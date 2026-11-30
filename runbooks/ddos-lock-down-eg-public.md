# DDoS: lock down eg-public

For clusters running the `eg-cloudflare` Gateway (`apps/eg-cloudflare`). Use this when a flood is hitting `eg-public` directly, going around Cloudflare. Hosts served through Cloudflare stay up on `eg-cloudflare`, which has its own Envoy pods and load balancer; `eg-public` is closed to the internet until the attack ends.

On EKS the lock is the load balancer's security group, so the flood is dropped before it reaches the cluster. On other platforms kube-proxy enforces it on the nodes, which still receive the packets.

## 1. Check what will go offline

Locking `eg-public` cuts off every host whose record is DNS only and points at it. List what is attached:

```shell
kubectl get httproute,tcproute -A -o json | jq -r '
  .items[] | select(any(.spec.parentRefs[]; .name == "eg-public")) |
  "\(.metadata.namespace)/\(.metadata.name)\t\(.spec.hostnames // [] | join(","))\t\([.spec.parentRefs[].name] | join("+"))"'
```

- Routes on `eg-public+eg-cloudflare`: stay up, provided their record is **Proxied** and points at `eg-cloudflare`. Check each one in Cloudflare now. Any that is DNS only (left over from a Cloudflare failover) must be switched back first.
- Routes on `eg-public` alone: go offline for everyone outside the allowed ranges. Accept that, or attach the important ones to `eg-cloudflare` and proxy them first (`apps/eg-cloudflare/README.md`, steps 4 and 5).

## 2. Lock it

Limit `eg-public`'s load balancer to the addresses that still need direct access, such as the VPN's egress. In `apps/eg-custom-resources/envoyproxy-public.yaml`, add to `spec.provider.kubernetes.envoyService`:

```yaml
        loadBalancerSourceRanges:
          - 198.51.100.7/32   # VPN egress
```

Commit, push, and reconcile:

```shell
flux-operator -n flux-system reconcile resource GitRepository/flux-system
flux-operator -n flux-system reconcile resource Kustomization/eg-custom-resources
```

If git or Flux is part of what's down, patch it directly and suspend the Kustomization so Flux doesn't undo it. Commit the same change as soon as you can, then resume.

```shell
flux-operator -n flux-system suspend resource Kustomization/eg-custom-resources
kubectl -n envoy-gateway-system patch envoyproxy eg-public --type merge \
  -p '{"spec":{"provider":{"kubernetes":{"envoyService":{"loadBalancerSourceRanges":["198.51.100.7/32"]}}}}}'
```

To allow nobody at all, use a range nothing can come from, such as `192.0.2.1/32`. An empty list means "allow everyone".

## 3. Verify

From outside the allowed ranges, `eg-public` no longer answers, and proxied hosts still do:

```shell
PUBLIC=$(kubectl -n envoy-gateway-system get gateway eg-public -o jsonpath='{.status.addresses[0].value}')
curl -m 5 -sk "https://$PUBLIC" ; echo "exit $?"                                    # 28 = timed out
curl -sI https://app.project1-dev.devops.coop | grep -i -E '^(HTTP|cf-ray)'   # still served, through Cloudflare
```

`eg-public`'s Envoy pods stay healthy throughout: health checks come from the load balancer, not from the internet. Watch the `eg-cloudflare` fleet on the Envoy dashboards, since it now carries all the traffic, and use Cloudflare's own tools (Under Attack mode, rate limiting rules) against whatever part of the attack comes through Cloudflare.

## 4. Unlock

When the attack has stopped, remove `loadBalancerSourceRanges` again (revert the commit; if you suspended the Kustomization, `flux-operator -n flux-system resume resource Kustomization/eg-custom-resources`) and verify a DNS only host on `eg-public` answers from the internet.

The attackers know `eg-public`'s address and may come back. If they do, consider leaving it locked to the VPN and serving every public host through Cloudflare.
