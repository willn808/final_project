#!/bin/bash
# Fills the DEVELOPMENT database (docker-compose.yml) with generated test data:
# 1,000 users and 20,000 tweets built from a small fixed vocabulary.
# Safe to run more than once (fixed ids + ON CONFLICT DO NOTHING).
set -e
cd "$(dirname "$0")"

echo "Waiting for the dev database..."
ready=0
for attempt in $(seq 1 60); do
    if docker compose exec -T db pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
if [ "$ready" != "1" ]; then
    echo "The dev database did not become ready (attempt $attempt)."
    exit 1
fi

echo "Loading test data..."
docker compose exec -T db psql -v ON_ERROR_STOP=1 <<'EOF_SQL'
BEGIN;

INSERT INTO users (id_users, created_at, screen_name, name, description)
SELECT
    g,
    timestamptz '2020-01-01 00:00:00+00' + g * interval '1 hour',
    'test_user_' || g,
    'Test User ' || g,
    'generated test user'
FROM generate_series(1, 1000) AS g
ON CONFLICT (id_users) DO NOTHING;

INSERT INTO tweets (id_tweets, id_users, created_at, text, lang)
SELECT
    g,
    1 + (g * 7) % 1000,
    timestamptz '2021-01-01 00:00:00+00' + g * interval '1 minute',
    concat_ws(' ',
        v.w[1 + g % 3],
        v.w[4 + (g / 3) % 21],
        v.w[4 + (g / 63) % 21],
        v.w[4 + (g * 5 + 2) % 21],
        v.w[1 + (g / 7) % 24],
        v.w[4 + (g * 11 + 9) % 21]
    ),
    'en'
FROM generate_series(1, 20000) AS g
CROSS JOIN (
    SELECT ARRAY[
        'happy', 'birthday', 'coffee',
        'morning', 'friend', 'weekend', 'music', 'sunshine', 'pizza', 'garden',
        'travel', 'movie', 'puppy', 'dinner', 'beach', 'book', 'summer',
        'winter', 'laugh', 'dream', 'party', 'smile', 'river', 'city'
    ] AS w
) AS v
ON CONFLICT (id_tweets) DO NOTHING;

COMMIT;

-- fts_words samples 5% of the table pages, so on this small table we repeat
-- the refresh until the sample contains the words the tests rely on.
DO $$
DECLARE
    found_words integer := 0;
BEGIN
    FOR attempt IN 1..20 LOOP
        REFRESH MATERIALIZED VIEW fts_words;
        SELECT count(*) INTO found_words
        FROM fts_words
        WHERE word IN ('happy', 'birthday', 'coffee');
        EXIT WHEN found_words = 3;
    END LOOP;
    IF found_words < 3 THEN
        RAISE EXCEPTION 'fts_words does not contain the test vocabulary';
    END IF;
END
$$;

ANALYZE;

SELECT 'users' AS table_name, count(*) AS row_count FROM users
UNION ALL
SELECT 'tweets', count(*) FROM tweets
UNION ALL
SELECT 'fts_words', count(*) FROM fts_words;
EOF_SQL

echo "Test data loaded."
