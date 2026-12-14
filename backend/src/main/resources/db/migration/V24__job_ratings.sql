-- The request and its confirmed reservation identify both parties.
CREATE TABLE job_ratings (
    id TEXT PRIMARY KEY,
    request_id TEXT NOT NULL UNIQUE REFERENCES requests(id) ON DELETE CASCADE,
    score SMALLINT NOT NULL CHECK (score BETWEEN 0 AND 100),
    review TEXT CHECK (char_length(review) BETWEEN 1 AND 1000 AND review ~ '[^[:space:]]'),
    status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','held','published','overturned')),
    submitted_at TIMESTAMPTZ NOT NULL
);
