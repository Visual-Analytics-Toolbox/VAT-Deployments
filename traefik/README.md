# Traefik

Traefik is the ingress controller of the cluster. It replaces ingress-nginx, which was installed by hand
from the upstream YAML (v1.8.2) and is not part of this repo.

- Chart: official `traefik/traefik` Helm chart, wrapped like the other apps (`Chart.yaml` + `values.yaml`).
- Argo CD Application: `base/templates/traefik.yaml`, namespace `traefik`.
- Every setting in `values.yaml` has a comment saying why it differs from the chart default.
- `templates/default-headers.yaml`: headers added to every HTTPS response (X-Robots-Tag, HSTS), as nginx did.

## How traffic reaches Traefik

MetalLB has a single address, the node IP `141.20.26.37`. The Traefik Service is `type: LoadBalancer` and
asks MetalLB for exactly that IP. Only one Service can hold it on ports 80/443, so **as long as the
ingress-nginx Service exists, the Traefik Service stays `<pending>`**. Deleting the ingress-nginx
Service hands the IP over. That is the whole cutover.

## How apps use it

| What nginx did | Traefik equivalent | Where |
|---|---|---|
| `ingressClassName: nginx` | `ingressClassName: traefik` | every Ingress |
| `ssl-redirect` / `force-ssl-redirect` | redirect on the `web` entrypoint, for all hosts | `values.yaml` |
| `proxy-body-size`, `proxy-read-timeout` | not needed: no body limit, no response timeout; `readTimeout: 0` for long uploads | `values.yaml` |
| `ssl-passthrough` (Argo CD) | `IngressRouteTCP` with `tls.passthrough` | `argocd/templates/ingressroutetcp.yaml` |
| basic auth (mlflow) | `basicAuth` Middleware | `mlflow/templates/basic-auth-middleware.yaml` |
| `auth-url` / `auth-signin` (labelstudio) | `forwardAuth` + `errors` Middlewares, reusable by any app | `oauth-proxy/templates/middlewares.yaml` |
| `server-snippet` bot blocking (fileserver, backup) | moved into the app's own nginx.conf | `*/templates/cm.yaml` |
| `configuration-snippet` add_header (fileserver, backup) | `headers` Middleware | `*/templates/headers-middleware.yaml` |
| vaultwarden chart's `limit-rps` | `rateLimit` Middleware | `vaultwarden/templates/ratelimit-middleware.yaml` |
| global `http-snippet` X-Robots-Tag, default HSTS | `headers` Middleware on the `websecure` entrypoint | `templates/default-headers.yaml` |

To attach a Middleware to an Ingress, add the annotation
`traefik.ingress.kubernetes.io/router.middlewares: <namespace>-<middleware-name>@kubernetescrd`
(several are comma-separated and run in that order).

## Dashboard

The dashboard is enabled but not exposed to the internet. To look at routers, services and middlewares:

```sh
kubectl -n traefik port-forward deploy/traefik 8080:8080
# open http://localhost:8080/dashboard/
```

## Cutover from ingress-nginx (one-time)

Expect a few minutes of downtime for all sites. It starts when the PR is merged and ends when step 3 is done.

### 0. Before merging

Save the ingress-nginx Service in case you need to roll back:

```sh
kubectl -n ingress-nginx get svc ingress-nginx-controller -o yaml > ingress-nginx-svc-backup.yaml
```

### 1. Merge the PR and let Argo CD sync

- The `base` app creates the new `traefik` Application, which installs the Traefik CRDs, the pod and the Service.
- All other apps switch their Ingresses to `ingressClassName: traefik`. From this moment nginx stops serving
  them (sites are down), except Argo CD itself, whose old Ingress stays on nginx until step 4.
- Apps that contain Traefik Middlewares may fail their first sync if the CRDs are not installed yet. They retry
  automatically (`retry` in their Application) for about 10 minutes.

Wait until Traefik is running. `EXTERNAL-IP <pending>` is expected here:

```sh
kubectl -n traefik get pods,svc
```

### 2. Hand the IP over

```sh
kubectl -n ingress-nginx delete svc ingress-nginx-controller
kubectl -n traefik get svc traefik -w   # EXTERNAL-IP should become 141.20.26.37 within seconds
```

If it stays `<pending>` for more than a minute, restart the MetalLB controller so it re-allocates:
`kubectl -n metallb-system rollout restart deploy controller`.

### 3. Check

```sh
kubectl get ingress -A                    # ADDRESS column should show 141.20.26.37 again
curl -sI http://vat.berlin-united.com     # 301/308 redirect to https
curl -sI https://vat.berlin-united.com    # 200, with X-Robots-Tag and Strict-Transport-Security headers
curl -s -o /dev/null -w '%{http_code}\n' -A Googlebot https://logs.berlin-united.com/   # 403
```

Then by hand, in a browser:

- [ ] labelstudio.berlin-united.com: redirects to the Keycloak login and back (this is the most involved migration)
- [ ] mlflow.berlin-united.com: asks for the basic auth password
- [ ] argo.berlin-united.com and `argocd login argo.berlin-united.com`
- [ ] keycloak, pass (vaultwarden), mattermost (chat must update live, that uses websockets), minio console, tasks, vat, docs-staging, naoth.de
- [ ] a large upload (minio or mlflow) still works
- [ ] in Argo CD, no app is stuck with a sync error (press Sync if the retries ran out)

### 4. Remove ingress-nginx

Argo CD does not prune (`automated: {}` without `prune: true`), so delete the old Argo CD Ingress by hand:

```sh
kubectl -n argocd delete ingress argo-server-ingress
```

Then remove ingress-nginx. Delete the admission webhook first: if it stays behind after its pod is gone, the
API server rejects every Ingress create/update.

```sh
kubectl delete validatingwebhookconfiguration ingress-nginx-admission
kubectl delete namespace ingress-nginx
kubectl delete clusterrole,clusterrolebinding -l app.kubernetes.io/name=ingress-nginx
kubectl delete ingressclass nginx
```

This also removes the old port 4000 (TCP passthrough). Check nothing still points at it:
`kubectl get svc -A | grep LoadBalancer` should list only `traefik/traefik`.

### Rollback (if something is badly broken after step 2)

1. Revert the merge commit on `main`, so Argo CD switches the Ingresses back to `nginx`.
2. Release the IP from Traefik: `kubectl -n traefik patch svc traefik -p '{"spec":{"type":"ClusterIP"}}'`
   (Argo CD has no self-heal configured, so it won't undo this right away).
3. Recreate the nginx Service from the backup made in step 0. Remove `metadata.resourceVersion`, `metadata.uid`,
   `spec.clusterIP`, `spec.clusterIPs` and `status` from the file first, then `kubectl apply -f ingress-nginx-svc-backup.yaml`.
