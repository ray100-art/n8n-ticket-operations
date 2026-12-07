BEGIN;
CREATE SCHEMA desk;
CREATE TABLE desk.ticket (
  ticket_key text PRIMARY KEY,
  subject text NOT NULL,
  queue text NOT NULL,
  priority text NOT NULL,
  state text NOT NULL CHECK (state IN ('open','acknowledged','resolved')),
  owner_name text,
  cycle integer NOT NULL DEFAULT 1,
  ack_due timestamptz NOT NULL,
  resolve_due timestamptz NOT NULL,
  acknowledged_at timestamptz,
  resolved_at timestamptz
);
CREATE TABLE desk.event (
  event_id text PRIMARY KEY,
  ticket_key text NOT NULL REFERENCES desk.ticket,
  payload jsonb NOT NULL,
  result jsonb NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX ON desk.event(ticket_key, recorded_at);
CREATE TABLE desk.outbox (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  ticket_key text NOT NULL REFERENCES desk.ticket,
  cycle integer NOT NULL,
  kind text NOT NULL,
  state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','sending','sent','dead')),
  attempts integer NOT NULL DEFAULT 0,
  next_try timestamptz NOT NULL DEFAULT now(),
  lease uuid,
  last_error text,
  UNIQUE(ticket_key, cycle, kind)
);
CREATE INDEX ON desk.outbox(next_try) WHERE state IN ('pending','sending');
CREATE INDEX ON desk.ticket(ack_due) WHERE acknowledged_at IS NULL;
CREATE INDEX ON desk.ticket(resolve_due) WHERE resolved_at IS NULL;

CREATE FUNCTION desk.apply_event(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  k text := trim(p->>'ticket_key');
  eid text := trim(p->>'event_id');
  action text := p->>'action';
  old desk.event%ROWTYPE;
  t desk.ticket%ROWTYPE;
  urgent boolean;
  route text;
  stamp timestamptz;
  msg jsonb;
BEGIN
  IF jsonb_typeof(p) IS DISTINCT FROM 'object'
    OR coalesce(k,'') !~ '^[A-Za-z0-9._:-]{1,100}$'
    OR coalesce(eid,'') !~ '^[A-Za-z0-9._:-]{1,128}$'
    OR coalesce(action,'') NOT IN ('create','reply','acknowledge','resolve','reopen') THEN
    RETURN jsonb_build_object('http',422,'error','Invalid action, event_id or ticket_key');
  END IF;
  -- Distinct lock namespaces serialize an event replay and updates to one ticket.
  PERFORM pg_advisory_xact_lock(701,hashtext(eid));
  PERFORM pg_advisory_xact_lock(702,hashtext(k));
  SELECT * INTO old FROM desk.event WHERE event_id=eid;
  IF FOUND THEN
    IF old.payload <> p THEN RETURN jsonb_build_object('http',409,'error','Event ID reused with different data'); END IF;
    RETURN old.result || '{"replay":true}'::jsonb;
  END IF;
  stamp := clock_timestamp();
  SELECT * INTO t FROM desk.ticket WHERE ticket_key=k FOR UPDATE;
  IF action='create' THEN
    IF FOUND THEN RETURN jsonb_build_object('http',409,'error','Ticket already exists'); END IF;
    IF coalesce(length(trim(p->>'subject')),0) NOT BETWEEN 1 AND 500
      OR coalesce(p->>'category','') NOT IN ('outage','degraded','billing','request')
      OR jsonb_typeof(p->'affected_users') IS DISTINCT FROM 'number'
      OR coalesce(p->>'affected_users','') !~ '^[1-9][0-9]{0,7}$' THEN
      RETURN jsonb_build_object('http',422,'error','Provide subject, supported category and positive integer affected_users');
    END IF;
    urgent := p->>'category'='outage' OR (p->>'affected_users')::integer >= 10;
    route := CASE WHEN urgent THEN 'Incident response' WHEN p->>'category'='billing' THEN 'Billing'
      WHEN p->>'category'='degraded' THEN 'Technical support' ELSE 'Service desk' END;
    INSERT INTO desk.ticket(ticket_key,subject,queue,priority,state,ack_due,resolve_due)
      VALUES(k,trim(p->>'subject'),route,CASE WHEN urgent THEN 'urgent' ELSE 'standard' END,'open',
        stamp + CASE WHEN urgent THEN interval '15 minutes' ELSE interval '2 hours' END,
        stamp + CASE WHEN urgent THEN interval '4 hours' ELSE interval '24 hours' END) RETURNING * INTO t;
  ELSE
    IF NOT FOUND THEN RETURN jsonb_build_object('http',404,'error','Unknown ticket'); END IF;
    IF action='reply' THEN
      IF coalesce(length(trim(p->>'message')),0) NOT BETWEEN 1 AND 4000 THEN
        RETURN jsonb_build_object('http',422,'error','Reply requires 1 to 4000 characters'); END IF;
    ELSIF action='acknowledge' AND t.state='open' THEN
      IF coalesce(length(trim(p->>'owner')),0) NOT BETWEEN 1 AND 120 THEN
        RETURN jsonb_build_object('http',422,'error','Provide an owner'); END IF;
      UPDATE desk.ticket SET state='acknowledged',owner_name=trim(p->>'owner'),acknowledged_at=stamp WHERE ticket_key=k RETURNING * INTO t;
    ELSIF action='resolve' AND t.state='acknowledged' THEN
      UPDATE desk.ticket SET state='resolved',resolved_at=stamp WHERE ticket_key=k RETURNING * INTO t;
    ELSIF action='reopen' AND t.state='resolved' THEN
      UPDATE desk.ticket SET state='open',cycle=cycle+1,owner_name=NULL,acknowledged_at=NULL,resolved_at=NULL,
        ack_due=stamp + CASE WHEN priority='urgent' THEN interval '15 minutes' ELSE interval '2 hours' END,
        resolve_due=stamp + CASE WHEN priority='urgent' THEN interval '4 hours' ELSE interval '24 hours' END
        WHERE ticket_key=k RETURNING * INTO t;
    ELSE RETURN jsonb_build_object('http',409,'error','Transition unavailable','state',t.state);
    END IF;
  END IF;
  IF action IN ('create','resolve','reopen') THEN
    INSERT INTO desk.outbox(ticket_key,cycle,kind) VALUES(k,t.cycle,action);
  END IF;
  msg := jsonb_build_object('http',CASE WHEN action='create' THEN 201 ELSE 200 END,'ticket_key',k,
    'state',t.state,'queue',t.queue,'priority',t.priority,'cycle',t.cycle,'replay',false);
  INSERT INTO desk.event(event_id,ticket_key,payload,result) VALUES(eid,k,p,msg);
  RETURN msg;
END $$;

-- Compare the actual acknowledgement/resolution times as well as open deadlines.
-- A late acknowledgement still records a breach if the scheduler runs after it.
CREATE FUNCTION desk.scan_deadlines() RETURNS integer LANGUAGE sql AS $$
  WITH due AS (
    SELECT ticket_key,cycle,'ack_breach' AS kind FROM desk.ticket
      WHERE ack_due < now() AND (acknowledged_at IS NULL OR acknowledged_at > ack_due)
    UNION ALL
    SELECT ticket_key,cycle,'resolution_breach' FROM desk.ticket
      WHERE resolve_due < now() AND (resolved_at IS NULL OR resolved_at > resolve_due)
  ), inserted AS (
    INSERT INTO desk.outbox(ticket_key,cycle,kind) SELECT * FROM due
    ON CONFLICT DO NOTHING RETURNING 1
  ) SELECT count(*)::integer FROM inserted
$$;

CREATE FUNCTION desk.claim_delivery() RETURNS SETOF desk.outbox LANGUAGE sql AS $$
  WITH picked AS (
    SELECT id FROM desk.outbox WHERE state IN ('pending','sending') AND next_try<=now()
    ORDER BY next_try,id LIMIT 20 FOR UPDATE SKIP LOCKED
  )
  UPDATE desk.outbox o SET state='sending',attempts=attempts+1,lease=gen_random_uuid(),next_try=now()+interval '5 minutes'
    FROM picked WHERE picked.id=o.id RETURNING o.*
$$;

CREATE FUNCTION desk.finish_delivery(job bigint, token uuid, ok boolean, detail text) RETURNS boolean LANGUAGE sql AS $$
  WITH updated AS (
    UPDATE desk.outbox SET state=CASE WHEN ok THEN 'sent' WHEN attempts>=5 THEN 'dead' ELSE 'pending' END,
      next_try=now()+make_interval(secs=>least(3600,30*(1<<least(attempts-1,7)))),
      lease=NULL,last_error=CASE WHEN ok THEN NULL ELSE left(detail,300) END
      WHERE id=job AND state='sending' AND lease=token RETURNING 1
  ) SELECT EXISTS(SELECT 1 FROM updated)
$$;
CREATE VIEW desk.queue_report AS
  SELECT queue,priority,count(*) FILTER (WHERE state<>'resolved') AS open_tickets,
    count(*) FILTER (WHERE state='open' AND ack_due < now()) AS awaiting_overdue_ack,
    count(*) FILTER (WHERE state='resolved') AS resolved_tickets
  FROM desk.ticket GROUP BY queue,priority;
COMMIT;
