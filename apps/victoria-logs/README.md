# VictoriaLogs

VictoriaLogs as a log store, deployed **single-node** (one StatefulSet pod
writing to a local PVC). This is the logs half of the VictoriaMetrics-based
observability stack — deploy it alongside `apps/victoria-metrics`,
`apps/tempo` and `apps/otel-collector`.

VictoriaLogs only *stores* logs — `apps/otel-collector` ships pod logs into it.

## Ingestion

Everything talks to the server Service:
`http://victoria-logs-server.victoria-logs.svc.cluster.local:9428`
(the name is pinned via `server.fullnameOverride` in `values.yaml`).

- **OTLP logs** — `POST /insert/opentelemetry/v1/logs`. This is what
  `apps/otel-collector` uses to ship pod logs.
- **Loki push API** — `POST /insert/loki/api/v1/push`, so any shipper that
  speaks the Loki protocol (Promtail, Alloy, Fluent Bit's loki output) can
  point here with no pipeline changes.

(VictoriaLogs also accepts Elasticsearch bulk, jsonline and syslog; see the
upstream data-ingestion docs.)

## Querying

- The `victoriametrics-logs-datasource` Grafana plugin is provisioned by the
  Grafana in `apps/victoria-metrics`, pointed at the Service above.
- Built-in web UI (vmui) for ad-hoc LogsQL queries — hits histogram, per-field
  facets with click-to-filter, live tailing — at
  <https://vlogs.project1-dev.devops.coop/select/vmui> (private Gateway:
  vmui-httproute.yaml — the wildcard HTTPS listener in
  apps/eg-custom-resources covers the hostname, so there is nothing to add
  there). Without gateway access:
  `kubectl -n victoria-logs port-forward svc/victoria-logs-server 9428`,
  then open `http://localhost:9428/select/vmui`.

## Availability

VictoriaLogs runs as **one replica**, and the design goal is that its
restarts lose nothing, not that it never restarts:

- **Ingestion** — `apps/otel-collector` keeps a queue on each node's disk
  (512MiB) and retries without a time limit, so logs produced while
  VictoriaLogs is down are delivered when it is back. Past a full queue the
  collector stops reading pod log files until there is room, so the files on
  the node become the buffer; logs pushed to the collector over OTLP are
  rejected at that point.
- **Queries** — fail for the minute or two a restart takes. So does the
  evaluation of any alert rule that queries logs.
- **Restarts are kept rare on EKS** — the `karpenter` block in values.yaml
  pins the pod to on-demand capacity and sets `karpenter.sh/do-not-disrupt`,
  so Karpenter never evicts it to consolidate or replace a node. The node
  under it then needs a manual pod delete or drain when it has to go.

Why not more replicas: VictoriaLogs does not replicate, in any edition. The
alternatives were weighed and set aside:

- **Two independent replicas, each sent every log** (upstream's
  high-availability layout) keeps queries up through a node loss, but stores
  and ingests everything twice, and the copies drift whenever one is down
  longer than the writer can buffer for it.
- **Cluster mode** only shards: ingestion continues with a storage node
  down, but queries fail (or return about half the matching logs, if partial
  responses are allowed) until it is back, twice as often as with one pod,
  and upstream prefers single-node whenever one host can carry the load.
- **A store on object storage** (Loki, say) is the only route to real
  replication, and a migration of the datasource, the alert rules and the
  dashboards.

## Durability caveat

VictoriaLogs has **no object-storage backend** — every log lives only on the
pod's PVC, so durability is exactly the durability of the underlying PV
(e.g. a single-AZ EBS volume). Losing the volume loses the logs. If that's
not acceptable, back the PVC up externally (e.g. EBS snapshots).

## Notes

- Retention is 31 days (`server.retentionPeriod: 31d`), alongside the 30-day
  metrics retention in `apps/victoria-metrics` and 30-day trace retention in
  `apps/tempo`.
- Disk grows with ingestion. VictoriaLogs compresses aggressively, so the
  20Gi PVC goes a long way; watch `vl_data_size_bytes` (scraped via the
  VMServiceScrape) and grow `server.persistentVolume.size` with usage —
  gp3/EBS volumes expand online, but never shrink. A hard safety net is
  available via `server.retentionDiskSpaceUsage` if the volume ever runs
  tight before retention kicks in.
