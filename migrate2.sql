\set ON_ERROR_STOP on
\timing on
SET work_mem TO '2GB';
SET maintenance_work_mem TO '1GB';
SET max_parallel_maintenance_workers TO 60;
SET max_parallel_workers TO 60;

/* clean up the two leftovers from the first run */
DROP INDEX IF EXISTS tweets_rum_idx;
DROP INDEX IF EXISTS tweets_created_at_idx;

/* one row per tweet: keep the old table as tweets_raw, build the new one from it */
BEGIN;
ALTER TABLE tweets RENAME TO tweets_raw;
CREATE TABLE tweets (
    id_tweets BIGINT PRIMARY KEY DEFAULT nextval('tweets_id_tweets_seq'),
    id_users BIGINT,
    created_at TIMESTAMPTZ,
    in_reply_to_status_id BIGINT,
    in_reply_to_user_id BIGINT,
    quoted_status_id BIGINT,
    retweet_count SMALLINT,
    favorite_count SMALLINT,
    quote_count SMALLINT,
    withheld_copyright BOOLEAN,
    withheld_in_countries VARCHAR(2)[],
    source TEXT,
    text TEXT,
    country_code VARCHAR(2),
    state_code VARCHAR(2),
    lang TEXT,
    place_name TEXT,
    geo geometry
);
INSERT INTO tweets
SELECT DISTINCT ON (id_tweets) *
FROM tweets_raw
WHERE id_tweets IS NOT NULL
ORDER BY id_tweets;
COMMIT;
ANALYZE tweets;
SELECT (SELECT count(*) FROM tweets_raw) AS rows_before, (SELECT count(*) FROM tweets) AS rows_after;

CREATE INDEX tweets_created_at_idx ON tweets(created_at);
SELECT 'STARTING RUM INDEX' AS status;
CREATE INDEX CONCURRENTLY tweets_rum_idx ON tweets USING rum(to_tsvector('english', text) rum_tsvector_ops);
SELECT 'MIGRATION FINISHED' AS status;
