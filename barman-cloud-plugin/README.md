# Barman Cloud Plugin

The [CloudNativePG Barman Cloud Plugin](https://cloudnative-pg.io/plugin-barman-cloud/) lets CNPG `Cluster`s
archive WAL files and take base backups to S3. It replaces the old in-tree `spec.backup.barmanObjectStore`
of the `Cluster`, which is deprecated since CNPG 1.26 and will be removed.

Chart: [plugin-barman-cloud](https://github.com/cloudnative-pg/charts/tree/main/charts/plugin-barman-cloud) 0.9.0 (plugin v0.16.0).
The plugin needs CloudNativePG 1.30 or newer (`postgres-operator/` runs 1.31) and cert-manager (`cert-manager/`).

Chart defaults, except `fullnameOverride` in `values.yaml` (short names, see the comment there). What the chart installs:

- the CRD `objectstores.barmancloud.cnpg.io`: an `ObjectStore` says where a cluster's backups go (bucket, endpoint, keys),
- a Deployment `barman-cloud` (one pod). The CNPG operator talks to it over gRPC on port 9090 through the Service `barman-cloud`.
  It injects a sidecar container into every Postgres pod that uses the plugin; the sidecar does the actual upload and download,
- a self-signed cert-manager `Issuer` and two `Certificate`s for the mutual TLS between operator and plugin,
- RBAC: a ClusterRole that lets the plugin manage `ObjectStore`s, read and write Secrets, and create Roles and
  RoleBindings in every namespace. It needs this to give each Postgres pod a Role that can read exactly its own
  `ObjectStore` and the Secret with its S3 keys. It is broad (like the CNPG operator's own ClusterRole), but it is
  only bound to the plugin's own service account.

It **must** run in the same namespace as the CNPG operator, so `base/templates/barman-cloud-plugin.yaml` deploys it to
`postgres-operator`. The operator finds it there by the Service's labels; nothing has to be set on the operator.

Check after the sync:

```bash
kubectl -n postgres-operator rollout status deploy/barman-cloud
kubectl -n postgres-operator get certificate        # barman-cloud-client and barman-cloud-server Ready=True
kubectl get crd objectstores.barmancloud.cnpg.io
```

How a cluster uses it: see `cnpg-backup-example/README.md`.
