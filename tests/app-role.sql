-- Proves the least-privilege grants cover every workflow query. Rolled back.
BEGIN;
CREATE ROLE ticket_ops_test_app NOLOGIN;
\set app_role ticket_ops_test_app
\ir ../db/optional/grant-app-role.sql
SET ROLE ticket_ops_test_app;
DO $test$
DECLARE
  n record;
BEGIN
  ASSERT desk.apply_event('{"event_id":"role-1","ticket_key":"ROLE-1","action":"create","subject":"Role check","category":"outage","affected_users":1}')->>'http' = '201', 'create';
  ASSERT desk.apply_event('{"event_id":"role-2","ticket_key":"ROLE-1","action":"acknowledge","owner":"On-call engineer"}')->>'state' = 'acknowledged', 'acknowledge';
  PERFORM desk.scan_deadlines();
  FOR n IN SELECT * FROM desk.claim_notifications() LOOP
    PERFORM desk.finish_delivery(n.id::bigint, n.lease::uuid,
      (desk.deliver_to_inbox(n.id::bigint, n.lease::uuid)->>'accepted')::boolean, 'role check');
  END LOOP;
  PERFORM desk.capture_shift_report();
  BEGIN
    INSERT INTO desk.delivery_route VALUES ('Billing', 'https://hooks.example.test/x');
    ASSERT false, 'app role must not change routing';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM desk.redrive(1);
    ASSERT false, 'app role must not redrive';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'Least-privilege application role passed';
END $test$;
RESET ROLE;
ROLLBACK;
