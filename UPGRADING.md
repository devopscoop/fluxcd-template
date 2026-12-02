# Upgrading

How to bring a cluster repo that was created from this template up to a newer version of it.

## Versions

Releases are git tags named `vMAJOR.MINOR.PATCH`.

- A new **major** version has a breaking change: deploying it without the steps in this file would break something a running cluster depends on.
- Minor and patch versions are safe to merge and deploy as they are.

`variables.sh` records the major version a cluster is on, as `template_major_version`. `deploy.sh` stops when that number differs from the one the code expects. A `variables.sh` from before v2 has no `template_major_version`, and counts as v1.

`deploy.sh` is the only thing that checks. Flux applies whatever is pushed, so always run `./deploy.sh` after merging a template update and before pushing it.

## How to upgrade

Upgrade one major version at a time. Do not skip one, even when you are several behind: each section below assumes the one before it is finished.

1. Find your current version: `template_major_version` in `variables.sh`, or v1 if it isn't there.
1. Merge the newest tag of your current major version, and run `./deploy.sh`.

   ```shell
   git fetch upstream --tags
   git merge v1.4.2   # the newest v1 tag
   ./deploy.sh
   ```

   With `git subtree`, pull the tag instead: `git subtree pull --prefix <dir> upstream v1.4.2`.

1. Merge the first tag of the next major version (`v2.0.0`), and follow that version's section below.
1. Repeat until you are on the newest major version, then merge its newest tag.

On EKS, [aws-eks-template](https://github.com/devopscoop/aws-eks-template) is versioned the same way and has its own `UPGRADING.md`. Where a step needs the other repo, the section says which version.

## v2

**Breaking change, EKS only:** the IAM role names in the `eks.amazonaws.com/role-arn` annotations and in the Karpenter EC2NodeClass now start with the cluster name (`project1-dev-cert-manager` instead of `cert-manager`), to match aws-eks-template v2.

On k0s and Talos nothing changes: set `template_major_version=2` in `variables.sh` and carry on.

On EKS this is the middle of the aws-eks-template v2 upgrade. Start there, in that repo's `UPGRADING.md`, and come here when it tells you to.

1. Check that aws-eks-template v2 is applied with `keep_unprefixed_iam_roles = true`, so the prefixed roles exist next to the old ones. If it isn't, stop: the roles this version points at do not exist yet.
1. Merge `v2.0.0`.
1. Set `export template_major_version=2` in `variables.sh`.
1. Run `./deploy.sh`, which rewrites the `project1-dev` placeholder in the new role names to your cluster name, then push.
1. Check the role ARNs you had already uncommented or edited by hand: `git grep -n ':role/'` should show your cluster name in every one that is in use.
1. Restart the workloads that use the roles, once Flux has reconciled. A changed annotation does not restart pods.
1. Wait for Karpenter to replace its nodes. The EC2NodeClass role change drifts them, and Karpenter replaces them within its disruption budgets.
1. Go back to aws-eks-template's `UPGRADING.md` to remove the old roles.
