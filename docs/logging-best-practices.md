# Logging Best Practices

This is the standard for how services running on this stack log. It is opinionated on purpose: where there are several reasonable choices, it picks one so that every service looks the same to the person or agent reading its logs.

It is written to be checked against. To audit a service, give an agent this document and the service's repo, and ask it to make the service comply. The [audit procedure](#auditing-a-service) says what that involves.

## Conformance

The key words MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY in this document are to be interpreted as described in BCP 14 ([RFC 2119](https://datatracker.ietf.org/doc/html/rfc2119), [RFC 8174](https://datatracker.ietf.org/doc/html/rfc8174)) when, and only when, they appear in all capitals.

Every requirement is a numbered rule. Text that is not part of a numbered rule explains or gives examples, and is not a requirement.

| Prefix | Applies to | Checked in |
| --- | --- | --- |
| `LOG-` | Application code | The service's repo |
| `PLAT-` | The collector, the log store, Grafana, and alert rules | This repo |

A service complies when both of these hold:

- Every `LOG-` MUST and MUST NOT is satisfied.
- Every `LOG-` SHOULD and SHOULD NOT is satisfied, or the deviation is recorded. A deviation is recorded as a comment at the code that deviates, naming the rule and the reason: `// LOG-37 deviation: batch size is at most 3`.

A service's compliance does not depend on the `PLAT-` rules.

Rule numbers are stable. A rule that is withdrawn keeps its number, marked as withdrawn, and the number is not reused.

## Levels

Levels are the six severities of the [OpenTelemetry Logs Data Model](https://opentelemetry.io/docs/specs/otel/logs/data-model/#field-severitynumber), with its names and numbers. The model gives each a one-line meaning. This section says how we apply them.

| Level | `SeverityNumber` | Meaning | Does anyone need to act? | On in production |
| --- | --- | --- | --- | --- |
| `TRACE` | 1 | Fine-grained, step-by-step detail | No | Never |
| `DEBUG` | 5 | Detail a developer needs to diagnose a problem | No | No (switchable at runtime) |
| `INFO` | 9 | Normal lifecycle and business events | No | Yes |
| `WARN` | 13 | Unexpected or degraded, but handled | Eventually, if it recurs | Yes |
| `ERROR` | 17 | An operation failed; the process is still running | Yes | Yes |
| `FATAL` | 21 | The process cannot continue | Yes, now | Yes |

**LOG-01.** A service MUST log only at these six levels, and MUST write the level name exactly as in the table, in capitals.

A `SeverityNumber` of 17 or higher means an error. Queries and alerts that span many sources filter on the number, because sources spell level names differently.

**LOG-02.** The level of a line MUST reflect the impact of the event, as described in the table and the definitions below. A line MUST NOT be logged at a higher level to make it stand out.

Choosing a level:

- Nobody needs to act: `INFO`, `DEBUG`, or `TRACE`.
- Someone should look eventually: `WARN`.
- Something that was asked for did not happen: `ERROR`.
- The service is dead: `FATAL`.

### TRACE

Step-by-step execution detail: function entry and exit, loop iterations, raw payloads. The volume is enormous and it is where sensitive data leaks most easily.

**LOG-03.** `TRACE` MUST NOT be enabled in a deployed environment.

### DEBUG

Information that helps a developer and is noise to an operator: intermediate values, cache hit or miss decisions, which branch was taken, config values resolved at startup, the SQL query being issued.

**LOG-04.** `DEBUG` MUST be off by default in production. It SHOULD be possible to turn it on for one service at runtime, without a redeploy.

### INFO

Normal, expected events at the business or lifecycle level. A reader should be able to follow the story of the service from `INFO` alone.

Examples: service started or stopped, listening on a port, job started or completed with a duration, user signed up, migration applied, scheduled task ran.

**LOG-05.** A line that is emitted on every request in a high-throughput path SHOULD NOT be at `INFO` or above. It SHOULD be at `DEBUG`, or be a metric or a span. The access log is the exception: middleware MAY emit one `INFO` line per request, and handlers MUST NOT emit their own.

### WARN

Something unexpected or degraded happened, and the system handled it and kept going.

Examples: a retry succeeded after a transient failure, a fallback to a default because a config value was missing, a deprecated API or flag was used, a limit is being approached (disk 85% full, connection pool nearly exhausted), a dependency responded slowly.

A `WARN` never needs immediate action. If every occurrence needs action, it is an `ERROR`. If nobody would ever act on it, it is `INFO`.

### ERROR

An operation failed and the system could not do what was asked, but the process is still running.

Examples: an unhandled exception in a request handler, a database write that failed after retries, a downstream 5xx with no fallback, a message sent to a dead-letter queue.

Error-rate alerts are built on this level, so a false `ERROR` costs someone's attention.

### FATAL

The process, or a core subsystem, cannot continue and is about to exit.

Examples: cannot bind to the port, a required secret or config value is missing at startup, the database is unreachable at boot with no way to proceed, data corruption detected.

**LOG-06.** A `FATAL` line MUST be followed immediately by a non-zero exit. A line that is not followed by an exit MUST NOT be logged at `FATAL`.

### Common cases

**LOG-07.** A response of 5xx MUST be logged at `ERROR`. A 4xx caused by the client's input MUST NOT be logged at `ERROR`. It SHOULD be `INFO`, or `WARN` when it suggests a client bug or abuse.

**LOG-08.** An expected outcome MUST NOT be logged at `ERROR`. A lookup that often misses, a cancelled request, and a failed login are `INFO` or `DEBUG`.

**LOG-09.** For a retried operation, each failed attempt SHOULD be `DEBUG`, a success after retrying SHOULD be `WARN`, and giving up SHOULD be `ERROR`.

### Other level names

**LOG-10.** When a library or framework uses a level name outside the six, the service MUST map it as the data model's [example mappings](https://opentelemetry.io/docs/specs/otel/logs/data-model-appendix/#appendix-b-severitynumber-example-mappings) do:

- `NOTICE`: `INFO`.
- `ALERT`, `PANIC`, and syslog's `CRITICAL`: `ERROR`.
- `EMERGENCY`: `FATAL`.

The data model calls the level name `SeverityText`, the level as the source wrote it, and says to compare levels by `SeverityNumber`, not by text.

## Format

### JSON, one object per line, to stdout

**LOG-11.** In every deployed environment, a service MUST write its logs to stdout as one JSON object per line. It MUST NOT write log files, send logs over the network, or manage rotation.

The platform collects, ships, and rotates. The node's log file is the buffer: if the collector is down or shedding load, tailed logs are delayed, not lost. Logs pushed over OTLP would be dropped, so services push only traces and metrics.

**LOG-12.** JSON MUST be the default format. A human-readable text format MAY be selected by configuration for local development.

With JSON as the default, a service that is misconfigured in production still emits parseable logs.

**LOG-13.** One log entry MUST be exactly one line. A stack trace MUST be a single string field.

**LOG-14.** A line SHOULD be under 16 KB.

The container runtime splits longer lines into parts, and the collector truncates what it reassembles at 1 MiB.

### What the pipeline does with a line

The otel-collector DaemonSet tails pod stdout and ships to VictoriaLogs (`apps/otel-collector/values.yaml`). For a JSON line it:

- Reads `level` (or `severity`, `lvl`) into `severity_text`. It lowercases the value and folds `warn` into `warning`, so the stored text is `warning` even though the app wrote `WARN`.
- Adds `k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name`, and the owning workload as resource attributes. These become the VictoriaLogs stream fields.
- Ships the rest of the object as the log body. Until PLAT-01 holds, queries reach the other keys with `| unpack_json`.

Two consequences:

- App fields are ordinary fields, not stream fields, so high-cardinality IDs are safe to log.
- A non-JSON line gets a guessed level and no fields.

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

### Required keys

**LOG-15.** Every line MUST have these keys, with exactly these names:

| Key | Value |
| --- | --- |
| `time` | RFC 3339, UTC, with sub-second precision |
| `level` | One of `TRACE`, `DEBUG`, `INFO`, `WARN`, `ERROR`, `FATAL` |
| `msg` | A constant, human-readable string (see LOG-24) |

**LOG-16.** Every line emitted while a span is active MUST have `trace_id` and `span_id`. It MAY have `trace_flags`. The logger MUST add these from the context. Call sites MUST NOT add them.

| Key | Value |
| --- | --- |
| `trace_id` | 32 lowercase hex characters, from the active span |
| `span_id` | 16 lowercase hex characters, from the active span |
| `trace_flags` | 2 lowercase hex characters (`01` when sampled) |

Grafana's links between a log line and its trace in Tempo match on the key named exactly `trace_id`. A different spelling or format breaks the link.

### Identity comes from the platform

**LOG-17.** A service MUST NOT put its own name, version, environment, pod, or host in a log line.

The collector attaches identity as resource attributes:

| Field | Source |
| --- | --- |
| `service.name` | The pod's `app.kubernetes.io` labels, or the workload's name without them |
| `service.version` | Pod label `app.kubernetes.io/version`, or the image tag without it |
| `k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name` | The collector's Kubernetes metadata |

There is no environment field. Each environment has its own cluster and its own stores.

### Field names

**LOG-18.** Where the [OpenTelemetry semantic conventions](https://opentelemetry.io/docs/specs/semconv/) define a name for a piece of data, a service MUST use that name. It MUST NOT use a synonym.

The collector, Tempo, and the Kubernetes metadata on every line already use these names, so a log line, a span, and a metric describe the same thing with the same name. A filter such as `http.route` or `service.name` then works across all three signals.

The names that come up most:

| Key | Value |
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

**LOG-19.** Where no convention exists, a name MUST be lowercase, namespaced with dots, with `snake_case` inside a segment. The ID of a domain entity SHOULD be named `<entity>.id` (`organization.id`, `job.id`), following `user.id` and `session.id`. A unit SHOULD be part of the name (`duration_ms`, `ttl_seconds`).

**LOG-20.** Keys MUST be written flat with dots (`"http.route": "/users/:id"`), not as nested objects.

**LOG-21.** A key MUST have one type everywhere it is used. Numbers MUST be JSON numbers and booleans MUST be JSON booleans, not strings.

**LOG-22.** A value MUST be bounded in size. A service MUST NOT log an unbounded list or a full result set. It SHOULD log a count and the first few IDs.

**LOG-23.** Fields that belong to a unit of work (a request, a job, a message) MUST be bound to the logger once, at the top of that unit, and carried through the context. Call sites SHOULD NOT pass them by hand.

The fields of a unit of work are the IDs that identify it, such as `organization.id`, `job.id`, or `user.id`. Bound once, they appear on every line logged below that point, including lines from helper code that knows nothing about the job:

```go
logger := base.With("job.id", jobID, "organization.id", orgID)
ctx = withLogger(ctx, logger)

// Anywhere below. The line carries both IDs.
loggerFrom(ctx).Info("rows written", "count", n)
```

Filtering on one `job.id` then returns the whole story of that job. Each name is written in one place, so a synonym cannot creep in at one call site and hide its lines from the filter. A call site adds only what is specific to its event, which can include an ID that becomes known partway through.

`trace_id` and `span_id` are bound the same way, by the logger. LOG-16 covers them.

### Messages

**LOG-24.** The message MUST be a constant string. Variable data MUST go in fields. A log call MUST NOT build its message with string formatting, concatenation, or interpolation.

```text
Bad:   "User 4182 uploaded report.pdf (2.1MB) in 340ms"
Good:  msg="file uploaded"  user.id="4182"  file.name="report.pdf"  file.size=2202009  duration_ms=340
```

A constant message can be searched for, grouped, counted, and traced back to one line of code. An interpolated message can do none of these.

**LOG-25.** A message SHOULD be lowercase, without trailing punctuation, and in the past tense for things that happened (`"job completed"`, `"payment declined"`). It SHOULD say what happened, not where the code is.

## Errors

**LOG-26.** An error MUST be logged once, where it is handled. A layer that cannot handle an error MUST NOT log it. It wraps the error with context and returns or rethrows it.

Logging and rethrowing at every layer produces the same failure several times.

**LOG-27.** An `ERROR` line MUST carry the error and enough identifiers to find the affected request and entity. The error object MUST be passed to the logger, which fills in `exception.type`, `exception.message`, and `exception.stacktrace`. The error MUST NOT be formatted into the message.

**LOG-28.** A service MUST NOT discard an error silently. Where ignoring an error is correct, the code SHOULD log it at `DEBUG` and say why in a comment.

**LOG-29.** A top-level handler MUST log each unhandled error once, at `ERROR`, with a stack trace.

## What never goes in a log

These rules apply at every level, including `DEBUG` and `TRACE`.

**LOG-30.** A service MUST NOT log credentials: passwords, API keys, tokens, session IDs, cookies, `Authorization` headers, signed URLs, or connection strings.

**LOG-31.** A service MUST NOT log personal data: emails, names, phone numbers, addresses, government IDs, payment data, or an IP address tied to a user. The access log MAY record `client.address`.

**LOG-32.** A service MUST NOT log customer content: document bodies, message text, uploaded file contents, or free-text form fields.

**LOG-33.** A service MUST NOT log a whole request or response body, a whole headers map, or a dump of its configuration or environment.

**LOG-34.** The logger SHOULD redact known-sensitive key names (`password`, `token`, `secret`, `authorization`, `cookie`, `api_key`).

Redaction is a backstop, not the control. Log opaque IDs and look the rest up when needed.

## Logs, metrics, and traces

- **Metrics** answer "how many" and "how fast".
- **Traces** answer "where did the time go" across services.
- **Logs** answer "what happened, and why" for one event.

**LOG-35.** A line that exists only to be counted SHOULD be replaced with a counter or a histogram.

**LOG-36.** A service SHOULD NOT log function entry and exit to reconstruct timing. It SHOULD use a span.

## Volume

**LOG-37.** A service SHOULD NOT log inside a tight loop. It SHOULD log a summary after the loop, with counts and a duration.

**LOG-38.** Health checks and readiness probes MUST NOT be logged at `INFO` or above.

**LOG-39.** A line that repeats thousands of times a minute SHOULD be sampled or rate-limited at the call site, and SHOULD say so (`sampled=true`).

**LOG-40.** `INFO` in production SHOULD be readable by a person tailing one instance. An audit reports on this rule; it does not change code to satisfy it.

## Implementation

**LOG-41.** A service MUST log through one shared logging package per language, which sets the format, the level, and the trace fields. Service code MUST NOT use `print`, `console.log`, `fmt.Println`, `System.out`, or another logger.

**LOG-42.** The level MUST come from the `LOG_LEVEL` environment variable, and MUST default to `INFO` when it is unset.

**LOG-43.** A library or shared package MUST NOT configure logging. It accepts a logger or uses the one in the context.

**LOG-44.** Third-party library logs SHOULD be routed through the same logger and format. A noisy library SHOULD be capped at `WARN`.

**LOG-45.** A service SHOULD log one `INFO` line at startup with the non-secret configuration that matters, and one at shutdown with the reason.

**LOG-46.** A Go service SHOULD use the standard library's `log/slog` with a JSON handler. `slog` has no `TRACE` or `FATAL`, so the shared package SHOULD define them as `slog.Level(-8)` and `slog.Level(12)`, and MUST print all six names as written in LOG-01.

## Platform rules

These rules are about this repo, not about a service. The field rules above assume PLAT-01 to PLAT-06. The collector as shipped satisfies PLAT-02. This template does not ship the others yet.

**PLAT-01.** The collector MUST parse JSON bodies at ingest, so that every top-level key becomes a VictoriaLogs field and `msg` becomes `_msg`. `apps/otel-collector/README.md` describes the `transform` processor route.

**PLAT-02.** The collector MUST set `service.name` and `service.version` on tailed logs from the pod's metadata. `service.name` MUST be the same string in logs, traces (`OTEL_SERVICE_NAME`), and metrics.

**PLAT-03.** The VictoriaLogs stream fields MUST be an explicit short list (`k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name`, `service.name`), not every resource attribute. A high-cardinality field MUST NOT be a stream field.

**PLAT-04.** The collector MUST map `level` to both `SeverityText` and `SeverityNumber`. VictoriaLogs stores the number as `severity_number`, which is `0` on every line until the collector sets it.

**PLAT-05.** Grafana MUST link the two datasources on `trace_id`: a derived field on VictoriaLogs that opens Tempo, and a trace-to-logs query on Tempo that opens VictoriaLogs.

**PLAT-06.** Log-content alerts MUST be evaluated by a vmalert whose datasource is VictoriaLogs. The stack's vmalert queries VictoriaMetrics and cannot evaluate LogsQL.

### Alerting

**PLAT-07.** An alert SHOULD be built on a metric. A log-content alert (a `VMRule` group with `type: vlogs`) SHOULD be used only for an event that has no metric.

**PLAT-08.** An alert MUST be on a rate, not on a single line. A `FATAL` line is the exception, and MAY page directly.

**PLAT-09.** An alert MUST NOT be built on `WARN` lines. Dashboards and periodic review are the right place for them.

**PLAT-10.** A log-content alert MUST filter on `service.name`, severity, and fields. It MAY match a whole constant message. It MUST NOT extract a value out of message text; that value belongs in a field.

## Auditing a service

When asked to make a service comply with this document:

1. **Inventory.** Find the logging library, where it is configured, and every call site, including `print`-style calls and the logging configuration of third-party libraries.
2. **Fix the foundation first.** These rules decide the shape of every line: LOG-11, LOG-12, LOG-15, LOG-16, LOG-17, LOG-41, and LOG-42.
3. **Check every `LOG-` rule** against the configuration and each call site.
   - Fix every MUST and MUST NOT violation.
   - Fix every SHOULD and SHOULD NOT violation, or record the deviation as [Conformance](#conformance) describes.
4. **Leave the `PLAT-` rules alone.** They are not checked in a service's repo. If the audit shows that one does not hold, say so in the report.
5. **Report** one row per rule: the rule number, its status (pass, fixed, deviation, not applicable, or needs review), and the file and line that shows it.

List separately anything that changes what operators see: lines removed, levels lowered below the production threshold, and any message or field name that changed.

Do not change a message or a field name that an alert or dashboard queries without calling it out. Search `apps/` in this repo for the old strings first: VMRules, Grafana dashboards, and the collector's transform and filter processors all match on field names and message text.
