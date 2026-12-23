-- Radio dongle status and restarts. Adds two tables and touches nothing else,
-- so it is safe to run again.

-- What the reader machine last said about its radio dongle. One row.
CREATE TABLE IF NOT EXISTS dongle_status (
  id          INTEGER PRIMARY KEY CHECK(id = 1),
  seen_at     TEXT NOT NULL,           -- ISO 8601 UTC, when the panel heard it
  usb_present INTEGER NOT NULL,
  meters      TEXT NOT NULL            -- JSON: failures and last reading per meter
);

-- Restarts of the dongle's USB port, asked for on the panel or done by the
-- reader on its own. Pruned nightly.
CREATE TABLE IF NOT EXISTS dongle_resets (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  source       TEXT NOT NULL CHECK(source IN ('manual', 'auto')),
  status       TEXT NOT NULL CHECK(status IN ('pending', 'running', 'ok', 'failed', 'expired')),
  requested_at TEXT NOT NULL,
  started_at   TEXT,
  finished_at  TEXT,
  method       TEXT,                   -- the step that worked, or the last one tried
  detail       TEXT
);
CREATE INDEX IF NOT EXISTS dongle_resets_status ON dongle_resets(status);
