# CNPG backup example

A minimal CloudNativePG Postgres cluster that backs up to SeaweedFS. It holds no real data. It is the
template for adding backups to the other CNPG clusters (keycloak, mlflow, kaneo, vaultwarden, ...).

Backups go through the [Barman Cloud Plugin](https://cloudnative-pg.io/plugin-barman-cloud/)
(`barman-cloud-plugin/`), not through `spec.backup.barmanObjectStore` of the `Cluster`. That in-tree way is
deprecated since CNPG 1.26 and will be removed.

## What is in here

| File | What it is |
|---|---|
| `templates/cluster.yaml` | The Postgres `Cluster`: 1 instance, 1Gi, archives WAL through the plugin |
| `templates/objectstore.yaml` | `ObjectStore` "seaweedfs": bucket, endpoint, keys, compression, retention |
| `templates/scheduledbackup.yaml` | A base backup every night at 03:00 UTC, and one right after creation |
| `templates/s3-credentials.yaml` | `ExternalSecret` with the S3 keys of the SeaweedFS user `cnpg-backup-example` |

Outside this folder:

- `base/templates/cnpg-backup-example.yaml`: the Argo CD Application (namespace `cnpg-backup-example`,
  automated sync without prune and selfHeal, retried until the plugin's CRD exists).
- `barman-cloud-plugin/` and `base/templates/barman-cloud-plugin.yaml`: the plugin, in namespace `postgres-operator`.
- `seaweedfs/values.yaml`: the bucket `cnpg-backup-example` (`createBuckets`).
- `seaweedfs/templates/s3-config.yaml`: the user `cnpg-backup-example`, which may only read, list and write
  (write includes delete) that bucket.

Every setting is explained in a comment next to it.

## How a backup works

Two parts, both needed for a restore:

1. **WAL archive** (continuous). Postgres writes every change to its write-ahead log (WAL) in 16 MB files.
   When a file is full, or at the latest after 5 minutes (`archive_timeout`, set by CNPG), the plugin sidecar
   in the Postgres pod uploads it to `s3://cnpg-backup-example/cnpg-backup-example/wals/`.
2. **Base backups** (nightly). A full copy of the data folder, taken while the database runs,
   to `s3://cnpg-backup-example/cnpg-backup-example/base/<backup id>/`.

A restore takes a base backup and replays the WAL files after it. It can stop at any moment
(point in time recovery, PITR) between the end of the oldest kept base backup and the last archived WAL file.
So with the 5 minute `archive_timeout` you lose at most about 5 minutes of writes.

`retentionPolicy: "30d"` keeps enough to go back 30 days and deletes older base backups and WAL files.

Not covered: SeaweedFS keeps one copy on the same node disk as the database (see `seaweedfs/README.md`).
These backups protect against a broken database, a bad migration or a deleted table, not against losing the
node or its disk. For that the bucket needs a copy somewhere else.

## Before the first sync

1. In GitLab (the project the `gitlab-secret-store` reads), add two variables with a new random key pair,
   for example from `openssl rand -hex 20` and `openssl rand -hex 40`:
   - `SEAWEEDFS_CNPG_BACKUP_EXAMPLE_ACCESS_KEY`
   - `SEAWEEDFS_CNPG_BACKUP_EXAMPLE_SECRET_KEY`

   Do this before merging. The SeaweedFS ExternalSecret reads all users at once; while one variable is missing
   it fails and the SeaweedFS users stay as they were.
2. Merge. Argo CD syncs `seaweedfs` (new bucket and user), `barman-cloud-plugin` and `cnpg-backup-example`.
3. Restart SeaweedFS once so it loads the new user (it does not notice a changed Secret on its own):

   ```bash
   kubectl -n seaweedfs get externalsecret seaweedfs-s3-config   # Ready=True first
   kubectl -n seaweedfs rollout restart deployment seaweedfs-all-in-one
   ```

   Until then WAL archiving fails with AccessDenied and retries by itself; the WAL files wait on the
   Postgres volume, nothing is lost. The immediate first base backup fails in that time, though. If
   `kubectl -n cnpg-backup-example get backup` shows it as failed, take one by hand (see below) instead of
   waiting for the night.

## Verify that backups work

```bash
NS=cnpg-backup-example

# Plugin is running (in the operator's namespace)
kubectl -n postgres-operator rollout status deploy/barman-cloud

# Postgres pod has 2 containers: postgres and the plugin sidecar plugin-barman-cloud
kubectl -n $NS get pods

# WAL archiving: ContinuousArchiving must be True. LastBackupSucceeded shows the last base backup.
kubectl -n $NS get cluster cnpg-backup-example \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'

# Base backups: the first one comes right after creation (immediate: true), then every night.
# PHASE must be "completed".
kubectl -n $NS get scheduledbackup,backup

# What can be restored: first point you can go back to, and the last successful backup
kubectl -n $NS get objectstore seaweedfs -o jsonpath='{.status.serverRecoveryWindow}'; echo
```

If something fails, the sidecar logs say why (wrong keys, bucket missing, endpoint not reachable):

```bash
kubectl -n $NS logs cnpg-backup-example-1 -c plugin-barman-cloud --tail=50
kubectl -n postgres-operator logs deploy/barman-cloud --tail=50
```

Look at the files in the bucket (admin keys, see `seaweedfs/README.md`):

```bash
aws --endpoint-url https://s3.berlin-united.com s3 ls --recursive s3://cnpg-backup-example/ | tail
```

Take an extra base backup by hand (for example before an upgrade):

```bash
kubectl cnpg backup -n $NS cnpg-backup-example --method=plugin --plugin-name=barman-cloud.cloudnative-pg.io
# or without the cnpg kubectl plugin:
kubectl -n $NS apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: manual-backup-1
spec:
  cluster:
    name: cnpg-backup-example
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
```

A backup is only proven by a restore. Do the test restore below once after the setup and then from time to time.

## Test restore (leaves the running cluster alone)

Restore into a second cluster next to the original. Apply it by hand, it is not in `templates/`.
It has no `plugins:` section, so it does not archive anything and only reads from the bucket.

First write something to restore, and note the time:

```bash
kubectl -n $NS exec -it cnpg-backup-example-1 -c postgres -- psql app -c \
  "create table if not exists restore_test(at timestamptz default now()); insert into restore_test default values; select * from restore_test;"
date -u +"%Y-%m-%d %H:%M:%S+00"
```

Wait at least 5 minutes, so the WAL file with that insert is archived. Then:

```bash
kubectl -n $NS apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: cnpg-backup-example-restore
spec:
  instances: 1
  storage:
    size: 1Gi
  bootstrap:
    recovery:
      # The externalClusters entry below
      source: origin
      # Without recoveryTarget: replay all archived WAL (latest state).
      # For point in time recovery, stop at a moment instead (UTC, inside the recovery window):
      # recoveryTarget:
      #   targetTime: "2026-12-12 10:00:00+00"
  externalClusters:
  - name: origin
    plugin:
      name: barman-cloud.cloudnative-pg.io
      parameters:
        barmanObjectName: seaweedfs
        # The folder in the bucket = name of the cluster that wrote the backups
        serverName: cnpg-backup-example
EOF

kubectl -n $NS get pods -w       # a ...-full-recovery job runs first, then cnpg-backup-example-restore-1
kubectl -n $NS exec -it cnpg-backup-example-restore-1 -c postgres -- psql app -c "select * from restore_test;"
```

The rows must be there (with `targetTime`: only those written before that time). Then remove it:

```bash
kubectl -n $NS delete cluster cnpg-backup-example-restore   # deletes its PVC too
```

The restored cluster uses the operator's default Postgres image. A backup can only be restored with the same
Postgres major version. If the operator was upgraded to a new default major since the backup, set
`spec.imageName` of the restore cluster to an image of the old major (`kubectl -n $NS get cluster
cnpg-backup-example -o jsonpath='{.status.image}'` shows the one in use).

## Restore into a local Postgres (Docker)

To look at the backed up data on your own machine, without touching the cluster:
`local-restore/restore-local.sh` restores it into a Postgres container with the cluster's image.
See `local-restore/README.md`.

## Real restore (replace a broken cluster)

Done through git, so Argo CD creates the cluster again from the backup.

1. For PITR, note the target time in UTC (just before the bad change).
2. Delete the broken cluster. **This deletes its PVC and data**, so only once you know the backup is good
   (for example after a test restore to the target time as above):

   ```bash
   kubectl -n cnpg-backup-example delete cluster cnpg-backup-example
   ```

   Argo CD does not create it again by itself (no selfHeal) until the next change in git.
3. Change `templates/cluster.yaml`: add a `bootstrap.recovery` and an `externalClusters` entry like in the test
   restore, and give the WAL archive of the new cluster a **new folder** with the `serverName` parameter:

   ```yaml
   spec:
     bootstrap:
       recovery:
         source: origin
         # recoveryTarget:
         #   targetTime: "..."
     externalClusters:
     - name: origin
       plugin:
         name: barman-cloud.cloudnative-pg.io
         parameters:
           barmanObjectName: seaweedfs
           serverName: cnpg-backup-example
     plugins:
     - name: barman-cloud.cloudnative-pg.io
       isWALArchiver: true
       parameters:
         barmanObjectName: seaweedfs
         # New folder: the plugin refuses to archive into a folder that already has WAL
         # files (they belong to the old history). The old folder stays, untouched.
         serverName: cnpg-backup-example-2
   ```

   The ScheduledBackup needs no change: its backups go to the folder set in `plugins` of the Cluster.
4. Merge. Check as in "Verify that backups work". `bootstrap` only acts when a cluster is created, so it can
   stay in the file afterwards. The old folder `cnpg-backup-example/` in the bucket is not cleaned by the
   retention policy any more; delete it by hand when it is no longer needed.

## Adding backups to an existing cluster (e.g. keycloak-postgres)

1. SeaweedFS: a bucket in `seaweedfs/values.yaml` (`createBuckets`), a user limited to it in
   `seaweedfs/templates/s3-config.yaml` with its two GitLab variables (`SEAWEEDFS_<APP>_ACCESS_KEY` /
   `_SECRET_KEY`), then the SeaweedFS restart from "Before the first sync".
2. In the app's chart: copy `s3-credentials.yaml` and `objectstore.yaml` (change secret name, variables, bucket)
   and `scheduledbackup.yaml` (change the cluster name).
3. Add the `plugins:` block from `cluster.yaml` to the existing `Cluster`. CNPG restarts the Postgres pod once
   to add the sidecar (a few seconds of downtime with one instance).
4. The bucket must be empty for that cluster name, see the note about `serverName` above.
5. Add a `retry:` block to the app's Argo CD Application only if the app could sync before `barman-cloud-plugin`
   (only on a fresh cluster; on ours the CRD exists already).

## Left out on purpose

- No `bootstrap` in `cluster.yaml`: the CNPG default (empty database `app`, owner `app`) is enough for an example.
- No `monitoring.enablePodMonitor` (the other clusters have it): nothing to watch here.
- No `instanceSidecarConfiguration` (resources, env): defaults are fine for a tiny database.
  If uploads fail with an `x-amz-content-sha256` or checksum error, the plugin docs suggest the env variables
  `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` and `AWS_RESPONSE_CHECKSUM_VALIDATION=when_required` there.
  SeaweedFS 4.57 understands the new boto3 checksums, so they should not be needed.
- No encryption of the backups: SeaweedFS runs in the cluster and the traffic does not leave the node.
- No `backupOwnerReference` on the ScheduledBackup: `Backup` objects stay when it is deleted (they are only records,
  the files are in the bucket either way).
