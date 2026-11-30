# DDoS: switch to Cloudflare

For clusters running the standby `eg-cloudflare` Gateway (`apps/eg-cloudflare`). Use this when a flood is hitting `eg-public` and its hosts are slow or down. It puts Cloudflare in front of the hosts that were prepared for it, then closes `eg-public` to the internet.

Signs that it is a flood and not a broken deploy: request rate on the `eg-public` fleet far above normal on the Envoy dashboards, many client addresses, `EnvoyRateLimiting` or `EnvoyDownstreamSlowRequests` firing, coraza blocks climbing, Envoy pods at their CPU limit while the apps behind them are idle or drowning.

## 1. Switch the records to Cloudflare

In the Cloudflare dashboard, for each host attached to both Gateways, edit the DNS record:

- **Proxy status**: Proxied
- **Target**: the `eg-cloudflare` address

The address is wherever it was stored when the Gateway was set up, or:

```shell
kubectl -n envoy-gateway-system get gateway eg-cloudflare -o jsonpath='{.status.addresses[0].value}{"\n"}'
```

Don't paste it into the incident channel or ticket.

To see which hosts are ready to switch, and which are on `eg-public` alone:

```shell
kubectl get httproute,tcproute -A -o json | jq -r '
  .items[] | select(any(.spec.parentRefs[]; .name == "eg-public")) |
  "\(.metadata.namespace)/\(.metadata.name)\t\(.spec.hostnames // [] | join(","))\t\([.spec.parentRefs[].name] | join("+"))"'
```

Then turn on what Cloudflare offers against the attack: the rules prepared in advance, and **Under Attack mode** if it is still getting through.

## 2. Verify the switched hosts

```shell
HOST=app.project1-dev.devops.coop
dig +short "$HOST"                                        # Cloudflare addresses, not the eg-public one
curl -sI "https://$HOST/" | grep -i -E '^(HTTP|cf-ray)'   # the app's status, with a cf-ray header
```

Users move over as their resolvers' caches expire, which takes up to the TTL the DNS only record had.

If a switched host returns a Cloudflare error:

| Status | Meaning | Check |
| -- | -- | -- |
| 525, 526 | The TLS handshake with the Gateway failed, or Cloudflare has no edge certificate for the hostname | `kubectl -n envoy-gateway-system get certificate`; the zone's edge certificates |
| 522 | Cloudflare can't connect | Cloudflare's address list in `apps/eg-cloudflare/envoyproxy.yaml` against the published one |
| 404 from Envoy | The host's route isn't attached to `eg-cloudflare` | The route's `parentRefs` |

Does the canary (`cloudflare-canary.project1-dev.devops.coop`) still answer? If it does, the path works and the problem is specific to the host.

## 3. Close eg-public

The attackers know `eg-public`'s address and switching DNS doesn't move them. Once the switched hosts answer through Cloudflare, close it.

This takes every host that is still DNS only on `eg-public` offline for everyone outside the allowed ranges: the routes listed as `eg-public` alone in step 1, and any user whose resolver still has the old record. If the flood is already taking those hosts down, nothing is lost by closing now. Otherwise wait out the TTL first.

Limit the load balancer to the addresses that still need direct access, such as the VPN's egress. In `apps/eg-custom-resources/envoyproxy-public.yaml`, add to `spec.provider.kubernetes.envoyService`:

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

On EKS this changes the load balancer's security group, so the flood is dropped before it reaches the cluster. On other platforms kube-proxy enforces it on the nodes, which still receive the packets.

Verify from outside the allowed ranges:

```shell
PUBLIC=$(kubectl -n envoy-gateway-system get gateway eg-public -o jsonpath='{.status.addresses[0].value}')
curl -m 5 -sk "https://$PUBLIC" ; echo "exit $?"   # 28 = timed out
```

`eg-public`'s Envoy pods stay healthy throughout: health checks come from the load balancer, not from the internet. Watch the `eg-cloudflare` fleet on the Envoy dashboards, since it now carries all the traffic.

## 4. Go back

When the attack has been over for a while:

1. Open `eg-public`: remove `loadBalancerSourceRanges` again (revert the commit; if you suspended the Kustomization, `flux-operator -n flux-system resume resource Kustomization/eg-custom-resources`). Check that it answers from the internet.
2. Switch each record back: **DNS only**, target the `eg-public` address.
3. Turn Under Attack mode off.

Open `eg-public` before switching the records, or users land on a closed door.

If the attackers come back each time, consider staying on Cloudflare.
