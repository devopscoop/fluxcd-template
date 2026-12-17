# victoria-metrics

The metrics half of the VictoriaMetrics observability stack, via the [victoria-metrics-k8s-stack](https://docs.victoriametrics.com/helm/victoria-metrics-k8s-stack/) chart:

- **VMCluster** — the metrics store (30d retention): two `vmstorage` pods that each hold a full copy of every series (`replicationFactor: 2`, one PVC each), two `vminsert` and two `vmselect`. Remote-write endpoint: `http://vminsert-victoria-metrics.victoria-metrics.svc.cluster.local:8480/insert/0/prometheus/api/v1/write`; query API: `http://vmselect-victoria-metrics.victoria-metrics.svc.cluster.local:8481/select/0/prometheus`; query UI at `https://vmui.project1-dev.devops.coop/select/0/vmui/`. The `0` is the default tenant.
- **vmagent** — two replicas; each scrapes the cluster (kubelet, cAdvisor, apiserver, CoreDNS, kube-state-metrics, node-exporter, and anything selected by VM scrape CRs) and remote-writes to vminsert.
- **vmalert** — two replicas; each evaluates the chart's default alerting/recording rules (the upstream kube-prometheus rule set, fetched by the chart's sync-job) plus any `VMRule`/`PrometheusRule` objects in the cluster.
- **Alertmanager** — two replicas that gossip silences and the notification log to each other, each with a 1Gi PVC; UI at `https://alertmanager.project1-dev.devops.coop`.
- **VictoriaMetrics operator** — reconciles the `VM*` CRs above and converts prometheus-operator objects (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`, `Probe`, `ScrapeConfig`) into their VM equivalents, so charts written for prometheus-operator plug in unchanged.
- **Grafana** — at `https://grafana.project1-dev.devops.coop`, provisioned with datasources for VictoriaMetrics (this app), VictoriaLogs (`apps/victoria-logs`), Tempo (`apps/tempo`), and Alertmanager.

## CRD ownership

victoria-metrics + victoria-logs + tempo + otel-collector + goalert form the observability stack, and it is a required part of this template: every app ships its own VM scrape/rule objects (AGENTS.md → "Monitoring conventions").

The VictoriaMetrics CRDs (`operator.victoriametrics.com`) come from `apps/victoria-metrics-crds`, not from this chart (its `victoria-metrics-operator.crds` install is off). That app installs nothing but the CRDs and depends on nothing, so every app with VM objects — this one included — can depend on it without depending on the whole stack. The stack itself can't be that dependency: it ships HTTPRoutes, so it needs eg's Gateway API CRDs, and it has `wait: true`, so a failing Grafana or VictoriaMetrics upgrade would hold every dependent app. The CRDs carry `helm.sh/resource-policy: keep`, because deleting a CRD deletes every object of its kind.

The operator *converts* prometheus-operator objects (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`, …) but does not install their `monitoring.coreos.com` CRDs, so a chart's `serviceMonitor.enabled` toggle fails the apply here — write a `VMServiceScrape`/`VMPodScrape` instead (AGENTS.md → "Monitoring conventions"). If a chart ever leaves no other option, install the [prometheus-operator-crds](https://artifacthub.io/packages/helm/prometheus-community/prometheus-operator-crds) chart as its own app; from this chart's perspective those CRDs are read-only inputs, so there is no conflict with whoever installs them.

## Alert routing (Slack + GoAlert)

Alertmanager sends every alert to both GoAlert for paging (see apps/goalert/README.md → "Wiring Alertmanager to GoAlert") and Slack — one match-everything sub-route to a single `default` receiver that carries both a `slack_configs` and a `webhook_configs` entry, since Alertmanager fans each notification out to every integration on the receiver. It is one combined receiver rather than a `goalert` sub-route with `continue: true` falling through to a `slack` sub-route because the Alertmanager UI lists each alert group once per receiver, so the split-receiver layout displayed every alert twice. Two alerts are exceptions. The Watchdog alert fires nonstop by design and belongs with a heartbeat monitor in a GoAlert *outside* the cluster, which pages when it stops arriving; it stays blackholed until one is wired up (apps/goalert/README.md → "Heartbeat monitors" has the route and receiver). InfoInhibitor is blackholed for good: it exists only to drive the inhibit rules described below.

The routing config is split across two files, and the split follows Flux's merge semantics — valuesFrom merges like `helm -f`: maps deep-merge, but lists are replaced wholesale, so each list must live entirely in one file:

- **helm_secrets.yaml** (edit with `sops helm_secrets.yaml`; before bootstrap, helm_secrets.yaml.decrypted) holds the `route.routes` and `receivers` lists — including the non-secret Slack channel and message templates — because the GoAlert webhook receiver's URL embeds an integration key, and the Slack webhook URL (`alertmanager.config.global.slack_api_url`) is secret too.
- **values.yaml** keeps the default route receiver (`route.receiver: default`), `route.group_by`, and the `inhibit_rules` list in its `>>> slack` marker block (uncommented by deploy.sh when `slack_alerts=true` in variables.sh) — none of that is secret, so it stays reviewable outside sops.

To enable it before running deploy.sh:

1. In helm_secrets.yaml.decrypted, uncomment the `alertmanager` block (deleting the trailing `{}`), replace the placeholder `slack_api_url` with a [Slack incoming webhook](https://api.slack.com/messaging/webhooks) URL, and set your channel. The GoAlert integration-key URL can only be created once GoAlert is running, so leave its placeholder on a first bootstrap and fill it in afterwards with `sops helm_secrets.yaml` (apps/goalert/README.md walks through it).
1. Set `slack_alerts=true` in variables.sh. deploy.sh uncomments the `>>> slack` block in values.yaml and encrypts the secrets.

To enable it on an already-deployed cluster instead, uncomment the `>>> slack` block in values.yaml — run `./toggle_blocks.sh --enable slack` from the repo root, or by hand: strip the leading `#` and space between the markers, leaving the markers in place — and edit the webhook URLs into the encrypted secrets with `sops helm_secrets.yaml`.

`group_by` is `["alertname", "namespace"]`, and getting it right matters more than it looks. Alertmanager's default is to put **every** firing alert into a single group with no common labels, and GoAlert's Alertmanager integration opens **one alert per group** — not one per Prometheus alert. With the default, six unrelated alerts (TargetDown, KubePodNotReady, TooManyLogs, …) arrived in GoAlert as one alert with nothing in it naming them, so a `TargetDown` page never appeared under its own name (ENG-1613). Grouping on alertname+namespace gives one group per distinct problem while still collapsing a single alert that fires across many pods into one page. It sits on the root route because child routes inherit it and grouping is not secret, so it stays reviewable outside sops — the trade-off being that Slack gets a message per alertname+namespace instead of one digest. Changing paging alone would require splitting the combined `default` receiver back into separate `goalert` and `slack` routes in `helm_secrets.yaml`, which brings back the duplicate per-receiver listing in the Alertmanager UI. If you ever want strictly one GoAlert alert per firing alert, `group_by: ["..."]` (a literal ellipsis) disables aggregation entirely, at the cost of a page per affected pod.

### Inhibit rules and InfoInhibitor

The bundled alert rules assume a severity ladder that Alertmanager only enforces if `inhibit_rules` are configured, and this chart doesn't ship them — its default values carry the standard three only as a commented-out example. values.yaml's slack block therefore declares them: critical mutes warning+info for the same alertname+namespace, warning mutes info likewise, and `InfoInhibitor` mutes every info alert in its namespace. `InfoInhibitor` is a bundled meta-alert (severity=none, no `for:` delay) that fires whenever a severity=info alert is pending or firing in a namespace, and stops when a warning/critical alert fires there — so info alerts never notify on their own, but automatically ride along as context when something real breaks in the same namespace. Per its upstream runbook it must never reach a receiver itself, hence the blackhole route; being routed to a blackhole doesn't stop it working as an inhibition source. Without all this, every transient info blip pages: a falcon-kac pod replacement briefly fills its 2-pod ResourceQuota, `KubeQuotaFullyUsed` (info) goes pending, and InfoInhibitor paged GoAlert through the catch-all within seconds — twice in one day (2026-09-08). Two more inhibit rules target the Watchdog alert, holding it back while this cluster can't page: one for `GoAlertDown`, `GoAlertEngineNotCycling` or `GoAlertNotificationsNotLeaving` (apps/goalert/vmrule.yaml), and one for `AlertmanagerFailedToSendAlerts` on the `webhook` integration (alertmanager-vm.yaml). With a heartbeat monitor watching the Watchdog, the beats stop and the watching GoAlert pages; with Watchdog still blackholed, they do nothing.

## High availability

Everything on the alerting path runs as two replicas, spread across nodes (required) and zones (preferred), each with a PodDisruptionBudget of one, so a spot reclaim, a Karpenter consolidation or a node drain takes one replica and the other carries on.

| Component | Replicas | What makes two safe |
| --- | --- | --- |
| vmstorage | 2 | `replicationFactor: 2` — vminsert writes every sample to both, and vmselect answers from whichever is up |
| vminsert, vmselect | 2 each | Stateless, behind their Services |
| vmagent | 2 | Both scrape every target; `dedup.minScrapeInterval: 20s` on vmstorage and vmselect keeps one sample of each pair |
| vmalert | 2 | Both evaluate every rule; Alertmanager deduplicates the alerts, and the same dedup setting folds the recording rules |
| Alertmanager | 2 | Gossip between the replicas; vmalert sends to both |

What this costs and what it leaves out:

- **Disk and memory double.** Each vmstorage holds a full copy, so the PVC size in values.yaml is the usable capacity, not half of the total.
- **Resolution is capped at 20s.** `dedup.minScrapeInterval` keeps one sample per series per 20s, which matches the scrape and evaluation interval. A scrape or a pushed metric with a shorter interval is thinned to that. Raise the scrape interval and this flag together, never one without the other.
- **Two replicas survive one loss.** While one vmstorage is down the other takes all writes with a single copy; the returning pod is not backfilled, and vmselect covers the hole from the copy that stayed up. Losing both volumes loses the data.
- **Needs at least two schedulable nodes.** The hostname spread is `DoNotSchedule`, so on a one-node cluster the second replicas stay Pending and this app's Flux health check fails. Relax it to `ScheduleAnyway` there.
- **Grafana, kube-state-metrics and the operator stay single.** None is on the alerting path: Grafana keeps its state in a local SQLite file and needs an external database before it can run two replicas, and a kube-state-metrics or operator restart is a gap of seconds in its own metrics. VictoriaLogs (`apps/victoria-logs`) stays a single replica on purpose — it cannot replicate, so the collector buffers through its restarts instead; its README has the reasoning. Traces (`apps/tempo`) are still a single pod.

### Moving an existing cluster from vmsingle

The chart allows only one of vmsingle and vmcluster, so this change removes the VMSingle and starts the VMCluster **empty**: dashboards lose their history, and alerts with a long `for:` or a long range start over. The operator deletes the vmsingle Deployment with the CR; check what your StorageClass's reclaim policy does to its volume before merging if you want the data.

[`vmctl vm-native`](https://docs.victoriametrics.com/victoriametrics/vmctl/) copies history from a single-node instance (`http://<vmsingle>:8428`) into a cluster (`http://vminsert-victoria-metrics:8480/insert/0/prometheus`), but it needs both running at once, which the chart won't do for you. The workable order is to keep the old volume (set its PersistentVolume to `Retain` before merging), merge, then start a throwaway single-node VictoriaMetrics on that volume and run vmctl from it. No migration has been run against this template; rehearse it on a non-production cluster first, or accept starting empty.

In the same change, anything outside this repo that used the vmsingle Service needs the new URLs above: writers move to vminsert, readers to vmselect. The apps here that hardcode them (`apps/otel-collector`, `apps/tempo`, `apps/opencost`) are already updated.

## Enabling this app

deploy.sh's `core_app_list` registers `victoria-metrics-crds.yaml`, `victoria-metrics.yaml`, `victoria-logs.yaml`, `tempo.yaml`, `otel-collector.yaml`, `goalert.yaml` (plus `cnpg.yaml` for GoAlert's database) in `flux/flux-system/kustomization.yaml` at bootstrap.

## Notes

- The cluster is IPv6-only, and VictoriaMetrics binaries listen and dial IPv4-only by default; every VM component in values.yaml sets `enableTCP6: "true"`. Alertmanager, Grafana, and the exporters are ordinary dual-stack Go listeners and need nothing.
- The chart's sync-job fetches the default dashboards and rules from raw.githubusercontent.com at install time, and at every Grafana pod start the plugins download from grafana.com and the `grafana.dashboards` entries in values.yaml (the per-app dashboards) download from grafana.com and raw.githubusercontent.com — all of it needs internet egress.
- Upgrading the chart: keep `apps/victoria-metrics-crds/ocirepo.yaml` on the `victoria-metrics-operator-crds` release whose appVersion matches the operator this chart bundles (`helm show chart` on the `victoria-metrics-operator` subchart in the new k8s-stack version). Bump the CRDs first, or in the same commit: Flux upgrades `victoria-metrics-crds` before `victoria-metrics` because of the dependsOn.
- Migrating a repo that predates `victoria-metrics-crds` (it had `apps/victoria-metrics-custom-resources`): in the same change that pulls this in, replace `victoria-metrics-custom-resources.yaml` with `victoria-metrics-crds.yaml` in `flux/flux-system/kustomization.yaml` — a resources entry naming a deleted file breaks the whole flux-system build — and move any repo-local files from the old app into the app they monitor. On the cluster nothing needs doing by hand. The new HelmRelease takes ownership of the existing CRDs, which this chart had installed from its `crds/` directory; Helm never deletes those, so turning the chart's CRDs off removes nothing. Flux prunes the old Kustomization's objects from the `victoria-metrics` namespace as the moved copies appear in each app's namespace. Pod scrapes without a `jobLabel` start new series under `job="<app namespace>/<name>"`; no shipped rule or dashboard matches on the old `victoria-metrics/<name>` value.
- Nothing in this stack is pinned to on-demand capacity: every component on the alerting path has two replicas, so a spot reclaim takes one and the other carries on. Two spot nodes from one capacity pool can still be reclaimed together; the zone spread makes that less likely, and a `karpenter.sh/capacity-type: on-demand` nodeSelector on vmstorage and Alertmanager rules it out.
