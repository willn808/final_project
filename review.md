# Review pass

Below are the assignment README and the current state of my final project, which you wrote in an earlier session. It is deployed and working: test.sh passes fully against production (31.5 million tweets, 7.2 million users). Measured page times: home 10 ms, home page 500 50 ms, searches 0.3 to 1.3 s. .env.prod is not shown; it sets the same variables as .env.dev plus FLASK_DEBUG=0, APP_FOLDER=/home/app/web and a real SECRET_KEY.

Act as a strict grader, then fix what you find.

1. Audit every requirement of Tasks 1 to 7 and the "Other Notes" in the README against the code. The professor clicks through the site live and gives zero for a route that returns any error page, and negative points for SQL injection.
2. Hunt for anything that could produce a 500: odd query strings (empty, very long, NUL bytes, emoji, only punctuation, websearch syntax like quotes, OR and minus), bad or huge page numbers, very long usernames, passwords or messages, a session cookie whose user no longer exists, forms submitted with missing fields, GET versus POST on every route.
3. Known cosmetic bug to fix: tweets imported from Twitter are stored HTML-encoded, so the site shows a literal "&amp;" (also &lt; and &gt;). Decode entities with html.unescape before the text is escaped for display, on the home page and in the highlighted search results, without opening an XSS hole.
4. Add a custom error page for 404 and 500 that keeps the menu, so a mistyped URL still looks like the site.
5. Write README.md for the repo: what the project is, the build badge https://github.com/willn808/final_project/actions/workflows/build.yml/badge.svg, the tech stack, how to run the dev stack and the tests, how the production data was loaded (the twitter_postgres_indexes homework loader, then migrate.sql and migrate2.sql to remove duplicate users and tweets and add primary keys), and a table of each route with its SQL query and the index that makes it fast.
6. Extend test.sh to cover everything you fix.

Rules, same as before:
- Do NOT change docker-compose.prod.yml, services/postgres/, services/nginx/, .env.prod, services/web/Dockerfile.prod, services/web/entrypoint.prod.sh, services/web/requirements.txt.
- Raw SQL with bind parameters only. No DDL. Never count(*) or scan the big tables. Queries must keep using the existing indexes.
- flake8 --ignore=E501,F401 must pass, with W503 and W504 both active.
- Change only what needs changing. Do not rewrite working code for style.

Output format: exactly one fenced code block opened with ```bash containing one bash script, run from the repo root, that rewrites ONLY the files you changed, using cat with quoted heredocs and a different delimiter per file. Start the script with a comment block of at most 25 lines listing what you found and what you changed. No docker or git commands. No triple backticks inside the script. No text outside the code block.
