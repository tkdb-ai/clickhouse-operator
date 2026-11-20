-- Target table: where the data lives. Replicated across every replica of the
-- cluster. Never dropped by `nats.sh configure` -- only the consumer side is.
CREATE DATABASE IF NOT EXISTS {{DB}} ON CLUSTER {{CLUSTER}};

CREATE TABLE IF NOT EXISTS {{DB}}.events ON CLUSTER {{CLUSTER}}
(
    ts         DateTime64(3),
    event_type LowCardinality(String),
    user_id    UInt64,
    payload    String
)
ENGINE = ReplicatedMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (event_type, ts);
