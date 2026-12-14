import datetime
import re
import secrets

import sqlalchemy
from flask import (
    Flask,
    redirect,
    render_template,
    request,
    send_from_directory,
    session,
    url_for,
)
from flask_sqlalchemy import SQLAlchemy
from markupsafe import Markup, escape
from sqlalchemy.exc import IntegrityError
from werkzeug.security import check_password_hash, generate_password_hash

app = Flask(__name__)
app.config.from_object("project.config.Config")
db = SQLAlchemy(app)

PER_PAGE = 20
MAX_PAGE = 1000
MAX_QUERY_LENGTH = 200
MAX_MESSAGE_LENGTH = 1000
MAX_USERNAME_LENGTH = 50
MAX_SPELL_WORDS = 10

WORD_RE = re.compile(r"[^\W\d_]+")
SIMPLE_WORD_RE = re.compile(r"[a-z]{3,30}")

# Home page: pick the 21 newest tweets with tweets_created_at_idx first,
# then join those few rows to users (query with a JOIN).
SQL_HOME = """
SELECT t.id_tweets, t.created_at, t.text, u.screen_name
FROM (
    SELECT id_tweets, id_users, created_at, text
    FROM tweets
    WHERE created_at IS NOT NULL
    ORDER BY created_at DESC
    LIMIT :limit OFFSET :offset
) AS t
LEFT JOIN users AS u ON u.id_users = t.id_users
ORDER BY t.created_at DESC, t.id_tweets DESC
"""

# Login: query without a JOIN, served by the UNIQUE index on username.
SQL_LOGIN = """
SELECT id_users, username, password
FROM credentials
WHERE username = :username
"""

SQL_INSERT_USER = """
INSERT INTO users (screen_name, name, created_at)
VALUES (:screen_name, :name, now())
RETURNING id_users
"""

SQL_INSERT_CREDENTIALS = """
INSERT INTO credentials (id_users, username, password)
VALUES (:id_users, :username, :password)
"""

SQL_INSERT_TWEET = """
INSERT INTO tweets (id_users, created_at, text, lang)
VALUES (:id_users, now(), :text, 'en')
"""

SQL_QUERY_NODES = """
SELECT numnode(websearch_to_tsquery('english', :q)) AS nodes
"""

# Full text search: the RUM index returns the matches already ordered by
# relevance, so only 21 rows are read before the join.
SQL_SEARCH = """
SELECT t.id_tweets, t.created_at, t.text, t.distance, u.screen_name
FROM (
    SELECT id_tweets, id_users, created_at, text,
           to_tsvector('english', text) <=> websearch_to_tsquery('english', :q) AS distance
    FROM tweets
    WHERE to_tsvector('english', text) @@ websearch_to_tsquery('english', :q)
    ORDER BY to_tsvector('english', text) <=> websearch_to_tsquery('english', :q)
    LIMIT :limit OFFSET :offset
) AS t
LEFT JOIN users AS u ON u.id_users = t.id_users
ORDER BY t.distance
"""

# Highlighting is only computed for the rows that are displayed.
SQL_HEADLINES = """
SELECT id_tweets,
       ts_headline('english', text, websearch_to_tsquery('english', :q), :options) AS headline
FROM tweets
WHERE id_tweets = ANY(:ids)
"""

SQL_WORD_EXISTS = """
SELECT 1 FROM fts_words WHERE word = :w
"""

SQL_WORD_SUGGEST = """
SELECT word
FROM fts_words
WHERE word % :w
ORDER BY similarity(word, :w) DESC, ndoc DESC
LIMIT 1
"""


def clean(value):
    """Remove NUL characters, which PostgreSQL text values cannot hold."""
    return (value or "").replace("\x00", "")


def get_page():
    """Read ?page=N, falling back to 1 and capping at MAX_PAGE."""
    try:
        page = int(request.args.get("page", "1"))
    except ValueError:
        page = 1
    return max(1, min(page, MAX_PAGE))


def format_time(value):
    if value is None:
        return "unknown time"
    if value.tzinfo is not None:
        value = value.astimezone(datetime.timezone.utc)
    return value.strftime("%Y-%m-%d %H:%M:%S UTC")


def build_messages(rows, headlines=None):
    """Turn database rows into the dictionaries used by the templates."""
    messages = []
    for row in rows:
        body = row["text"] or ""
        if headlines is not None and row["id_tweets"] in headlines:
            body = headlines[row["id_tweets"]]
        messages.append({
            "screen_name": row["screen_name"] or "unknown",
            "created_at": format_time(row["created_at"]),
            "body": body,
        })
    return messages


def insert_account(username, password_hash):
    """Create the users and credentials rows in one transaction.

    Returns the new id_users, or None when the username is already taken.
    """
    try:
        id_users = db.session.execute(
            sqlalchemy.text(SQL_INSERT_USER),
            {"screen_name": username, "name": username},
        ).scalar_one()
        db.session.execute(
            sqlalchemy.text(SQL_INSERT_CREDENTIALS),
            {"id_users": id_users, "username": username, "password": password_hash},
        )
        db.session.commit()
    except IntegrityError:
        db.session.rollback()
        return None
    return id_users


def highlight(rows, q):
    """Return {id_tweets: Markup} with the matching words wrapped in <mark>."""
    ids = [row["id_tweets"] for row in rows]
    if not ids:
        return {}
    # Random markers cannot be guessed, so tweet text cannot forge them.
    start = "hlstart{}".format(secrets.token_hex(8))
    stop = "hlstop{}".format(secrets.token_hex(8))
    options = "StartSel={}, StopSel={}, HighlightAll=true".format(start, stop)
    result = db.session.execute(
        sqlalchemy.text(SQL_HEADLINES),
        {"q": q, "options": options, "ids": ids},
    ).mappings().all()
    headlines = {}
    for row in result:
        html = str(escape(row["headline"] or ""))
        html = html.replace(start, "<mark>").replace(stop, "</mark>")
        headlines[row["id_tweets"]] = Markup(html)
    return headlines


def correct_word(word):
    """Return the word itself when it is known, else the most similar known word."""
    found = db.session.execute(
        sqlalchemy.text(SQL_WORD_EXISTS),
        {"w": word},
    ).first()
    if found is not None:
        return word
    row = db.session.execute(
        sqlalchemy.text(SQL_WORD_SUGGEST),
        {"w": word},
    ).first()
    if row is None:
        return word
    return row[0]


def spelling_suggestion(q):
    """Return a corrected version of q, or None when nothing looks misspelled."""
    lowered = q.lower()
    corrections = {}
    for word in WORD_RE.findall(lowered):
        if len(corrections) >= MAX_SPELL_WORDS:
            break
        if word in corrections:
            continue
        if not SIMPLE_WORD_RE.fullmatch(word):
            continue
        corrections[word] = correct_word(word)
    changed = {}
    for word, corrected in corrections.items():
        if corrected != word:
            changed[word] = corrected
    if not changed:
        return None

    def replace(match):
        word = match.group(0)
        return changed.get(word, word)

    return WORD_RE.sub(replace, lowered)


@app.route("/")
def index():
    page = get_page()
    offset = (page - 1) * PER_PAGE
    rows = db.session.execute(
        sqlalchemy.text(SQL_HOME),
        {"limit": PER_PAGE + 1, "offset": offset},
    ).mappings().all()
    has_next = len(rows) > PER_PAGE and page < MAX_PAGE
    messages = build_messages(rows[:PER_PAGE])
    return render_template(
        "index.html",
        messages=messages,
        page=page,
        has_next=has_next,
    )


@app.route("/login", methods=["GET", "POST"])
def login():
    if "id_users" in session:
        return redirect(url_for("index"))
    error = None
    username = ""
    if request.method == "POST":
        username = clean(request.form.get("username")).strip()
        password = request.form.get("password", "")
        row = db.session.execute(
            sqlalchemy.text(SQL_LOGIN),
            {"username": username},
        ).mappings().first()
        if row is not None and check_password_hash(row["password"], password):
            session.clear()
            session["id_users"] = row["id_users"]
            session["username"] = row["username"]
            return redirect(url_for("index"))
        error = "Incorrect username or password."
    return render_template("login.html", error=error, username=username)


@app.route("/logout")
def logout():
    session.clear()
    return redirect(url_for("index"))


@app.route("/create_account", methods=["GET", "POST"])
def create_account():
    if "id_users" in session:
        return redirect(url_for("index"))
    error = None
    username = ""
    if request.method == "POST":
        username = clean(request.form.get("username")).strip()
        password = request.form.get("password", "")
        password2 = request.form.get("password2", "")
        if not username or not password or not password2:
            error = "Username and both password fields are required."
        elif len(username) > MAX_USERNAME_LENGTH:
            error = "Username must be at most {} characters.".format(MAX_USERNAME_LENGTH)
        elif password != password2:
            error = "Passwords do not match."
        else:
            id_users = insert_account(username, generate_password_hash(password))
            if id_users is None:
                error = "That username is already taken."
            else:
                session.clear()
                session["id_users"] = id_users
                session["username"] = username
                return redirect(url_for("index"))
    return render_template("create_account.html", error=error, username=username)


@app.route("/create_message", methods=["GET", "POST"])
def create_message():
    if "id_users" not in session:
        return redirect(url_for("login"))
    error = None
    message = ""
    if request.method == "POST":
        message = clean(request.form.get("text")).strip()
        if not message:
            error = "Message cannot be empty."
        elif len(message) > MAX_MESSAGE_LENGTH:
            error = "Message must be at most {} characters.".format(MAX_MESSAGE_LENGTH)
        else:
            db.session.execute(
                sqlalchemy.text(SQL_INSERT_TWEET),
                {"id_users": session["id_users"], "text": message},
            )
            db.session.commit()
            return redirect(url_for("index"))
    return render_template(
        "create_message.html",
        error=error,
        message=message,
        max_length=MAX_MESSAGE_LENGTH,
    )


@app.route("/search")
def search():
    q = clean(request.args.get("q")).strip()[:MAX_QUERY_LENGTH]
    page = get_page()
    messages = []
    has_next = False
    empty_query = False
    suggestion = None
    if q:
        suggestion = spelling_suggestion(q)
        nodes = db.session.execute(
            sqlalchemy.text(SQL_QUERY_NODES),
            {"q": q},
        ).scalar_one()
        if nodes == 0:
            empty_query = True
        else:
            offset = (page - 1) * PER_PAGE
            rows = db.session.execute(
                sqlalchemy.text(SQL_SEARCH),
                {"q": q, "limit": PER_PAGE + 1, "offset": offset},
            ).mappings().all()
            has_next = len(rows) > PER_PAGE and page < MAX_PAGE
            shown = rows[:PER_PAGE]
            messages = build_messages(shown, highlight(shown, q))
    return render_template(
        "search.html",
        q=q,
        page=page,
        messages=messages,
        has_next=has_next,
        empty_query=empty_query,
        suggestion=suggestion,
    )


@app.route("/static/<path:filename>")
def staticfiles(filename):
    return send_from_directory(app.config["STATIC_FOLDER"], filename)
