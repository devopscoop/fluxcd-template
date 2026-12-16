# Woodpecker CI

[Woodpecker CI](https://woodpecker-ci.org/) — a self-hosted CI server and agents on the [upstream Helm chart](https://github.com/woodpecker-ci/helm) (`release.yaml`), served at <https://woodpecker.project1-dev.devops.coop>. Pipelines are `.woodpecker/*.yaml` files in the repos; the agents run them on the Kubernetes backend, one pod per step, in this namespace. GitHub is the forge: users log in with GitHub OAuth, enable repos from the UI, and the server registers a webhook on each. State lives in PostgreSQL (`db-cluster.yaml`, a CloudNativePG cluster from `apps/templates/cnpg-database`, cert-authenticated), pipeline logs included. The comparison that picked Woodpecker over GitHub Actions on self-hosted runners is `arguments/woodpecker_vs_github_actions_arc.argdown`.

Opt-in: `deploy.sh` never registers this app. Add `woodpecker.yaml` to the `resources` list in `flux/flux-system/kustomization.yaml` (`yq -i '.resources += ["woodpecker.yaml"] | .resources |= unique' flux/flux-system/kustomization.yaml`), then follow the steps below.

## First run

1. Register a GitHub **OAuth App** (not a GitHub App: Woodpecker's docs warn those break token refresh) under the organization — Settings → Developer settings → OAuth Apps → New OAuth App — with Homepage URL `https://woodpecker.project1-dev.devops.coop` and Authorization callback URL `https://woodpecker.project1-dev.devops.coop/authorize`. Put the client id and a generated client secret into `helm_secrets.yaml.decrypted`, set its `WOODPECKER_GRPC_SECRET` to the output of `openssl rand -hex 32` (the key the server signs agent tokens with; left unset, every server restart would log the agents out), and run `../../encrypt_secrets.sh` (on a running cluster: `sops helm_secrets.yaml`).
2. In `values.yaml`, set `WOODPECKER_ADMIN` to the GitHub usernames that administer the instance and `WOODPECKER_ORGS` to the organizations whose members may log in. Both before the first login: registration is closed to everyone else, and the first user in is not made admin.
3. On EKS, add the database to `local.cnpg_databases` in aws-eks-template `cluster/cnpg-backups.tf` (`{ woodpecker = "woodpecker-db" }`). The bucket name and role ARNs in `db-cluster.yaml` and `serviceaccount.yaml` need no edits: `replace_placeholders.sh` fills in their org, cluster, and account from `variables.sh` (set `aws_account_id` there).
4. Let Flux reconcile; the flux Kustomization `dependsOn` cert-manager, cnpg, and cnpg-barman-plugin, so ordering is handled. First boot also runs the schema migrations:

   ```shell
   kubectl -n woodpecker get cluster woodpecker-db   # wait for "Cluster in healthy state"
   kubectl -n woodpecker rollout status statefulset/woodpecker-server
   kubectl -n woodpecker rollout status statefulset/woodpecker-agent
   ```

5. Log in at <https://woodpecker.project1-dev.devops.coop>, open **Repositories → Add repository**, and enable a repo. Woodpecker creates the webhook; the next push carrying a `.woodpecker/*.yaml` file runs.

## How pipelines run

Each step of a workflow is a pod in this namespace, created by the agent (the chart's Role grants it pods, pods/log, PVCs, Services, and Secrets here and nothing elsewhere). The steps of one workflow share a workspace volume — a temporary PVC the agent creates for the run and deletes after it — so every run starts clean. Settings in `values.yaml` that shape those pods:

- `WOODPECKER_BACKEND_K8S_STORAGE_RWX: false`. EBS can't provide ReadWriteMany, and EFS can but is slow for what workspaces hold (checkouts, `node_modules`, restored caches). Under ReadWriteOnce the volume is created in the AZ of a run's first step, and the scheduler keeps every later step in that AZ (Karpenter launches a node there if none has room), but not on the same node: a step on a different node waits tens of seconds for the volume to reattach, and parallel `depends_on` steps on different nodes run one at a time. Prefer few steps with several commands each, and parallelize with separate workflows (each `.woodpecker/*.yaml` gets its own volume). Don't point it at the `efs` StorageClass as it stands: it retains volumes, so every run would leave its workspace on EFS.
- On EKS, the per-run volumes use `gp3-dangerous` (the `eks` marker block), keeping them out of the DLM snapshot policy.
- On Longhorn, the per-run volumes use `longhorn-ephemeral` (the `longhorn` marker block, enabled by hand with `apps/longhorn`): every other Longhorn class retains its volumes, so each run would leave a Released volume behind. This one deletes the volume with its PVC and keeps a single replica.
- On EKS, step pods carry `karpenter.sh/do-not-disrupt` (the `karpenter` marker block), so consolidation never drains a node mid-step. A node being replaced for an upgrade or expiry waits for the step as well, up to the NodePool's `terminationGracePeriod` (2h). A spot reclaim still can interrupt one; the workflow fails and needs a re-run.

Nothing persists between runs unless a pipeline step does it. This repo's assumption is the [S3 cache plugin](https://woodpecker-ci.org/plugins/s3-cache): restore and save steps keyed by branch (`{{branch}}-{{arch}}` by default; the pull request's source branch for PRs). It restores exactly one key with no fallback, so the convention for a cache that should warm pull requests is to read the default branch's key and limit the save step to pushes on that branch with `when`.

The bucket is `devopscoop-project1-dev-woodpecker-cache`, from aws-eks-template's `cluster/woodpecker-cache.tf`; entries not rewritten for 14 days expire. Cache steps reach it as the `woodpecker-cache` ServiceAccount (`serviceaccount.yaml`), which on EKS assumes the matching IRSA role, so no keys go into pipelines:

```yaml
steps:
  - name: restore-cache
    image: quay.io/landre/woodpecker/cache
    settings:
      action: download
      bucket: devopscoop-project1-dev-woodpecker-cache
      region: us-east-2
      path: node_modules
    backend_options:
      kubernetes:
        serviceAccountName: woodpecker-cache
```

Two caveats. The s3-cache plugin documents only `access_key_id`/`secret_access_key` settings; confirm it falls back to the AWS SDK credential chain (the web identity token IRSA injects) before relying on the role, or use a plugin that does, such as `meltwater/drone-cache`. And any pipeline in this namespace can name the ServiceAccount, so a pull request's pipeline can write to the default branch's key: keep Woodpecker's approval requirement on for pull requests from people who shouldn't be able to poison the cache.

Privileged steps — image builds with the [docker-buildx plugin](https://woodpecker-ci.org/plugins/docker-buildx), a Docker-in-Docker service — need two things this app ships without: `privileged: true` on the step, and the repo given the **Security** trust by an admin (repo settings → Project → Trusted), without which Woodpecker refuses the step. Don't list the image in `WOODPECKER_PLUGINS_PRIVILEGED` instead: images there run privileged in every enabled repo, with no trust check (`values.yaml` explains). Two cluster-side gotchas, both hit on a Talos fork:

- If the cluster enforces PodSecurity `baseline` or stricter (Talos does by default; EKS doesn't), privileged step pods are rejected until `namespace.yaml` carries `pod-security.kubernetes.io/enforce: privileged`.
- Set the plugin's `mtu` setting to the pod network's MTU when it is below 1500 (`cat /sys/class/net/eth0/mtu` in any pod; 1450 on VXLAN overlays such as Talos's default flannel). The plugin's own dockerd defaults its bridge to 1500, so larger packets from build steps are silently dropped and downloads (apk, npm, git) hang rather than fail. EKS's VPC CNI runs at 9001, so it is unaffected.

A BuildKit server in the cluster reached with the buildx remote driver is the alternative that keeps the step pods unprivileged.

## Database

`db-cluster.yaml` is the standard per-app CNPG cluster: three instances, synchronous replication, barman backups to S3, and client-certificate auth (`db-client-cert.yaml`) as the only login for the `woodpecker` role — the DSN in `values.yaml` carries no password. Woodpecker applies its own schema migrations at startup. Logs live in the database (`WOODPECKER_LOG_STORE=database`), so its 1Gi data volume (this repo's default) will need growing with pipeline volume, or old logs purged through the API. Connecting a client: `runbooks/connect-cnpg-database.md`; restoring: `runbooks/restore-cnpg-database.md`.

## Monitoring

The server serves Prometheus metrics on `:9001` (`WOODPECKER_METRICS_SERVER_ADDR` in `values.yaml`), scraped by `apps/woodpecker/vm.yaml`, whose VMRule pages when no agent is connected and warns when steps sit pending for 30 minutes. Both ship with this app (`vm.yaml` is in its `kustomization.yaml`), so there is nothing to enable separately. No dashboard is downloaded; `apps/woodpecker/vm.yaml`'s header explains why. The database is covered by the fleet-wide cnpg-instances scrape.

## Networking

`httproute.yaml` puts the server on the public Gateway: GitHub must reach `/hook` to deliver webhooks, and the UI and API ride along behind Woodpecker's own login. If `apps/coraza` is enabled on `eg-public`, watch for WAF 403s on `/hook` — webhook payloads are JSON bodies the ruleset has not been tuned for here. The agents reach the server in-cluster over gRPC (`woodpecker-server:9000`), never through the Gateway.
