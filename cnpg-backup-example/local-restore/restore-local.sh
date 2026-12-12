#!/usr/bin/env bash
# Restore the cnpg-backup-example backups from SeaweedFS into a local Postgres in Docker.
#
#   export AWS_ACCESS_KEY_ID=...        # SEAWEEDFS_CNPG_BACKUP_EXAMPLE_ACCESS_KEY from GitLab
#   export AWS_SECRET_ACCESS_KEY=...    # SEAWEEDFS_CNPG_BACKUP_EXAMPLE_SECRET_KEY
#   ./restore-local.sh                                         # latest state
#   TARGET_TIME="2026-12-12 10:00:00+00" ./restore-local.sh    # point in time (UTC)
#
# Optional: PG_IMAGE (default: read from the cluster with kubectl), S3_ENDPOINT, BUCKET,
# SERVER_NAME, BACKUP_ID, LOCAL_PORT (default 5432). See README.md.
set -euo pipefail
cd "$(dirname "$0")"

NAME=cnpg-backup-example-local
VOLUME=$NAME-data
LOCAL_PORT=${LOCAL_PORT:-5432}

: "${AWS_ACCESS_KEY_ID:?export AWS_ACCESS_KEY_ID (the bucket's access key)}"
: "${AWS_SECRET_ACCESS_KEY:?export AWS_SECRET_ACCESS_KEY (the bucket's secret key)}"

# Same Postgres image as the cluster, so the same version.
if [ -z "${PG_IMAGE:-}" ]; then
  PG_IMAGE=$(kubectl -n cnpg-backup-example get cluster cnpg-backup-example \
    -o jsonpath='{.status.image}' 2>/dev/null || true)
  if [ -z "$PG_IMAGE" ]; then
    echo "Could not read the image from the cluster (no kubectl access?)." >&2
    echo "Set PG_IMAGE to the cluster's image, e.g. PG_IMAGE=ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie" >&2
    exit 1
  fi
fi
echo "== Postgres image: $PG_IMAGE"

# A restore only runs into an empty volume. Do not silently reuse or delete an old one.
if docker container inspect "$NAME" >/dev/null 2>&1 || docker volume inspect "$VOLUME" >/dev/null 2>&1; then
  echo "A local restore exists already. Remove it first to restore again:" >&2
  echo "  docker rm -f $NAME && docker volume rm $VOLUME" >&2
  exit 1
fi

docker build --build-arg PG_IMAGE="$PG_IMAGE" -t "$NAME" .

# -e VAR without a value copies it from this shell, so the keys do not show up in `ps`.
# The port is published on 127.0.0.1 only, because the local server trusts every login.
# host.docker.internal lets S3_ENDPOINT point at a `kubectl port-forward` on this machine
# (built into Docker Desktop, this line adds it on Linux).
docker run -d --name "$NAME" \
  -p "127.0.0.1:$LOCAL_PORT:5432" \
  -v "$VOLUME:/var/lib/postgresql/data" \
  --add-host=host.docker.internal:host-gateway \
  -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY \
  -e S3_ENDPOINT -e BUCKET -e SERVER_NAME -e TARGET_TIME -e BACKUP_ID \
  "$NAME" >/dev/null

echo "== Restoring, follow with: docker logs -f $NAME"
# Ready = accepts connections and is out of recovery (all WAL up to the target replayed).
for _ in $(seq 1 360); do
  if ! docker container inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null | grep -q true; then
    echo "The container stopped. Its log:" >&2
    docker logs --tail 50 "$NAME" >&2
    echo "Fix the cause, then remove the half-done restore and run again:" >&2
    echo "  docker rm -f $NAME && docker volume rm $VOLUME" >&2
    exit 1
  fi
  if [ "$(docker exec "$NAME" psql -h /tmp -U postgres -Atqc 'select pg_is_in_recovery()' 2>/dev/null)" = "f" ]; then
    echo "== Done. Restored database (all users trusted, local only):"
    echo "   psql -h 127.0.0.1 -p $LOCAL_PORT -U postgres app"
    echo "   Stop: docker stop $NAME    Start again: docker start $NAME"
    echo "   Remove: docker rm -f $NAME && docker volume rm $VOLUME"
    exit 0
  fi
  sleep 5
done
echo "Still not done after 30 minutes. Check: docker logs $NAME" >&2
exit 1
