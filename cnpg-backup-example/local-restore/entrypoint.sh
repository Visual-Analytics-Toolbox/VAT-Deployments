#!/bin/bash
# Runs in the container. On the first start (empty volume) it restores the newest base
# backup (or the one for TARGET_TIME) from S3 and sets Postgres up to replay the archived
# WAL; then, and on every later start, it runs Postgres.
set -euo pipefail

: "${AWS_ACCESS_KEY_ID:?set AWS_ACCESS_KEY_ID}"
: "${AWS_SECRET_ACCESS_KEY:?set AWS_SECRET_ACCESS_KEY}"
S3_ENDPOINT=${S3_ENDPOINT:-https://s3.berlin-united.com}
BUCKET=${BUCKET:-cnpg-backup-example}
# Folder in the bucket = name of the cluster that wrote the backups
SERVER_NAME=${SERVER_NAME:-cnpg-backup-example}
# Empty: replay all archived WAL (latest state). Else a time like "2026-12-12 10:00:00+00".
TARGET_TIME=${TARGET_TIME:-}
# "auto": newest base backup, or with TARGET_TIME the newest one that ended before it.
BACKUP_ID=${BACKUP_ID:-auto}

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "== Backups in s3://$BUCKET/$SERVER_NAME/"
  barman-cloud-backup-list --endpoint-url "$S3_ENDPOINT" "s3://$BUCKET" "$SERVER_NAME"

  target_args=()
  if [ -n "$TARGET_TIME" ]; then target_args=(--target-time "$TARGET_TIME"); fi

  echo "== Restoring base backup ($BACKUP_ID${TARGET_TIME:+, target time $TARGET_TIME})"
  barman-cloud-restore --endpoint-url "$S3_ENDPOINT" "${target_args[@]}" \
    "s3://$BUCKET" "$SERVER_NAME" "$BACKUP_ID" "$PGDATA"
  chmod 700 "$PGDATA"

  # The backup holds CNPG's config files. They point at certificates and programs that
  # only exist in the Kubernetes pod, so replace them with a minimal local config.
  rm -f "$PGDATA/custom.conf" "$PGDATA/override.conf"
  : > "$PGDATA/postgresql.auto.conf"
  : > "$PGDATA/pg_ident.conf"
  cat > "$PGDATA/postgresql.conf" <<CONF
listen_addresses = '*'
# The image's default socket folder may belong to another uid (CNPG images change the
# postgres uid to 26), so put the socket where everyone can write.
unix_socket_directories = '/tmp'
# Fetch archived WAL files from the bucket while recovering. Only reads; there is no
# archive_command, so this copy never writes to the bucket.
restore_command = 'barman-cloud-wal-restore --endpoint-url $S3_ENDPOINT s3://$BUCKET $SERVER_NAME %f %p'
${TARGET_TIME:+recovery_target_time = '$TARGET_TIME'}
# When the target (or the end of the archive) is reached, become a normal server.
recovery_target_action = 'promote'
# CNPG runs with larger limits (e.g. max_worker_processes = 32) than the Postgres
# defaults. With hot_standby on, recovery would stop on those differences. We do not
# need to read during recovery, so turn it off.
hot_standby = off
CONF
  # Local only: restore-local.sh publishes the port on 127.0.0.1 only. CNPG gives the
  # postgres user no password, so trust is the simple way in.
  cat > "$PGDATA/pg_hba.conf" <<'CONF'
local all all trust
host  all all all trust
CONF
  # Start in recovery mode (replay WAL, then promote and delete this file).
  touch "$PGDATA/recovery.signal"
  echo "== Starting Postgres, it now replays WAL from the bucket"
fi

exec postgres -D "$PGDATA"
