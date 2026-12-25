# Compliance Notes

`nova_audit` is a generic primitive. Compliance frameworks layer on top.

## What this library gives you

- Append-only event log with `event_id`, `schema_version`, `actor`,
  `action`, `occurred_at` (microseconds), and optional `target`,
  `outcome`, `source`, `request_id`, `metadata`.
- Sync and async write paths. Sync blocks until the adapter returns.
  Async is in-memory by default, or durable through shigoto per log (see
  below).
- Query API with eight filter keys.
- Write-time redaction hook.
- Telemetry events.
- `nova_audit_kura:hardening_sql/0` to REVOKE UPDATE and DELETE on the
  audit table.

## What is durable and what is not

| Path                              | Survives a node crash | Retried on adapter error | Caller learns of failure |
| --------------------------------- | --------------------- | ------------------------ | ------------------------ |
| `log/2`                           | yes, once it returns `ok` | no, caller decides | yes, `{error, _}` |
| `log_async/2`, default worker     | no: queued events are lost; full queue drops | no | no, telemetry only |
| `log_async/2`, `async => shigoto` | yes, once it returns `ok` | yes, up to shigoto's `max_attempts` | insert failures yes; write failures via telemetry |

With `async => shigoto`, the redacted event sits in shigoto's job table
until it is written, so that table holds audit data too: apply the same
access control and backups. Retried writes reuse the `event_id` and the
Postgres adapters ignore a duplicate, so an event lands at most once.

## What this library deliberately does NOT give you

- **Retention policies.** Operator's job. Compliance modules layer this
  on top.
- **Tamper-evidence / chain hashing.** Planned for v0.2+ as a wrapper
  that layers cryptographic anchoring on top of the adapter.
- **Cryptographic signatures.** Same as above.
- **Forensic chain-of-custody.** Same as above.
- **Query-time access control.** Caller's job; `query/2,3` returns raw
  events.
- **PII detection / auto-redaction.** Caller supplies the `redactor`.
- **Logger / metrics / traces.** Use `logger`, `telemetry`, OTel.

## Mapping to common frameworks

These mappings are guidance, not certification. Consult a qualified
auditor for the specifics of your environment.

### DORA Article 28 (ICT-related incident reporting)

- Required: incident actor, action, timestamp, outcome. All native fields.
- Retention: 5 years for major incidents. Operator's archival job.

### NIS2 Article 21

- Required: security event audit trail with attribution.
- `actor` + `action` + `target` cover the required attribution.

### GDPR Article 30 (records of processing)

- Required: who accessed personal data, when, for what purpose.
- `actor`, `action`, `target` (data subject id), `metadata.purpose`.
- The `redactor` hook can strip the personal data itself from the log
  payload — log the access, not the contents.

### EU AI Act (high-risk system logs)

- Required: input/output recording, operator/user attribution,
  timestamp, decision outcome.
- `actor`, `action` (e.g. `<<"model.predict">>`), `outcome`, `metadata`
  for model version + input hash.

## Recommended operator hardening

1. Apply `nova_audit_kura:hardening_sql/0` after the Kura migration to
   prevent UPDATE and DELETE from the application role.
2. Ship audit-table backups to immutable storage (S3 Object Lock, etc.).
3. Monitor `[nova_audit, overflow]` telemetry — if it fires, increase
   `max_queue`, write must-land events with `log/2`, or set
   `async => shigoto` on the log.
4. Monitor `[nova_audit, write_error]` — adapter write failures should
   page someone.
