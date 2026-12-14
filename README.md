# Chirp: a Twitter clone on the Instagram tech stack

[![tests](https://github.com/willn808/final_project/actions/workflows/build.yml/badge.svg)](https://github.com/willn808/final_project/actions/workflows/build.yml)

Chirp is a database-backed Twitter clone. Visitors can read the newest
messages, search all messages with ranked full text search, create an
account, log in and post messages. The production database holds
31.5 million tweets and 7.2 million users.

## Tech stack

| Layer | Technology |
|---|---|
| Web server (production) | nginx reverse proxy in front of gunicorn |
| Application | Python 3.11, Flask, Jinja2 templates |
| Database access | SQLAlchemy connection pool with hand-written SQL and bind parameters (no ORM models) |
| Database | PostgreSQL with the RUM, pg_trgm and PostGIS extensions |
| Containers | Docker Compose: `docker-compose.yml` (development), `docker-compose.prod.yml` (production) |
| Continuous integration | GitHub Actions (`.github/workflows/build.yml`) |

## Repository layout

    docker-compose.yml          development stack: web (Flask dev server) + db
    docker-compose.prod.yml     production stack: nginx + web (gunicorn) + db
    services/postgres/          database image and schema.sql (tables and all indexes)
    services/web/project/       the Flask application and its templates
    services/nginx/             nginx configuration
    load_test_data.sh           fills the development database with test data
    test.sh                     end-to-end tests (curl)

## Running the development stack

    docker compose up -d --build
    ./load_test_data.sh

The site is then at <http://localhost:1142>. `schema.sql` is loaded
automatically the first time the database container starts, and the
database lives in a named volume, so `docker compose down` keeps the data.
`load_test_data.sh` inserts 1,000 users and 20,000 tweets and can be run
more than once.

## Running the tests

    ./test.sh                                 # development stack on http://localhost:1142
    TEST_STALE_SESSION=1 ./test.sh            # development only, see below
    BASE_URL=http://localhost:1142 ./test.sh  # any other server, for example production
    SKIP_SEARCH=1 ./test.sh                   # skip the /search checks

`test.sh` uses only curl. It walks through every route, logged out and
logged in, and checks the menu, the error messages, pagination, search
highlighting, spelling suggestions, SQL injection strings, odd input
(NUL bytes, emoji, very long values, missing form fields, bad page
numbers), the 404 and 405 error pages and the HTML escaping of messages.
Each run creates two accounts and three messages on the server it tests.

`TEST_STALE_SESSION=1` additionally deletes the test account with
`docker compose exec db psql` and checks that its old cookie is treated as
logged out. It needs the development database, so do not use it against
production. GitHub Actions runs the tests with this option.

The search checks assume the word `happy` exists and that `hapy` is
corrected to `happy`; override them with `SEARCH_WORD`, `TYPO_QUERY` and
`TYPO_EXPECT` if the loaded data is different.

Lint, exactly as the production image build does it:

    docker compose exec -T web sh -c "pip install --quiet flake8==6.0.0 && flake8 --ignore=E501,F401 ."

## Running production

Production reads its settings from `.env.prod`, which holds the same
variables as `.env.dev` with these differences:

    FLASK_DEBUG=0
    APP_FOLDER=/home/app/web
    SECRET_KEY=<a long random value that is kept private>

Then:

    docker compose -f docker-compose.prod.yml up -d --build

nginx listens on port 1142. Development and production use the same port,
so only one of the two stacks can run at a time on one machine.

## How the production data was loaded

1. The tweets and users were loaded with the loader from the
   `twitter_postgres_indexes` homework. Its database directory,
   `$HOME/bigdata/pg_normalized_batch`, is the directory that
   `docker-compose.prod.yml` mounts into the db container, so the web site
   runs directly on top of that data.
2. `migrate.sql` and `migrate2.sql` were then run once. They remove the
   duplicate users and tweets left by the loader and add the primary keys,
   so that the database matches `services/postgres/schema.sql`.
3. `fts_words`, the word list behind the spelling suggestions, is a
   materialized view over a 5% sample of the tweets. It has to be refreshed
   after bulk loading: `REFRESH MATERIALIZED VIEW fts_words;`

Result: 31.5 million tweets and 7.2 million users.

## Routes, queries and indexes

Every statement is raw SQL with bind parameters. No route counts or scans
a big table: each list asks for 21 rows and shows 20, and the extra row
tells the page whether a next page exists.

| Route | SQL | Index that makes it fast |
|---|---|---|
| `/` | `SELECT ... FROM tweets WHERE created_at IS NOT NULL ORDER BY created_at DESC LIMIT 21 OFFSET :offset`, then `LEFT JOIN users` for those 21 rows (query with a JOIN) | `tweets_created_at_idx` (btree, read backwards, stops after the requested rows); primary key of `users` for the join |
| `/login` | `SELECT id_users, username, password FROM credentials WHERE username = :username` (query without a JOIN) | `credentials_username_key` (UNIQUE btree) |
| `/logout` | none, the session cookie is cleared | none needed |
| `/create_account` | `INSERT INTO users ... RETURNING id_users` and `INSERT INTO credentials ...` in one transaction | `credentials_username_key` rejects an existing username with one btree lookup; the rollback also removes the `users` row |
| `/create_message` | `INSERT INTO tweets (id_users, created_at, text, lang) VALUES (:id_users, now(), :text, 'en')` | no read; the new row is added to the primary key, `tweets_created_at_idx` and `tweets_rum_idx`, so it shows up on `/` and in `/search` at once |
| `/search` results | `SELECT ... FROM tweets WHERE to_tsvector('english', text) @@ websearch_to_tsquery('english', :q) ORDER BY to_tsvector('english', text) <=> websearch_to_tsquery('english', :q) LIMIT 21 OFFSET :offset`, then `LEFT JOIN users` | `tweets_rum_idx` (RUM): finds the matches and returns them ordered by relevance; primary key of `users` for the join |
| `/search` highlighting | `SELECT id_tweets, ts_headline('english', text, websearch_to_tsquery('english', :q), :options) FROM tweets WHERE id_tweets = ANY(:ids)` for the 20 rows shown | primary key of `tweets` |
| `/search` spelling | `SELECT 1 FROM fts_words WHERE word = :w`, then `SELECT word FROM fts_words WHERE word % :w ORDER BY similarity(word, :w) DESC, ndoc DESC LIMIT 1` | `fts_words_word_idx` (UNIQUE btree) and `fts_words_trgm_idx` (GIN with `gin_trgm_ops`, pg_trgm) |
| any request with a login cookie | `SELECT username FROM credentials WHERE id_users = :id_users` | primary key of `credentials` |

Two small statements protect `/search`. `querytree()` and `numnode()` on
the parsed query detect searches with nothing to look up in the index
(only stop words, only punctuation, only excluded words such as `-word`),
and those get a friendly note instead of a scan of every tweet. A 20 second
`statement_timeout`, set for the request's transaction only, stops a query
that runs too long.

Page times measured on the production data: home page 10 ms, home page 500
50 ms, searches 0.3 to 1.3 s. OFFSET gets slower the deeper it goes, so
page numbers are capped at 1000.

## Safety notes

* SQL injection: user input only ever reaches PostgreSQL as a bind parameter.
* XSS: Jinja2 escapes everything it prints. Tweets are stored the way
  Twitter delivers them, with `&`, `<` and `>` as HTML entities; messages
  created on the site are stored the same way. The text is decoded once
  and then escaped again on output. Search highlighting escapes the text
  first and then inserts `<mark>` tags at random markers that tweet text
  cannot guess.
* Passwords are stored as salted hashes (werkzeug), never as plain text.
* 404, 405 and 500 errors are shown inside the site layout with the menu.

## Known limits

* nginx and gunicorn answer some malformed requests themselves (a URL
  longer than about 4 KB, a request body over 1 MB, missing files under
  `/static/`), so those error pages do not have the site layout. The search
  form limits a query to 200 characters, so the site itself never produces
  such a URL.
* Usernames are case sensitive.
