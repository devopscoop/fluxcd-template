# karpenter

[Karpenter](https://karpenter.sh/) provisions and consolidates EC2 nodes in
response to pending pods. Three apps make up the deployment, reconciled in
this order via `dependsOn`:

1. `apps/karpenter-crd` — the CRDs, from the separate karpenter-crd chart so
   they can actually be upgraded (Helm never touches a chart's `crds/`
   directory on upgrade). Keep its version in lockstep with the main chart.
2. `apps/karpenter` — the controller, installed into kube-system with
   `crds: Skip`.
3. `apps/karpenter-custom-resources` — the default NodePool and EC2NodeClass.

The AWS side (controller IRSA role, `karpenter-node` role, interruption
queue, `karpenter.sh/discovery` tags) lives in aws-eks-template
(`cluster/karpenter.tf`); its outputs name the values to paste here.

## Disruption policy

Karpenter is meant to move things: it consolidates underused nodes and
replaces drifted ones, which is how AMI and Kubernetes upgrades reach its
nodes. The default NodePool (`apps/karpenter-custom-resources/nodepool.yaml`)
sets three things to keep that from hurting, and its comments have the
reasoning:

- **`consolidateAfter: 15m`** — a node is only repacked after 15 minutes
  without a pod arriving or leaving, so short dips in load don't restart
  long-running pods. Upgrades are not delayed by it.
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

## TODO

- Look into encrypted root volumes for Karpenter-launched nodes. They
  currently get the AMI's default volume settings, while the blue node
  group's launch template (aws-eks-template `cluster/main.tf`) encrypts the
  root volume with the customer-managed KMS key (`alias/eks/project1-dev/ebs`).
  Parity needs `blockDeviceMappings` with `kmsKeyID` in the EC2NodeClass
  (apps/karpenter-custom-resources) plus key-policy grants in aws-eks-template
  so instances launched by Karpenter (no ASG service-linked role involved) can
  use the key.
