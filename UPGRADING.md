# Upgrading

How to bring a cluster repo that was created from this template up to a newer version of it.

## Two kinds of update

- **No breaking change:** merge the template into your repo and run `./deploy.sh`. Nothing else to do.
- **Breaking change:** deploying it as it is would break something a running cluster depends on. Follow the steps for it in this file, then carry on.

Breaking changes are numbered, and the commit that brings one in is tagged with its number: `v2`, `v3` and so on. `v1` is the template before the first one. This file has a section for each.

The `template-major-version` file records which breaking change your cluster is up to. `deploy.sh` stops when that number differs from the one the code expects. The template does not contain that file, so merging the template never changes it. A cluster from before v2 has no such file, and counts as v1.

`deploy.sh` is the only thing that checks. Flux applies whatever is pushed, so always run `./deploy.sh` after merging a template update and before pushing it.

## How to upgrade

1. Find the number your cluster is on: the contents of `template-major-version`, or 1 if the file isn't there.
1. Find the newest breaking change:

   ```shell
   git fetch upstream --tags
   git tag --list 'v[0-9]*' --sort=-v:refname | head -n 1
   ```

1. If the two match, merge `upstream/main` and run `./deploy.sh`. You are done.

   With `git subtree`: `git subtree pull --prefix <dir> upstream main`.

1. If they don't, merge the tag after yours (`v2` when you are on 1) and follow its section below. Then go back to step 1.

   With `git subtree`: `git subtree pull --prefix <dir> upstream v2`.

Take the breaking changes one at a time, in order, even when you are several behind: each section assumes the one before it is finished.

If you merged `upstream/main` too early, `./deploy.sh` stops with a message that names this file, before it pushes or changes anything. Undo the merge (`git reset --hard ORIG_HEAD`, if you have not pushed it) and start from step 1.

On EKS, [aws-eks-template](https://github.com/devopscoop/aws-eks-template) numbers its breaking changes the same way and has its own `UPGRADING.md`. Where a step needs the other repo, the section says which tag.

## v2

**Breaking change, EKS only:** the IAM role names in the `eks.amazonaws.com/role-arn` annotations and in the Karpenter EC2NodeClass now start with the cluster name (`project1-dev-cert-manager` instead of `cert-manager`), to match aws-eks-template v2.

On k0s and Talos nothing changes: put `2` in `template-major-version` (`echo 2 > template-major-version`), commit it, and carry on.

On EKS this is the middle of the aws-eks-template `v2` steps. Start there, in that repo's `UPGRADING.md`, and come here when it tells you to.

1. Check that aws-eks-template `v2` is applied with `keep_unprefixed_iam_roles = true`, so the prefixed roles exist next to the old ones. If it isn't, stop: the roles this version points at do not exist yet.
1. Put `2` in `template-major-version` (`echo 2 > template-major-version`) and commit it.
1. Run `./deploy.sh`, which rewrites the `project1-dev` placeholder in the new role names to your cluster name, then push.
1. Check the role ARNs you had already uncommented or edited by hand: `git grep -n ':role/'` should show your cluster name in every one that is in use.
1. Restart the workloads that use the roles, once Flux has reconciled. A changed annotation does not restart pods.
1. Wait for Karpenter to replace its nodes. The EC2NodeClass role change drifts them, and Karpenter replaces them within its disruption budgets.
1. Go back to aws-eks-template's `UPGRADING.md` to remove the old roles.
