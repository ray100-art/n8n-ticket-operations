-- Run only on a dedicated lab database with both migrations applied.
-- Every fixture, including inbox delivery, is rolled back.
BEGIN;
DO $test$
DECLARE
  key text := 'drill-' || gen_random_uuid()::text;
  e jsonb;
  result jsonb;
  job desk.outbox%ROWTYPE;
  old_token uuid;
  n integer;
BEGIN
  e := jsonb_build_object('event_id',key || '-1','ticket_key',key,'action','create',
    'subject','Checkout is down','category','outage','affected_users',1);
  result := desk.apply_event(e);
  ASSERT result->>'http'='201' AND result->>'queue'='Incident response','urgent intake';
  ASSERT (desk.apply_event(e)->>'replay')::boolean,'event replay';
  ASSERT desk.apply_event(e || '{"subject":"Different"}')->>'http'='409','event collision';
  ASSERT desk.apply_event(e || jsonb_build_object('event_id',key || '-dupe'))->>'http'='409','duplicate create';
  ASSERT desk.apply_event(e || jsonb_build_object('ticket_key',key || '-bad','affected_users',0,'event_id',key || '-invalid'))->>'http'='422','invalid payload';
  ASSERT desk.apply_event(e || jsonb_build_object('event_id',key || '-early','action','resolve'))->>'http'='409','invalid transition';
  ASSERT desk.apply_event(e || jsonb_build_object('event_id',key || '-reply','action','reply','message','Still down'))->>'http'='200','reply recorded';

  UPDATE desk.ticket SET ack_due=now()-interval '1 minute' WHERE ticket_key=key;
  PERFORM desk.scan_deadlines();
  PERFORM desk.scan_deadlines();
  ASSERT (SELECT count(*)=1 FROM desk.outbox WHERE ticket_key=key AND kind='ack_breach'),'single escalation';
  ASSERT desk.apply_event(e || jsonb_build_object('event_id',key || '-ack','action','acknowledge','owner','On-call engineer'))->>'state'='acknowledged','acknowledge';
  UPDATE desk.ticket SET resolve_due=now()-interval '1 minute' WHERE ticket_key=key;
  ASSERT desk.apply_event(e || jsonb_build_object('event_id',key || '-done','action','resolve'))->>'state'='resolved','resolve';
  ASSERT desk.apply_event(e || jsonb_build_object('event_id',key || '-new','action','reopen'))->>'cycle'='2','fresh SLA cycle';
  ASSERT (SELECT count(*)=1 FROM desk.outbox WHERE ticket_key=key AND cycle=1 AND kind='resolution_breach'),'late resolution recorded before reopen';

  SELECT * INTO STRICT job FROM desk.claim_delivery() WHERE ticket_key=key AND kind='create';
  old_token := job.lease;
  ASSERT (desk.deliver_to_inbox(job.id,job.lease)->>'accepted')::boolean,'first delivery';
  UPDATE desk.outbox SET next_try=now()-interval '1 second' WHERE id=job.id;
  SELECT * INTO STRICT job FROM desk.claim_delivery() WHERE id=job.id;
  ASSERT NOT desk.finish_delivery(job.id,old_token,true,'stale worker'),'lease fencing';
  ASSERT (desk.deliver_to_inbox(job.id,job.lease)->>'accepted')::boolean,'crash replay';
  ASSERT (SELECT count(*)=1 FROM desk.team_inbox WHERE delivery_id=job.id),'inbox uniqueness';
  ASSERT desk.finish_delivery(job.id,job.lease,true,'ok'),'new lease settles';

  INSERT INTO desk.delivery_control VALUES('Incident response',true) ON CONFLICT(queue) DO UPDATE SET paused=true;
  SELECT * INTO STRICT job FROM desk.outbox WHERE ticket_key=key AND kind='reopen';
  FOR n IN 1..5 LOOP
    UPDATE desk.outbox SET next_try=now()-interval '1 second' WHERE id=job.id;
    SELECT * INTO STRICT job FROM desk.claim_delivery() WHERE id=job.id;
    ASSERT NOT (desk.deliver_to_inbox(job.id,job.lease)->>'accepted')::boolean,'paused inbox fails';
    ASSERT desk.finish_delivery(job.id,job.lease,false,'Paused'),'failed attempt settles';
    EXIT WHEN (SELECT state='dead' FROM desk.outbox WHERE id=job.id);
    ASSERT (SELECT next_try>now() FROM desk.outbox WHERE id=job.id),'retry delayed';
  END LOOP;
  ASSERT (SELECT state='dead' FROM desk.outbox WHERE id=job.id),'dead-letter after five attempts';
  ASSERT desk.redrive(job.id),'redrive';
  UPDATE desk.delivery_control SET paused=false WHERE queue='Incident response';
  SELECT * INTO STRICT job FROM desk.claim_delivery() WHERE id=job.id;
  ASSERT (desk.deliver_to_inbox(job.id,job.lease)->>'accepted')::boolean,'delivery recovered';
  ASSERT desk.finish_delivery(job.id,job.lease,true,'ok'),'redriven notice settled';

  e := e || jsonb_build_object('ticket_key',key || '-billing','event_id',key || '-billing',
    'category','billing','affected_users',9);
  ASSERT desk.apply_event(e)->>'queue'='Billing','below impact threshold';
  ASSERT desk.apply_event(e || jsonb_build_object('action','acknowledge','owner','Billing agent','event_id',key || '-on-time'))->>'state'='acknowledged','early acknowledgement';
  PERFORM desk.scan_deadlines();
  ASSERT NOT EXISTS(SELECT 1 FROM desk.outbox WHERE ticket_key=key || '-billing' AND kind='ack_breach'),'on-time ack suppresses breach';
  ASSERT desk.apply_event(e || jsonb_build_object('ticket_key',key || '-ten','event_id',key || '-ten','affected_users',10))->>'priority'='urgent','impact threshold';
  RAISE NOTICE 'Ticket lifecycle, deadlines, replay, lease recovery, backoff and redrive passed';
END $test$;
ROLLBACK;
