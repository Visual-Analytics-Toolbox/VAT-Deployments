# Restore the example backups into a local Postgres (Docker)

`restore-local.sh` builds an image from the **same Postgres image the cluster runs**, restores the
newest base backup (or the one for a point in time) from SeaweedFS into a Docker volume, replays the
archived WAL, and leaves a normal Postgres running on `127.0.0.1:5432`. The cluster and the bucket are
not changed: the local server only reads.

| File | What it is |
|---|---|
| `restore-local.sh` | Run this on your machine. Builds, starts, waits until the restore is done. |
| `Dockerfile` | `FROM` the cluster's image (passed in by the script), plus barman-cloud if that image has none |
| `entrypoint.sh` | Runs in the container: on an empty volume restore + recovery config, then `postgres` |

## Needs

- Docker (BuildKit, the default since Docker 23).
- The bucket's keys: GitLab variables `SEAWEEDFS_CNPG_BACKUP_EXAMPLE_ACCESS_KEY` and `_SECRET_KEY`
  (the admin keys work too).
- `kubectl` access to the cluster, so the script can read the Postgres image. Without it, set `PG_IMAGE`.
- Network access to `https://s3.berlin-united.com`. If that does not work from your machine, use a port-forward (below).

## Run

```bash
cd cnpg-backup-example/local-restore
export AWS_ACCESS_KEY_ID=...        # SEAWEEDFS_CNPG_BACKUP_EXAMPLE_ACCESS_KEY
export AWS_SECRET_ACCESS_KEY=...    # SEAWEEDFS_CNPG_BACKUP_EXAMPLE_SECRET_KEY

./restore-local.sh                                          # latest archived state
TARGET_TIME="2026-12-12 10:00:00+00" ./restore-local.sh     # point in time, UTC

psql -h 127.0.0.1 -p 5432 -U postgres app
```

Restore again (for example another point in time): remove the old one first, the script never overwrites it.

```bash
docker rm -f cnpg-backup-example-local && docker volume rm cnpg-backup-example-local-data
```

Settings (environment variables, all optional):

| Variable | Default | Meaning |
|---|---|---|
| `PG_IMAGE` | read from the cluster (`.status.image`) | Postgres image to build on. Must be the same major version as the backup. |
| `TARGET_TIME` | empty = latest | Stop replaying WAL at this time (with time zone). Must be after the end of the oldest kept base backup. |
| `BACKUP_ID` | `auto` | Base backup to start from. `auto` takes the newest one (before `TARGET_TIME`, if set). IDs: first lines of `docker logs`. |
| `S3_ENDPOINT` | `https://s3.berlin-united.com` | S3 endpoint |
| `BUCKET` / `SERVER_NAME` | `cnpg-backup-example` / `cnpg-backup-example` | Bucket and folder (= cluster name). For a restored cluster with a new `serverName`, set that. |
| `LOCAL_PORT` | `5432` | Port on 127.0.0.1 |

Without the public endpoint, through the cluster instead:

```bash
kubectl -n seaweedfs port-forward svc/seaweedfs-all-in-one 8333:8333 &
S3_ENDPOINT=http://host.docker.internal:8333 ./restore-local.sh
```

## What happens

1. `barman-cloud-backup-list` prints the base backups in the bucket.
2. `barman-cloud-restore` downloads and unpacks the chosen base backup into the volume.
3. The CNPG config files in the backup (`postgresql.conf`, `custom.conf`, `override.conf`, `pg_hba.conf`, ...)
   point at certificates and programs of the Kubernetes pod, so they are replaced by a small local config:
   `restore_command` fetches WAL with `barman-cloud-wal-restore`, `recovery_target_time` if set,
   `recovery_target_action = promote`, `hot_standby = off` (CNPG's larger `max_worker_processes` etc. would
   otherwise stop the recovery), no `archive_command` (nothing is ever written to the bucket),
   and `trust` logins (the port is only on 127.0.0.1).
4. Postgres starts in recovery, replays WAL up to the target or the last archived file, and becomes a normal server.

Lines like `ERROR: WAL file 000000010000000000000005 ... does not exist` or `... 00000002.history ... does not exist`
in `docker logs` are normal: that is how Postgres finds the end of the archive.

The restored copy is a separate server: changes in it go nowhere, and the cluster knows nothing about it.

## Tested

Not against the real cluster (no access from where this was written). Tested end to end with SeaweedFS 4.57
and a Postgres configured like CNPG (`custom.conf` include with `ssl` and `max_worker_processes = 32`,
archiving with `barman-cloud-wal-archive --gzip`, `barman-cloud-backup --gzip`, barman 3.20.1):
latest restore, point in time restore (stopped before the later transaction), restart of the restored
container, and wrong keys (script stops and shows the error). The CNPG image itself could not be pulled
there, so the test used an Ubuntu Postgres 16 image with the CNPG uid 26; that also exercised the
"install barman-cloud" branch of the `Dockerfile`.
