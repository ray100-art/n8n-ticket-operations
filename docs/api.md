# API reference

Both endpoints accept `POST` with a JSON body and require the `X-Ticket-Key` header, which n8n checks against the Header Auth credential assigned to each webhook. Every response body includes an `http` field that mirrors the status code.

| Endpoint | Actions | Caller |
| --- | --- | --- |
| `/webhook/ticket-ops-intake` | `create`, `reply` | Support form backend |
| `/webhook/ticket-ops-agent` | `acknowledge`, `resolve`, `reopen` | Agent tools |

## Common fields

| Field | Rules |
| --- | --- |
| `event_id` | Required. 1–128 characters from `A-Z a-z 0-9 . _ : -`. Must be unique per change and stable across retries. |
| `ticket_key` | Required. 1–100 characters from the same set. Identifies the case; it does not authenticate a customer. |
| `action` | Required. One of the actions allowed on the endpoint. |

## Actions

| Action | Extra fields | Allowed from | Result |
| --- | --- | --- | --- |
| `create` | `subject` (1–500 chars), `category` (`outage`, `degraded`, `billing`, `request`), `affected_users` (positive integer) | new ticket | `201`, state `open` |
| `reply` | `message` (1–4000 chars) | any state | `200`, state unchanged; stored in the event history |
| `acknowledge` | `owner` (1–120 chars) | `open` | `200`, state `acknowledged` |
| `resolve` | — | `acknowledged` | `200`, state `resolved` |
| `reopen` | — | `resolved` | `200`, state `open`, `cycle` + 1, new SLA deadlines |

### Routing and SLA

| Condition | Queue | Priority | Acknowledge within | Resolve within |
| --- | --- | --- | --- | --- |
| `category = outage` or `affected_users >= 10` | Incident response | urgent | 15 minutes | 4 hours |
| `billing` | Billing | standard | 2 hours | 24 hours |
| `degraded` | Technical support | standard | 2 hours | 24 hours |
| `request` | Service desk | standard | 2 hours | 24 hours |

`create`, `resolve` and `reopen` queue a team notification, and so does each missed deadline.

## Responses

Success:

```json
{"http":200,"ticket_key":"SUP-1001","state":"acknowledged","queue":"Incident response","priority":"urgent","cycle":1,"replay":false}
```

| Status | Meaning | What the caller should do |
| --- | --- | --- |
| `200` / `201` | Applied. `replay: true` means this `event_id` was already applied and the stored result is returned. | Nothing |
| `401` / `403` | Missing or wrong `X-Ticket-Key` | Fix the credential |
| `404` | Unknown `ticket_key` | Create the ticket first |
| `409` | `event_id` reused with different data, ticket already exists, or transition not allowed (body includes the current `state`) | Do not retry unchanged |
| `422` | Invalid or missing fields, or an action not allowed on this endpoint | Fix the request |
| `503` | Database unavailable | Retry later with the **same** `event_id` |
