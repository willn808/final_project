# What I need

Write the Flask application for my CSCI 143 final project, a Twitter clone. The official assignment is included below under "ASSIGNMENT README", followed by every relevant file in my repo.

I already did the Docker and database work by hand. The production database is running and holds about 31.5 million tweets and 7.2 million users. Your job is the application layer: Flask routes, HTML templates, a test script, and the development/CI setup. Implement Tasks 1 through 7 of the assignment.

# Files you must NOT change or recreate

- docker-compose.prod.yml
- everything in services/postgres/ (Dockerfile, schema.sql)
- everything in services/nginx/
- .env.prod
- services/web/Dockerfile.prod, services/web/entrypoint.prod.sh, services/web/requirements.txt

# Database facts

- PostgreSQL 18 with the postgis, rum and pg_trgm extensions. The schema is services/postgres/schema.sql, included below. Never run DDL from the app: no SQLAlchemy models, no create_all, no drop_all.
- users.id_users and tweets.id_tweets fill themselves from sequences. INSERTs must omit them and use RETURNING when the new id is needed.
- users has one row per user. Imported Twitter users have no row in credentials. A new account is one row in users (screen_name = name = the username, created_at = now()) plus one row in credentials (id_users, username, password hash), both in one transaction. credentials.username is UNIQUE: catch IntegrityError, roll back, and report that the username is taken.
- Indexes: users_pkey (id_users), tweets_pkey (id_tweets), tweets_created_at_idx btree (created_at), tweets_rum_idx rum (to_tsvector('english', text) rum_tsvector_ops), credentials_pkey (id_users), credentials_username_key (username). The materialized view fts_words(word, ndoc) has a unique btree on word and a gin_trgm_ops index on word.
- The tables are huge. Never count(*) on tweets or users. Never ORDER BY something an index does not serve. Never use LIKE/ILIKE on tweets. To know whether a next page exists, fetch 21 rows and display 20. Cap the page number at 1000.

# Code rules

- Put the app in services/web/project/__init__.py with templates in services/web/project/templates/. Keep project/config.py and add SECRET_KEY = os.getenv("SECRET_KEY", "dev-only-secret").
- gunicorn runs `manage:app`, so manage.py must still expose `app` and `cli`. Remove the User model and the create_db and seed_db commands. Remove the upload and media routes.
- All SQL is raw SQL through db.session.execute(sqlalchemy.text(...), {...}) with bind parameters. Never build SQL with f-strings, % or + from user input. A SQL injection costs me points.
- Passwords: werkzeug.security generate_password_hash / check_password_hash. Login state: Flask session holding id_users and username. Logout clears the session.
- Jinja autoescaping stays on. Tweets contain arbitrary text, so never mark raw tweet text as safe.
- Only use packages already in requirements.txt (markupsafe comes with Flask).
- Dockerfile.prod runs `flake8 --ignore=E501,F401 .` and the build fails on any other warning. That flag replaces flake8's default ignore list, so W503 and W504 are BOTH active: never break a line before or after a binary operator. Keep expressions on one line or use intermediate variables. No unused variables, two blank lines between top-level definitions, newline at end of file.

# Routes

Follow the assignment README. Specifics:

- `/` : newest 20 messages, with `?page=N` and newer/older links. Select the 21 tweets first using tweets_created_at_idx (ORDER BY created_at DESC LIMIT/OFFSET inside a subquery), then LEFT JOIN users for the screen name, and keep the ORDER BY on the outer query. Show screen name, time and text.
- `/login` : form with a password input. Query credentials by username (a query with no JOIN). One generic error message for a wrong username or wrong password. Redirect to `/` on success.
- `/logout` : clear the session, redirect to `/`.
- `/create_account` : username, password, password again. Errors for empty fields, mismatched passwords, username taken. Log the user in and redirect to `/` on success.
- `/create_message` : login required (redirect to /login otherwise). Insert into tweets (id_users, created_at = now(), text, lang = 'en'). Reject empty text. Redirect to `/`, where the new message must appear at the top.
- `/search?q=...&page=N` : full text search.
  - Build the query with websearch_to_tsquery('english', :q). If numnode(...) is 0 (empty or stop words only), show a friendly message and run no search.
  - Inside a subquery: WHERE to_tsvector('english', text) @@ query ORDER BY to_tsvector('english', text) <=> query LIMIT 21 OFFSET ..., also selecting that distance. The expression must be written exactly as to_tsvector('english', text) so the RUM index is used. Then LEFT JOIN users outside and ORDER BY the distance again.
  - Highlight with ts_headline('english', text, query, ...) computed only on the 20 displayed rows. Use unusual marker strings for StartSel/StopSel, HTML-escape the headline in Python, then replace the markers with <mark> and </mark> and wrap in Markup.
  - Spelling (Task 7): split q into lowercase words of letters only. For each word of 3+ letters not found in fts_words (exact match), look up `SELECT word FROM fts_words WHERE word % :w ORDER BY similarity(word, :w) DESC, ndoc DESC LIMIT 1`. If any word changed, show "Did you mean: <corrected query>" as a link to the corrected search.
- The menu on every page shows Home and Search always, Login and Create account when logged out, Create message and Logout (with the username) when logged in.
- Simple clean CSS inline in a base template. No external assets.

# Development and CI

- Rewrite docker-compose.yml (dev) so db is `build: services/postgres` with environment POSTGRES_USER=postgres, POSTGRES_PASSWORD=pass, PGUSER=postgres and a named volume mounted at /var/lib/postgresql (this image is PostgreSQL 18; mounting at /var/lib/postgresql/data makes it refuse to start). Keep web on host port 1142. Set .env.dev DATABASE_URL to postgresql://postgres:pass@db:5432/postgres.
- services/web/entrypoint.sh must only wait for postgres and exec the command.
- load_test_data.sh: fills the DEV database through `docker compose exec -T db psql` using generate_series: about 1,000 users and 20,000 tweets built from a small fixed vocabulary that includes the words happy, birthday and coffee, then REFRESH MATERIALIZED VIEW fts_words and ANALYZE.
- test.sh: bash with `set -e`, curl only, against BASE_URL (default http://localhost:1142). It checks every route returns 200 or the expected redirect, creates an account named test_<random>, logs out, logs in with a cookie jar, posts a message containing a random marker and checks the marker is on `/`, checks a wrong password is rejected, checks menu links by login state, sends SQL-injection strings to login and search and requires a normal 200 page, checks a search for `happy` returns highlighted results, checks `/search?q=hapy` suggests happy, and checks `?page=2` works. If SKIP_SEARCH=1 is set, skip every /search check (the big index may still be building). Print a line per check and end with ALL TESTS PASSED. Careful with `set -e` and pipes into grep: use explicit if statements.
- .github/workflows: replace the existing workflow with one that builds the dev stack, waits for it, runs load_test_data.sh, then test.sh.

# Output format

Reply with exactly one fenced code block, opened with ```bash, containing a single bash script that I run from the repo root. It recreates every file you are writing with `mkdir -p` and `cat > path <<'EOF_SOMETHING'` heredocs (quoted delimiters, a different delimiter per file), and does chmod +x on the shell scripts. Complete files only, no placeholders. No docker or git commands in the script. No triple backticks anywhere inside the script. No text outside the code block.

Keep your private reasoning brief: settle the design quickly, then write each file once. Do not draft the code in your reasoning.
