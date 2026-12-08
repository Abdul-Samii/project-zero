-- Apply to the existing database before deploying v21; safe to reapply.
BEGIN;
ALTER TABLE bookings ADD COLUMN IF NOT EXISTS idempotency_key text;
ALTER TABLE bookings ADD COLUMN IF NOT EXISTS available_after integer;
CREATE UNIQUE INDEX IF NOT EXISTS bookings_event_idempotency_key_uq
    ON bookings (event_id, idempotency_key)
    WHERE idempotency_key IS NOT NULL;
COMMIT;
