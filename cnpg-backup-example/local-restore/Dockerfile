# Local copy of the cnpg-backup-example database, restored from its backups in SeaweedFS.
# Built and started by restore-local.sh, see README.md next to this file.

# The image the cluster runs (kubectl -n cnpg-backup-example get cluster cnpg-backup-example
# -o jsonpath='{.status.image}'), so the local Postgres has exactly the same version.
# A backup can only be restored with the same major version. restore-local.sh reads the
# image from the cluster and passes it here; this default is the one CNPG 1.31 uses.
ARG PG_IMAGE=ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie
FROM ${PG_IMAGE}

USER root

# The restore needs barman-cloud-restore and barman-cloud-wal-restore. The CNPG "system"
# images (like the default above) already have them. The smaller "minimal" and "standard"
# images do not, so install barman with its S3 support only if they are missing.
# 3.20.1 is the version in the current CNPG system images. barman needs psycopg2, taken
# from Debian/Ubuntu like the CNPG images do (pip would have to compile it).
ARG BARMAN_VERSION=3.20.1
RUN if ! command -v barman-cloud-restore >/dev/null; then \
      apt-get update && \
      apt-get install -y --no-install-recommends python3-pip python3-psycopg2 && \
      PIP_BREAK_SYSTEM_PACKAGES=1 pip3 install --no-cache-dir "barman[cloud]==${BARMAN_VERSION}" && \
      rm -rf /var/lib/apt/lists/*; \
    fi

COPY --chmod=755 entrypoint.sh /usr/local/bin/restore-entrypoint.sh

# Folder for the Docker volume, owned by the image's postgres user (uid 26 in CNPG images).
# A new named volume takes over this owner, so the restore can write into it.
RUN install -d -o 26 -m 700 /var/lib/postgresql/data

USER 26
ENV PGDATA=/var/lib/postgresql/data/pgdata
EXPOSE 5432
ENTRYPOINT ["/usr/local/bin/restore-entrypoint.sh"]
