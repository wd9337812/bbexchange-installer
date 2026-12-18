#!/bin/sh
set -eu

COMPOSE_FILE="${1:-deploy/docker-compose.prod.yml}"
ENV_FILE="${2:-.env.prod}"
BACKUP_ROOT="${BACKUP_ROOT:-apps/backend/data/backups}"
KEEP_COUNT="${BACKUP_KEEP_COUNT:-10}"
POSTGRES_SERVICE="${POSTGRES_SERVICE:-postgres}"

if [ ! -f "$ENV_FILE" ]; then
  echo "env file not found: $ENV_FILE"
  exit 1
fi

set -a
. "./$ENV_FILE"
set +a

SERVICES="$(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config --services 2>/dev/null || true)"
if ! printf '%s\n' "$SERVICES" | grep -qx "$POSTGRES_SERVICE"; then
  if printf '%s\n' "$SERVICES" | grep -qx "postgres_admin"; then
    POSTGRES_SERVICE="postgres_admin"
  fi
fi
HAS_BTCPAY_POSTGRES=false
if printf '%s\n' "$SERVICES" | grep -qx "postgres_btcpay"; then
  HAS_BTCPAY_POSTGRES=true
fi

# BBX_UPGRADE_PAIRS_V1. No wildcard deletion in the shared user backup directory.
TS="$(date +%Y%m%d_%H%M%S)"
PAIR_ROOT=
if [ "${BBX_UPGRADE_BACKUP:-0}" = 1 ] || [ "$COMPOSE_FILE" = "deploy/docker-compose.image.yml" ]; then
  umask 077
  case "$KEEP_COUNT" in ''|*[!0-9]*|0*) echo 'invalid backup retention';exit 1;; esac
  PAIR_ROOT="$BACKUP_ROOT/upgrade"
  [ ! -L "$BACKUP_ROOT" ] && [ ! -L "$PAIR_ROOT" ] || exit 1
  mkdir -p "$PAIR_ROOT"
  STAGE="$(mktemp -d "$PAIR_ROOT/.pending_${TS}_XXXXXX")"
  BACKUP_ROOT="$STAGE"
fi
mkdir -p "$BACKUP_ROOT/postgres" "$BACKUP_ROOT/files"

sql_escape_literal() {
  printf "%s" "$1" | sed "s/'/''/g"
}

ensure_app_identity() {
  APP_USER="${POSTGRES_USER:-bb}"
  APP_DB="${POSTGRES_DB:-bbexchange}"
  APP_PASS="${POSTGRES_PASSWORD:-bb_change_me}"
  APP_USER_ESC="$(sql_escape_literal "$APP_USER")"
  APP_DB_ESC="$(sql_escape_literal "$APP_DB")"
  APP_PASS_ESC="$(sql_escape_literal "$APP_PASS")"

  if docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T "$POSTGRES_SERVICE" \
    sh -lc "PGPASSWORD='${APP_PASS}' psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -U '${APP_USER}' -d '${APP_DB}' -c 'select 1;' >/dev/null" >/dev/null 2>&1; then
    return
  fi

  echo "db_backup: app db credential mismatch detected, repairing role/db mapping..."
  SUPERUSER_ROLE="${POSTGRES_SUPERUSER:-${POSTGRES_USER:-bb}}"
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T "$POSTGRES_SERVICE" \
    psql -v ON_ERROR_STOP=1 -U "${SUPERUSER_ROLE}" -d postgres <<EOF >/dev/null
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='${APP_USER_ESC}') THEN
    EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', '${APP_USER_ESC}', '${APP_PASS_ESC}');
  ELSE
    EXECUTE format('ALTER ROLE %I WITH LOGIN PASSWORD %L', '${APP_USER_ESC}', '${APP_PASS_ESC}');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_database WHERE datname='${APP_DB_ESC}') THEN
    EXECUTE format('CREATE DATABASE %I OWNER %I', '${APP_DB_ESC}', '${APP_USER_ESC}');
  END IF;
  EXECUTE format('GRANT ALL PRIVILEGES ON DATABASE %I TO %I', '${APP_DB_ESC}', '${APP_USER_ESC}');
END
\$\$;
EOF
}

if [ "${STORAGE_MODE:-postgres}" = "postgres" ]; then
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d "$POSTGRES_SERVICE" >/dev/null
  if [ "$HAS_BTCPAY_POSTGRES" = "true" ]; then
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d postgres_btcpay >/dev/null
  fi
  READY=false
  echo "db_backup: waiting for postgres readiness..."
  i=0
  while [ $i -lt 60 ]; do
    if docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T "$POSTGRES_SERVICE" \
      pg_isready -U "${POSTGRES_USER:-bb}" -d "${POSTGRES_DB:-bbexchange}" >/dev/null 2>&1; then
      READY=true
      break
    fi
    i=$((i+1))
    sleep 2
  done
  if [ "$READY" != "true" ]; then
    echo "db_backup: postgres is not ready"
    exit 1
  fi
  echo "db_backup: checking database connection..."
  ensure_app_identity
  echo "db_backup: postgres dump..."
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T "$POSTGRES_SERVICE" \
    sh -lc "PGPASSWORD='${POSTGRES_PASSWORD:-bb_change_me}' pg_dump -h 127.0.0.1 -U '${POSTGRES_USER:-bb}' -d '${POSTGRES_DB:-bbexchange}' -Fc" \
    > "$BACKUP_ROOT/postgres/pg_${TS}.dump"

  if [ "$HAS_BTCPAY_POSTGRES" = "true" ] && [ "${BTCPAY_ENABLE:-true}" = "true" ]; then
    BTCPAY_DB_USER="${BTCPAY_DB_USER:-btcpay}"
    BTCPAY_DB_PASSWORD="${BTCPAY_DB_PASSWORD:-btcpay_change_me}"
    BTCPAY_DB_NAME="${BTCPAY_DB_NAME:-btcpayserver}"
    echo "db_backup: btcpay postgres dump..."
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T postgres_btcpay \
      sh -lc "PGPASSWORD='${BTCPAY_DB_PASSWORD}' pg_dump -h 127.0.0.1 -U '${BTCPAY_DB_USER}' -d '${BTCPAY_DB_NAME}' -Fc" \
      > "$BACKUP_ROOT/postgres/btcpay_${TS}.dump" || true
  fi
fi

echo "db_backup: file snapshot..."
tar -czf "$BACKUP_ROOT/files/data_${TS}.tar.gz" \
  --exclude='apps/backend/data/backups' \
  --exclude="$BACKUP_ROOT" \
  apps/backend/data
if [ -n "$PAIR_ROOT" ]; then
  [ "${STORAGE_MODE:-postgres}" = postgres ] || { echo 'file-only backup retained without rotation';exit 0; }
  tar -tzf "$STAGE/files/data_${TS}.tar.gz" >/dev/null
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" exec -T "$POSTGRES_SERVICE" \
    pg_restore --list < "$STAGE/postgres/pg_${TS}.dump" >/dev/null
  (cd "$STAGE" && printf '%s\n' "${IMAGE_TAG:-unknown}" > version &&
    sha256sum "postgres/pg_${TS}.dump" "files/data_${TS}.tar.gz" version > SHA256SUMS && sha256sum -c SHA256SUMS)
  [ ! -e "$PAIR_ROOT/$TS" ] || exit 1
  mv "$STAGE" "$PAIR_ROOT/$TS"
  # Only rotate our own complete, verified pairs. An existing backup can be pinned with KEEP.
  count=0
  for stamp in $(find "$PAIR_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -E '^[0-9]{8}_[0-9]{6}$' | sort -r); do
    dir="$PAIR_ROOT/$stamp"
    [ -f "$dir/SHA256SUMS" ] && [ ! -L "$dir" ] && [ ! -L "$dir/postgres" ] && [ ! -L "$dir/files" ] || continue
    [ -s "$dir/postgres/pg_${stamp}.dump" ] && [ -s "$dir/files/data_${stamp}.tar.gz" ] || continue
    [ ! -L "$dir/version" ] && [ ! -L "$dir/SHA256SUMS" ] && [ ! -L "$dir/postgres/pg_${stamp}.dump" ] && [ ! -L "$dir/files/data_${stamp}.tar.gz" ] || continue
    if [ "$count" -lt "$KEEP_COUNT" ]; then
      count=$((count+1))
      continue
    fi
    count=$((count+1))
    [ "$count" -gt "$KEEP_COUNT" ] && [ "$stamp" != "$TS" ] && [ ! -e "$dir/KEEP" ] && [ ! -e "$dir/RESTORING" ] || continue
    [ ! -e "$dir/postgres/btcpay_${stamp}.dump" ] || continue
    version=$(cat "$dir/version" 2>/dev/null || true)
    echo "$version" | grep -Eq '^sha-[0-9a-f]{10,40}$' || continue
    protected=false
    for ptr in current_verified_image_tag previous_verified_image_tag last_good_image_tag update_attempt; do
      path="apps/backend/data/$ptr.txt"
      if [ ! -s "$path" ] || ! grep -Eq '^sha-[0-9a-f]{10,40}$' "$path" || grep -Fxq "$version" "$path"; then protected=true; fi
    done
    [ "$protected" = false ] || continue
    (cd "$dir" && sha256sum "postgres/pg_${stamp}.dump" "files/data_${stamp}.tar.gz" version | cmp -s - SHA256SUMS) || continue
    rm -- "$dir/postgres/pg_${stamp}.dump" "$dir/files/data_${stamp}.tar.gz" "$dir/version" "$dir/SHA256SUMS"
    rmdir "$dir/postgres" "$dir/files" "$dir" 2>/dev/null || true
  done
fi
echo "db_backup: done"
