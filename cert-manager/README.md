# cert-manager
Chart: https://artifacthub.io/packages/helm/cert-manager/cert-manager
Upgrade notes: https://cert-manager.io/docs/releases/

cert-manager issues the Let's Encrypt certificates for all apps. Every app has its own `Issuer` and
`Certificate` in its own chart (`<app>/templates/issuer.yaml` and `cert.yaml`), and all Issuers use the
**DNS-01** challenge through Cloudflare (Secret `cloudflare-token` in each namespace). Nothing uses HTTP-01,
so the ingress controller (Traefik) is not involved in issuing certificates.

The chart tarball is not committed: Argo CD downloads the version from `Chart.yaml`. For a local render:
```bash
helm dependency build
helm template cert-manager . -n cert-manager -f values.yaml
```

The CRDs are part of the chart (`crds.enabled: true`), so a chart upgrade also upgrades the CRDs.
`crds.keep` is left at its default (`true`): the CRDs carry `helm.sh/resource-policy: keep`, so removing the
chart never deletes the CRDs and with them every Certificate and Issuer.

### What happens if cert-manager is down
Nothing visible at first. The certificates live in TLS Secrets, and Traefik keeps serving them whether
cert-manager runs or not. cert-manager is only needed to renew them: our certificates last 90 days and are
renewed 15 days before they expire, so a broken cert-manager has to stay broken for about two weeks before
a site shows an expired certificate. Check the expiry dates any time with:
```bash
kubectl get certificates -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,READY:.status.conditions[0].status,EXPIRES:.status.notAfter,RENEWAL:.status.renewalTime
```

## Upgrading cert-manager
cert-manager asks to upgrade **one minor version at a time**, each time to the latest patch of that minor
(https://cert-manager.io/docs/installation/upgrade/), and to read the upgrade notes of every minor.
Also check the supported Kubernetes versions on https://cert-manager.io/docs/releases/ before picking the
target (our cluster runs Kubernetes 1.32; cert-manager 1.21 needs 1.33 or newer).

Argo CD always syncs the newest commit on `main`, so it would jump straight to the last version. To step
through the minors, the upgrade PR has one commit per minor version, and before merging we point the
Argo CD Application at each of those commits in turn (see "Step by step" below).

### Before starting
```bash
# Which version runs now (write it down for the rollback)
kubectl get deploy -n cert-manager -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image

# Everything should be Ready now, so new problems after the upgrade stand out
kubectl get certificates -A
kubectl get issuers,clusterissuers -A

# Backup of all cert-manager objects and the Secrets they use
# (TLS certificates, ACME account keys, Cloudflare tokens)
kubectl get -A -o yaml issuers,clusterissuers,certificates > cert-manager-objects-$(date +%F).yaml
kubectl get secrets -A -o yaml \
  --field-selector type=kubernetes.io/tls > cert-manager-tls-secrets-$(date +%F).yaml
kubectl get secrets -A -o yaml \
  --field-selector metadata.name=letsencrypt-prod > cert-manager-acme-keys-$(date +%F).yaml
kubectl get secrets -A -o yaml \
  --field-selector metadata.name=cloudflare-token > cert-manager-cloudflare-$(date +%F).yaml
```
The Secret files hold private keys and the Cloudflare API token: keep them somewhere private and delete them
once the upgrade has been stable for a while. The Issuers and Certificates are also in this repository, so
the backup is mostly for the Secrets: with them, a reinstall does not need new certificates or new ACME
accounts.

Do not merge anything else to `main` while stepping through the versions (see the warning below).

### Step by step
For every commit of the upgrade PR, oldest first:
```bash
# <sha> = the commit for this step, from the PR's "Commits" tab
kubectl patch application cert-manager -n argocd --type merge \
  -p '{"spec":{"source":{"targetRevision":"<sha>"}}}'

# Wait until Argo CD shows the app Synced and Healthy, then:
kubectl get deploy -n cert-manager -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
kubectl get pods -n cert-manager                     # all Running, no restarts
kubectl logs -n cert-manager deploy/cert-manager --since=5m | grep -iE 'error|fail' | head
kubectl get certificates -A                          # all still READY=True
```
Only go to the next commit once all three Deployments run the new version and the Certificates are still
Ready. The `cert-manager-startupapicheck` Job runs after each sync and only checks that the webhook answers.

When the last commit runs fine, merge the PR and point the Application back at `main`:
```bash
kubectl patch application cert-manager -n argocd --type merge \
  -p '{"spec":{"source":{"targetRevision":"HEAD"}}}'
```
The Application is defined in `base/templates/cert-manager.yaml`; if the app-of-apps syncs while you are
stepping, it also sets `targetRevision` back to `HEAD`.

> **Warning:** while you are stepping, `HEAD` of `main` still holds the old version. If anything is merged
> to `main` in that time, the app-of-apps may set `targetRevision` back to `HEAD`, and Argo CD would then
> *downgrade* cert-manager to the old version in one jump. Merge the upgrade PR first if that happens
> (then `HEAD` is the new version again).

### After the upgrade
Automated sync runs without prune, so objects the new chart no longer renders stay in the cluster and the
`cert-manager` app shows them as "requires pruning". Delete them by hand once the upgrade is healthy.

To test issuing end to end, renew one certificate by hand and watch it become Ready again
(`cmctl` is a separate download: https://cert-manager.io/docs/reference/cmctl/):
```bash
cmctl renew -n minio certificate-minio
kubectl get certificate -n minio certificate-minio -w
```
Without `cmctl`, deleting the Certificate's TLS Secret has the same effect, but the site serves no
certificate until the new one is issued (usually under two minutes with DNS-01).

### Rollback
cert-manager does not officially support downgrades, but going back **one** minor version works for our
simple Issuers and Certificates. Point the Application at the commit of the previous step:
```bash
kubectl patch application cert-manager -n argocd --type merge \
  -p '{"spec":{"source":{"targetRevision":"<sha of the previous step>"}}}'
```
If the PR is already merged, revert it on `main` instead (that goes back to the version before the PR, more
than one minor, so prefer fixing forward).

If the CRDs or the objects are lost (for example after a reinstall from scratch), let Argo CD sync
cert-manager and the apps again, then restore the Secrets so nothing has to be issued again:
```bash
# Kubernetes refuses to create objects that still carry resourceVersion/uid from the old cluster,
# so strip them first (yq: https://github.com/mikefarah/yq)
for f in cert-manager-cloudflare-<date>.yaml cert-manager-acme-keys-<date>.yaml cert-manager-tls-secrets-<date>.yaml; do
  yq 'del(.items[].metadata.resourceVersion, .items[].metadata.uid, .items[].metadata.creationTimestamp, .items[].metadata.managedFields)' "$f" \
    | kubectl apply -f -
done
```
