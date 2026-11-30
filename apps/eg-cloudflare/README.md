# eg-cloudflare: a standby Gateway for DDoS

An opt-in third Gateway that serves the same hostnames and backends as `eg-public`, on its own Envoy fleet and its own load balancer, and accepts connections only from Cloudflare's addresses. It carries no user traffic in normal operation. It exists so that, under attack, putting Cloudflare in front of a host is one DNS record edit instead of a build.

| | Normal | DDoS |
| -- | -- | -- |
| Hosts on both Gateways | DNS only → `eg-public` | Proxied → `eg-cloudflare` |
| `eg-public` | open | locked down |
| `eg-cloudflare` | idle, except the canary | serving |

Day to day, users connect straight to `eg-public` and nothing depends on Cloudflare's proxy. The price is that Cloudflare's protection is not on until someone switches it on: expect a few minutes of impact at the start of an attack, for noticing it plus the record's TTL.

The switch is in `runbooks/ddos-switch-to-cloudflare.md`. The reasoning behind the design, and the alternatives, is in `arguments/cloudflare_origin_gateway.argdown`.

## What keeps everyone else out

Proxying a hostname doesn't protect an origin that attackers can reach directly, and they already know `eg-public`'s address. That is why the standby is a separate load balancer, and two things keep it reachable only through Cloudflare:

1. **The address is not published.** A Proxied record doesn't reveal its target, and the Gateway carries the label `external-dns: ignore`, which `apps/external-dns/values.yaml` filters on, so external-dns never writes a record for it. Never point a DNS only record at this load balancer, and keep the address out of tickets, chat and public repos.
2. **Only Cloudflare's addresses can connect.** `envoyproxy.yaml` sets `loadBalancerSourceRanges` to Cloudflare's published ranges. On EKS these become the load balancer's security group rules, so a flood from anywhere else is dropped before it reaches the cluster.

What this does not stop: every Cloudflare customer shares those addresses. Someone who learns this load balancer's address can point a proxied record in their own Cloudflare zone at it and reach the Gateway through Cloudflare, skipping the WAF and rate-limiting rules of your zone. They still meet everything on the Gateway itself: the coraza WAF, the per-client rate limit, and the apps' own authentication, which is one reason to keep coraza attached here. Closing the gap takes Authenticated Origin Pulls with your own client certificate, which Cloudflare can't renew for you; this template leaves it out to avoid a certificate that has to be rotated by hand. If the address leaks and it matters, rename the Gateway to get a new load balancer and repoint the records.

The Gateway otherwise copies `eg-public`: the coraza WAF, the idle timeout, the per-client rate limit, and client IP detection from Cloudflare's `X-Forwarded-For`, so logs, the WAF and the rate limit see the real client.

## Enabling

Requires `eg-custom-resources` and `cert-manager-custom-resources` (with a DNS-01 solver, as for the other Gateways). Everything here is done ahead of time, so that the runbook is short.

1. Deploy the app and attach the WAF to it. On EKS, also open the `eks` blocks in the new files (`deploy.sh` does this on its next run, or do it directly):

   ```bash
   yq -i '.resources = (.resources + ["eg-cloudflare.yaml"] | unique)' flux/flux-system/kustomization.yaml
   ./toggle_blocks.sh --enable eg-cloudflare
   ./toggle_blocks.sh --enable eks   # EKS only
   ```

   If coraza isn't deployed, the `eg-cloudflare` block changes nothing.

2. Once Flux has applied it, note the load balancer's address. Keep it out of tickets, chat and public repos, and put it where on-call can find it during an attack without cluster access (a password manager entry, for example).

   ```bash
   kubectl -n envoy-gateway-system get gateway eg-cloudflare -o jsonpath='{.status.addresses[0].value}{"\n"}'
   ```

3. Prepare the Cloudflare zone:

   - Set the SSL/TLS encryption mode to **Full (strict)**, so Cloudflare validates the Gateway's certificate.
   - Check that Cloudflare has an edge certificate for every hostname you may switch. Universal SSL covers the zone's apex and names one label below it. A deeper name, such as `app.project1-dev.devops.coop` in the zone `devops.coop`, needs an Advanced certificate, and ordering one mid-attack costs time.
   - Set up the rules you would want under attack (rate limiting, WAF, bot settings) now. They do nothing while the records are DNS only.

4. Set up the canary. Create a **Proxied** CNAME for `cloudflare-canary.project1-dev.devops.coop` pointing at the address from step 2, and check it:

   ```bash
   curl -s https://cloudflare-canary.project1-dev.devops.coop/   # ok
   ```

   Then point a monitor at it, expecting 200. It is the only thing that tells you the standby still works: every other host on this Gateway gets no traffic until the day you need it. See `httproute-canary.yaml`.

5. Attach each host you want to be able to switch to both Gateways:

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

   The label matters when external-dns manages the zone the hostname is in. Without it, external-dns owns the record and puts it back to DNS only → `eg-public` within minutes of you switching it during an attack. With it, the record is yours to manage in Cloudflare: create it as a **DNS only** CNAME to the `eg-public` address. If external-dns already created the record, also delete its ownership TXT records, or it deletes the record when the label lands.

   Give these records a short TTL (60 to 300 seconds). It is how long the switch takes to reach users.

   A hostname outside the Gateways' wildcard needs its own listener on both Gateways.

6. Drill the switch once on the least important host, in a non-production cluster first: `runbooks/ddos-switch-to-cloudflare.md`, and back.

## Verifying

The canary answers through Cloudflare:

```bash
curl -sI https://cloudflare-canary.project1-dev.devops.coop/ | grep -i -E '^(HTTP|cf-ray)'
```

Directly, the load balancer doesn't answer. From a machine that isn't Cloudflare, this times out:

```bash
curl -m 5 -sk https://<address from step 2> ; echo "exit $?"   # 28 = timed out
```

Every host that should be switchable is attached to both Gateways and accepted by both:

```bash
kubectl get httproute -A -o json | jq -r '
  .items[] | select(any(.spec.parentRefs[]; .name == "eg-cloudflare")) |
  "\(.metadata.namespace)/\(.metadata.name)\t\([.status.parents[]? | "\(.parentRef.name)=\(.conditions[] | select(.type == "Accepted") | .status)"] | join(" "))"'
```

If the canary fails, Cloudflare's error says where to look. A **525** or **526** means the TLS handshake with the Gateway failed: check the Gateway's certificate (`kubectl -n envoy-gateway-system get certificate`). A **522** means Cloudflare can't connect: check the source ranges against Cloudflare's current list (below).

## Keeping Cloudflare's address list current

The list of Cloudflare's ranges is pinned in four places that must match: `loadBalancerSourceRanges` in `envoyproxy.yaml`, `trustedCIDRs` in `clienttrafficpolicy.yaml`, and `trustedCIDRs` in both `clienttrafficpolicy-*.yaml` files in `apps/eg-custom-resources`. The command to compare against Cloudflare's published list is in `envoyproxy.yaml`. A range missing from `loadBalancerSourceRanges` is blocked, so Cloudflare changes there cause 522s for some requests until the list is updated. Changes to the list are rare, and the canary monitor is what notices one.

## Limits

- A third load balancer and three more Envoy pods that sit idle between attacks.
- Protection starts when a person switches it on, not when the attack starts.
- Hosts that are attached to `eg-public` alone get nothing from this. Locking `eg-public` down takes them offline for the duration.
- While switched, the hosts depend on Cloudflare reaching the origin. If that fails during an attack there is no good move, only a choice between the two failures.
- Both Gateways run in the same cluster and region. A failure there takes out both paths.
- Outside AWS, `loadBalancerSourceRanges` is enforced by kube-proxy on the nodes, so a flood still reaches them.
- Another Cloudflare customer who learns the address can reach the Gateway (see "What keeps everyone else out").
