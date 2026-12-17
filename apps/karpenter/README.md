# karpenter

[Karpenter](https://karpenter.sh/) provisions and consolidates EC2 nodes in
response to pending pods. Three apps make up the deployment, reconciled in
this order via `dependsOn`:

1. `apps/karpenter-crd` — the CRDs, from the separate karpenter-crd chart so
   they can actually be upgraded (Helm never touches a chart's `crds/`
   directory on upgrade). Keep its version in lockstep with the main chart.
2. `apps/karpenter` — the controller, installed into kube-system with
   `crds: Skip`.
3. `apps/karpenter-custom-resources` — the default NodePool and EC2NodeClass,
   plus the tainted arm64 NodePool (see "arm64 nodes" below).

The AWS side (controller IRSA role, `karpenter-node` role, interruption
queue, `karpenter.sh/discovery` tags) lives in aws-eks-template
(`cluster/karpenter.tf`); its outputs name the values to paste here.

## Disruption policy

Karpenter is meant to move things: it consolidates underused nodes and
replaces drifted ones, which is how AMI and Kubernetes upgrades reach its
nodes. The default NodePool (`apps/karpenter-custom-resources/nodepool.yaml`)
sets two things to keep that from hurting, and its comments have the
reasoning:

- **`karpenter.sh/do-not-disrupt` is for pods that run to completion** —
  Jobs, CronJobs, CI steps (Woodpecker's step pods carry it). Keep it off
  long-running pods: there it blocks consolidation of the whole node for
  good and holds up upgrades. Make a long-running pod safe to move instead
  (replicas with a PodDisruptionBudget, or a writer that buffers through the
  restart, as `apps/otel-collector` does for VictoriaLogs).
- **`terminationGracePeriod: 2h`** — the longest a node being replaced
  waits for its pods, annotated or protected by a PodDisruptionBudget, before
  they are deleted regardless. Raise it if a cluster runs Jobs longer than
  that.

## arm64 nodes

The default NodePool launches amd64 nodes only. Nothing checks that a pod's
images have an arm64 build before it is scheduled, so letting that pool
launch arm64 nodes would put amd64-only images on them, where they crash
with `exec format error` or fail to pull.

`apps/karpenter-custom-resources/nodepool-arm64.yaml` is a second pool for
arm64 (Graviton) nodes that only takes pods that opt in. Its nodes carry the
taint `kubernetes.io/arch=arm64:NoSchedule`, and a pod opts in by tolerating
it.

The template's own workloads opt in wherever every image they run is
multi-arch. Each gets the toleration from a `karpenter` marker block, in its
`values.yaml` or its manifest, so on EKS most of the template can run on
arm64 nodes.

These are left on amd64, and the list is the place to look before adding a
toleration to one of them:

| Workload | Why it has no toleration |
| --- | --- |
| `apps/harbor` | The goharbor images are amd64 only. |
| `apps/radicle` | The seed-node image is amd64 only. |
| Woodpecker agent (`apps/woodpecker`) | The Kubernetes backend pins every step pod to the agent's own architecture, so an arm64 agent would send every pipeline to arm64, whatever its step images support. The server is opted in. |
| falcon-kac and the image analyzer (`apps/falcon-platform`) | Their images sit in CrowdStrike's private registry and weren't checked. The sensor DaemonSet is opted in, as every arm64 node needs it. |
| Flux controllers | Multi-arch, but their Deployments are patched in `flux/flux-system/flux-instance.yaml`, which this doesn't touch. |
| CNPG databases, Karpenter itself | Pinned to the managed node group, which Karpenter's taints don't reach. |
| `apps/longhorn`, `apps/rook-ceph*`, `apps/metallb` | Not part of an EKS deploy. Their node components would all need the toleration before a pod with one of their volumes could run on an arm64 node. |
| Pods an app creates at run time (Woodpecker steps, Helm test pods, the VictoriaMetrics chart's hook Jobs) | Short-lived, and for CI steps the images are the pipeline author's. |

### Opting a workload in

Give the pod a toleration for the taint, after checking that every image it
runs has an arm64 build (init containers, sidecars and image volumes
included):

```yaml
tolerations:
  - key: kubernetes.io/arch
    operator: Equal
    value: arm64
    effect: NoSchedule
```

```shell
docker buildx imagetools inspect <image>   # lists linux/arm64 when it has one
```

A pod with the toleration and nothing else can run on either pool. Karpenter
launches from the arm64 pool first, because it has the higher `weight`, and
falls back to the default pool when the arm64 pool can't be used. The
scheduler still places the pod on an existing node of either architecture
when one has room. To keep a pod on arm64 only, add a
`kubernetes.io/arch: arm64` nodeSelector as well.

### Before a cluster relies on the pool

- **Every DaemonSet has to tolerate the taint**, or the arm64 nodes come up
  without it. The EKS add-ons, node-exporter and `apps/registry-mirrors`
  already tolerate every `NoSchedule` taint. Check any DaemonSet a cluster
  adds on top of this template.
- **A pod that tolerates every taint counts as opted in.** A toleration
  with `operator: Exists` and no key matches this taint too. A DaemonSet
  written that way runs on the arm64 nodes once they exist, and any other
  pod written that way makes Karpenter launch one, so their images need
  arm64 builds as well.
- **A second pool can cost more than it saves.** Only opted-in pods can fill
  an arm64 node, and every node carries the DaemonSets' requests. If the
  opted-in pods don't fill a node between them, the cluster ends up with
  more nodes, not cheaper ones.
- **arm64 is not always the cheaper or steadier choice.** Compare spot
  prices, placement scores and interruption rates for the region first
  (`aws ec2 describe-spot-price-history`, `aws ec2
  get-spot-placement-scores`). The pool's `weight` is a fixed preference,
  not a price comparison.
- **The two pools' `limits` add up.** Each pool has its own cap.

## TODO

- Look into encrypted root volumes for Karpenter-launched nodes. They
  currently get the AMI's default volume settings, while the blue node
  group's launch template (aws-eks-template `cluster/main.tf`) encrypts the
  root volume with the customer-managed KMS key (`alias/eks/project1-dev/ebs`).
  Parity needs `blockDeviceMappings` with `kmsKeyID` in the EC2NodeClass
  (apps/karpenter-custom-resources) plus key-policy grants in aws-eks-template
  so instances launched by Karpenter (no ASG service-linked role involved) can
  use the key.
