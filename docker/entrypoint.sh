#!/usr/bin/env bash
# PoultryOS all-in-one container entrypoint.
#
# On every start:  PostgreSQL → app role/database → prisma migrate deploy → Next.js → cron loop.
# On first start:  also generates secrets, creates plans + the super admin, and seeds the
#                  SAFI demo in the background (skip with SEED_SKIP_DEMO=1).
#
# Everything persistent lives under /data (mount a volume there):
#   /data/postgres     database files
#   /data/uploads      uploaded documents
#   /data/secrets.env  generated APP_ENCRYPTION_KEY, CRON_SECRET and database password
set -Eeuo pipefail

log() { printf '[poultryos] %s\n' "$*"; }

DATA_DIR=/data
PGDATA="$DATA_DIR/postgres"
PGSOCK=/run/postgresql
SECRETS_FILE="$DATA_DIR/secrets.env"
DB_NAME=poultryos
DB_USER=poultryos
export UPLOAD_DIR="$DATA_DIR/uploads"
export PORT="${PORT:-3000}"

PG_PID="" APP_PID="" CRON_PID=""

# ── Shutdown: stop the app first, then PostgreSQL cleanly (also on any startup error) ──
cleanup() {
  local code=$?
  trap - EXIT TERM INT
  set +e
  [ -n "$CRON_PID" ] && kill -TERM "$CRON_PID" 2>/dev/null
  if [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null; then
    log "stopping app"
    kill -TERM "$APP_PID"
    wait "$APP_PID" 2>/dev/null
  fi
  if [ -n "$PG_PID" ] && kill -0 "$PG_PID" 2>/dev/null; then
    log "stopping PostgreSQL"
    kill -INT "$PG_PID" # fast shutdown
    wait "$PG_PID" 2>/dev/null
  fi
  exit "$code"
}
trap cleanup EXIT
trap 'exit 0' TERM INT

# Hosting panels often keep the quotes from a .env file (KEY="value") as part of the value.
unquote() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  if [[ ${#v} -ge 2 && ( ( "$v" == \"*\" ) || ( "$v" == \'*\' ) ) ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s' "$v"
}
for name in APP_URL APP_ENCRYPTION_KEY CRON_SECRET SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASSWORD SMTP_FROM SEED_ADMIN_EMAIL SEED_ADMIN_PASSWORD; do
  if [ -n "${!name:-}" ]; then export "$name=$(unquote "${!name}")"; fi
done

# ── Directories and ownership (volumes may arrive owned by root) ──
mkdir -p "$PGDATA" "$UPLOAD_DIR" "$PGSOCK"
chown postgres:postgres "$PGDATA" "$PGSOCK"
chmod 700 "$PGDATA"
find "$PGDATA" \! -user postgres -exec chown postgres:postgres {} +
find "$UPLOAD_DIR" \! -user node -exec chown node:node {} +

# ── One container per data volume ──
# If a deploy ever starts the new container before the old one has stopped, the new one waits
# here instead of starting a second PostgreSQL on the same files (which would corrupt them).
exec 9>"$DATA_DIR/.lock"
if ! flock -n 9; then
  log "another container is still using $DATA_DIR; waiting up to ${DATA_LOCK_WAIT:-90}s for it to stop"
  flock -w "${DATA_LOCK_WAIT:-90}" 9 || { log "$DATA_DIR is still in use; refusing to start a second database on it"; exit 1; }
fi

# ── Secrets: environment wins, else the stored value, else a new random one; always persisted ──
umask 077
touch "$SECRETS_FILE"
stored() { sed -n "s/^$1=//p" "$SECRETS_FILE" | tail -n 1; }
resolve_secret() {
  local name=$1 value="${!1:-}"
  [ -n "$value" ] || value="$(stored "$name")"
  if [ -z "$value" ]; then
    value="$(openssl rand -hex 32)"
    log "generated $name (stored in $SECRETS_FILE)"
  fi
  printf -v "$name" '%s' "$value"
  export "$name"
}
resolve_secret APP_ENCRYPTION_KEY
resolve_secret CRON_SECRET
DB_PASSWORD="$(stored DB_PASSWORD)"
[ -n "$DB_PASSWORD" ] || DB_PASSWORD="$(openssl rand -hex 24)"
printf 'APP_ENCRYPTION_KEY=%s\nCRON_SECRET=%s\nDB_PASSWORD=%s\n' "$APP_ENCRYPTION_KEY" "$CRON_SECRET" "$DB_PASSWORD" >"$SECRETS_FILE"
umask 022

if [ -z "${APP_URL:-}" ]; then
  export APP_URL="http://localhost:$PORT"
  log "APP_URL is not set; email links will use $APP_URL (set -e APP_URL=https://your-domain)"
fi

# ── PostgreSQL ──
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  log "initialising PostgreSQL in $PGDATA"
  gosu postgres initdb -D "$PGDATA" --username=postgres --encoding=UTF8 --locale=C.UTF-8 \
    --auth-local=peer --auth-host=scram-sha-256 >/dev/null
fi

log "starting PostgreSQL"
# Listens on 127.0.0.1 only: the database is never reachable from outside the container.
gosu postgres postgres -D "$PGDATA" -c listen_addresses=127.0.0.1 -c port=5432 \
  -c unix_socket_directories="$PGSOCK" &
PG_PID=$!
for _ in $(seq 1 60); do
  gosu postgres pg_isready -q -h "$PGSOCK" && break
  kill -0 "$PG_PID" 2>/dev/null || { log "PostgreSQL failed to start"; exit 1; }
  sleep 1
done
gosu postgres pg_isready -q -h "$PGSOCK" || { log "PostgreSQL did not become ready"; exit 1; }

# The app role must NOT be a superuser and must NOT have BYPASSRLS,
# otherwise row-level security (tenant isolation) is skipped.
gosu postgres psql -h "$PGSOCK" -U postgres -d postgres -q -v ON_ERROR_STOP=1 -v pw="$DB_PASSWORD" <<'SQL' >/dev/null
SELECT 'CREATE ROLE poultryos LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'poultryos') \gexec
ALTER ROLE poultryos WITH LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE PASSWORD :'pw';
SELECT 'CREATE DATABASE poultryos OWNER poultryos' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'poultryos') \gexec
SQL

if [ -n "${DATABASE_URL:-}" ]; then
  log "ignoring DATABASE_URL from the environment; this image uses its built-in database"
fi
export DATABASE_URL="postgresql://$DB_USER:$DB_PASSWORD@127.0.0.1:5432/$DB_NAME?schema=public&connection_limit=${DB_CONNECTION_LIMIT:-10}"

# ── Migrations and first-start seed ──
log "applying database migrations"
gosu node node_modules/.bin/prisma migrate deploy

if [ ! -f "$DATA_DIR/.seeded-platform" ]; then
  log "first start: creating subscription plans and the super admin"
  SEED_SKIP_DEMO=1 gosu node node_modules/.bin/tsx prisma/seed.ts | { grep -v -e 'SAFI Demo:' -e 'B2B portal:' || true; }
  touch "$DATA_DIR/.seeded-platform"
fi

# ── App and cron ──
log "starting PoultryOS on port $PORT"
gosu node node_modules/.bin/next start -H 0.0.0.0 -p "$PORT" &
APP_PID=$!

gosu node node docker/cron.mjs &
CRON_PID=$!

if [ "${SEED_SKIP_DEMO:-0}" != "1" ] && [ ! -f "$DATA_DIR/.seeded-demo" ]; then
  log "seeding the SAFI demo in the background (several minutes; the super admin can already log in)"
  (
    if gosu node node_modules/.bin/tsx prisma/seed.ts; then
      touch "$DATA_DIR/.seeded-demo"
      log "demo data ready"
    else
      log "demo seed failed; it will be retried on the next start"
    fi
  ) &
fi

# ── Daily logical backup into /data/backups ──
# A pg_dump file restores cleanly; a file-level copy of a running database may not.
backup_loop() {
  set +e
  local dir="$DATA_DIR/backups" keep="${BACKUP_KEEP:-7}" f
  mkdir -p "$dir" && chown postgres:postgres "$dir" && chmod 700 "$dir"
  rm -f "$dir"/*.tmp
  sleep "${BACKUP_FIRST_DELAY_SECONDS:-3600}"
  while true; do
    f="$dir/poultryos-$(date +%Y%m%d-%H%M).dump"
    if gosu postgres pg_dump -h "$PGSOCK" -U postgres -Fc -f "$f.tmp" "$DB_NAME"; then
      mv "$f.tmp" "$f"
      log "backup written: $f"
      ls -1t "$dir"/poultryos-*.dump | tail -n +"$((keep + 1))" | xargs -r rm -f
    else
      rm -f "$f.tmp"
      log "backup failed"
    fi
    sleep "${BACKUP_INTERVAL_SECONDS:-86400}"
  done
}
if [ "${BACKUP_KEEP:-7}" != "0" ]; then backup_loop & fi

# Stop the whole container if PostgreSQL, the app or the cron loop exits.
set +e
wait -n "$PG_PID" "$APP_PID" "$CRON_PID"
code=$?
log "a core process exited (code $code); shutting down"
[ "$code" -eq 0 ] && code=1
exit "$code"
