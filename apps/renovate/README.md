# renovate

[Renovate](https://docs.renovatebot.com/) keeps dependencies current. It finds the dependency files in a repo, looks up newer versions in their registries, and lists every available update on a Dependency Dashboard issue in that repo. This app runs it from the [official chart](https://github.com/renovatebot/helm-charts) as a CronJob. Every hour on weekdays, at 33 minutes past in UTC, a Job starts one pod, which works through each repo and exits. Nothing runs between runs.

All of Renovate's config lives in the global config in `values.yaml`. Renovate ignores any `renovate.json` (or other config file) in a repo and never opens a "Configure Renovate" onboarding PR, so every repo the GitHub App is installed on runs on the same config. To change what Renovate does in one repo, add a `packageRules` entry with `matchRepositories` to the global config.

Stable minor and patch updates merge on their own. Once a release is 3 days old, Renovate puts every such update in a repo into one "all non-major dependencies" PR and merges it when its checks pass. Nobody ticks or approves anything. Versions below 1.0 (`0.x` and `v0.x`) are left out, because semver lets any 0.x bump break things.

Everything else waits on the repo's Dependency Dashboard: major updates, 0.x updates, and updates whose registry gives no release date. Renovate opens a PR for one only after someone ticks its box, and assigns it to the code owners of the files it changes, from the repo's `CODEOWNERS` file.

An automerge PR has no assignees until its checks fail. Renovate then assigns the code owners, so a stuck group PR shows up in their GitHub notifications. The dashboard also lists every open Renovate PR. One that has been open more than a day or two is stuck: failing checks, a conflict, or branch protection. The config extends Renovate's [`config:best-practices`](https://docs.renovatebot.com/presets-config/#configbest-practices) preset, so beyond the usual version updates the dashboard also offers:

- PRs that pin devDependencies to exact versions, for example `^1.2.3` to `1.2.3`.
- One PR every Monday before 04:00 UTC that refreshes every lock file in the repo.

It also warns on the dashboard about packages that look abandoned.

Release age and digest pinning are left to `config:best-practices`. It holds back an npm update until its release is 3 days old, so a malicious or pulled release is likely caught first, and offers to pin container images and GitHub Actions to digests, so a moved tag can't change what runs.

Terraform `required_version` and `.opentofu-version` files are looked up against [OpenTofu](https://opentofu.org/)'s releases and bumped together, since this stack runs OpenTofu. Images in private ECR registries are skipped: Renovate has no AWS credentials to read them.

Security fixes skip both the wait and the dashboard: Renovate opens them on its own as soon as it finds them, from GitHub's vulnerability alerts and from [osv.dev](https://osv.dev/)'s database.

Renovate's pods can reach DNS and the internet, but no private address: not the rest of the cluster, the nodes, or the cloud metadata endpoint. See [Network access](#network-access).

This app is optional and not in `deploy.sh`'s app lists.

## Setup

1. Create a GitHub App in the organization's settings under Developer settings → GitHub Apps. Turn off the webhook. Give it these repository permissions, from [Renovate's GitHub docs](https://docs.renovatebot.com/modules/platform/github/#running-as-a-github-app):

   | Permission        | Access         |
   | ----------------- | -------------- |
   | Checks            | Read and write |
   | Commit statuses   | Read and write |
   | Contents          | Read and write |
   | Issues            | Read and write |
   | Pull requests     | Read and write |
   | Workflows         | Read and write |
   | Administration    | Read           |
   | Dependabot alerts | Read           |
   | Metadata          | Read           |

   Add the organization permission Members: Read.

2. Generate a private key on the app's General page. Install the app on the repos Renovate should manage. Renovate discovers repos through the installation, so the installation's repo list is the only list to maintain.

3. Set the App ID and installation ID in the `github-app-token` init container's `env` in `values.yaml`. Neither is secret. Put the full PEM private key in `github-app.secrets.yaml.decrypted` and encrypt it with `./encrypt_secrets.sh`.

4. Register the app the same way `deploy_new_app.sh --deploy` would:

   ```shell
   yq -i '.resources = (.resources + ["renovate.yaml"] | unique)' flux/flux-system/kustomization.yaml
   ```

To start a run without waiting for the schedule, for example right after ticking a box on a dashboard:

```shell
kubectl -n renovate create job --from=cronjob/renovate "renovate-manual-$(date +%s)"
```

The first run creates the dashboard issue in each repo. To let Renovate open PRs on its own in a repo, add a `packageRules` entry with `"matchRepositories": ["<owner>/<repo>"]` and `"dependencyDashboardApproval": false` to the global config.

A `renovate.json` left over from before the config moved here does nothing, and can be deleted. So can an open "Configure Renovate" PR.

## Authentication

Renovate signs in with a GitHub App installation token, which expires after one hour and which Renovate cannot mint from the app's private key. The `github-app-token` init container mints a fresh token for every run and passes it to Renovate through an in-memory volume. The private key is mounted only into the init container. The Renovate container runs package-manager commands from the repos it updates, so it never sees the key.

Because the token expires after an hour, `activeDeadlineSeconds` stops a run after 55 minutes.

## Network access

`networkpolicy.yaml` limits what pods in the `renovate` namespace can reach; the chart has no NetworkPolicy setting of its own. Renovate runs package-manager commands on the repos it updates, and some of those run code from the dependencies themselves, for example building a Python sdist to read its metadata, or running Gradle. That code runs as Renovate, so it can read the installation token. Nothing can prevent that, which is why the private key stays in the init container. The policy keeps that code from reaching anything else:

- **Egress:** DNS through the cluster's CoreDNS, and any port on any internet address, but no private (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, and `fc00::/7`), shared (`100.64.0.0/10`), or link-local (`169.254.0.0/16` and `fe80::/10`) address. That rules out other pods and Services, the nodes, the Kubernetes API, internal load balancers, and the cloud metadata endpoint, which on EKS hands out the node's IAM credentials.
- **Ingress:** none. Renovate listens on nothing.

On an IPv6 EKS cluster, the private ranges above don't cover the cluster itself. AWS gives each VPC an IPv6 CIDR from its public address space, and pods, nodes, and the Kubernetes API's network interfaces all get addresses from it, so the policy treats them as internet addresses. Add the VPC's IPv6 CIDR to the `::/0` rule's `except` list in `networkpolicy.yaml`. The metadata endpoint (`fd00:ec2::254`) and Service IPs are unique local addresses, which the policy already blocks. To find the CIDR:

```shell
aws ec2 describe-vpcs --vpc-ids <vpc-id> --query 'Vpcs[].Ipv6CidrBlockAssociationSet[].Ipv6CidrBlock'
```

A NetworkPolicy does nothing unless the cluster's CNI enforces it. kube-router (k0s's default), Calico, and Cilium do. Flannel (Talos's default) doesn't. EKS's VPC CNI does only when the `vpc-cni` add-on's `enableNetworkPolicy` setting is on. To check, run a pod from the Renovate image in the namespace, from the repo's root:

```shell
kubectl -n renovate run netpol-check --rm -i --restart=Never \
  --image="$(yq '.cronjob.initContainers[0].image' apps/renovate/values.yaml)" \
  --command -- node -e '
for (const url of ["http://169.254.169.254/", "https://kubernetes.default.svc/", "https://api.github.com/"]) {
  fetch(url, { signal: AbortSignal.timeout(5000) }).then(
    (res) => console.log(url, "answered", res.status),
    (err) => console.log(url, err.name === "TimeoutError" ? "timed out" : (err.cause?.code ?? err.message)),
  );
}'
```

GitHub should answer with a status. The metadata endpoint and the Kubernetes API should time out or print a refusal such as `ECONNREFUSED` or `EHOSTUNREACH`, depending on the CNI. A status or a certificate error (such as `SELF_SIGNED_CERT_IN_CHAIN`) from either means the policy isn't enforced. Bare-metal clusters have no metadata endpoint, so there only the Kubernetes API result tells you anything.

If Renovate needs a registry or Git host on a private address, such as one behind an internal load balancer, add an egress rule for that address to `networkpolicy.yaml`. The same goes for NodeLocal DNSCache, if a cluster adds it: allow its link-local address on port 53.

## Monitoring

Renovate has no metrics endpoint, so this app adds no scrape. A failed run fires `KubeJobFailed`, a warning from the bundled `kubernetes-apps` rules in `apps/victoria-metrics`, which pages. The alert keeps firing until the failed Job is deleted:

```shell
kubectl -n renovate delete job <job-name>
```

The run's logs are in the cluster's log store under the `renovate` namespace.

## Upgrading

Bump the chart tag in `ocirepo.yaml`. Then set the init container's image in `values.yaml` to the new chart's `appVersion`, so both containers run the same Renovate release.
