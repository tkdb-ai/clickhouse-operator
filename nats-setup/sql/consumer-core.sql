-- Core NATS consumer (works on any ClickHouse version with the NATS engine).
-- At-most-once: messages published while no replica is subscribed are lost.
-- nats_queue_group makes the replicas share the subscription, so each message
-- is inserted by exactly one replica (replication copies it to the others).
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
         nats_queue_group          = '{{QUEUE_GROUP}}',
         nats_format               = 'JSONEachRow',
         nats_skip_broken_messages = 100;

CREATE MATERIALIZED VIEW {{DB}}.events_mv ON CLUSTER {{CLUSTER}}
TO {{DB}}.events AS
SELECT ts, event_type, user_id, payload FROM {{DB}}.events_queue;
