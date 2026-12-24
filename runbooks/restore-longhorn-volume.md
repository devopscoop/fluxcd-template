# Restoring a Longhorn volume from backup

Longhorn restores a backup into a *new* volume, never in place. This runbook restores next to the live volume, checks the data, and only then points the app's PVC at the restored volume. Nothing is deleted until step 8.

- **To replace an app's data**, follow every step.
- **To practise, or to copy out a few files**, do steps 1 to 4, then [clean up the restored volume](#discarding-a-restored-volume). The app keeps running.
- **For a CNPG database**, use `runbooks/restore-cnpg-database.md` instead: it recovers to a point in time, and a volume backup doesn't.

**What a restore cannot bring back:**

- Anything written after the backup you pick.
- An encrypted volume whose key you lost. Backups of `longhorn-crypto-global` volumes are encrypted with `CRYPTO_KEY_VALUE` from the `longhorn-crypto` Secret (`apps/longhorn/longhorn-crypto.secrets.yaml`). Restoring to another cluster needs the same key there.
- A volume that was never backed up. This template sets a backup target but ships no backup schedule: you need a Longhorn `RecurringJob` with `task: backup`.

## Prerequisites

- `kubectl` admin access, the `flux` CLI, and `jq`.
- Run every step in the same shell, because later steps use variables and functions from earlier ones.

## 1. Pick the backup

This example restores the `autokuma-data` PVC in the `uptime-kuma` namespace. Change these two for your app:

```shell
NS=uptime-kuma
PVC=autokuma-data
```

List every backup of that PVC, oldest first. Scheduled backups record the PVC's name, so they show up even if the PVC is gone. Manual ones may not, so this also looks for the PVC's current volume:

```shell
VOLUME=$(kubectl -n "$NS" get pvc "$PVC" --ignore-not-found -o jsonpath='{.spec.volumeName}')
kubectl -n longhorn-system get backups.longhorn.io -o json |
  jq -r --arg ns "$NS" --arg pvc "$PVC" --arg volume "$VOLUME" '
    [.items[] | select(.status.state == "Completed")
      | select(.status.volumeName == $volume
          or (.status.labels.KubernetesStatus // "{}" | fromjson
              | .namespace == $ns and .pvcName == $pvc))]
    | sort_by(.status.backupCreatedAt)[]
    | [.metadata.name, .status.backupCreatedAt, .status.volumeName, .status.volumeSize] | @tsv'
```

More than one volume name means the PVC has been replaced before; check that you want the newest. Set the backup you picked:

```shell
BACKUP=backup-0123456789abcdef
```

## 2. Check that it fits

```shell
backup() { kubectl -n longhorn-system get backups.longhorn.io "$BACKUP" -o jsonpath="$1"; }
URL=$(backup '{.status.url}')
SIZE=$(backup '{.status.volumeSize}')
ENCRYPTED=true # false only for a volume from an unencrypted storage class
NEW=restore-$(date -u +%Y%m%d-%H%M%S)
echo "restoring $((SIZE / 1024 ** 3))Gi, encrypted=$ENCRYPTED, into $NEW"

# Space Longhorn can still allocate on each disk, in Gi
kubectl -n longhorn-system get nodes.longhorn.io -o json | jq -r \
  --argjson over "$(kubectl -n longhorn-system get settings.longhorn.io storage-over-provisioning-percentage -o jsonpath='{.value}')" '
  .items[] | .metadata.name as $node | .spec.disks as $disks | .status.diskStatus | to_entries[]
  | [$node, .key, (((.value.storageMaximum - $disks[.key].storageReserved) * $over / 100
      - .value.storageScheduled) / pow(1024; 3) | floor)] | @tsv'
```

Every storage class in `apps/longhorn` is encrypted. Don't rely on the backup's `volume-encrypted` label to tell: older backups of encrypted volumes don't have it.

The volume's full size must fit on as many nodes as it has replicas, however little data it holds. Longhorn also stops using a disk that is nearly full (less than 25% free by default). If it doesn't, add a disk or remove volumes you no longer need. Deleting the live volume to make room is a last resort: it leaves the backup as your only copy.

## 3. Restore into a new volume

```shell
REPLICAS=3

kubectl apply -f - <<YAML
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: $NEW
  namespace: longhorn-system
spec:
  accessMode: $(backup '{.status.labels.longhorn\.io/volume-access-mode}')
  dataEngine: v1
  encrypted: $ENCRYPTED
  fromBackup: "$URL"
  frontend: blockdev
  numberOfReplicas: $REPLICAS
  size: "$SIZE"
  staleReplicaTimeout: 2880
YAML
```

Wait until it prints `restored`. Longhorn downloads the whole backup, so a large volume can take hours:

```shell
until kubectl -n longhorn-system get volumes.longhorn.io "$NEW" -o json |
  jq -e '.status | .restoreInitiated and (.restoreRequired | not) and .state == "detached"' >/dev/null; do
  kubectl -n longhorn-system get engines.longhorn.io -l longhornvolume="$NEW" -o json |
    jq -r '[.items[].status.restoreStatus // {} | .[].progress // 0] | "\(min // 0)%"'
  sleep 10
done; echo restored
```

If the progress stops moving, look for the reason in `kubectl -n longhorn-system describe volumes.longhorn.io "$NEW"`.

## 4. Check the data before touching the app

Mount the restored volume in a temporary pod, in its own namespace:

```shell
# Usage: make_pv NAMESPACE PVC_NAME
make_pv() {
  kubectl create -f - <<YAML
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $NEW
spec:
  accessModes: [$MODE]
  capacity:
    storage: "$SIZE"
  claimRef:
    apiVersion: v1
    kind: PersistentVolumeClaim
    namespace: $1
    name: $2
  persistentVolumeReclaimPolicy: Retain
  storageClassName: $CLASS
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: $NEW
    volumeAttributes:
      encrypted: "$ENCRYPTED"
      numberOfReplicas: "$REPLICAS"
      staleReplicaTimeout: "2880"
    nodeStageSecretRef: &key {name: longhorn-crypto, namespace: longhorn-system}
    nodePublishSecretRef: *key
    nodeExpandSecretRef: *key
YAML
}

CLASS=longhorn-crypto-global # the storage class of the app's PVC
MODE=ReadWriteOnce           # the access mode of the app's PVC

kubectl create namespace longhorn-restore
make_pv longhorn-restore inspect
kubectl create -f - <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: inspect
  namespace: longhorn-restore
spec:
  accessModes: [$MODE]
  storageClassName: $CLASS
  volumeName: $NEW
  resources:
    requests:
      storage: "$SIZE"
---
apiVersion: v1
kind: Pod
metadata:
  name: inspect
  namespace: longhorn-restore
spec:
  containers:
    - name: inspect
      image: busybox:1.37
      command: [sleep, infinity]
      volumeMounts:
        - {name: data, mountPath: /data, readOnly: true}
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: inspect
YAML
kubectl -n longhorn-restore wait --for=condition=Ready pod/inspect --timeout=5m
kubectl -n longhorn-restore exec -it inspect -- sh
```

Look around `/data`: are the newest files as recent as the backup, and is the damage you are recovering from absent? To copy something out, run `kubectl -n longhorn-restore cp inspect:/data/some/file ./file` from another shell.

**If you are only practising or copying files, stop here** and [clean up](#discarding-a-restored-volume). Otherwise remove the temporary pod. The restored volume stays, because its PV is `Retain`:

```shell
kubectl delete namespace longhorn-restore
kubectl delete pv "$NEW"
```

## 5. Stop the app

Suspend Flux so it doesn't undo your changes. An app without a HelmRelease only needs the first command:

```shell
flux suspend kustomization "$NS"
flux -n "$NS" suspend helmrelease "$NS"
```

Note the replica count, scale the workload to zero, and wait until nothing uses the PVC:

```shell
WORKLOAD=deployment/autokuma
COUNT=$(kubectl -n "$NS" get "$WORKLOAD" -o jsonpath='{.spec.replicas}')
kubectl -n "$NS" scale "$WORKLOAD" --replicas=0

while kubectl -n "$NS" get pods -o json | jq -e --arg pvc "$PVC" '
  any(.items[]; any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $pvc))' >/dev/null; do sleep 2; done
```

## 6. Point the PVC at the restored volume

A bound PVC can't change volumes, so replace it with one of the same name. Set the old PV to `Retain` first, or deleting the PVC could delete the old data:

```shell
OLD=$(kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.volumeName}')
kubectl patch pv "$OLD" --type merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
kubectl get pv "$OLD" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}{"\n"}' # must say Retain

# Keep the labels and annotations, so Flux and Helm still recognize the PVC
kubectl -n "$NS" get pvc "$PVC" -o json | jq --arg new "$NEW" '
  del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
      .metadata.finalizers, .metadata.managedFields)
  | .metadata.annotations |= with_entries(select(.key | test("^(pv|volume)\\.") | not))
  | .spec.volumeName = $new' > "$PVC-restored.json"

kubectl -n "$NS" delete pvc "$PVC"
make_pv "$NS" "$PVC"
kubectl create -f "$PVC-restored.json"
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Bound "pvc/$PVC" --timeout=2m
```

## 7. Start the app, then resume Flux

```shell
kubectl -n "$NS" scale "$WORKLOAD" --replicas="$COUNT"
kubectl -n "$NS" rollout status "$WORKLOAD" --timeout=10m
```

Check the app itself, then resume whatever you suspended in step 5. Nothing needs committing: the PVC in git doesn't name a volume.

```shell
flux -n "$NS" resume helmrelease "$NS"
flux resume kustomization "$NS"
```

**To go back to the old volume**, repeat steps 5 to 7 with `NEW=$OLD`. Before step 6, run `kubectl delete pv "$OLD"` so `make_pv` can recreate it; the volume itself is kept.

## 8. Afterwards

- Check that the new volume is in your backup schedule. A volume with no recurring job of its own joins the `default` group:

  ```shell
  kubectl -n longhorn-system get volumes.longhorn.io "$NEW" -o json | jq '.metadata.labels'
  ```

- The old volume still takes up space. Once you're sure you don't need it, delete it. **This can't be undone:**

  ```shell
  kubectl delete pv "$OLD"
  kubectl -n longhorn-system delete volumes.longhorn.io "$OLD"
  ```

- The old volume's backups stay on the backup target, under the old volume name, and are no longer pruned. Delete them once the new volume has enough backups of its own:

  ```shell
  kubectl -n longhorn-system get backupvolumes.longhorn.io -o json |
    jq -r --arg v "$OLD" '.items[] | select(.spec.volumeName == $v) | .metadata.name'
  kubectl -n longhorn-system delete backupvolumes.longhorn.io NAME_FROM_ABOVE
  ```

## Rebuilding the cluster

Secure these **before** you need them, somewhere that depends on neither the cluster nor one laptop (a password manager plus an offline copy):

| What | Where it normally lives | If it's lost |
| --- | --- | --- |
| SOPS age private key | `~/.config/sops/age/keys.txt`, and the `flux-system/sops-age` Secret | Nothing encrypted in this repo can be read |
| Passphrase for `keys.txt` | With whoever created it | That copy of the key is useless |
| `CRYPTO_KEY_VALUE` | `apps/longhorn/longhorn-crypto.secrets.yaml` | Encrypted backups can't be read by anyone |
| Bucket credentials | `apps/longhorn/longhorn-backup.secrets.yaml` | Create new ones with the storage provider |
| Storage provider login and MFA recovery codes | Outside this repo | You may lose the backups themselves |
| An up-to-date clone of this repo | Your git host | You have to rewrite the manifests |

Prove that a saved age key works. This doesn't print the secret:

```shell
SOPS_AGE_KEY_FILE=/path/to/saved-key sops -d apps/longhorn/longhorn-crypto.secrets.yaml >/dev/null && echo "key works"
```

Then, when you rebuild:

1. **Use the existing age key.** The README's setup steps create a new one, which can't decrypt the secrets already in the repo.
2. **Keep the existing `longhorn-crypto` Secret.** Restored volumes don't open with a new `CRYPTO_KEY_VALUE`.
3. **Hold back every app that has a volume to restore**: remove its file from `resources` in `flux/flux-system/kustomization.yaml` before the first deploy. Otherwise the app starts on a new, empty volume.
4. Deploy, then wait for Longhorn to find the backups on the backup target. It checks every 5 minutes by default:

   ```shell
   kubectl -n longhorn-system get backupvolumes.longhorn.io
   ```

5. For each volume, do steps 1 to 4, including deleting the temporary namespace and PV. Then reserve the restored volume for the app's PVC. The PVC doesn't need to exist yet, but its storage class and access mode must match `CLASS` and `MODE`, and it can't ask for more space than the volume has:

   ```shell
   make_pv "$NS" "$PVC"
   ```

6. Put the app back in `resources`. Its PVC binds to the reserved volume. Check that before trusting the app:

   ```shell
   kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.volumeName}{"\n"}' # must print the restore- volume
   ```

## Discarding a restored volume

For a practice run, or if you picked the wrong backup. Check that `$NEW` is the restored volume, not the live one:

```shell
echo "$NEW" # must start with restore-
kubectl delete namespace longhorn-restore
kubectl delete pv "$NEW"
kubectl -n longhorn-system delete volumes.longhorn.io "$NEW"
```
