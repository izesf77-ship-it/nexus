-- +goose Up
-- An upload passes through `assembling` while the server concatenates and
-- hashes its chunks. The state exists so two simultaneous complete calls
-- cannot both insert an attachment; it is not visible to clients.

ALTER TABLE uploads DROP CONSTRAINT IF EXISTS uploads_status_check;
UPDATE uploads SET status = 'open' WHERE status = 'assembling';
ALTER TABLE uploads ADD CONSTRAINT uploads_status_check
    CHECK (status IN ('open', 'assembling', 'complete', 'aborted'));

-- +goose Down
UPDATE uploads SET status = 'open' WHERE status = 'assembling';
ALTER TABLE uploads DROP CONSTRAINT IF EXISTS uploads_status_check;
ALTER TABLE uploads ADD CONSTRAINT uploads_status_check
    CHECK (status IN ('open', 'complete', 'aborted'));
