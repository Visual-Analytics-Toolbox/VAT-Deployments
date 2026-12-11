# SeaweedFS

S3 compatible object storage, meant to replace MinIO (`minio/`). For now both run side by side:
MinIO stays at `minio.berlin-united.com`, SeaweedFS answers at `s3.berlin-united.com`.
No app uses SeaweedFS until it is switched by hand (see "Migration plan" below).

Chart: [seaweedfs/seaweedfs](https://github.com/seaweedfs/seaweedfs/tree/master/k8s/charts/seaweedfs) 4.57.0 (SeaweedFS 4.57).

## Layout

One pod, `seaweedfs-all-in-one` in namespace `seaweedfs`, runs `weed server` with all parts in one process:

| Part | What it does | Port |
|---|---|---|
| master | knows which volume holds which file id | 9333 |
| volume server | stores the data, in 1 GB "volume" files under `/data` | 8080 |
| filer | maps paths and buckets to file ids; its metadata is a LevelDB under `/data` | 8888 |
| S3 gateway | the S3 API the apps talk to | 8333 |

Everything lives on one PVC `seaweedfs-all-in-one-data` (storage class `local-path`, so a folder under
`/opt/local-path-provisioner` on the node).

- Replication is `000`: one copy of everything. With one node and one disk there is nowhere to put a second copy.
  This is the same as MinIO today (standalone mode). It is not a backup.
- Each bucket gets its own volumes. A volume is full at 1000 MB and then a new one is made.
  The number of volumes is limited by the free disk space (`-volume.max=0`), and the volume server
  goes read only when less than 1% of the disk is free (chart defaults).
- Deleted data is not freed at once. The master compacts a volume when more than 30% of it is garbage.

Endpoints:

- From outside: `https://s3.berlin-united.com` (Traefik Ingress, cert from Let's Encrypt via DNS-01).
- From inside the cluster: `http://seaweedfs-all-in-one.seaweedfs:8333` (no TLS, no detour through Traefik).
- Path style only (`https://s3.berlin-united.com/<bucket>/<key>`), like MinIO today.

## Users and buckets

`templates/s3-config.yaml` builds the S3 users from GitLab variables. It reuses the MinIO keys,
so an app only has to change its endpoint, and one key pair works on both sides for copying:

| SeaweedFS user | GitLab variables | Allowed |
|---|---|---|
| admin | `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` | everything |
| mlflow | `MINIO_MLFLOW_USER` / `MINIO_MLFLOW_PASSWORD` | bucket `mlflow` only |
| mattermost | `MINIO_MATTERMOST_USER` / `MINIO_MATTERMOST_PASSWORD` | bucket `mattermost` only |
| cnpg-backup-example | `SEAWEEDFS_CNPG_BACKUP_EXAMPLE_ACCESS_KEY` / `SEAWEEDFS_CNPG_BACKUP_EXAMPLE_SECRET_KEY` | bucket `cnpg-backup-example` only (Postgres backups, see `cnpg-backup-example/README.md`) |

The buckets `mlflow`, `mattermost` and `cnpg-backup-example` are created by the chart's bucket Job after a sync (`createBuckets` in `values.yaml`).
To add an app: add a bucket there, a user in `templates/s3-config.yaml`, and its variables in GitLab.

After changing a key in GitLab, restart the pod (the chart cannot notice the change):

```bash
kubectl -n seaweedfs rollout restart deployment seaweedfs-all-in-one
```

## Before the first sync

1. Cloudflare: add `s3.berlin-united.com` as an A record to `141.20.26.37`, the same as `minio.berlin-united.com`.
2. Merge. Argo CD syncs the new `seaweedfs` app.

## Checks after the first sync

```bash
kubectl -n seaweedfs get pods,pvc,certificate,externalsecret
kubectl -n seaweedfs logs deploy/seaweedfs-all-in-one | tail -20
# bucket Job output (it is deleted when it succeeds, so look quickly or check the events)
kubectl -n seaweedfs get jobs,events --sort-by=.lastTimestamp | tail
```

Test with the admin keys (from any machine with the aws CLI):

```bash
export AWS_ACCESS_KEY_ID=<MINIO_ROOT_USER> AWS_SECRET_ACCESS_KEY=<MINIO_ROOT_PASSWORD>
aws --endpoint-url https://s3.berlin-united.com s3 ls            # shows mlflow and mattermost
echo hello > /tmp/t.txt
aws --endpoint-url https://s3.berlin-united.com s3 cp /tmp/t.txt s3://mlflow/test/t.txt
aws --endpoint-url https://s3.berlin-united.com s3 rm s3://mlflow/test/t.txt
```

Try the same with the mlflow keys: `s3 ls s3://mlflow` must work, `s3 ls s3://mattermost` must give AccessDenied.

## What uses MinIO today

Found in this repository:

| App | Bucket | Keys (ExternalSecret) | Endpoint it uses |
|---|---|---|---|
| mlflow | `mlflow` | `mlflow-minio` from `MINIO_MLFLOW_*` | `https://minio.berlin-united.com` (`MLFLOW_S3_ENDPOINT_URL` in `mlflow/values.yaml`) |
| mattermost | `mattermost` | `mattermost-minio` from `MINIO_MATTERMOST_*` | `minio.minio:9000`, plain HTTP (`fileStore.external` in `mattermost/templates/mattermost.yaml`) |

Not using S3: backup (hostPath `/mnt/backup`), fileserver and logcrawler (hostPath `/mnt/repl`, `/mnt/datasets`, `/mnt/models`),
labelstudio (Postgres; cloud storage set up in its UI is not visible here), vat-backend, keycloak, kaneo, vaultwarden.

Not visible from the repository, check before switching off MinIO:

- other buckets in MinIO (list the folders in its PVC, see below),
- clients outside the cluster that use `minio.berlin-united.com` (scripts, robots, Metaflow, Label Studio cloud storage),
- old MLflow runs whose artifact URI is `s3://mlflow/...` instead of `mlflow-artifacts:/...`. Clients read those
  directly from S3 with their own `MLFLOW_S3_ENDPOINT_URL`, so they need the new endpoint too.

```bash
kubectl -n minio get pvc
# on the node: the folders directly below the MinIO volume are the buckets
sudo ls /opt/local-path-provisioner/ | grep minio
sudo du -sh /opt/local-path-provisioner/<minio-volume-folder>/*
```

## Migration plan

One bucket at a time, mlflow first (less traffic than chat). The idea: copy while the app keeps running on MinIO,
switch the app, copy again for the files written in between. MinIO stays untouched as the way back.

### 1. Bulk copy

`migration/rclone-job.yaml` is a Job that copies one bucket from MinIO to SeaweedFS. It runs in namespace `minio`
and reads the root keys from `minio-secret`; the same keys are the SeaweedFS admin. It is not in `templates/`,
so Argo CD does not run it. Apply it by hand:

```bash
# set BUCKET in the file (mlflow or mattermost), then
kubectl apply -f seaweedfs/migration/rclone-job.yaml
kubectl -n minio logs -f job/rclone-to-seaweedfs
kubectl -n minio delete job rclone-to-seaweedfs   # before the next run
```

`rclone copy` never deletes anything on the target, and it skips files that are there already, so it can be run again and again.
The first run takes as long as the data size needs; the next runs only copy new files.

### 2. Verify

The Job ends with `rclone check`, which compares names, sizes and, where both sides have one, MD5 sums.
It must report `0 differences found`. Files uploaded in several parts have no MD5 on either side and are compared by size.

### 3. Switch the app

**mlflow**, in `mlflow/values.yaml`:

```yaml
  - name: MLFLOW_S3_ENDPOINT_URL
    value: "http://seaweedfs-all-in-one.seaweedfs:8333"
```

(`https://s3.berlin-united.com` works too, but the in-cluster address does not depend on Traefik and the certificate.)

**mattermost**, in `mattermost/templates/mattermost.yaml`:

```yaml
  fileStore:
    external:
      url: "seaweedfs-all-in-one.seaweedfs:8333"
      bucket: "mattermost"
      secret: mattermost-minio
```

`MM_FILESETTINGS_AMAZONS3SSL: "false"` stays, the in-cluster address is plain HTTP like MinIO's.
The keys do not change, so the `*-minio` ExternalSecrets stay as they are (rename them when MinIO is gone).

Merge, and right after the app has restarted run the copy Job once more for that bucket.
It picks up what the app wrote to MinIO between the first copy and the switch.

Test: mlflow, open an old run and download an artifact, then log a new run with an artifact.
Mattermost, open an old image in a channel, then upload a new file.

### 4. Rollback

Revert the commit from step 3. MinIO still has everything up to the switch. Files written to SeaweedFS
after the switch are missing there; copy them back by running the Job with source and target swapped
(`seaweedfs:` to `minio:` in its last two commands).

### 5. Remove MinIO

When every bucket is switched and nothing has used MinIO for a few weeks (check its logs):
remove `base/templates/minio.yaml` and `minio/`, delete the `minio` namespace (this deletes its PVC and data),
remove the Cloudflare record `minio.berlin-united.com` and `console.berlin-united.com`,
and rename the GitLab variables and ExternalSecrets from `MINIO_*` / `*-minio`.

## Settings left at the chart defaults, on purpose

- No admin UI: the chart's `admin` component is a separate pod with its own login. `weed shell` in the pod does the same:
  `kubectl -n seaweedfs exec -it deploy/seaweedfs-all-in-one -- weed shell` (`s3.bucket.list`, `volume.list`, `fs.du /buckets`).
- No TLS/JWT between the SeaweedFS parts (`enableSecurity`): they talk inside one pod.
- Resources: requests 500m CPU / 1 GiB, limits 2 CPU / 2 GiB.
- No NetworkPolicy, like the other apps in the cluster.
- The chart always renders a Secret `seaweedfs-sftp-secret` with random passwords, even with SFTP off. Nothing uses it.
