CREATE EXTENSION postgis;
CREATE EXTENSION rum;
CREATE EXTENSION pg_trgm;

\set ON_ERROR_STOP on

BEGIN;
CREATE SEQUENCE users_id_users_seq START 5000000000000000000;
CREATE SEQUENCE tweets_id_tweets_seq START 5000000000000000000;
/*
 * Users may be partially hydrated with only a name/screen_name 
 * if they are first encountered during a quote/reply/mention 
 * inside of a tweet someone else's tweet.
 */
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

/*
 * Tweets may be entered in hydrated or unhydrated form.
 */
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
CREATE TABLE credentials (
    id_users BIGINT PRIMARY KEY REFERENCES users(id_users),
    username TEXT NOT NULL UNIQUE,
    password TEXT NOT NULL
);

CREATE INDEX tweets_created_at_idx ON tweets(created_at);
CREATE INDEX tweets_rum_idx ON tweets USING rum(to_tsvector('english', text) rum_tsvector_ops);
/*
 * Words that appear in the tweets, used for spelling suggestions.
 * After loading data, run: REFRESH MATERIALIZED VIEW fts_words;
 */
CREATE MATERIALIZED VIEW fts_words AS
SELECT word, ndoc
FROM ts_stat($$ SELECT to_tsvector('simple', text) FROM public.tweets TABLESAMPLE SYSTEM (5) $$)
WHERE ndoc >= 5 AND word ~ '^[a-z]{3,30}$';
CREATE UNIQUE INDEX fts_words_word_idx ON fts_words(word);
CREATE INDEX fts_words_trgm_idx ON fts_words USING gin(word gin_trgm_ops);
CREATE TABLE tweet_urls (
    id_tweets BIGINT,
    urls TEXT
);


CREATE TABLE tweet_mentions (
    id_tweets BIGINT,
    id_users BIGINT
);

CREATE TABLE tweet_tags (
    id_tweets BIGINT,
    tag TEXT
);
COMMENT ON TABLE tweet_tags IS 'This table links both hashtags and cashtags';


CREATE TABLE tweet_media (
    id_tweets BIGINT,
    urls TEXT,
    type TEXT
);

/*
 * Precomputes the total number of occurrences for each hashtag
 */
CREATE MATERIALIZED VIEW tweet_tags_total AS (
    SELECT 
        row_number() over (order by count(*) desc) AS row,
        tag, 
        count(*) AS total
    FROM tweet_tags
    GROUP BY tag
    ORDER BY total DESC
);

/*
 * Precomputes the number of hashtags that co-occur with each other
 */
CREATE MATERIALIZED VIEW tweet_tags_cooccurrence AS (
    SELECT 
        t1.tag AS tag1,
        t2.tag AS tag2,
        count(*) AS total
    FROM tweet_tags t1
    INNER JOIN tweet_tags t2 ON t1.id_tweets = t2.id_tweets
    GROUP BY t1.tag, t2.tag
    ORDER BY total DESC
);

COMMIT;
