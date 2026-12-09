# Logging Best Practices

This is the standard for how our services log. It is opinionated on purpose: where there are several reasonable choices, it picks one so that every service looks the same to the person (or agent) reading its logs.

It is also written to be used as an audit checklist. Point Claude at this file and a repo, and ask it to bring the repo in line. The [audit procedure](#auditing-a-service-against-this-doc) at the end says how.

## The short version

1. Use the six OpenTelemetry severities: `TRACE`, `DEBUG`, `INFO`, `WARN`, `ERROR`, `FATAL`. The level reflects impact, not how much you care.
2. Emit one JSON object per line to stdout. Never write log files from the app.
3. Put variable data in fields, not in the message string.
4. Log an error once, where it is handled.
5. Never log secrets, tokens, or PII, at any level.
6. Count things with metrics, not log lines.

## Levels

Levels are the six severities of the [OpenTelemetry Logs Data Model](https://opentelemetry.io/docs/specs/otel/logs/data-model/#field-severitynumber), with its names and numbers. The model gives each a one-line meaning. The rest of this section says how we apply them.

| Level | `SeverityNumber` | Meaning | Does anyone need to act? | On in production |
| --- | --- | --- | --- | --- |
| `TRACE` | 1 | Fine-grained, step-by-step detail | No | Never |
| `DEBUG` | 5 | Detail a developer needs to diagnose a problem | No | No (switchable at runtime) |
| `INFO` | 9 | Normal lifecycle and business events | No | Yes |
| `WARN` | 13 | Unexpected or degraded, but handled | Eventually, if it recurs | Yes |
| `ERROR` | 17 | An operation failed; the process is still running | Yes | Yes |
| `FATAL` | 21 | The process cannot continue | Yes, now | Yes |

The model has four numbers per level (`INFO2`, `ERROR3`, ...). We use only the first of each range. A number of 17 or higher means an error, which is what error-rate queries and alerts filter on.

Choosing a level:

- Nobody needs to act: `INFO`, `DEBUG`, or `TRACE`.
- Someone should look eventually: `WARN`.
- Something that was asked for did not happen: `ERROR`.
- The service is dead: `FATAL`.

### TRACE

Step-by-step execution detail: function entry and exit, loop iterations, raw payloads. The volume is enormous and it is where sensitive data leaks most easily.

`TRACE` is never enabled in a deployed environment. It exists for a local session. For timing across calls, use distributed tracing instead.

### DEBUG

Information that helps a developer and is noise to an operator: intermediate values, cache hit or miss decisions, which branch was taken, config values resolved at startup, the SQL query being issued.

`DEBUG` is off in production by default. It must be possible to turn it on per service (ideally per module) at runtime, without a redeploy.

### INFO

Normal, expected events at the business or lifecycle level. A reader should be able to follow the story of the service from `INFO` alone.

Examples: service started or stopped (with version and key config), listening on a port, job started or completed with a duration, user signed up, migration applied, scheduled task ran.

If a line fires on every request in a high-throughput path, it is `DEBUG`, or it belongs in metrics or traces. The one exception is the access log: one line per request, emitted by middleware, never by handlers.

### WARN

Something unexpected or degraded happened, and the system handled it and kept going.

Examples: a retry succeeded after a transient failure, a fallback to a default because a config value was missing, a deprecated API or flag was used, a limit is being approached (disk 85% full, connection pool nearly exhausted), a dependency responded slowly, a request was rejected for bad input in a way that suggests a client bug.

A `WARN` never needs immediate action. If every occurrence needs action, it is an `ERROR`. If nobody would ever act on it, it is `INFO`.

### ERROR

An operation failed and the system could not do what was asked, but the process is still running.

Examples: an unhandled exception in a request handler, a database write that failed after retries, a downstream 5xx with no fallback, a message sent to a dead-letter queue.

Every `ERROR` carries the error itself and enough identifiers to find the affected request and entity. Error-rate alerts are built on this level, so a false `ERROR` costs someone's attention.

### FATAL

The process, or a core subsystem, cannot continue and is about to exit.

Examples: cannot bind to the port, a required secret or config value is missing at startup, the database is unreachable at boot with no way to proceed, data corruption detected.

A `FATAL` line is followed immediately by a non-zero exit. These are rare and can page directly.

### Other level names

Services emit only the six names above. When a library or a third-party component uses another name, map it as the data model's [example mappings](https://opentelemetry.io/docs/specs/otel/logs/data-model-appendix/#appendix-b-severitynumber-example-mappings) do:

- **`NOTICE`**: `INFO`.
- **`ALERT`, `PANIC`, and syslog's `CRITICAL`**: `ERROR`.
- **`EMERGENCY`**: `FATAL`.

On the wire, `level` is the name exactly as written here, in capitals. The data model calls this `SeverityText`, the level as the source wrote it, and says to compare levels by `SeverityNumber`, not by text.

### Rules that apply at every level

- **Level reflects impact.** Do not log at `ERROR` to make a line stand out.
- **Client mistakes are not our errors.** A 4xx caused by bad input is `INFO` (or `WARN` if it looks like a client bug or abuse). A 5xx is `ERROR`.
- **Expected outcomes are not errors.** "Not found" on a lookup that often misses, a cancelled request, and a failed login are all `INFO` or `DEBUG`.
- **Retries:** each failed attempt is `DEBUG`, a success after retrying is `WARN`, and giving up is `ERROR`.

## Format

### JSON, one object per line, to stdout

Every service emits newline-delimited JSON to stdout in every deployed environment. The platform collects, ships, and rotates. The app does not write log files, ship logs over the network, or manage rotation.

A human-readable text format is fine for local development, selected by config. JSON is the default, so a service that is misconfigured in production still emits parseable logs.

Multi-line output is a bug. Stack traces go in a single string field.

Keep a line under 16 KB. The container runtime splits longer lines into parts, and the collector truncates what it reassembles at 1 MiB.

### What the pipeline does with a line

The otel-collector DaemonSet tails pod stdout and ships to VictoriaLogs (`apps/otel-collector/values.yaml`). For a JSON line it:

- Reads `level` (or `severity`, `lvl`) into `severity_text`. It lowercases the value and folds `warn` into `warning`, so the stored text is `warning` even though the app wrote `WARN`.
- Adds `k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name`, and the owning workload as resource attributes. These become the VictoriaLogs stream fields.
- Ships the rest of the object as the log body. Until the collector parses it at ingest (see [Platform prerequisites](#platform-prerequisites)), queries reach the other keys with `| unpack_json`.

Three consequences:

- App fields are ordinary fields, not stream fields, so high-cardinality IDs are safe to log.
- A non-JSON line gets a guessed level and no fields. Plain-text logging from a service is a bug.
- The node's log file is the buffer. If the collector is down or shedding load, tailed logs are delayed, not lost. Logs pushed over OTLP would be dropped, so services log to stdout and push only traces and metrics.

### How a line maps to the OpenTelemetry log record

The collector turns each line into a log record of the [OpenTelemetry Logs Data Model](https://opentelemetry.io/docs/specs/otel/logs/data-model/). The JSON keys in this document are chosen to map onto its fields one to one:

| JSON key | Log record field |
| --- | --- |
| `time` | `Timestamp` |
| `level` | `SeverityText`, and `SeverityNumber` from the table in [Levels](#levels) |
| `msg` | `Body` |
| `trace_id`, `span_id`, `trace_flags` | `TraceId`, `SpanId`, `TraceFlags` |
| Every other key | `Attributes` |
| Nothing: the collector sets it | `Resource`, `ObservedTimestamp` |

Services do not set `InstrumentationScope` or `EventName`.

### Naming: OpenTelemetry semantic conventions

Field names follow the [OpenTelemetry semantic conventions](https://opentelemetry.io/docs/specs/semconv/). The collector, Tempo, and the Kubernetes metadata on every line already use them, so a log line, a span, and a metric describe the same thing with the same name. A filter such as `http.route` or `service.name` then works across all three signals.

Keys are written flat with dots (`"http.route": "/users/:id"`), not as nested objects.

### Required fields

Every line the app emits has these, with exactly these names:

| Field | Value |
| --- | --- |
| `time` | RFC 3339, UTC, with sub-second precision |
| `level` | One of `TRACE`, `DEBUG`, `INFO`, `WARN`, `ERROR`, `FATAL` |
| `msg` | A constant, human-readable string |

Every line inside a traced operation also has:

| Field | Value |
| --- | --- |
| `trace_id` | 32 lowercase hex characters, from the active span |
| `span_id` | 16 lowercase hex characters, from the active span |
| `trace_flags` | 2 lowercase hex characters (`01` when sampled). Optional |

Grafana's links between a log line and its trace in Tempo match on the field named exactly `trace_id`. A different spelling or format breaks the link. The logger adds these fields from the context; call sites never do.

### Identity comes from the platform

The app does not put its own name, version, environment, pod, or host in a log line. The collector attaches them as resource attributes:

| Field | Source |
| --- | --- |
| `service.name` | Pod label `app.kubernetes.io/name` |
| `service.version` | Pod label `app.kubernetes.io/version` |
| `k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name` | The collector's Kubernetes metadata |

`service.name` must be the same string in logs, traces (`OTEL_SERVICE_NAME`), and metrics. That one value is what ties the three signals together.

There is no environment field. Each environment has its own cluster and its own stores.

### Contextual fields

Use these names when the data exists. Do not invent synonyms.

| Field | Value |
| --- | --- |
| `http.request.method` | `GET`, `POST`, ... |
| `http.route` | The route template (`/users/:id`) |
| `http.response.status_code` | A number |
| `url.path` | The path without the query string, because query strings carry tokens |
| `user_agent.original` | Access log only |
| `client.address` | Access log only |
| `exception.type`, `exception.message`, `exception.stacktrace` | The error's type, its message, and the stack as one string |
| `error.type` | A low-cardinality class of failure (`timeout`, `conflict`), for grouping |
| `user.id` | Opaque internal ID only, never an email or name |
| `duration_ms` | A number, in milliseconds |

Where a semantic convention exists, use it. Where none does, name domain IDs `<entity>.id` (`organization.id`, `job.id`, `execution.id`), following `user.id` and `session.id`.

Request-scoped fields are bound to the logger once at the top of a unit of work and carried through the context. Handlers never pass them by hand.

### Field conventions

- Names are lowercase, namespaced with dots, with `snake_case` inside a segment (`http.response.status_code`).
- A field name has one type everywhere. `user.id` is never a string in one service and a number in another.
- Units go in the name: `duration_ms`, `size_bytes`, `ttl_seconds`.
- Numbers are numbers and booleans are booleans, not strings.
- Field values are bounded. Do not log whole request bodies, full result sets, or unbounded lists. Log a count and the first few IDs.
- High-cardinality values (IDs, URLs) go in fields, never in the message, and never become index labels in the log store.

### Messages

The message is a constant string that describes the event. Everything variable goes in fields.

```text
Bad:   "User 4182 uploaded report.pdf (2.1MB) in 340ms"
Good:  msg="file uploaded"  user.id="4182"  file.name="report.pdf"  file.size=2202009  duration_ms=340
```

A constant message can be searched for, grouped, counted, and traced back to one line of code. An interpolated message can do none of these.

- Write messages in lowercase, without trailing punctuation, in past tense for things that happened: `"job completed"`, `"payment declined"`, `"cache miss"`.
- Say what happened, not where the code is. `"in handleUpload"` is not a message.
- No string formatting, concatenation, or f-strings in a log call.

## Errors

- **Log once, where the error is handled.** Layers that cannot handle an error wrap it with context and return or rethrow it. They do not log it. Logging and rethrowing at every layer produces the same failure five times.
- **Pass the error object to the logger.** Do not stringify it into the message. The logger fills in `exception.type`, `exception.message`, and `exception.stacktrace`.
- **Include what the operator needs to reproduce it:** the IDs of the request and the entity, the operation, and the dependency that failed.
- **Do not swallow errors silently.** An empty `catch` or an ignored error return is a bug. If ignoring it is correct, log at `DEBUG` and say why in a comment.
- **Top-level handlers log unhandled errors at `ERROR`** with a stack trace, once, in middleware.

## What never goes in a log

At any level, including `DEBUG`:

- Passwords, API keys, tokens, session IDs, cookies, `Authorization` headers, signed URLs, connection strings.
- PII: emails, names, phone numbers, addresses, IP addresses tied to a user, government IDs, payment data.
- Customer content: document bodies, message text, uploaded file contents, free-text form fields.
- Whole request or response bodies, whole headers maps, whole config or environment dumps.

Log opaque IDs instead and look the rest up when needed. Configure redaction in the logger for known-sensitive key names (`password`, `token`, `secret`, `authorization`, `cookie`, `api_key`) as a backstop, not as the control.

## Logs, metrics, and traces

- **Metrics** answer "how many" and "how fast". If a log line exists only to be counted, replace it with a counter or histogram.
- **Traces** answer "where did the time go" across services. Do not log function entry and exit to reconstruct timing.
- **Logs** answer "what happened, and why" for one event. Every log line inside a request carries `trace_id`, so a log line leads to its trace and back.

## Volume

- No logging inside tight loops. Log a summary after the loop, with counts and a duration.
- Health checks and readiness probes are not logged at `INFO`.
- A line that repeats thousands of times a minute is sampled or rate-limited at the call site, and the line says so (`sampled=true`).
- `INFO` in production should be readable by a person tailing one instance. If it is not, the service logs too much.

## Alerting

- Alert on rates, not single lines. A sustained rise in `ERROR` rate is a signal. One `ERROR` is not.
- `FATAL` can page directly.
- Never alert on `WARN`. Dashboards and periodic review are the right place for it.
- Alert from metrics by default. Log-content alerts (`VMRule` groups with `type: vlogs`) are for events that have no metric.
- A log-content alert filters on `service.name`, severity, and fields. It may match a whole constant message. It never extracts a value out of message text; that value should be a field.

## Implementation

- One logging library per language, configured in one shared place per service. No `print`, `console.log`, `fmt.Println`, or `System.out` in service code.
- The logger is configured once at startup. Level comes from `LOG_LEVEL` and defaults to `INFO` when unset.
- Go services use the standard library's `log/slog` with a JSON handler. `slog` has no `TRACE` or `FATAL`, so the shared package defines them as `slog.Level(-8)` and `slog.Level(12)` and prints all six names as written in this document. Each language has one shared logging package that sets the format, the level, and the trace fields; services use it and nothing else.
- Libraries and shared packages accept a logger or use the context logger. They never configure logging themselves.
- Third-party libraries are routed through the same logger and format, and noisy ones are capped at `WARN`.
- At startup, log one `INFO` line with the version and the non-secret config that matters. At shutdown, log one `INFO` line with the reason.

## Platform prerequisites

This document assumes six things that this template does not ship yet. Check them before auditing services, because the field rules above depend on them.

1. The collector parses JSON bodies at ingest: every top-level key becomes a VictoriaLogs field, and `msg` becomes `_msg`. `apps/otel-collector/README.md` describes the `transform` processor route.
2. The collector sets `service.name` and `service.version` on tailed logs from the pod labels.
3. The VictoriaLogs stream fields are an explicit short list (`k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name`, `service.name`), not every resource attribute.
4. The collector maps `level` to both `SeverityText` and `SeverityNumber`, and VictoriaLogs stores the number.
5. Grafana links the two datasources on `trace_id`: a derived field on VictoriaLogs that opens Tempo, and a trace-to-logs query on Tempo that opens VictoriaLogs.
6. Log-content alerts have a vmalert whose datasource is VictoriaLogs. The stack's vmalert queries VictoriaMetrics and cannot evaluate LogsQL.

## Auditing a service against this doc

When asked to bring a repo in line with this document:

1. **Inventory.** Find the logging library, where it is configured, and every call site, including `print`-style calls and logging in third-party library config.
2. **Fix the foundation first.** JSON to stdout, required fields set at construction, `LOG_LEVEL` honored, request-scoped fields bound in middleware.
3. **Walk the call sites.** For each one, check:
   - Is the level right, by the table above?
   - Is the message a constant string, with variable data in fields?
   - Do the field names match this document?
   - Does it leak a secret, PII, or customer content?
   - Is the error logged once, with the error object?
   - Is it in a hot path or a loop? Should it be a metric?
4. **Remove** level names outside the six (`CRITICAL`, `NOTICE`, `PANIC`), duplicate log-and-rethrow lines, and logs that only count things.
5. **Report** what changed, grouped by the rule that drove it. List separately anything that changes behavior: lines removed, levels lowered below the production threshold, and any message or field that an existing alert, dashboard, or saved query depends on.

Do not change messages or field names that alerts or dashboards query without calling it out. Search `apps/` in this repo for the old strings first: VMRules, Grafana dashboards, and the collector's transform and filter processors all match on field names and message text.
