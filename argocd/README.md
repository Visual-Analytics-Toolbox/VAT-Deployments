# ArgoCD
Currently argocd is just deployed by running kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
The problem is that this yaml always changes. We should probably deploy it via community supported helm chart: https://github.com/argoproj/argo-helm/tree/main/charts/argo-cd

## Setup ArgoCD
Create namespace
```bash
kubectl create namespace argocd
```

Install the helm chart
```bash
helm upgrade --install -f values.yaml argocd . --namespace argocd
```

Currently the base application is still handled by click ops. Important to note there is that the 
- project default
- namespace: argocd, 
- cluster: https://kubernetes.default.svc
- repo: git@github.com:efcy/visual_analytics.git
- path: base

## Upgrading Argo CD
Argo CD manages itself (the `argocd` app in `base/`), so a bad upgrade can stop it from syncing its own fix.
Read the chart notes (Changelog section of the argo-cd chart README) and the Argo CD upgrade notes
(https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/overview/) for every minor version you skip.

`argocd-cm` and `argocd-rbac-cm` are not rendered by the chart (`configs.cm.create: false`), so new chart
defaults for them must be copied into `templates/argocd-cm.yaml` by hand. Compare with:
```bash
helm dependency build
helm template argocd . -n argocd --set argo-cd.configs.cm.create=true \
  --show-only charts/argo-cd/templates/argocd-configs/argocd-cm.yaml
```

### Before merging
```bash
# Backup of all Applications, AppProjects, repo secrets and settings
argocd admin export -n argocd > argocd-backup-$(date +%F).yaml
# Everything should be Synced/Healthy, so new OutOfSync apps after the upgrade stand out
kubectl get applications -n argocd
```

### After merging
```bash
kubectl get pods -n argocd -w        # all pods roll once
kubectl get applications -n argocd   # argocd app Synced/Healthy, other apps unchanged
argocd login argo.berlin-united.com  # checks the gRPC path through Traefik
```
Automated sync runs without prune, so objects the new chart no longer renders stay in the cluster and
the `argocd` app shows them as "requires pruning". Delete them by hand once the upgrade is healthy.

### Rollback
If Argo CD still works: revert the upgrade commit on `main`; Argo CD syncs the old chart version back.
If Argo CD is broken and cannot sync itself, apply the previous version by hand:
```bash
git checkout <commit before the upgrade> -- argocd
cd argocd && helm dependency build
helm template argocd . -n argocd | kubectl apply -n argocd --server-side --force-conflicts -f -
```

## Setup the CLI
https://argo-cd.readthedocs.io/en/stable/cli_installation/



## Adding Users
For the image updater we need a user which can have an api key. But this is not possible for the admin user.
You can add a user in the values.yaml. This user will have the admin role by default.

After adding the user you need the cli to change the password
```bash
argocd login argo.berlin-united.com
argocd account update-password --account <account name>
```
If you need an api token you can create that in the UI or with the Argocd CLI

To have argocd reflect the new user you need to restart the argocd-server:
```bash
kubectl rollout restart deployment argocd-server -n argocd
```

## Image Updater
Image Updater is now deployed by the `argocd-image-updater` app, see `../argocd-image-updater/README.md`.
It no longer needs an Argo CD user or API token: v1 is a controller that reads and patches
Applications through the Kubernetes API, with the RBAC the chart creates.
