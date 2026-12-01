-- Describes the lists and todos tables in the schema itself (OT-013 D2, D6).
--
-- Comments only: the previous release can't notice them, so a rollback runs it
-- against this schema unchanged. This is the migration OT-014 7.1 rolls back
-- across, proving the previous image starts against a newer schema.

COMMENT ON TABLE lists IS 'A todo list; belongs to exactly one account and is deleted with it';
COMMENT ON TABLE todos IS 'A todo in a list; open todos are ordered by position, done ones by completed_at';
COMMENT ON COLUMN todos.position IS 'Order among open todos; NULL exactly when the todo is done';
COMMENT ON COLUMN todos.completed_at IS 'When the todo was marked done; NULL while open';
