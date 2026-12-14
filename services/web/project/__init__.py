import datetime
import html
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
from sqlalchemy.exc import IntegrityError, OperationalError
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
MAX_BIGINT = 2 ** 63 - 1
# /search statements are cancelled after this long, well before gunicorn's
# 30 second worker timeout would turn a slow query into a 502 page.
SEARCH_TIMEOUT = "20s"
QUERY_CANCELED = "57014"

ERROR_PAGES = {
    400: ("Bad request", "The server could not understand that request."),
    404: ("Page not found", "There is no page at this address."),
    405: ("Method not allowed", "This page cannot be requested that way."),
    413: ("Request too large", "That request is too large."),
    500: ("Something went wrong", "The server hit an unexpected error. Please try again."),
}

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

# Session check: one lookup in the primary key of credentials.
SQL_SESSION_USER = """
SELECT username
FROM credentials
WHERE id_users = :id_users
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

# Applies to the current transaction only (third argument true).
SQL_SEARCH_TIMEOUT = """
SELECT set_config('statement_timeout', :timeout, true)
"""

# nodes = 0: the query has no lexemes (stop words, punctuation).
# tree = 'T': the query has no part an index can look up (only -excluded words).
SQL_QUERY_INFO = """
SELECT numnode(s.tsq) AS nodes, querytree(s.tsq) AS tree
FROM (SELECT websearch_to_tsquery('english', :q) AS tsq) AS s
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
        # Tweets are stored the way Twitter sends them, with & < > as HTML
        # entities. Decode here; Jinja escapes the result again on output.
        body = html.unescape(row["text"] or "")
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
        # Decode the stored entities first, escape everything, and only then
        # turn the markers into the one tag that is allowed through.
        marked = str(escape(html.unescape(row["headline"] or "")))
        marked = marked.replace(start, "<mark>").replace(stop, "</mark>")
        headlines[row["id_tweets"]] = Markup(marked)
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


def error_page(error):
    """Show HTTP errors inside the normal site layout, menu included."""
    code = getattr(error, "code", None)
    if code not in ERROR_PAGES:
        code = 500
    title, detail = ERROR_PAGES[code]
    return render_template("error.html", code=code, title=title, detail=detail), code


for error_code in ERROR_PAGES:
    app.register_error_handler(error_code, error_page)


@app.before_request
def drop_stale_session():
    """Forget a login cookie whose account no longer exists."""
    if "id_users" not in session:
        return None
    id_users = session["id_users"]
    row = None
    if isinstance(id_users, int) and not isinstance(id_users, bool) and 0 < id_users <= MAX_BIGINT:
        row = db.session.execute(
            sqlalchemy.text(SQL_SESSION_USER),
            {"id_users": id_users},
        ).first()
    if row is None:
        session.clear()
    return None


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
            # Store & < > as entities, exactly like the imported tweets, so
            # that build_messages() can decode every row the same way and
            # the text comes back exactly as it was typed.
            db.session.execute(
                sqlalchemy.text(SQL_INSERT_TWEET),
                {"id_users": session["id_users"], "text": html.escape(message, quote=False)},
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
    timed_out = False
    suggestion = None
    if q:
        try:
            db.session.execute(
                sqlalchemy.text(SQL_SEARCH_TIMEOUT),
                {"timeout": SEARCH_TIMEOUT},
            )
            suggestion = spelling_suggestion(q)
            info = db.session.execute(
                sqlalchemy.text(SQL_QUERY_INFO),
                {"q": q},
            ).mappings().one()
            # Without at least one positive word the RUM index has nothing
            # to look up and every tweet would have to be scanned.
            if info["nodes"] == 0 or (info["tree"] or "").strip() in ("", "T"):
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
        except OperationalError as exc:
            if getattr(exc.orig, "pgcode", None) != QUERY_CANCELED:
                raise
            db.session.rollback()
            messages = []
            has_next = False
            timed_out = True
    return render_template(
        "search.html",
        q=q,
        page=page,
        messages=messages,
        has_next=has_next,
        empty_query=empty_query,
        timed_out=timed_out,
        suggestion=suggestion,
    )


@app.route("/static/<path:filename>")
def staticfiles(filename):
    return send_from_directory(app.config["STATIC_FOLDER"], filename)
