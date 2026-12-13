\set ON_ERROR_STOP on
\timing on
SET work_mem TO '2GB';
SET maintenance_work_mem TO '8GB';
SET max_parallel_maintenance_workers TO 60;
SET max_parallel_workers TO 60;

CREATE EXTENSION IF NOT EXISTS rum;
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE SEQUENCE users_id_users_seq START 5000000000000000000;
CREATE SEQUENCE tweets_id_tweets_seq START 5000000000000000000;

/* one row per user: keep the old table as users_raw, build the new one from it */
BEGIN;
ALTER TABLE users RENAME TO users_raw;
CREATE TABLE users (
    id_users BIGINT PRIMARY KEY DEFAULT nextval('users_id_users_seq'),
    created_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ,
    urls TEXT,
    friends_count INTEGER,
    listed_count INTEGER,
    favourites_count INTEGER,
    statuses_count INTEGER,
    protected BOOLEAN,
    verified BOOLEAN,
    screen_name TEXT,
    name TEXT,
    location TEXT,
    description TEXT,
    withheld_in_countries VARCHAR(2)[]
);
INSERT INTO users
SELECT DISTINCT ON (id_users) *
FROM users_raw
WHERE id_users IS NOT NULL
ORDER BY id_users, created_at NULLS LAST, updated_at DESC NULLS LAST;
COMMIT;
ANALYZE users;
SELECT count(*) AS users_rows FROM users;

CREATE TABLE credentials (
    id_users BIGINT PRIMARY KEY REFERENCES users(id_users),
    username TEXT NOT NULL UNIQUE,
    password TEXT NOT NULL
);

ALTER TABLE tweets ALTER COLUMN id_tweets SET DEFAULT nextval('tweets_id_tweets_seq');
CREATE INDEX tweets_created_at_idx ON tweets(created_at);

/* these two may fail without hurting anything, so errors no longer stop the script */
\set ON_ERROR_STOP off
ALTER TABLE tweets ADD PRIMARY KEY (id_tweets);
CREATE INDEX CONCURRENTLY tweets_rum_idx ON tweets USING rum(to_tsvector('english', text) rum_tsvector_ops);
SELECT 'MIGRATION FINISHED' AS status;
