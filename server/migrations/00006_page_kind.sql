-- A page's kind (docs/protocol.md sections 6 and 7, ADR 0022): talk, call or text. The create
-- request names it; the idempotent replay compares it and the answer action branches on it, so
-- it is a column rather than re-parsed from the stored envelope.
--
-- Expand-only: the default makes every in-flight page, and every row the previous server version
-- inserts, a talk page, which is what both of them are.

-- +goose Up
ALTER TABLE active_pages ADD COLUMN kind TEXT NOT NULL DEFAULT 'talk'
  CHECK (kind IN ('talk', 'call', 'text'));

-- +goose Down
ALTER TABLE active_pages DROP COLUMN kind;
