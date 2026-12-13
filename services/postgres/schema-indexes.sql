SET max_parallel_maintenance_workers TO 60;
SET max_parallel_workers TO 60;
SET maintenance_work_mem TO '8GB';

CREATE INDEX ON tweet_tags(tag, id_tweets);
CREATE INDEX ON tweet_tags(id_tweets, tag);
CREATE INDEX ON tweets(id_tweets, lang);
CREATE INDEX ON tweets USING gin(to_tsvector('english',text));
