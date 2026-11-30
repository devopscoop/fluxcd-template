# Cloudflare can't reach the origin

For hosts served through Cloudflare on the `eg-cloudflare` Gateway (`apps/eg-cloudflare`). Use this when users get Cloudflare error pages (**520**, **522**, **525**, **526**, or Cloudflare's own outage page) while the cluster is healthy. The fix is to take Cloudflare out of the path: switch the host's record to **DNS only**, pointing at `eg-public`, which serves the same hosts.

## 1. Confirm the origin is healthy and Cloudflare is the problem

Ask `eg-public` for the host directly, skipping DNS:

```shell
HOST=app.project1-dev.devops.coop
PUBLIC=$(kubectl -n envoy-gateway-system get gateway eg-public -o jsonpath='{.status.addresses[0].value}')
curl -sS -o /dev/null -w '%{http_code}\n' --connect-to "$HOST:443:$PUBLIC:443" "https://$HOST/"
```

- The app's normal status code: the origin is fine. Continue.
- A 5xx or a timeout here too: the problem is in the cluster, and failing over won't help. Check the Envoy and app alerts instead.

Then look at what fails through Cloudflare:

```shell
curl -sS -o /dev/null -w '%{http_code}\n' "https://$HOST/"
```

| Status | Meaning | Check before failing over |
| -- | -- | -- |
| 525, 526 on every request | The TLS handshake with the origin fails | Did the origin-pull client certificate expire or get replaced (`EgCloudflareOriginPullCertExpiring`)? Did the Gateway's certificate expire? Both are fixed at the origin; fail over meanwhile. |
| 522 on some requests | Cloudflare can't connect from some of its ranges | Is Cloudflare's address list current (`apps/eg-cloudflare/README.md`)? |
| 520, 522, 523 from some locations only | Cloudflare's path to the origin is broken in places | Nothing to fix on our side. Fail over. |

The failure can be regional. One location working doesn't mean it works: check from several (the `apps/globalping` probes, if deployed).

## 2. Fail over

In the Cloudflare dashboard, for each affected host, edit the DNS record:

- **Proxy status**: DNS only
- **Target**: the `eg-public` address (`$PUBLIC` above)

It takes effect as resolvers' caches expire: up to the TTL the Proxied record was served with, which is 300 seconds.

What changes while DNS only:

- Cloudflare's DDoS protection, WAF, caching and any rules on the host are off. The coraza WAF and the rate limit on `eg-public` still apply.
- Users connect straight to `eg-public`, whose address is public.

## 3. Verify

```shell
dig +short "$HOST"                                  # the eg-public address, not Cloudflare's
curl -sI "https://$HOST/" | grep -i -E '^(HTTP|cf-ray)'   # the app's status, and no cf-ray header
```

## 4. Go back

When Cloudflare has recovered, or the origin-side cause is fixed, edit the record back: **Proxied**, target the `eg-cloudflare` address.

```shell
kubectl -n envoy-gateway-system get gateway eg-cloudflare -o jsonpath='{.status.addresses[0].value}{"\n"}'
```

Verify from several locations that requests return the app's status with a `cf-ray` header. Don't paste the `eg-cloudflare` address into the incident channel or ticket.
