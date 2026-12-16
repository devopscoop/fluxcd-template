# VictoriaLogs

VictoriaLogs as a log store, deployed as **two independent single-node
replicas** (one StatefulSet, each pod writing to its own PVC), with a vmauth
in front for queries. This is the logs half of the VictoriaMetrics-based
observability stack — deploy it alongside `apps/victoria-metrics`,
`apps/tempo` and `apps/otel-collector`.

VictoriaLogs only *stores* logs — `apps/otel-collector` ships pod logs into it.

## Ingestion

Writers send every log to **each replica**, addressed by pod name:
`http://victoria-logs-server-<n>.victoria-logs-server.victoria-logs.svc.cluster.local:9428`
for `<n>` 0 and 1 (the name is pinned via `server.fullnameOverride` in
`values.yaml`). Don't write to the bare Service name or to the vmauth: the
first resolves to both pods, so each replica would get about half the logs,
and the second refuses inserts.

- **OTLP logs** — `POST /insert/opentelemetry/v1/logs`. This is what
  `apps/otel-collector` uses to ship pod logs, with one exporter per replica.
- **Loki push API** — `POST /insert/loki/api/v1/push`, so any shipper that
  speaks the Loki protocol (Promtail, Alloy, Fluent Bit's loki output) can
  point here with no pipeline changes — configured with both replicas as
  outputs.

(VictoriaLogs also accepts Elasticsearch bulk, jsonline and syslog; see the
upstream data-ingestion docs.)

## Querying

- The `victoriametrics-logs-datasource` Grafana plugin is provisioned by the
  Grafana in `apps/victoria-metrics`, pointed at the vmauth:
  `http://vmauth-victoria-logs.victoria-logs.svc.cluster.local:8427`.
- Built-in web UI (vmui) for ad-hoc LogsQL queries — hits histogram, per-field
  facets with click-to-filter, live tailing — at
  <https://vlogs.project1-dev.devops.coop/select/vmui> (private Gateway:
  vmui-httproute.yaml — the wildcard HTTPS listener in
  apps/eg-custom-resources covers the hostname, so there is nothing to add
  there). Without gateway access:
  `kubectl -n victoria-logs port-forward svc/vmauth-victoria-logs 8427`,
  then open `http://localhost:8427/select/vmui`. To query one replica
  directly — to compare them, say — port-forward
  `pod/victoria-logs-server-<n>` on 9428 instead.

## High availability

VictoriaLogs does not replicate, in any edition: its cluster mode shards logs
across storage nodes, so losing a node loses that node's share. The
[upstream high-availability layout](https://docs.victoriametrics.com/victorialogs/cluster/#high-availability)
is what this app runs instead — independent instances that are each sent
every log, with vmauth choosing one for queries:

- **Two replicas**, never on one node, in different zones when there is
  capacity, with a PodDisruptionBudget of one. A spot reclaim, a Karpenter
  consolidation or a node drain takes one; ingestion and queries carry on
  with the other.
- **Writes** go to both (see Ingestion). In `apps/otel-collector` each
  replica has its own exporter, queue and retries, so a replica that is down
  holds nothing up.
- **Reads** go through `vmauth.yaml`: replica 0 while it is up, replica 1
  otherwise. Reads are pinned to one replica rather than balanced so results
  don't change from one request to the next.

What this costs and what it leaves out:

- **Disk and memory double.** Each replica holds a full copy on its own PVC.
- **The replicas can differ.** Nothing copies logs between them. A replica
  that was down is missing whatever the collector's queue could not hold
  until it came back — the collector's `OtelcolExporterQueueDropping` alert
  says when that happens — and it stays missing on that replica until
  retention ages the gap out. If the gap is on replica 0, queries return to
  it as soon as it is up; query replica 1 directly for that window.
- **Needs at least two schedulable nodes.** The hostname spread is
  `DoNotSchedule`, so on a one-node cluster the second replica stays Pending
  and this app's Flux health check fails. Relax it to `ScheduleAnyway` there.
- **No object-storage backend.** Every log lives only on the two PVCs.
  Losing both volumes loses the logs; back them up externally (e.g. EBS
  snapshots) if that's not acceptable.

### Moving an existing cluster from one replica

Replica 1 starts empty and only has logs from the day it starts. Queries
keep going to replica 0, which has the history, so nothing changes for
readers — but for the first 31 days (the retention) a failover to replica 1
shows only what it has collected since. Writers outside this repo that used
the Service name must be given both pod addresses in the same change.

## Notes

- Retention is 31 days (`server.retentionPeriod: 31d`), alongside the 30-day
  metrics retention in `apps/victoria-metrics` and 30-day trace retention in
  `apps/tempo`.
- Disk grows with ingestion. VictoriaLogs compresses aggressively, so the
  PVCs go a long way; watch `vl_data_size_bytes` (scraped via the
  VMServiceScrape) and grow `server.persistentVolume.size` with usage —
  gp3/EBS volumes expand online, but never shrink. A hard safety net is
  available via `server.retentionDiskSpaceUsage` if the volume ever runs
  tight before retention kicks in.
