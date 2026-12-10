# Operations runbook

Run these statements as the schema owner. The application role used by n8n cannot change routing, pause queues or redrive notices.

## Health at a glance

```sql
-- Notices by state
SELECT state, count(*) FROM desk.outbox GROUP BY state ORDER BY state;

-- Backlog per queue and priority
SELECT * FROM desk.queue_report ORDER BY queue, priority;

-- Latest shift reports
SELECT generated_at, report FROM desk.shift_report ORDER BY id DESC LIMIT 7;
```

Alert when `dead` is above zero, or when notices stay overdue for longer than one delivery interval:

```sql
SELECT count(*) FROM desk.outbox WHERE state IN ('pending','sending') AND next_try < now() - interval '20 minutes';
```

## Delivery behaviour

| Step | Detail |
| --- | --- |
| Claim | Up to 20 due notices per run (`FOR UPDATE SKIP LOCKED`, safe with parallel workers). Each claim gets a new lease valid for 5 minutes. |
| Deliver | To the queue's webhook if one is set in `desk.delivery_route`, otherwise to `desk.team_inbox`. |
| Settle | Only the current lease holder can settle. A worker that stalls past its lease cannot overwrite a newer attempt. |
| Retry | Failed attempts wait 30 s, 60 s, 120 s and 240 s before the next try. |
| Dead letter | The 5th failed attempt marks the notice `dead`. It stays there until an operator redrives it. |

Delivery is *at least once*. If a worker stops after a webhook accepted a notice but before settlement, the notice is sent again once the lease expires, with the same `Idempotency-Key` header. The team inbox ignores the repeat.

## Pause a queue during a channel outage

```sql
INSERT INTO desk.delivery_control(queue, paused) VALUES ('Incident response', true)
ON CONFLICT (queue) DO UPDATE SET paused = true;
```

Paused notices count as failed attempts, so a long pause ends in dead letters. Resume, then redrive:

```sql
UPDATE desk.delivery_control SET paused = false WHERE queue = 'Incident response';
```

## Inspect and redrive failed notices

```sql
SELECT id, ticket_key, kind, cycle, attempts, next_try, last_error
FROM desk.outbox WHERE state = 'dead' ORDER BY id;

SELECT desk.redrive(42);                                        -- one notice
SELECT desk.redrive(id) FROM desk.outbox WHERE state = 'dead';  -- all, after fixing the cause
```

The next **Notification delivery** run picks up the redriven notices.

## Change a channel

```sql
INSERT INTO desk.delivery_route(queue, webhook_url) VALUES ('Billing', 'https://hooks.slack.com/services/...')
ON CONFLICT (queue) DO UPDATE SET webhook_url = EXCLUDED.webhook_url;

DELETE FROM desk.delivery_route WHERE queue = 'Billing';  -- back to the team inbox
```

## Ticket history

```sql
SELECT recorded_at, payload->>'action' AS action, payload, result
FROM desk.event WHERE ticket_key = 'SUP-1001' ORDER BY recorded_at;
```

## n8n settings

- Set an **error workflow** in each workflow's settings so that failed executions alert the team.
- Workflows save their execution data for audit. Set n8n's execution pruning (`EXECUTIONS_DATA_MAX_AGE`) to match your retention policy.
- **Schedule frequency.** The SLA monitor and delivery run every 15 minutes, which keeps usage within small n8n Cloud execution allowances (about 190 executions a day). So an alert can reach the team up to 15 minutes after the event. On a self-hosted or higher-tier plan, set both to every 1–5 minutes for faster alerts. Urgent tickets have only a 15-minute acknowledgement target.
