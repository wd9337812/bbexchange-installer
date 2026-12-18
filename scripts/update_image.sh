#!/usr/bin/env bash
set -Eeuo pipefail

TARGET_TAG="${1:-}"
COMPOSE_FILE="${COMPOSE_FILE:-deploy/docker-compose.image.yml}"
ENV_FILE="${ENV_FILE:-.env.prod}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAST_TAG_FILE="${REPO_DIR}/apps/backend/data/last_good_image_tag.txt"
INSTALLER_RAW_BASE_DEFAULT="https://raw.githubusercontent.com/wd9337812/bbexchange-installer/main"
CHANNEL_BASE_DEFAULT="https://raw.githubusercontent.com/wd9337812/bbexchange-installer/main/release-channel"
REQUIRED_FREE_GB="${REQUIRED_FREE_GB:-6}"
REQUIRED_FREE_INODE_PERCENT="${REQUIRED_FREE_INODE_PERCENT:-10}"
AUTO_CLEANUP="${AUTO_CLEANUP:-true}"
DRY_RUN="${DRY_RUN:-false}"
REQUIRE_NEW_IMAGE="${REQUIRE_NEW_IMAGE:-false}"
CHANNEL_NAME_OVERRIDE=""
ALLOW_STALE_CHANNEL_FALLBACK="${ALLOW_STALE_CHANNEL_FALLBACK:-false}"

cd "${REPO_DIR}"
command -v flock >/dev/null || { echo "[update] flock is required for safe upgrade coordination";exit 34; }
exec 9>"${REPO_DIR}/.bb-update.lock"
recover_stopped_upgrade_clients() {
  local fd pid name state parent cwd start before holder=false recovered=0
  local -A roots=() candidates=() seen=()
  for fd in /proc/[0-9]*/fd/*; do
    [[ "$fd" -ef "${REPO_DIR}/.bb-update.lock" ]] 2>/dev/null || continue
    pid=${fd#/proc/};pid=${pid%%/*};[[ "$pid" != "$$" && -z "${seen[$pid]:-}" ]] || continue
    seen[$pid]=1
    name=$(cat "/proc/$pid/comm" 2>/dev/null) || continue
    [[ "$name" == docker || "$name" == docker-compose ]] || continue
    state=$(awk '/^State:/{print $2}' "/proc/$pid/status" 2>/dev/null) || continue
    parent=$(awk '/^PPid:/{print $2}' "/proc/$pid/status" 2>/dev/null) || continue
    cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null) || continue
    [[ "$state" == T && "$cwd" == "$REPO_DIR" ]] || continue
    # A stopped client from an orphaned upgrade, not a live updater/user job.
    [[ "$name" == docker-compose ]] || tr '\0' ' ' < "/proc/$pid/cmdline" | grep -qE '(^| )compose( |$)' || continue
    candidates[$pid]=$parent
    [[ "$parent" != 1 ]] || roots[$pid]=1
  done
  for pid in "${!candidates[@]}"; do
    parent=${candidates[$pid]};[[ -n "${roots[$pid]:-}" || -n "${roots[$parent]:-}" ]] || continue
    before=$(cat "/proc/$pid/stat" 2>/dev/null) || continue
    start=$(awk '{print $22}' <<< "$before")
    state=$(awk '/^State:/{print $2}' "/proc/$pid/status" 2>/dev/null) || continue
    [[ "$state" == T && "$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)" == "$start" ]] || continue
    holder=false;for fd in /proc/"$pid"/fd/*;do [[ "$fd" -ef "${REPO_DIR}/.bb-update.lock" ]] 2>/dev/null && holder=true;done
    [[ "$holder" == true ]] || continue
    echo "[update] release stopped orphan upgrade client: $pid"
    kill -TERM "$pid" 2>/dev/null || true
    kill -CONT "$pid" 2>/dev/null || true
    recovered=$((recovered+1))
  done
  [[ "$recovered" -gt 0 ]]
}
if ! flock -w 5 9; then
  recover_stopped_upgrade_clients || { echo "[update] another update is running; active clients were left unchanged";exit 34; }
  flock -w 10 9 || { echo "[update] another update is running; active clients were left unchanged";exit 34; }
fi
# The parent alone owns the upgrade lock. No Docker/Compose child inherits it.
docker(){ command docker "$@" 9>&-; }

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "env file not found: ${ENV_FILE}"
  exit 1
fi

get_env_var() {
  local key="$1"
  sed -n "s/^${key}=//p" "${ENV_FILE}" | head -n 1
}

set_env_var() {
  local key="$1"
  local value="$2"
  if grep -q "^${key}=" "${ENV_FILE}"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "${ENV_FILE}"
  else
    echo "${key}=${value}" >> "${ENV_FILE}"
  fi
}

safe_tenant_name() {
  local raw="${1:-}"
  local cleaned
  cleaned="$(printf '%s' "${raw}" | tr -cd 'A-Za-z0-9._-')"
  cleaned="${cleaned#[-_.]}"
  cleaned="${cleaned%% }"
  if [[ -z "${cleaned}" ]]; then
    cleaned="tenant-host"
  fi
  printf '%s' "${cleaned}"
}

extract_host_from_url() {
  local url="${1:-}"
  printf '%s' "${url}" | sed -E 's#^[A-Za-z]+://([^/:]+).*#\1#'
}

resolve_ipv4_for_host() {
  local host="${1:-}"
  local ip=""
  if command -v getent >/dev/null 2>&1; then
    ip="$(getent ahostsv4 "${host}" 2>/dev/null | awk 'NR==1{print $1}')"
  fi
  if [[ -z "${ip}" && -x /usr/bin/getent ]]; then
    ip="$(/usr/bin/getent ahostsv4 "${host}" 2>/dev/null | awk 'NR==1{print $1}')"
  fi
  if [[ -z "${ip}" && "$(command -v dig >/dev/null 2>&1; echo $?)" -eq 0 ]]; then
    ip="$(dig +short "${host}" A | head -n 1)"
  fi
  printf '%s' "${ip}"
}

ensure_control_plane_dns_defaults() {
  local cp_url cp_host cp_ip
  cp_url="$(get_env_var CONTROL_PLANE_BASE_URL)"
  cp_url="${cp_url:-}"

  set_env_var "DOCKER_DNS_1" "${DOCKER_DNS_1:-1.1.1.1}"
  set_env_var "DOCKER_DNS_2" "${DOCKER_DNS_2:-8.8.8.8}"
  if [[ -z "${cp_url}" ]]; then
    return 0
  fi

  cp_host="$(extract_host_from_url "${cp_url}")"
  if [[ -z "${cp_host}" || "${cp_host}" == "${cp_url}" ]]; then
    return 0
  fi

  cp_ip="$(resolve_ipv4_for_host "${cp_host}")"
  if [[ -n "${cp_ip}" ]]; then
    set_env_var "CONTROL_PLANE_DNS_HOST" "${cp_host}"
    set_env_var "CONTROL_PLANE_DNS_IP" "${cp_ip}"
    echo "[update] control-plane mapping: ${cp_host} -> ${cp_ip}"
  else
    echo "[update] WARN: failed to resolve ${cp_host}, keep existing CONTROL_PLANE_DNS_IP"
    if [[ -z "$(get_env_var CONTROL_PLANE_DNS_HOST)" ]]; then
      set_env_var "CONTROL_PLANE_DNS_HOST" "${cp_host}"
    fi
  fi
}

require_control_plane_for_user_mode() {
  local mode cp_url cp_key tenant_code body code host_hint cp_host cp_ip
  mode="$(get_env_var APP_SERVER_MODE)"
  mode="${mode:-user}"
  if [[ "${mode}" != "user" ]]; then
    return 0
  fi
  cp_url="$(get_env_var CONTROL_PLANE_BASE_URL)"
  cp_key="$(get_env_var CONTROL_PLANE_SHARED_KEY)"
  tenant_code="$(get_env_var TENANT_CODE)"

  if [[ -z "${cp_url}" || -z "${cp_key}" ]]; then
    echo "[update] ERROR: user mode requires CONTROL_PLANE_BASE_URL and CONTROL_PLANE_SHARED_KEY in ${ENV_FILE}"
    exit 31
  fi

  if [[ -z "${tenant_code}" ]]; then
    host_hint="$(safe_tenant_name "$(hostname 2>/dev/null || echo tenant)")"
  # Checkout/bootstrap and in-place update cannot assert fresh deployment provenance.
    body="$(curl -sS -m 15 -X POST "${cp_url%/}/api/internal/tenant/register" \
      -H "Content-Type: application/json" \
      -H "X-Control-Plane-Key: ${cp_key}" \
      -H "X-Tenant-Code: bootstrap" \
      -d "{\"tenantName\":\"${host_hint}\"}" || true)"
    tenant_code="$(printf '%s' "${body}" | sed -n 's/.*"tenantCode":"\([^"]*\)".*/\1/p' | head -n 1)"
    if [[ -z "${tenant_code}" ]]; then
      echo "[update] ERROR: auto register tenant failed: ${body}"
      exit 31
    fi
    set_env_var "TENANT_CODE" "${tenant_code}"
    echo "[update] auto registered tenant code: ${tenant_code}"
  fi

  if [[ "${SKIP_CONTROL_PLANE_CHECK:-false}" == "true" ]]; then
    echo "[update] WARN: skip control-plane connectivity check (SKIP_CONTROL_PLANE_CHECK=true)"
    return 0
  fi

  local probe_url
  probe_url="${cp_url%/}/api/internal/subscription/current?tenantCode=${tenant_code}"
  body="$(mktemp)"
  code="$(curl -sS -m 12 -o "${body}" -w "%{http_code}" \
    -H "X-Control-Plane-Key: ${cp_key}" \
    -H "X-Tenant-Code: ${tenant_code}" \
    "${probe_url}" || true)"
  if [[ "${code}" != "200" ]]; then
    cp_host="$(get_env_var CONTROL_PLANE_DNS_HOST)"
    cp_host="${cp_host:-$(extract_host_from_url "${cp_url}")}"
    cp_ip="$(get_env_var CONTROL_PLANE_DNS_IP)"
    if [[ -n "${cp_host}" && -n "${cp_ip}" ]]; then
      echo "[update] probe retry with pinned resolve: ${cp_host} -> ${cp_ip}"
      code="$(curl -sS -m 12 -o "${body}" -w "%{http_code}" \
        --resolve "${cp_host}:443:${cp_ip}" \
        -H "X-Control-Plane-Key: ${cp_key}" \
        -H "X-Tenant-Code: ${tenant_code}" \
        "${probe_url}" || true)"
    fi
  fi
  if [[ "${code}" != "200" ]]; then
    echo "[update] ERROR: control plane probe failed, code=${code}, url=${probe_url}"
    echo "[update] response: $(head -c 300 "${body}" 2>/dev/null || true)"
    rm -f "${body}" >/dev/null 2>&1 || true
    exit 32
  fi
  rm -f "${body}" >/dev/null 2>&1 || true
}

bool_true() {
  local v="${1:-}"
  v="$(echo "${v}" | tr '[:upper:]' '[:lower:]')"
  [[ "${v}" == "1" || "${v}" == "true" || "${v}" == "yes" || "${v}" == "on" ]]
}

check_path_capacity() {
  local path="$1"
  local required_kb="$2"
  local required_inode_percent="$3"
  local label="$4"
  local df_line
  local dfi_line
  local avail_kb
  local inode_total
  local inode_avail
  local inode_free_percent
  df_line="$(df -Pk "${path}" | awk 'NR==2 {print $4}')"
  dfi_line="$(df -Pi "${path}" | awk 'NR==2 {print $2" "$4}')"
  avail_kb="${df_line:-0}"
  inode_total="$(echo "${dfi_line}" | awk '{print $1}')"
  inode_avail="$(echo "${dfi_line}" | awk '{print $2}')"
  inode_total="${inode_total:-0}"
  inode_avail="${inode_avail:-0}"
  if [[ "${inode_total}" -gt 0 ]]; then
    inode_free_percent=$(( inode_avail * 100 / inode_total ))
  else
    inode_free_percent=100
  fi
  echo "[preflight] ${label}: free=$((avail_kb / 1024 / 1024))GB inode_free=${inode_free_percent}%"
  if (( avail_kb < 20*1024*1024 )) || df -Pk "$path" | awk 'NR==2 {exit !($5+0 >= 80)}'; then
    echo "[preflight] WARNING: capacity low on $label. Review disk report before another upgrade."
  fi
  if [[ "${avail_kb}" -lt "${required_kb}" ]]; then
    echo "[preflight] insufficient disk on ${label}"
    return 1
  fi
  if [[ "${inode_free_percent}" -lt "${required_inode_percent}" ]]; then
    echo "[preflight] insufficient inode on ${label}"
    return 1
  fi
  return 0
}

run_preflight_upgrade() {
  local required_kb
  local docker_root
  local risk=0
  required_kb=$(( REQUIRED_FREE_GB * 1024 * 1024 ))
  docker_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  docker_root="${docker_root:-/var/lib/docker}"

  echo "[preflight] required free disk >= ${REQUIRED_FREE_GB}GB, inode free >= ${REQUIRED_FREE_INODE_PERCENT}%"
  docker system df || true
  df -h / "${docker_root}" 2>/dev/null || true
  df -ih / "${docker_root}" 2>/dev/null || true

  check_path_capacity "/" "${required_kb}" "${REQUIRED_FREE_INODE_PERCENT}" "rootfs(/)" || risk=1
  check_path_capacity "${docker_root}" "${required_kb}" "${REQUIRED_FREE_INODE_PERCENT}" "docker(${docker_root})" || risk=1
  local data_root="${REPO_DIR}/apps/backend/data" backup_kb active_kb extra_kb
  if [[ -d "$data_root" ]]; then
    backup_kb=$(find "$data_root/backups" -name 'pg_*.dump' -type f -printf '%s\n' 2>/dev/null | awk '$1>m{m=$1}END{print int(m/1024)}' || true)
    active_kb=$(du -sk --exclude=backups "$data_root" | awk '{print $1}')
    extra_kb=$(( ( ${backup_kb:-0} + ${active_kb:-0} ) * 3 / 2 + 524288 ))
    # Reserve room for both compressed downloads and unpacked layers in addition to the snapshot.
    if [[ $(stat -c %d "$docker_root") == "$(stat -c %d "$data_root")" ]]; then
      extra_kb=$((extra_kb + required_kb))
    fi
    echo "[preflight] backup and image space estimate: $extra_kb KiB"
    check_path_capacity "$data_root" "$extra_kb" "$REQUIRED_FREE_INODE_PERCENT" data || risk=1
  fi
  if [[ "${risk}" -eq 0 ]]; then
    echo "[preflight] capacity check passed."
    return 0
  fi

  if bool_true "${DRY_RUN}"; then
    echo "[preflight] DRY_RUN=true and capacity check failed."
    return 31
  fi

  if ! bool_true "${AUTO_CLEANUP}"; then
    echo "[preflight] AUTO_CLEANUP=false and capacity check failed."
    return 32
  fi

  echo "[preflight] insufficient capacity; refusing host-wide cleanup. Free disk space explicitly before retrying."
  return 32

}

ensure_env_var() {
  local key="$1"
  local value="$2"
  if grep -q "^${key}=" "${ENV_FILE}"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "${ENV_FILE}"
  else
    echo "${key}=${value}" >> "${ENV_FILE}"
  fi
}

ensure_secret_var() {
  local key="$1"
  local current
  current="$(sed -n "s/^${key}=//p" "${ENV_FILE}" | head -n 1)"
  if [[ -z "${current}" ]]; then
    if grep -q "^${key}=" "${ENV_FILE}"; then
      sed -i "s/^${key}=.*/${key}=$(openssl rand -hex 32)/" "${ENV_FILE}"
    else
      echo "${key}=$(openssl rand -hex 32)" >> "${ENV_FILE}"
    fi
  fi
}

ensure_env_var "TZ" "Asia/Shanghai"
ensure_env_var "APP_TIMEZONE" "Asia/Shanghai"
ensure_env_var "NODE_ENV" "production"
ads_api_version="$(get_env_var GOOGLE_ADS_API_VERSION)"
ads_api_version="${ads_api_version%$'\r'}"
if [[ "${ads_api_version}" == \"*\" || "${ads_api_version}" == \'*\' ]]; then
  ads_api_version="${ads_api_version:1:${#ads_api_version}-2}"
fi
if [[ -z "${ads_api_version}" || "${ads_api_version}" =~ ^v([1-9]|1[0-9]|2[0-4])$ ]]; then
  if [[ -n "${ads_api_version}" ]]; then
    cp -p -- "${ENV_FILE}" "${ENV_FILE}.before-google-ads-v25.$(date -u +%Y%m%dT%H%M%SZ).bak"
  fi
  ensure_env_var "GOOGLE_ADS_API_VERSION" "v25"
  echo "[update] Google Ads API -> v25 (API and Worker; old Google Ads scripts must be recopied)."
elif [[ ! "${ads_api_version}" =~ ^v[1-9][0-9]*$ ]]; then
  echo "[update] invalid GOOGLE_ADS_API_VERSION; expected a major version such as v25." >&2
  exit 33
fi
ensure_control_plane_dns_defaults
require_control_plane_for_user_mode
ensure_secret_var "AUTH_SECRET"
ensure_secret_var "CREDENTIAL_SECRET"

INSTALLER_RAW_BASE="$(sed -n 's/^SELF_UPDATE_INSTALLER_RAW_BASE=//p' "${ENV_FILE}" | head -n 1)"
INSTALLER_RAW_BASE="${INSTALLER_RAW_BASE:-${INSTALLER_RAW_BASE_DEFAULT}}"

self_update_ops_assets() {
  if ! command -v curl >/dev/null 2>&1; then
    echo "[update] curl not found, skip ops-assets self-update."
    return 0
  fi
  echo "[update] sync ops assets from public installer: ${INSTALLER_RAW_BASE}"
  mkdir -p deploy scripts
  local tmp
  tmp="$(mktemp)"

  fetch_one() {
    local rel="$1"
    local dst="${REPO_DIR}/${rel}"
    local dir
    dir="$(dirname "${dst}")"
    mkdir -p "${dir}"
    if curl -fsSL "${INSTALLER_RAW_BASE}/${rel}" -o "${tmp}"; then
      mv "${tmp}" "${dst}"
      echo "[update] ${rel} sync ok"
    else
      echo "[update] ${rel} keep local"
    fi
  }

  fetch_one "deploy/docker-compose.image.yml"
  fetch_one "scripts/db_migrate.sh"
  fetch_one "scripts/recover_upgrade_read_locks.sh"
  fetch_one "scripts/wait_runtime_ready.sh"
  fetch_one "scripts/db_backup.sh"
  fetch_one "scripts/bbx_storage.py"
  fetch_one "scripts/rollback_image.sh"
  fetch_one "scripts/update_image.sh"
  fetch_one "scripts/configure_runtime_resources.sh"

  rm -f "${tmp}" >/dev/null 2>&1 || true
  chmod +x scripts/db_migrate.sh scripts/db_backup.sh scripts/rollback_image.sh scripts/update_image.sh >/dev/null 2>&1 || true
}

self_update_ops_assets

if [[ -n "${TARGET_TAG}" && "${TARGET_TAG}" =~ ^[A-Za-z][A-Za-z0-9._-]*$ ]]; then
  case "${TARGET_TAG}" in
    stable|beta|nightly)
      CHANNEL_NAME_OVERRIDE="${TARGET_TAG}"
      TARGET_TAG=""
      ;;
  esac
fi

resolve_target_tag_from_channel() {
  local channel_base channel_name channel_url resolved
  channel_base="$(sed -n 's/^SELF_UPDATE_CHANNEL_BASE=//p' "${ENV_FILE}" | head -n 1)"
  channel_name="$(sed -n 's/^SELF_UPDATE_IMAGE_CHANNEL=//p' "${ENV_FILE}" | head -n 1)"
  channel_url="$(sed -n 's/^SELF_UPDATE_IMAGE_CHANNEL_URL=//p' "${ENV_FILE}" | head -n 1)"
  channel_base="${channel_base:-${CHANNEL_BASE_DEFAULT}}"
  if [[ "${channel_base}" == *"/wd9337812/BBexchange/"* ]]; then
    echo "[update] WARN: private application channel detected, switching to public installer stable channel."
    channel_base="${CHANNEL_BASE_DEFAULT}"
  fi
  channel_name="${CHANNEL_NAME_OVERRIDE:-${channel_name:-stable}}"
  if [[ "${channel_base}" == *"/BBexchange/"* ]]; then
    echo "[update] WARN: SELF_UPDATE_CHANNEL_BASE points to BBexchange (${channel_base})."
    echo "[update] WARN: if BBexchange is private, other users may not fetch release channel."
  fi
  if [[ -z "${channel_url}" ]]; then
    channel_url="${channel_base%/}/${channel_name}"
  elif [[ "${channel_url}" == *"/wd9337812/BBexchange/"* ]]; then
    echo "[update] WARN: private application channel URL detected, switching to public installer stable channel."
    channel_url="${CHANNEL_BASE_DEFAULT%/}/${channel_name}"
  fi
  echo "[update] resolving channel url: ${channel_url}"
  resolved="$(curl -fsSL --max-time 10 "${channel_url}" 2>/dev/null | tr -d '\r' | head -n 1 || true)"
  if [[ "${resolved}" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    TARGET_TAG="${resolved}"
    echo "[update] resolved image tag from channel (${channel_name}): ${TARGET_TAG}"
    return 0
  fi
  echo "[update] ERROR: failed to resolve channel tag from ${channel_url}"
  return 1
}

if [[ -z "${TARGET_TAG}" ]]; then
  if ! resolve_target_tag_from_channel; then
    fallback_tag="$(sed -n 's/^SELF_UPDATE_IMAGE_CHANNEL_TAG=//p' "${ENV_FILE}" | head -n 1)"
    if bool_true "${ALLOW_STALE_CHANNEL_FALLBACK}" && [[ -n "${fallback_tag}" ]]; then
      TARGET_TAG="${fallback_tag}"
      echo "[update] WARN: using stale fallback tag from SELF_UPDATE_IMAGE_CHANNEL_TAG=${TARGET_TAG}"
    else
      echo "[update] ERROR: channel resolve failed; refuse to use stale fallback."
      echo "[update] hint: set ALLOW_STALE_CHANNEL_FALLBACK=true to force fallback, or pass explicit tag."
      exit 12
    fi
  fi
  TARGET_TAG="${TARGET_TAG:-latest}"
fi

IMAGE_REGISTRY="$(sed -n 's/^IMAGE_REGISTRY=//p' "${ENV_FILE}" | head -n 1)"
API_IMAGE_NAME="$(sed -n 's/^API_IMAGE=//p' "${ENV_FILE}" | head -n 1)"
WORKER_IMAGE_NAME="$(sed -n 's/^WORKER_IMAGE=//p' "${ENV_FILE}" | head -n 1)"
IMAGE_REGISTRY="${IMAGE_REGISTRY:-ghcr.io/wd9337812}"
API_IMAGE_NAME="${API_IMAGE_NAME:-bbexchange-api}"
WORKER_IMAGE_NAME="${WORKER_IMAGE_NAME:-bbexchange-worker}"
API_IMAGE_REF="${IMAGE_REGISTRY}/${API_IMAGE_NAME}:${TARGET_TAG}"
WORKER_IMAGE_REF="${IMAGE_REGISTRY}/${WORKER_IMAGE_NAME}:${TARGET_TAG}"

if ! command -v docker >/dev/null 2>&1; then
  echo "docker is not installed"
  exit 1
fi

if run_preflight_upgrade; then
  :
else
  code=$?
  echo "[update] preflight failed with code=${code}"
  exit "${code}"
fi

mkdir -p apps/backend/data
CURRENT_TAG="$(sed -n 's/^IMAGE_TAG=//p' "${ENV_FILE}" | head -n 1)"
ROLLBACK_TAG="${CURRENT_TAG:-}"
ENV_TAG_WRITTEN=false
SERVICES_SWITCHED=false
SERVICES_STOPPED=false
CURRENT_VERIFIED_FILE="${REPO_DIR}/apps/backend/data/current_verified_image_tag.txt"
CURRENT_RESOURCE_FILE="${REPO_DIR}/apps/backend/data/current_verified_resource_env.txt"
PREVIOUS_VERIFIED_FILE="${REPO_DIR}/apps/backend/data/previous_verified_image_tag.txt"
ATTEMPT_FILE="${REPO_DIR}/apps/backend/data/update_attempt.txt"
printf '%s\n' "${TARGET_TAG}" > "${ATTEMPT_FILE}.tmp"
mv "${ATTEMPT_FILE}.tmp" "${ATTEMPT_FILE}"
RESOURCE_BACKUP="${REPO_DIR}/apps/backend/data/last_good_resource_env.txt"
if [[ -f scripts/configure_runtime_resources.sh ]]; then
  source scripts/configure_runtime_resources.sh
  capture_runtime_resource_env "${ENV_FILE}" "${RESOURCE_BACKUP}.attempt"
fi
restore_image_tag_on_error() {
  local code=$?
  trap - ERR
  if [[ "${SERVICES_SWITCHED}" == "true" ]]; then
    echo '[update] ERROR: services may already use the new image; keep its matching environment.'
    echo '[update] Inspect service logs. To roll back, use rollback_image.sh; it first drains captured task results.'
    exit "${code}"
  fi
  if [[ -f "${RESOURCE_BACKUP}.attempt" ]] && declare -F restore_runtime_resource_env >/dev/null; then
    restore_runtime_resource_env "${ENV_FILE}" "${RESOURCE_BACKUP}.attempt" || true
  fi
  if [[ "${ENV_TAG_WRITTEN}" == "true" && "${TARGET_TAG}" != "${ROLLBACK_TAG}" ]]; then
    echo "[update] ERROR: update failed before success; restore IMAGE_TAG=${ROLLBACK_TAG:-<empty>}"
    if [[ -n "${ROLLBACK_TAG}" ]]; then
      set_env_var "IMAGE_TAG" "${ROLLBACK_TAG}" || true
    else
      sed -i '/^IMAGE_TAG=/d' "${ENV_FILE}" || true
    fi
  fi
  if [[ "${SERVICES_STOPPED}" == true ]];then echo "[update] old services were stopped; inspect migration result and rerun this update. No automatic Ads replay was performed.";fi
  exit "${code}"
}
trap restore_image_tag_on_error ERR
echo "[update] preserve verified rollback records until the new version is ready"

before_api_id="$(docker image inspect "${API_IMAGE_REF}" --format '{{.Id}}' 2>/dev/null || true)"
before_worker_id="$(docker image inspect "${WORKER_IMAGE_REF}" --format '{{.Id}}' 2>/dev/null || true)"

echo "[update] backup database/files..."
run_bounded_phase() {
  local phase="$1" seconds="$2" code
  shift 2
  echo "[update] ${phase}: timeout=${seconds}s; terminal input detached"
  # GNU timeout creates a separate process group. Docker's attached stdin must
  # not read from the SSH terminal in that background group (SIGTTIN).
  if (exec 9>&-;timeout --kill-after=30s "${seconds}" "$@" </dev/null); then
    return 0
  else
    code=$?
    echo "[update] ERROR: ${phase} failed, exit=${code}." >&2
    if [[ "$code" == 124 || "$code" == 137 ]]; then
      echo "[update] ${phase} exceeded its time limit; inspect the last printed stage. The update was not marked successful." >&2
    fi
    return "$code"
  fi
}
grep -q BBX_UPGRADE_PAIRS_V1 scripts/db_backup.sh || { echo '[backup] isolated backup helper missing; retry the installer download';exit 1; }
export BBX_UPGRADE_BACKUP=1
run_bounded_phase backup "${DB_BACKUP_TIMEOUT_SEC:-1800}" bash scripts/db_backup.sh "${COMPOSE_FILE}" "${ENV_FILE}"
pull_root="$(docker info --format '{{.DockerRootDir}}')"
check_path_capacity "$pull_root" "$((REQUIRED_FREE_GB * 1024 * 1024))" "$REQUIRED_FREE_INODE_PERCENT" 'post-backup Docker storage' || exit 1
if [[ -f scripts/configure_runtime_resources.sh ]]; then
  bash scripts/configure_runtime_resources.sh "${ENV_FILE}"
fi

if grep -q '^IMAGE_TAG=' "${ENV_FILE}"; then
  sed -i "s/^IMAGE_TAG=.*/IMAGE_TAG=${TARGET_TAG}/" "${ENV_FILE}"
else
  echo "IMAGE_TAG=${TARGET_TAG}" >> "${ENV_FILE}"
fi
ENV_TAG_WRITTEN=true
write_env_stamp="${TARGET_TAG}-$(date +%s)"
if grep -q '^FRONTEND_BUILD_ID=' "${ENV_FILE}"; then
  sed -i "s/^FRONTEND_BUILD_ID=.*/FRONTEND_BUILD_ID=${write_env_stamp}/" "${ENV_FILE}"
else
  echo "FRONTEND_BUILD_ID=${write_env_stamp}" >> "${ENV_FILE}"
fi

echo "[update] pull images: ${TARGET_TAG}"
IMAGE_TAG="${TARGET_TAG}" docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" pull api worker

after_api_id="$(docker image inspect "${API_IMAGE_REF}" --format '{{.Id}}' 2>/dev/null || true)"
after_worker_id="$(docker image inspect "${WORKER_IMAGE_REF}" --format '{{.Id}}' 2>/dev/null || true)"

if [[ "${TARGET_TAG}" == "latest" && -n "${before_api_id}" && -n "${after_api_id}" && "${before_api_id}" == "${after_api_id}" && -n "${before_worker_id}" && -n "${after_worker_id}" && "${before_worker_id}" == "${after_worker_id}" ]]; then
  echo "[update] no new image pulled for tag 'latest'. Build may still be running or latest has not changed."
  echo "[update] current api image id: ${after_api_id}"
  echo "[update] current worker image id: ${after_worker_id}"
  if bool_true "${REQUIRE_NEW_IMAGE}"; then
    exit 2
  fi
  echo "[update] REQUIRE_NEW_IMAGE=false, continue with current images."
fi

echo "[update] migrate schema from image: ${API_IMAGE_REF}"
# Closing the old producers rolls back their metadata transactions before DDL.
# Durable task/Ads checkpoints stay in PostgreSQL; no queue or counter is cleared.
docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" stop -t 45 api worker
SERVICES_STOPPED=true
migration_log="$(mktemp)"
chmod 600 "$migration_log"
if run_bounded_phase migration "${DB_MIGRATION_TIMEOUT_SEC:-600}" env SOURCE_IMAGE="${API_IMAGE_REF}" bash scripts/db_migrate.sh "${COMPOSE_FILE}" "${ENV_FILE}" >"$migration_log" 2>&1;then
  cat "$migration_log";rm -f "$migration_log"
else
  migration_code=$?;cat "$migration_log"
  if grep -q 'canceling statement due to lock timeout' "$migration_log" && [[ -f scripts/recover_upgrade_read_locks.sh ]];then
    echo '[update] migration lock timeout; checking known read-only orphan queries before one retry'
    bash scripts/recover_upgrade_read_locks.sh "${COMPOSE_FILE}" "${ENV_FILE}" 9>&-
    rm -f "$migration_log"
    run_bounded_phase migration-retry "${DB_MIGRATION_TIMEOUT_SEC:-600}" env SOURCE_IMAGE="${API_IMAGE_REF}" bash scripts/db_migrate.sh "${COMPOSE_FILE}" "${ENV_FILE}"
  else
    rm -f "$migration_log";(exit "$migration_code")
  fi
fi

echo "[update] restart services"
SERVICES_SWITCHED=true
# Preserve custom logging drivers and limits. Only override existing uncapped json-file application services.
log_args=()
log_override="${REPO_DIR}/deploy/.bb-rotate.yml"
if [[ "${COMPOSE_FILE}" == deploy/docker-compose.image.yml ]] && ! grep -Eq '^[[:space:]]*logging:' "$COMPOSE_FILE"; then
  for svc in api worker; do
    driver="$(docker inspect -f '{{.HostConfig.LogConfig.Type}}:{{len .HostConfig.LogConfig.Config}}' "bbexchange-$svc" 2>/dev/null || true)"
    if [[ "$driver" == 'json-file:0' || ( "$driver" == 'json-file:2' && "$(docker inspect -f '{{index .HostConfig.LogConfig.Config "max-size"}}:{{index .HostConfig.LogConfig.Config "max-file"}}' "bbexchange-$svc" 2>/dev/null || true)" == '20m:5' ) ]]; then
      if (( ${#log_args[@]} == 0 )); then
        log_override=$(mktemp "${REPO_DIR}/deploy/.bb-rotate.XXXXXX")
        echo 'services:' > "$log_override"
        log_args=(-f "$log_override")
      fi
      printf '  %s:\n    logging:\n      driver: json-file\n      options: {max-size: "20m", max-file: "5"}\n' "$svc" >> "$log_override"
    fi
  done
fi
IMAGE_TAG="${TARGET_TAG}" docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" "${log_args[@]}" up -d --force-recreate api worker caddy
if (( ${#log_args[@]} )); then rm -- "$log_override";fi

echo "[update] waiting for database and Worker readiness"
if ! bash scripts/wait_runtime_ready.sh;then
  docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" ps
  echo '[update] failed before readiness; verified rollback pointers were not replaced.'
  exit 33
fi
verified_current="$(cat "${CURRENT_VERIFIED_FILE}" 2>/dev/null || true)"
if [[ -n "${verified_current}" && "${verified_current}" != "${TARGET_TAG}" ]];then
  printf '%s\n' "${verified_current}" > "${PREVIOUS_VERIFIED_FILE}.tmp"
  mv "${PREVIOUS_VERIFIED_FILE}.tmp" "${PREVIOUS_VERIFIED_FILE}"
  printf '%s\n' "${verified_current}" > "${LAST_TAG_FILE}.tmp"
  mv "${LAST_TAG_FILE}.tmp" "${LAST_TAG_FILE}"
  if [[ -f "${CURRENT_RESOURCE_FILE}" ]] && grep -qx "# verified_image_tag=${verified_current}" "${CURRENT_RESOURCE_FILE}";then
    cp -p "${CURRENT_RESOURCE_FILE}" "${RESOURCE_BACKUP}"
  elif [[ "${verified_current}" == "${CURRENT_TAG}" && -f "${RESOURCE_BACKUP}.attempt" ]];then cp -p "${RESOURCE_BACKUP}.attempt" "${RESOURCE_BACKUP}";fi
fi
if declare -F capture_runtime_resource_env >/dev/null;then
  capture_runtime_resource_env "${ENV_FILE}" "${CURRENT_RESOURCE_FILE}.values"
  { printf '# verified_image_tag=%s\n' "${TARGET_TAG}";cat "${CURRENT_RESOURCE_FILE}.values"; } > "${CURRENT_RESOURCE_FILE}.tmp"
  mv "${CURRENT_RESOURCE_FILE}.tmp" "${CURRENT_RESOURCE_FILE}"
fi
printf '%s\n' "${TARGET_TAG}" > "${CURRENT_VERIFIED_FILE}.tmp"
mv "${CURRENT_VERIFIED_FILE}.tmp" "${CURRENT_VERIFIED_FILE}"
echo "[update] success: IMAGE_TAG=${TARGET_TAG}"
trap - ERR
ENV_TAG_WRITTEN=false
api_cid="$(docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" ps -q api 2>/dev/null || true)"
worker_cid="$(docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" ps -q worker 2>/dev/null || true)"
api_started="$(docker inspect -f '{{.State.StartedAt}}' "${api_cid}" 2>/dev/null || true)"
worker_started="$(docker inspect -f '{{.State.StartedAt}}' "${worker_cid}" 2>/dev/null || true)"
api_digest="$(docker inspect --format='{{index .RepoDigests 0}}' "${API_IMAGE_REF}" 2>/dev/null || true)"
worker_digest="$(docker inspect --format='{{index .RepoDigests 0}}' "${WORKER_IMAGE_REF}" 2>/dev/null || true)"
echo "[summary] api image id=${after_api_id} started_at=${api_started} digest=${api_digest:-unknown}"
echo "[summary] worker image id=${after_worker_id} started_at=${worker_started} digest=${worker_digest:-unknown}"
if [[ "${BBX_AUTO_RETIRE:-0}" == 1 && -f scripts/bbx_storage.py ]]; then
  flock -u 9
  BBX_AUTO_RETIRE=1 python3 scripts/bbx_storage.py after-ready "$TARGET_TAG" || echo '[storage] skipped; inspect with preview'
fi
