-- Grants the n8n database login only what the workflows need.
-- Run once as the schema owner, after the migrations:
--   psql -X -1 -v ON_ERROR_STOP=1 -v app_role=ticket_ops_app -f db/optional/grant-app-role.sql
-- The role must already exist, for example:
--   CREATE ROLE ticket_ops_app LOGIN PASSWORD '<generated secret>';
-- Routing, pausing and redrive stay with the schema owner (operations staff).
GRANT USAGE ON SCHEMA desk TO :"app_role";
GRANT SELECT, INSERT, UPDATE ON desk.ticket, desk.outbox TO :"app_role";
GRANT SELECT, INSERT ON desk.event, desk.team_inbox, desk.shift_report TO :"app_role";
GRANT SELECT ON desk.delivery_control, desk.delivery_route, desk.queue_report TO :"app_role";
GRANT USAGE ON ALL SEQUENCES IN SCHEMA desk TO :"app_role";
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA desk FROM PUBLIC;
GRANT EXECUTE ON FUNCTION desk.apply_event(jsonb), desk.scan_deadlines(), desk.claim_delivery(),
  desk.claim_notifications(), desk.deliver_to_inbox(bigint, uuid), desk.finish_delivery(bigint, uuid, boolean, text),
  desk.notice_message(desk.outbox, desk.ticket), desk.notice_payload(desk.outbox, desk.ticket),
  desk.capture_shift_report(), desk.record_late_transition() TO :"app_role";
