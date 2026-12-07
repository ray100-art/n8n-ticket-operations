# Ticket Operations Lab

Five n8n workflows handle a support incident from first report to resolution and reopening. PostgreSQL records the ticket, event history, response deadlines and delivery attempts. The notification destination is a team inbox table that you can inspect and deliberately pause.

## First run on Windows

From this repository in PowerShell, run the following commands. The first checks the workflow files using Node.js. The second uses an installed PostgreSQL server binary to create a temporary local database, run the full incident drill and remove the test cluster. The drill prints a success notice when all database checks pass.

```powershell
node tests/workflows.mjs
node tools/run-lab.mjs
```

## Connect the n8n canvas

1. Use an empty PostgreSQL database dedicated to the lab. Apply the two migrations once as its owner. With the database selected via standard psql connection settings, run `psql -X -v ON_ERROR_STOP=1 -f db/001-schema.sql -f db/002-delivery.sql`. For n8n Cloud, use a database reachable from your cloud instance with TLS. A server listening only on your laptop's loopback address is reachable by a local n8n process.
2. Run `node tools/bundle.mjs` and import the generated `ticket-operations.json` into a new n8n workflow. Alternatively, import the five files in `workflows/` separately. Choose one layout per workspace because the layouts use the same webhook paths.
3. In every Postgres node, select a Postgres credential for the lab database. Use a dedicated lab login with SQL access to the desk schema, tables, sequences and functions. Store credentials in n8n.
4. Create two Header Auth credentials in n8n, using header name `X-Ticket-Key` and different secret values. Assign one to **Customer intake** and the other to **Agent lifecycle**. The intake webhook is intended for a trusted support form backend or other trusted sender. Ticket keys identify cases. They do not authenticate individual customers.
5. Open the intake webhook, click **Listen for test event**, copy its **Test URL**, and send the example below. Repeat the listening step for another manual webhook test. For continuing traffic and automatic schedules, publish the configured workflow and use its production URL. The two monitors run every five minutes and the shift report runs at 08:00 UTC. The combined canvas has one manual trigger for maintenance and reporting. The separate workflow files each have their own manual trigger for those steps.

```powershell
$event = @{ event_id='demo-001'; ticket_key='DEMO-42'; action='create'; subject='Checkout fails'; category='outage'; affected_users=12 }
Invoke-RestMethod -Method Post -Uri $intakeTestUrl -Headers @{'X-Ticket-Key'=$intakeSecret} -ContentType 'application/json' -Body ($event | ConvertTo-Json)
```

Set `$intakeTestUrl` to the displayed URL and `$intakeSecret` to your intake credential value in your local shell. The first response has priority **urgent** and queue **Incident response**. Repeat the same request to see `replay: true`. Change its subject while keeping the event ID to get HTTP 409.

## Follow one ticket

| Workflow | What to inspect |
| --- | --- |
| Customer intake | A create event validates the impact and category. A reply adds a message to the case history. Outages or at least ten affected users go to Incident response. Other tickets route by category. |
| Agent lifecycle | Acknowledge with an owner, resolve, then reopen. Reopening increments the cycle and starts fresh deadlines. Each event has its own event ID. |
| SLA monitor | Urgent tickets allow 15 minutes for acknowledgement and four hours for resolution. Standard tickets allow two and 24 hours. Each missed deadline is recorded once per cycle. |
| Notification delivery | Workers claim up to 20 notices and obtain five-minute leases. Only the current lease holder can settle a notice. The receiving inbox deduplicates by delivery ID. |
| Shift report | Inspect backlog by queue and priority, overdue acknowledgements, undelivered notices and dead letters. |

For the same ticket, send these request bodies in order. Use a fresh event ID for each new action. Agent requests use the agent webhook URL and secret.

```json
{"action":"reply","event_id":"demo-002","ticket_key":"DEMO-42","message":"The mobile checkout fails too"}
```
```json
{"action":"acknowledge","event_id":"demo-003","ticket_key":"DEMO-42","owner":"On-call engineer"}
```
```json
{"action":"resolve","event_id":"demo-004","ticket_key":"DEMO-42"}
```
```json
{"action":"reopen","event_id":"demo-005","ticket_key":"DEMO-42"}
```

## Practice failure and recovery

On the lab database, pause delivery to one team before running **Notification delivery**.

```sql
INSERT INTO desk.delivery_control(queue, paused) VALUES ('Incident response', true)
ON CONFLICT(queue) DO UPDATE SET paused=true;
SELECT id, ticket_key, kind, state, attempts, next_try, last_error FROM desk.outbox ORDER BY id;
```

Each recorded failure delays the next attempt. At the fifth recorded failure the notice moves to the dead-letter state. Fix the destination by setting `paused=false`, run `SELECT desk.redrive(<notice_id>);` with its numeric ID, and run the delivery workflow again. Verify the notice appears once in `desk.team_inbox`. The automated drill advances the test deadlines so you can observe recovery immediately.

The event ledger and ticket changes commit together. For a repeated accepted event, the stored result is returned. A separate event ID for an existing ticket creation returns a conflict. Use a stable ticket key and stable event ID in the source system. Replies to resolved tickets enter history; an agent explicitly reopens the ticket when more work is needed.

GitHub Actions runs graph checks and the database drill on pushes and pull requests. The repository contains workflow definitions and synthetic examples. Header secrets, database credentials, live ticket records and n8n execution histories belong in their respective systems.

Further reading: [n8n workflow import and export](https://docs.n8n.io/workflows/export-import/) and [n8n Postgres query parameters](https://docs.n8n.io/integrations/builtin/app-nodes/n8n-nodes-base.postgres/).
