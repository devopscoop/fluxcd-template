# eg-cloudflare: a Gateway only Cloudflare can reach

An opt-in third Gateway that serves the same hostnames and backends as `eg-public`, on its own Envoy fleet and its own load balancer, and accepts connections only from Cloudflare. It is the origin for hosts whose DNS record is **Proxied** in Cloudflare. `eg-public` keeps serving the same hosts directly, so there are two ways in and switching between them is one edit to a DNS record:

| | Normal | Cloudflare can't reach the origin | DDoS |
| -- | -- | -- | -- |
| Hosts on both Gateways | Proxied → `eg-cloudflare` | DNS only → `eg-public` | Proxied → `eg-cloudflare` |
| `eg-public` | open | open | locked down |

One hostname can't use both paths at once. A Cloudflare record is either Proxied or DNS only, and every record for a name shares that setting.

The reasoning behind this design, and the alternatives, is in `arguments/cloudflare_origin_gateway.argdown`.

## What keeps everyone else out

Proxying a hostname doesn't protect an origin that attackers can reach directly. Three things keep this one reachable only through Cloudflare, for your zone:

1. **The address is not published.** A Proxied record doesn't reveal its target, and the Gateway carries the label `external-dns: ignore`, which `apps/external-dns/values.yaml` filters on, so external-dns never writes a record for it. Never point a DNS only record at this load balancer. If the address leaks, treat it like a leaked credential: the next two layers still hold, but a flood aimed at it reaches the load balancer.
2. **Only Cloudflare's addresses can connect.** `envoyproxy.yaml` sets `loadBalancerSourceRanges` to Cloudflare's published ranges. On EKS these become the load balancer's security group rules.
3. **Only your zone's traffic completes a TLS handshake.** Every Cloudflare customer shares those addresses, so `clienttrafficpolicy.yaml` also requires a client certificate signed by a CA that exists only in this cluster (`origin-pull-certs.yaml`). You upload the client certificate to your Cloudflare zone (Authenticated Origin Pulls), and nobody else can make Cloudflare present it.

The Gateway otherwise copies `eg-public`: the coraza WAF, the idle timeout, the per-client rate limit, and client IP detection from Cloudflare's `X-Forwarded-For`, so logs, the WAF and the rate limit see the real client.

## Enabling

Requires `eg-custom-resources`, `cert-manager-custom-resources` (with a DNS-01 solver, as for the other Gateways) and `victoria-metrics-crds`. Do the steps in order: until step 3 is done, Cloudflare can't complete a handshake with this Gateway.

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

3. Give Cloudflare the client certificate. Write it to a private directory and delete the files afterwards:

   ```bash
   umask 077
   kubectl -n envoy-gateway-system get secret eg-cloudflare-origin-pull-client -o jsonpath='{.data.tls\.crt}' | base64 -d > origin-pull.crt
   kubectl -n envoy-gateway-system get secret eg-cloudflare-origin-pull-client -o jsonpath='{.data.tls\.key}' | base64 -d > origin-pull.key
   ```

   In the Cloudflare dashboard, open the zone, then **SSL/TLS → Origin Server → Authenticated Origin Pulls**. In the **Zone-level** section, upload the certificate and key, then switch zone-level Authenticated Origin Pulls **On**. Set the zone's SSL/TLS encryption mode to **Full (strict)**.

   Zone-level applies to every proxied hostname in the zone. Origins that don't ask for a client certificate ignore it. Use the **Per-hostname** section instead if another origin in the zone already expects a different client certificate.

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

A Cloudflare **525** or **526** on every request means the client certificate isn't getting through: check that Authenticated Origin Pulls is on and that the uploaded certificate is the current one. A **522** means Cloudflare can't connect: check the source ranges against Cloudflare's current list (below).

## Failing over

- Cloudflare can't reach the origin, or Cloudflare itself is down: `runbooks/cloudflare-origin-unreachable.md`.
- `eg-public` is being flooded: `runbooks/ddos-lock-down-eg-public.md`.

Drill both in a non-production cluster before you need them.

## Rotating the client certificate

The client certificate lasts a year, and cert-manager is told not to renew it early, because Cloudflare keeps presenting whatever was last uploaded (`origin-pull-certs.yaml` explains). `EgCloudflareOriginPullCertExpiring` pages 30 days before it expires. To rotate:

1. Re-issue it. Deleting the Secret makes cert-manager issue a new certificate with a new key. Envoy trusts the CA, not this Secret, so traffic is unaffected and the certificate Cloudflare holds stays valid.

   ```bash
   kubectl -n envoy-gateway-system delete secret eg-cloudflare-origin-pull-client
   kubectl -n envoy-gateway-system wait certificate eg-cloudflare-origin-pull-client --for=condition=Ready --timeout=2m
   ```

2. Upload the new certificate and key as in step 3 of "Enabling".
3. Check a proxied host still answers, then delete the old certificate in Cloudflare.

If the key leaks, rotate the same way, and delete the old certificate in Cloudflare first if you'd rather have an outage than accept the leaked one. To stop trusting everything issued so far, delete the `eg-cloudflare-origin-pull-ca` Secret first, which replaces the CA, and then the client Secret: Cloudflare is locked out until the new client certificate is uploaded.

## Keeping Cloudflare's address list current

The list of Cloudflare's ranges is pinned in four places that must match: `loadBalancerSourceRanges` in `envoyproxy.yaml`, `trustedCIDRs` in `clienttrafficpolicy.yaml`, and `trustedCIDRs` in both `clienttrafficpolicy-*.yaml` files in `apps/eg-custom-resources`. The command to compare against Cloudflare's published list is in `envoyproxy.yaml`. A range missing from `loadBalancerSourceRanges` is blocked, so Cloudflare changes there cause 522s for some requests until the list is updated. Changes to the list are rare.

## Limits

- A third load balancer and three more Envoy pods.
- Hosts that are DNS only on `eg-public` get nothing from this. Locking `eg-public` down during a DDoS takes them offline; move the ones that matter behind Cloudflare first.
- Both Gateways run in the same cluster and region. A failure there takes out both paths.
- Outside AWS, `loadBalancerSourceRanges` is enforced by kube-proxy on the nodes, so a flood still reaches them. The client certificate requirement holds everywhere.
