# Argo CD Image Updater
Rolls out new container images without a commit to this repo.
Chart: https://github.com/argoproj/argo-helm/tree/main/charts/argocd-image-updater
Docs: https://argocd-image-updater.readthedocs.io/en/stable/

Argo CD only reacts to changes in Git. Image Updater closes the gap: every 2 minutes it lists the
tags of the configured images in the registry, and when it finds a newer one it sets the new tag on
the Argo CD Application. Argo CD then renders the chart with that tag and rolls out the Deployment.

Since v1.0 the configuration lives in `ImageUpdater` resources (one per app, in `templates/`),
not in annotations on the Application. They must be in the `argocd` namespace, next to the
Applications. The old `argocd-image-updater.argoproj.io/*` annotations (still on `vat-backend`)
are ignored.

## vat2-backend
`templates/vat2-backend.yaml`. CI in the app repo pushes
`ghcr.io/solobots/visual-analytics-tool-2-backend:<full git sha>` for every commit on `main`.
- `updateStrategy: newest-build`: SHA tags have no order, so the image with the newest
  build date wins. If an image is tagged twice (e.g. a SHA and `latest`), both tags have the
  same date, which is why:
- `allowTags: regexp:^[0-9a-f]{40}$` only looks at full SHA tags.
- `pullSecret: pullsecret:argocd/ghcr-vat2`: the GHCR package is private. The secret comes from
  Vault (`secret/vat2`, property `registry`, the same one vat2-backend pulls with).
  Image Updater only reads secrets from the namespace of the `ImageUpdater` resource.

The build date is read from the image config. A build that pins the creation date
(reproducible builds, `SOURCE_DATE_EPOCH`) breaks `newest-build`.

### Write-back: argocd (chosen) vs git
`writeBackConfig.method: argocd` sets `image.tag` (and `image.name`) as Helm parameters directly on
the `vat2-backend` Application in the cluster.
- Simple: no Git credentials, no bot commits on `main`.
- The running tag is not in Git. `vat2-backend/values.yaml` keeps the tag it started with; see the
  current one in the Argo CD UI (vat2-backend > App Details > Parameters) or with
  `kubectl get application vat2-backend -n argocd -o jsonpath='{.spec.source.helm.parameters}'`.
- If the Application is deleted and recreated (or `base` replaces it), the override is gone and the
  tag from `values.yaml` runs until Image Updater sets the newest one again (within ~2 minutes).
  A normal `base` sync leaves the parameters alone, because `base` never set that field.

`method: git` would instead commit a `.argocd-source-vat2-backend.yaml` to this repo for every new
image. Every deploy is then a commit and survives a rebuild of the cluster, but Image Updater needs
a key with write access to the repo (check whether the Argo CD repo key `ARGO_VAT_REPO_KEY` has it) and `main` gets one commit
per backend build. Switch if that history becomes worth it.

## Install / first sync
Check that no older Image Updater is installed by hand (the v0.x install used the same names):
```bash
kubectl get deploy -A | grep image-updater
```
If one shows up, delete it before merging. For a v0.x install from install.yaml, delete what that
file created (`kubectl delete -n argocd -f <the install.yaml that was used>`), or at least the
`argocd-image-updater` Deployment, so two updaters do not run side by side.

After merging, the `base` app creates the `argocd-image-updater` app. Then:
```bash
kubectl get pods -n argocd -l app.kubernetes.io/name=argocd-image-updater
kubectl get externalsecret ghcr-vat2 -n argocd   # SecretSynced
kubectl get imageupdater -n argocd               # vat2-backend: APPS 1, IMAGES 1, READY True
kubectl logs -n argocd deploy/argocd-image-updater-controller -f
```
If the first sync fails because the `ImageUpdater` CRD was not ready yet, the app retries on its own.

## Adding another app
Add an `ImageUpdater` in `templates/` like `vat2-backend.yaml`. The app must be a Helm (or Kustomize)
app; for Helm, point `manifestTargets.helm` at the values keys that hold the image name and tag.
