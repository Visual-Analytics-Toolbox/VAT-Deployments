# Keycloak
Chart: https://artifacthub.io/packages/helm/codecentric/keycloakx

Keycloak is the SSO for oauth2-proxy (labelstudio and every app behind the `oauth-proxy` middlewares),
kaneo, vaultwarden and vat-backend. If Keycloak is down, nobody can log in to those apps.

The database is the CNPG cluster `keycloak-postgres` (`templates/pgcluster.yaml`). It has no scheduled
backup, so take one by hand before every upgrade (see below).

The Keycloak version is the chart's `appVersion`; `values.yaml` does not pin `image.tag`.
The chart tarball is not committed: Argo CD downloads the version from `Chart.yaml`. For a local render:
```bash
helm dependency build
helm template keycloak . -n keycloak -f values.yaml
```

## Upgrading Keycloak
Read the "Upgrading" section of the chart README and the Keycloak upgrade notes
(https://www.keycloak.org/docs/latest/upgrading/index.html) for every minor version you skip.

Every Keycloak minor release changes the database schema. Keycloak migrates it automatically on the first
start of the new version, and **the migration cannot be undone**: an older Keycloak must not run against the
migrated database. The only way back is to restore the backup taken before the upgrade.

We run one replica, and the StatefulSet's update strategy plus the chart's pod anti-affinity mean the old pod
is stopped before the new one starts, so the old and the new version never run side by side.
Expect a few minutes of downtime while the new pod starts and migrates the database.

### Before merging
```bash
# Which version runs now (write it down for the rollback)
kubectl get sts -n keycloak keycloak-keycloakx -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'

# PostgreSQL major version: Keycloak 26.5+ needs PostgreSQL 14 or newer
kubectl exec -n keycloak keycloak-postgres-1 -c postgres -- psql -tAc 'show server_version'

# Backup of the whole keycloak database (custom format, for pg_restore)
kubectl exec -n keycloak keycloak-postgres-1 -c postgres -- pg_dump -Fc -d keycloak > keycloak-$(date +%F).dump
# Check that the dump is readable and not empty
pg_restore -l keycloak-$(date +%F).dump | head
```
The dump holds password hashes and client secrets: keep it somewhere private and delete it once the
upgrade has been stable for a while.

`keycloak-postgres-1` is the primary when the cluster has one instance; check with
`kubectl get cluster -n keycloak keycloak-postgres` if that ever changes.

### After merging
```bash
kubectl get pods -n keycloak -w                        # keycloak-keycloakx-0 restarts once
kubectl logs -n keycloak keycloak-keycloakx-0 -f       # schema migration, then "Keycloak ... started"
```
Then check that logins still work:
- the admin console: https://keycloak.berlin-united.com/auth/admin
- an app behind oauth2-proxy (labelstudio), kaneo and vaultwarden

New `WARN` lines about client settings (for example "Full Scope Allowed") are deprecation notices, not errors.

### Rollback
Only needed if the new version does not work. Reverting the commit alone is **not** enough, because the old
Keycloak would start against the already migrated database.
```bash
# 1. Stop Keycloak so nothing writes to the database
kubectl scale sts -n keycloak keycloak-keycloakx --replicas=0

# 2. Replace the database with the backup
kubectl exec -n keycloak keycloak-postgres-1 -c postgres -- dropdb keycloak
kubectl exec -n keycloak keycloak-postgres-1 -c postgres -- createdb -O keycloak keycloak
kubectl exec -i -n keycloak keycloak-postgres-1 -c postgres -- pg_restore -d keycloak < keycloak-<date>.dump
```
3. Revert the upgrade commit on `main`. Argo CD syncs the old chart, which brings back the old image and
   sets the StatefulSet back to one replica.

Anything changed in Keycloak between the upgrade and the restore (new users, password changes, sessions)
is lost; users have to log in again.
