BEGIN;
-- Record breaches at the transition too. This preserves old cycles even if a
-- ticket is resolved and reopened between two scheduler runs.
CREATE FUNCTION desk.record_late_transition() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.acknowledged_at IS NULL AND NEW.acknowledged_at > NEW.ack_due THEN
    INSERT INTO desk.outbox(ticket_key,cycle,kind) VALUES(NEW.ticket_key,NEW.cycle,'ack_breach') ON CONFLICT DO NOTHING;
  END IF;
  IF OLD.resolved_at IS NULL AND NEW.resolved_at > NEW.resolve_due THEN
    INSERT INTO desk.outbox(ticket_key,cycle,kind) VALUES(NEW.ticket_key,NEW.cycle,'resolution_breach') ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER check_late_transition AFTER UPDATE ON desk.ticket FOR EACH ROW EXECUTE FUNCTION desk.record_late_transition();

CREATE TABLE desk.team_inbox (
  delivery_id bigint PRIMARY KEY REFERENCES desk.outbox(id),
  queue text NOT NULL,
  notice jsonb NOT NULL,
  delivered_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE desk.delivery_control (
  queue text PRIMARY KEY,
  paused boolean NOT NULL DEFAULT false
);
CREATE FUNCTION desk.deliver_to_inbox(job bigint, token uuid) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  row_job desk.outbox%ROWTYPE;
  team text;
BEGIN
  SELECT * INTO row_job FROM desk.outbox WHERE id=job AND lease=token AND state='sending' FOR UPDATE;
  IF NOT FOUND THEN RETURN '{"accepted":false,"reason":"stale lease"}'::jsonb; END IF;
  SELECT queue INTO team FROM desk.ticket WHERE ticket_key=row_job.ticket_key;
  IF EXISTS (SELECT 1 FROM desk.delivery_control WHERE queue=team AND paused) THEN
    RETURN jsonb_build_object('accepted',false,'reason','Queue delivery is paused');
  END IF;
  INSERT INTO desk.team_inbox(delivery_id,queue,notice) VALUES(job,team,
    jsonb_build_object('ticket_key',row_job.ticket_key,'cycle',row_job.cycle,'kind',row_job.kind))
    ON CONFLICT DO NOTHING;
  RETURN jsonb_build_object('accepted',true);
END $$;

-- Manual, targeted recovery after fixing a destination.
CREATE FUNCTION desk.redrive(job bigint) RETURNS boolean LANGUAGE sql AS $$
  WITH updated AS (
    UPDATE desk.outbox SET state='pending',attempts=0,next_try=now(),lease=NULL,last_error=NULL
      WHERE id=job AND state='dead' RETURNING 1
  ) SELECT EXISTS(SELECT 1 FROM updated)
$$;
COMMIT;
