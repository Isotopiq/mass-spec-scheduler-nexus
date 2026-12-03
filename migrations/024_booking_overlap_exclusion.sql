-- Make overlapping active bookings physically impossible at the database level.
--
-- Application-level conflict checks have repeatedly been bypassed (concurrent
-- writes, multi-row updates, invalid statuses). This exclusion constraint
-- enforces the rule no matter how rows are written — REST API, future
-- endpoints, scripts, or hand-run SQL.
--
-- Step 1: resolve existing overlaps. For any pair of overlapping active
-- bookings on the same instrument, the later-created one is denied; the
-- earliest active booking keeps its claim on the slot. Denied rows remain
-- visible in history and can be restored by an admin if needed.
--
-- Step 2: add the constraint, deferrable so atomic multi-row operations
-- (booking swaps, schedule delays) can transiently overlap inside one
-- transaction as long as they do not overlap at commit.

CREATE EXTENSION IF NOT EXISTS btree_gist;

UPDATE bookings b
SET status = 'denied'
WHERE lower(b.status) NOT IN ('cancelled', 'denied')
  AND EXISTS (
    SELECT 1 FROM bookings x
    WHERE x.id <> b.id
      AND x.instrument_id = b.instrument_id
      AND lower(x.status) NOT IN ('cancelled', 'denied')
      AND x.start_time < b.end_time
      AND x.end_time > b.start_time
      AND (x.created_at < b.created_at OR (x.created_at = b.created_at AND x.id < b.id))
  );

ALTER TABLE bookings
  ADD CONSTRAINT bookings_no_overlap
  EXCLUDE USING gist (
    instrument_id WITH =,
    tstzrange(start_time, end_time) WITH &&
  )
  WHERE (lower(status) NOT IN ('cancelled', 'denied'))
  DEFERRABLE INITIALLY DEFERRED;

-- Audit trail for every booking write, including writes that bypass the app
-- (hand-run SQL, scripts, future endpoints). Does not record which app user
-- acted — the API does that poorly anyway — but answers "what changed and when"
-- for any future incident.
CREATE TABLE IF NOT EXISTS booking_audit (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  booking_id UUID,
  action TEXT NOT NULL,
  changed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  old_row JSONB,
  new_row JSONB
);

CREATE OR REPLACE FUNCTION log_booking_write() RETURNS trigger AS $$
BEGIN
  INSERT INTO booking_audit (booking_id, action, old_row, new_row)
  VALUES (
    COALESCE(OLD.id, NEW.id),
    TG_OP,
    CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) END,
    CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) END
  );
  RETURN COALESCE(NEW, OLD);
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS bookings_audit_trigger ON bookings;
CREATE TRIGGER bookings_audit_trigger
  AFTER INSERT OR UPDATE OR DELETE ON bookings
  FOR EACH ROW EXECUTE FUNCTION log_booking_write();
