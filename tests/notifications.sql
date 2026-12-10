-- Channel routing, notice text and shift reports. Requires all migrations.
-- Every fixture is rolled back.
BEGIN;
DO $test$
DECLARE
  key text := 'notify-' || gen_random_uuid()::text;
  n record;
  report record;
  inbox jsonb;
BEGIN
  -- Isolate this test from notices created by earlier fixtures.
  UPDATE desk.outbox SET next_try = now() + interval '1 day' WHERE state IN ('pending','sending');

  PERFORM desk.apply_event(jsonb_build_object('event_id',key||'-1','ticket_key',key||'-OUT','action','create',
    'subject','Checkout is down','category','outage','affected_users',40));
  PERFORM desk.apply_event(jsonb_build_object('event_id',key||'-2','ticket_key',key||'-BILL','action','create',
    'subject','Invoice total is wrong','category','billing','affected_users',1));
  PERFORM desk.apply_event(jsonb_build_object('event_id',key||'-3','ticket_key',key||'-REQ','action','create',
    'subject','New laptop','category','request','affected_users',1));

  INSERT INTO desk.delivery_route VALUES ('Incident response', 'https://hooks.example.test/incident')
    ON CONFLICT (queue) DO UPDATE SET webhook_url = EXCLUDED.webhook_url;
  INSERT INTO desk.delivery_control VALUES ('Service desk', true) ON CONFLICT (queue) DO UPDATE SET paused = true;
  DELETE FROM desk.delivery_control WHERE queue = 'Billing';
  DELETE FROM desk.delivery_route WHERE queue = 'Billing';

  FOR n IN SELECT * FROM desk.claim_notifications() LOOP
    IF n.notice->>'ticket_key' = key||'-OUT' THEN
      ASSERT n.channel = 'webhook' AND n.webhook_url = 'https://hooks.example.test/incident', 'routed queue uses webhook';
      ASSERT n.message LIKE '[URGENT] New ticket '||key||'-OUT in Incident response: Checkout is down. Acknowledge by %', 'readable message';
      ASSERT n.notice ? 'ack_due' AND n.notice->>'priority' = 'urgent', 'structured payload';
    ELSIF n.notice->>'ticket_key' = key||'-BILL' THEN
      ASSERT n.channel = 'inbox' AND n.webhook_url IS NULL, 'unrouted queue uses team inbox';
      inbox := desk.deliver_to_inbox(n.id::bigint, n.lease::uuid);
      ASSERT (inbox->>'accepted')::boolean, 'inbox accepts';
      ASSERT (SELECT notice->>'message' FROM desk.team_inbox WHERE delivery_id = n.id::bigint) LIKE '[STANDARD] New ticket %', 'inbox stores message';
    ELSIF n.notice->>'ticket_key' = key||'-REQ' THEN
      ASSERT n.channel = 'paused', 'paused queue is held';
    END IF;
  END LOOP;
  ASSERT (SELECT count(*) = 3 FROM desk.outbox WHERE ticket_key LIKE key||'%' AND state = 'sending'), 'all three claimed';

  SELECT * INTO STRICT report FROM desk.capture_shift_report();
  ASSERT report.webhook_url IS NULL, 'no report route by default';
  ASSERT (report.report->>'open_tickets')::int >= 3 AND report.summary LIKE 'Shift report % open tickets,%', 'report summary';
  ASSERT EXISTS (SELECT 1 FROM desk.shift_report WHERE id = report.report_id), 'report stored';
  INSERT INTO desk.delivery_route VALUES ('Shift report', 'https://hooks.example.test/ops');
  ASSERT (SELECT webhook_url FROM desk.capture_shift_report()) = 'https://hooks.example.test/ops', 'report route';

  BEGIN
    INSERT INTO desk.delivery_route VALUES ('Billing', 'not a url');
    ASSERT false, 'invalid webhook URL accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  RAISE NOTICE 'Channel routing, notice messages and shift reports passed';
END $test$;
ROLLBACK;
