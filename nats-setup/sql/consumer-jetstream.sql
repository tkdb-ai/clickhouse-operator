-- JetStream consumer (needs a ClickHouse version that has nats_stream /
-- nats_consumer_name). Messages are kept in the stream until acked, so nothing
-- is lost while ClickHouse is down. All replicas pull from the same durable
-- consumer, so each message is delivered to exactly one of them.
CREATE TABLE {{DB}}.events_queue ON CLUSTER {{CLUSTER}}
(
    ts         DateTime64(3),
    event_type String,
    user_id    UInt64,
    payload    String
)
ENGINE = NATS
SETTINGS nats_url                  = '{{NATS_URL}}',
         nats_subjects             = '{{SUBJECTS}}',
         nats_stream               = '{{STREAM}}',
         nats_consumer_name        = '{{CONSUMER}}',
         nats_format               = 'JSONEachRow',
         nats_skip_broken_messages = 100;

CREATE MATERIALIZED VIEW {{DB}}.events_mv ON CLUSTER {{CLUSTER}}
TO {{DB}}.events AS
SELECT ts, event_type, user_id, payload FROM {{DB}}.events_queue;
