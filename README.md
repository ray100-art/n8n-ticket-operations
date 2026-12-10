# Ticket Operations for n8n

[![Checks](https://github.com/ray100-art/n8n-ticket-operations/actions/workflows/test.yml/badge.svg)](https://github.com/ray100-art/n8n-ticket-operations/actions/workflows/test.yml)

Support ticket automation built with **n8n** and **PostgreSQL**. It takes a ticket from first report to resolution and handles priority routing, SLA deadlines, team notifications and a daily operations report. It keeps working correctly when senders retry, workers crash or a notification channel goes down.

| Capability | How it works |
| --- | --- |
| **Ticket intake** | An authenticated webhook accepts new tickets and customer replies from your support form backend. |
| **Priority routing** | Outages and incidents affecting 10+ users go to *Incident response* as urgent. Other tickets route to *Billing*, *Technical support* or *Service desk*. |
| **Agent lifecycle** | A separate authenticated webhook acknowledges (with an owner), resolves and reopens tickets. Invalid transitions are rejected. |
| **SLA monitoring** | Urgent tickets: 15 min to acknowledge, 4 h to resolve. Standard: 2 h / 24 h. Every breach is recorded once per ticket cycle. |
| **Team notifications** | Each queue posts to Slack, Microsoft Teams or any HTTPS webhook, or to a built-in team inbox. Delivery is retried with exponential backoff, and failed notices go to a dead-letter queue. |
| **Shift report** | At 08:00 UTC: open and overdue tickets per queue, undelivered notices and dead letters. Saved for trend analysis and optionally posted to a channel. |

## Architecture

```mermaid
flowchart LR
  form[Support form backend] -- POST create / reply --> intake[Customer intake]
  agents[Agent tools] -- POST acknowledge / resolve / reopen --> agent[Agent lifecycle]
  intake & agent -- desk.apply_event --> db[(PostgreSQL<br/>tickets · event ledger · outbox)]
  sla[SLA monitor<br/>every 15 minutes] -- desk.scan_deadlines --> db
  db -- desk.claim_notifications --> delivery[Notification delivery<br/>every 15 minutes]
  delivery --> slack[Slack / Teams / webhook]
  delivery --> inbox[(Team inbox)]
  report[Shift report<br/>08:00 UTC] -- desk.capture_shift_report --> db
  report --> ops[Operations channel]
```

The rules live in the database as transactional functions, and n8n handles triggers, routing, HTTP and scheduling. This split gives the system three guarantees:

- **Idempotent intake.** Every request carries an `event_id`. A retried request returns the stored result (`"replay": true`). Reusing an ID with different data returns `409`. Ticket changes and the event ledger commit together.
- **No lost or duplicated notices.** Notices are written to an outbox in the same transaction as the ticket change (transactional outbox pattern). Workers claim notices under a 5-minute lease, and only the current lease holder can settle one. Webhook posts carry an `Idempotency-Key`, and the team inbox deduplicates by delivery ID.
- **No missed breaches.** A scheduled scan and a database trigger both record deadline breaches. Even a ticket that is resolved and reopened between two scans keeps its breach record.

## Workflows

| File | Trigger | Purpose |
| --- | --- | --- |
| `workflows/01-intake.json` | `POST /webhook/ticket-ops-intake` | Create tickets and append customer replies |
| `workflows/02-agent.json` | `POST /webhook/ticket-ops-agent` | Acknowledge, resolve and reopen |
| `workflows/03-deadlines.json` | Every 15 minutes | Record SLA breaches |
| `workflows/04-delivery.json` | Every 15 minutes | Deliver notices to webhooks or the team inbox |
| `workflows/05-report.json` | Daily 08:00 UTC | Capture and publish the shift report |

Every scheduled workflow also has a **Run now** trigger for on-demand runs.

## Quick start (Docker)

Requires Docker Desktop or Docker Engine with Compose.

```bash
cp .env.example .env        # then set POSTGRES_PASSWORD and N8N_ENCRYPTION_KEY
docker compose up -d
```

On its first start, PostgreSQL applies the migrations in `db/` automatically. Then open http://localhost:5678 and do the following:

1. **Import the workflows.** Go to *Workflows → Import from File* and import the five files in `workflows/`. To get everything on one canvas instead, run `npm run bundle` and import `dist/ticket-operations.json`. Use one layout per n8n instance, because both layouts use the same webhook paths.
2. **Create a Postgres credential.** Use host `postgres`, port `5432`, database `ticket_ops`, user `ticket_ops` and the password from `.env`. Select it in every Postgres node.
3. **Create two Header Auth credentials.** Both use the header name `X-Ticket-Key`, each with its own long random value. Assign one to *Receive customer event* and the other to *Receive agent event*.
4. **Publish all five workflows.** Production webhook URLs and schedules run only while a workflow is published.

### Use your own PostgreSQL or n8n Cloud

Apply the migrations once, in order, to an empty database:

```bash
psql -X -v ON_ERROR_STOP=1 -f db/001-schema.sql -f db/002-delivery.sql -f db/003-notifications.sql
```

For production, connect n8n with a least-privilege login instead of the schema owner (see [`db/optional/grant-app-role.sql`](db/optional/grant-app-role.sql)). n8n Cloud needs a database reachable over the internet with TLS.

## Try it

```powershell
$intake = 'http://localhost:5678/webhook/ticket-ops-intake'
$headers = @{ 'X-Ticket-Key' = '<intake secret>' }
$ticket = @{ event_id='evt-1001'; ticket_key='SUP-1001'; action='create'; subject='Checkout fails'; category='outage'; affected_users=12 }
Invoke-RestMethod -Method Post -Uri $intake -Headers $headers -ContentType 'application/json' -Body ($ticket | ConvertTo-Json)
```

```bash
curl -X POST http://localhost:5678/webhook/ticket-ops-intake \
  -H 'X-Ticket-Key: <intake secret>' -H 'Content-Type: application/json' \
  -d '{"event_id":"evt-1001","ticket_key":"SUP-1001","action":"create","subject":"Checkout fails","category":"outage","affected_users":12}'
```

Response (`201`):

```json
{"http":201,"ticket_key":"SUP-1001","state":"open","queue":"Incident response","priority":"urgent","cycle":1,"replay":false}
```

[`examples/`](examples/) has a request body for every step of the lifecycle. See [docs/api.md](docs/api.md) for the full request and response reference.

## Send notifications to Slack or Teams

Queues without a route deliver to the built-in `desk.team_inbox` table. To post a queue to a chat channel, add a route as the schema owner:

```sql
INSERT INTO desk.delivery_route(queue, webhook_url)
VALUES ('Incident response', 'https://hooks.slack.com/services/...')
ON CONFLICT (queue) DO UPDATE SET webhook_url = EXCLUDED.webhook_url;
```

The body is Slack-compatible: `text` holds a readable message and `notice` holds structured fields.

```json
{"text":"[URGENT] New ticket SUP-1001 in Incident response: Checkout fails. Acknowledge by 2026-12-10 09:15 UTC.",
 "notice":{"delivery_id":1,"ticket_key":"SUP-1001","kind":"create","cycle":1,"queue":"Incident response","priority":"urgent","state":"open","ack_due":"…","resolve_due":"…"}}
```

Add a route named `Shift report` to post the daily summary too. Treat webhook URLs as secrets.

## Operations

[docs/operations.md](docs/operations.md) covers pausing a queue during an outage, inspecting retries and dead letters, redriving failed notices and monitoring queries.

## Development

| Command | What it checks |
| --- | --- |
| `npm test` | Workflow structure: wiring, reachability, webhook auth and error responses, parameterized SQL, and that no credentials are exported |
| `npm run test:db` | Runs all migrations and test suites on a throwaway PostgreSQL 13+ cluster: lifecycle, replay, SLA breaches, lease fencing, backoff, dead letters, redrive, channel routing, reports, least-privilege grants and concurrent duplicate submissions |
| `npm run bundle` | Builds the single-canvas import file in `dist/` |

GitHub Actions runs both test suites against PostgreSQL 16 on every push and pull request.

```
db/                 Migrations (applied in order) and optional least-privilege grants
workflows/          n8n workflow exports, one per process
tests/              Workflow checks and SQL test suites
tools/              Bundler and database test runner
examples/           Request bodies for each lifecycle step
docs/               API reference and operations runbook
```

## Security

- Both webhooks need a Header Auth credential, and intake and agent traffic use different secrets. The intake endpoint is meant for a trusted backend such as your support form server, not for direct calls from browsers.
- All SQL uses bound parameters. Workflow exports contain no credentials, and secrets live in n8n credentials or `.env`, which is git-ignored.
- The optional application role can run the workflows but cannot change routing, pause queues or redrive notices.
