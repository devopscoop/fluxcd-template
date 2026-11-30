# eg-cloudflare: a Gateway only Cloudflare can reach

An opt-in third Gateway that serves the same hostnames and backends as `eg-public`, on its own Envoy fleet and its own load balancer, and accepts connections only from Cloudflare. It is the origin for hosts whose DNS record is **Proxied** in Cloudflare. `eg-public` keeps serving the same hosts directly, so there are two ways in and switching between them is one edit to a DNS record:

| | Normal | Cloudflare can't reach the origin | DDoS |
| -- | -- | -- | -- |
| Hosts on both Gateways | Proxied → `eg-cloudflare` | DNS only → `eg-public` | Proxied → `eg-cloudflare` |
| `eg-public` | open | open | locked down |

One hostname can't use both paths at once. A Cloudflare record is either Proxied or DNS only, and every record for a name shares that setting.

The reasoning behind this design, and the alternatives, is in `arguments/cloudflare_origin_gateway.argdown`.

## What keeps everyone else out

Proxying a hostname doesn't protect an origin that attackers can reach directly. Two things keep this one reachable only through Cloudflare:

1. **The address is not published.** A Proxied record doesn't reveal its target, and the Gateway carries the label `external-dns: ignore`, which `apps/external-dns/values.yaml` filters on, so external-dns never writes a record for it. Never point a DNS only record at this load balancer, and keep the address out of tickets, chat and public repos.
2. **Only Cloudflare's addresses can connect.** `envoyproxy.yaml` sets `loadBalancerSourceRanges` to Cloudflare's published ranges. On EKS these become the load balancer's security group rules, so a flood from anywhere else is dropped before it reaches the cluster.

What this does not stop: every Cloudflare customer shares those addresses. Someone who learns this load balancer's address can point a proxied record in their own Cloudflare zone at it and reach the Gateway through Cloudflare, skipping the WAF and rate-limiting rules of your zone. They still meet everything on the Gateway itself: the coraza WAF, the per-client rate limit, and the apps' own authentication, which is one reason to keep coraza attached here. Closing the gap takes Authenticated Origin Pulls with your own client certificate, which Cloudflare can't renew for you; this template leaves it out to avoid a certificate that has to be rotated by hand. If the address leaks and it matters, rename the Gateway to get a new load balancer and repoint the records.

The Gateway otherwise copies `eg-public`: the coraza WAF, the idle timeout, the per-client rate limit, and client IP detection from Cloudflare's `X-Forwarded-For`, so logs, the WAF and the rate limit see the real client.

## Enabling

Requires `eg-custom-resources` and `cert-manager-custom-resources` (with a DNS-01 solver, as for the other Gateways).

1. Deploy the app and attach the WAF to it. On EKS, also open the `eks` blocks in the new files (`deploy.sh` does this on its next run, or do it directly):

   ```bash
   yq -i '.resources = (.resources + ["eg-cloudflare.yaml"] | unique)' flux/flux-system/kustomization.yaml
   ./toggle_blocks.sh --enable eg-cloudflare
   ./toggle_blocks.sh --enable eks   # EKS only
   ```

   If coraza isn't deployed, the `eg-cloudflare` block changes nothing.

2. Once Flux has applied it, note the load balancer's address. Keep it out of tickets, chat and public repos.

   ```bash
   kubectl -n envoy-gateway-system get gateway eg-cloudflare -o jsonpath='{.status.addresses[0].value}{"\n"}'
   ```

3. Set the zone's SSL/TLS encryption mode in Cloudflare to **Full (strict)**, so Cloudflare validates the Gateway's certificate.

4. Attach each host's HTTPRoute to both Gateways:

   ```yaml
   metadata:
     labels:
       external-dns: ignore   # only if external-dns manages this hostname's zone
   spec:
     parentRefs:
       - name: eg-public
         namespace: envoy-gateway-system
         sectionName: https
       - name: eg-cloudflare
         namespace: envoy-gateway-system
         sectionName: https
   ```

   The label matters when external-dns manages the zone the hostname is in. Without it, external-dns owns the record, points it at `eg-public` as DNS only, and puts it back whenever you change it. With it, the record is yours to manage in Cloudflare. If external-dns already created the record, also delete its ownership TXT records, or it deletes the record when the label lands.

   A hostname outside the Gateways' wildcard needs its own listener on both Gateways.

5. Switch the host's record in Cloudflare to a **Proxied** CNAME pointing at the address from step 2. Start with the host that matters least: nothing can test this Gateway except Cloudflare, so the first real check is a request through it. Going back is the same edit in reverse.

## Verifying

Through Cloudflare, the response has a `cf-ray` header and the app answers:

```bash
curl -sI https://app.project1-dev.devops.coop | grep -i -E '^(HTTP|cf-ray|server)'
```

Directly, the load balancer doesn't answer. From a machine that isn't Cloudflare, this times out:

```bash
curl -m 5 -sk https://<address from step 2> ; echo "exit $?"   # 28 = timed out
```

The Envoy access log shows the real client address in `x-forwarded-for`, not a Cloudflare one:

```bash
kubectl -n envoy-gateway-system logs -l gateway.envoyproxy.io/owning-gateway-name=eg-cloudflare -c envoy --tail=20 | grep '^{' | jq -r '."x-forwarded-for"'
```

A Cloudflare **525** or **526** means the TLS handshake with the Gateway failed: check the Gateway's certificate (`kubectl -n envoy-gateway-system get certificate`). A **522** means Cloudflare can't connect: check the source ranges against Cloudflare's current list (below).

## Failing over

- Cloudflare can't reach the origin, or Cloudflare itself is down: `runbooks/cloudflare-origin-unreachable.md`.
- `eg-public` is being flooded: `runbooks/ddos-lock-down-eg-public.md`.

Drill both in a non-production cluster before you need them.

## Keeping Cloudflare's address list current

The list of Cloudflare's ranges is pinned in four places that must match: `loadBalancerSourceRanges` in `envoyproxy.yaml`, `trustedCIDRs` in `clienttrafficpolicy.yaml`, and `trustedCIDRs` in both `clienttrafficpolicy-*.yaml` files in `apps/eg-custom-resources`. The command to compare against Cloudflare's published list is in `envoyproxy.yaml`. A range missing from `loadBalancerSourceRanges` is blocked, so Cloudflare changes there cause 522s for some requests until the list is updated. Changes to the list are rare.

## Limits

- A third load balancer and three more Envoy pods.
- Hosts that are DNS only on `eg-public` get nothing from this. Locking `eg-public` down during a DDoS takes them offline; move the ones that matter behind Cloudflare first.
- Both Gateways run in the same cluster and region. A failure there takes out both paths.
- Outside AWS, `loadBalancerSourceRanges` is enforced by kube-proxy on the nodes, so a flood still reaches them.
- Another Cloudflare customer who learns the address can reach the Gateway (see "What keeps everyone else out").
