BEGIN;
-- Outbound channels. A queue with a route posts its notices to that webhook
-- (Slack incoming webhook, Microsoft Teams workflow, or any HTTPS endpoint).
-- A queue without a route delivers to desk.team_inbox. The reserved route
-- 'Shift report' receives the daily operations summary.
CREATE TABLE desk.delivery_route (
  queue text PRIMARY KEY,
  webhook_url text NOT NULL CHECK (webhook_url ~ '^https?://[^[:space:]]+$')
);

-- Human-readable text for one notice, used by every channel.
CREATE FUNCTION desk.notice_message(o desk.outbox, t desk.ticket) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE o.kind
      WHEN 'create' THEN format('[%s] New ticket %s in %s: %s', upper(t.priority), t.ticket_key, t.queue, t.subject)
      WHEN 'reopen' THEN format('[%s] Ticket %s reopened (cycle %s) in %s: %s', upper(t.priority), t.ticket_key, o.cycle, t.queue, t.subject)
      WHEN 'resolve' THEN format('Ticket %s resolved in %s: %s', t.ticket_key, t.queue, t.subject)
      WHEN 'ack_breach' THEN format('SLA breach: %s was not acknowledged in time (cycle %s, %s): %s', t.ticket_key, o.cycle, t.queue, t.subject)
      WHEN 'resolution_breach' THEN format('SLA breach: %s was not resolved in time (cycle %s, %s): %s', t.ticket_key, o.cycle, t.queue, t.subject)
      ELSE format('Ticket %s: %s', t.ticket_key, o.kind)
    END
    || CASE WHEN o.kind IN ('create','reopen') AND o.cycle = t.cycle
      THEN format('. Acknowledge by %s.', to_char(t.ack_due AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI "UTC"'))
      ELSE '.' END
$$;

CREATE FUNCTION desk.notice_payload(o desk.outbox, t desk.ticket) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('delivery_id', o.id, 'ticket_key', o.ticket_key, 'kind', o.kind, 'cycle', o.cycle,
    'queue', t.queue, 'priority', t.priority, 'subject', t.subject, 'state', t.state,
    'message', desk.notice_message(o, t))
    || CASE WHEN o.cycle = t.cycle
      THEN jsonb_build_object('ack_due', t.ack_due, 'resolve_due', t.resolve_due) ELSE '{}'::jsonb END
$$;

-- Claims due notices and tells the delivery workflow which channel to use.
CREATE FUNCTION desk.claim_notifications()
RETURNS TABLE(id text, lease text, channel text, webhook_url text, message text, notice jsonb)
LANGUAGE sql AS $$
  SELECT c.id::text, c.lease::text,
    CASE WHEN coalesce(p.paused, false) THEN 'paused' WHEN r.webhook_url IS NOT NULL THEN 'webhook' ELSE 'inbox' END,
    r.webhook_url, desk.notice_message(c, t), desk.notice_payload(c, t)
  FROM desk.claim_delivery() c
  JOIN desk.ticket t ON t.ticket_key = c.ticket_key
  LEFT JOIN desk.delivery_route r ON r.queue = t.queue
  LEFT JOIN desk.delivery_control p ON p.queue = t.queue
  ORDER BY c.id
$$;

-- The built-in inbox now stores the same readable payload as the webhooks.
CREATE OR REPLACE FUNCTION desk.deliver_to_inbox(job bigint, token uuid) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  row_job desk.outbox%ROWTYPE;
  t desk.ticket%ROWTYPE;
BEGIN
  SELECT * INTO row_job FROM desk.outbox WHERE id=job AND lease=token AND state='sending' FOR UPDATE;
  IF NOT FOUND THEN RETURN '{"accepted":false,"reason":"stale lease"}'::jsonb; END IF;
  SELECT * INTO t FROM desk.ticket WHERE ticket_key=row_job.ticket_key;
  IF EXISTS (SELECT 1 FROM desk.delivery_control WHERE queue=t.queue AND paused) THEN
    RETURN jsonb_build_object('accepted',false,'reason','Queue delivery is paused');
  END IF;
  INSERT INTO desk.team_inbox(delivery_id,queue,notice) VALUES(job,t.queue,desk.notice_payload(row_job,t))
    ON CONFLICT DO NOTHING;
  RETURN jsonb_build_object('accepted',true);
END $$;

-- Daily operations snapshot, kept for trend analysis.
CREATE TABLE desk.shift_report (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  generated_at timestamptz NOT NULL DEFAULT now(),
  report jsonb NOT NULL
);

CREATE FUNCTION desk.capture_shift_report()
RETURNS TABLE(report_id bigint, generated_at timestamptz, summary text, webhook_url text, report jsonb)
LANGUAGE sql AS $$
  WITH snapshot AS (
    SELECT jsonb_build_object(
      'open_tickets', (SELECT count(*) FROM desk.ticket WHERE state <> 'resolved'),
      'overdue_acknowledgements', (SELECT count(*) FROM desk.ticket WHERE state = 'open' AND ack_due < now()),
      'overdue_resolutions', (SELECT count(*) FROM desk.ticket WHERE state <> 'resolved' AND resolve_due < now()),
      'undelivered_notices', (SELECT count(*) FROM desk.outbox WHERE state IN ('pending','sending')),
      'dead_letters', (SELECT count(*) FROM desk.outbox WHERE state = 'dead'),
      'queues', coalesce((SELECT jsonb_agg(to_jsonb(q) ORDER BY q.queue, q.priority) FROM desk.queue_report q), '[]'::jsonb)
    ) AS body
  ), saved AS (
    INSERT INTO desk.shift_report(report) SELECT body FROM snapshot RETURNING id, generated_at, report
  )
  SELECT s.id, s.generated_at,
    format('Shift report %s: %s open tickets, %s overdue acknowledgements, %s overdue resolutions, %s undelivered notices, %s dead letters.',
      to_char(s.generated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI "UTC"'),
      s.report->>'open_tickets', s.report->>'overdue_acknowledgements', s.report->>'overdue_resolutions',
      s.report->>'undelivered_notices', s.report->>'dead_letters'),
    (SELECT r.webhook_url FROM desk.delivery_route r WHERE r.queue = 'Shift report'),
    s.report
  FROM saved s
$$;
COMMIT;
