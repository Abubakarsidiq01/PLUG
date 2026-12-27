-- Rate-limit counters shared by every backend instance. The key is a SHA-256 hash, never the raw phone number or address.
CREATE TABLE rate_windows (
    key_hash   TEXT PRIMARY KEY,
    count      INTEGER NOT NULL,
    window_end TIMESTAMPTZ NOT NULL
);
CREATE INDEX rate_windows_window_end_idx ON rate_windows(window_end);
