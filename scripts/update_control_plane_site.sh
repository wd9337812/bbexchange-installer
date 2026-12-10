#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (use: sudo bash scripts/update_control_plane_site.sh)"
  exit 1
fi

INSTALL_DIR="${INSTALL_DIR:-/opt/bbauto-control-plane}"
ENV_FILE="${ENV_FILE:-.env.admin.prod}"
COMPOSE_FILE="${COMPOSE_FILE:-deploy/docker-compose.admin.image.yml}"
TARGET_TAG="${TARGET_TAG:-}"
LAST_TAG_FILE_REL="apps/backend/data/last_good_admin_image_tag.txt"
LAST_TAG_FILE="${INSTALL_DIR}/${LAST_TAG_FILE_REL}"
REQUIRED_FREE_GB="${REQUIRED_FREE_GB:-4}"
REQUIRED_FREE_INODE_PERCENT="${REQUIRED_FREE_INODE_PERCENT:-10}"
AUTO_CLEANUP="${AUTO_CLEANUP:-true}"
DRY_RUN="${DRY_RUN:-false}"
REQUIRE_NEW_IMAGE="${REQUIRE_NEW_IMAGE:-false}"
INSTALLER_RAW_BASE_DEFAULT="https://raw.githubusercontent.com/wd9337812/bbexchange-installer/main"
CHANNEL_BASE_DEFAULT="https://raw.githubusercontent.com/wd9337812/bbexchange-installer/main/release-channel"
CHANNEL_NAME_OVERRIDE=""

parse_cli_args() {
  # New style:
  #   bash scripts/update_control_plane_site.sh [tag]
  # Legacy style:
  #   bash scripts/update_control_plane_site.sh <compose_file> <env_file> [tag]
  if [[ "$#" -eq 0 ]]; then
    return 0
  fi

  if [[ "$#" -ge 2 && ( "$1" == *.yml || "$1" == *.yaml || "$1" == deploy/* ) ]]; then
    COMPOSE_FILE="$1"
    ENV_FILE="$2"
    TARGET_TAG="${3:-${TARGET_TAG}}"
    return 0
  fi

  TARGET_TAG="$1"
}

RUNNER_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
parse_cli_args "$@"

if [[ -n "${TARGET_TAG}" && "${TARGET_TAG}" =~ ^[A-Za-z][A-Za-z0-9._-]*$ ]]; then
  case "${TARGET_TAG}" in
    stable|beta|nightly)
      CHANNEL_NAME_OVERRIDE="${TARGET_TAG}"
      TARGET_TAG=""
      ;;
  esac
fi

read_env() {
  local key="$1"
  local file="$2"
  sed -n "s/^${key}=//p" "$file" | head -n 1
}

write_env() {
  local key="$1"
  local value="$2"
  local file="$3"
  if grep -q "^${key}=" "$file"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$file"
  else
    echo "${key}=${value}" >> "$file"
  fi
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
  local avail_kb
  local inode_total
  local inode_avail
  local inode_free_percent
  avail_kb="$(df -Pk "${path}" | awk 'NR==2 {print $4}')"
  inode_total="$(df -Pi "${path}" | awk 'NR==2 {print $2}')"
  inode_avail="$(df -Pi "${path}" | awk 'NR==2 {print $4}')"
  avail_kb="${avail_kb:-0}"
  inode_total="${inode_total:-0}"
  inode_avail="${inode_avail:-0}"
  if [[ "${inode_total}" -gt 0 ]]; then
    inode_free_percent=$(( inode_avail * 100 / inode_total ))
  else
    inode_free_percent=100
  fi
  echo "[preflight] ${label}: free=$((avail_kb / 1024 / 1024))GB inode_free=${inode_free_percent}%"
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

  echo "[preflight] start safe cleanup (without volume prune)..."
  docker container prune -f || true
  docker network prune -f || true
  docker builder prune -af || true
  docker image prune -af || true
  docker system df || true
  df -h / "${docker_root}" 2>/dev/null || true
  df -ih / "${docker_root}" 2>/dev/null || true

  risk=0
  check_path_capacity "/" "${required_kb}" "${REQUIRED_FREE_INODE_PERCENT}" "rootfs(/)" || risk=1
  check_path_capacity "${docker_root}" "${required_kb}" "${REQUIRED_FREE_INODE_PERCENT}" "docker(${docker_root})" || risk=1
  if [[ "${risk}" -ne 0 ]]; then
    echo "[preflight] still insufficient after cleanup."
    return 32
  fi
  echo "[preflight] capacity recovered."
  return 0
}

self_update_ops_assets() {
  local base="$1" tmp rel sha actual_ref
  local -a assets=(deploy/docker-compose.admin.image.yml scripts/db_migrate.sh scripts/db_backup.sh scripts/clear_control_plane_billing.sh scripts/bootstrap_btcpay_payment_settings.sh scripts/update_control_plane_site.sh)
  if [[ -n "${CONTROL_OPS_REF:-}" ]];then
    [[ "$CONTROL_OPS_REF" =~ ^[a-f0-9]{40}$ && "$base" =~ ^https://raw\.githubusercontent\.com/wd9337812/bbexchange-installer/[^/?#]+/?$ ]] || { echo '[preflight] invalid operations revision or incompatible base';return 1; }
    base="https://raw.githubusercontent.com/wd9337812/bbexchange-installer/$CONTROL_OPS_REF"
  elif [[ "${base%/}" == "$INSTALLER_RAW_BASE_DEFAULT" ]];then
    actual_ref="$(curl -fsSL --connect-timeout 4 --max-time 15 https://api.github.com/repos/wd9337812/bbexchange-installer/git/ref/heads/main | jq -er '.object.sha')" &&
       [[ "$actual_ref" =~ ^[a-f0-9]{40}$ ]] || { echo '[preflight] cannot resolve immutable operations revision';return 1; }
    base="https://raw.githubusercontent.com/wd9337812/bbexchange-installer/$actual_ref"
  fi
  # A custom, explicitly configured mirror remains supported; supply a commit-specific mirror URL there.
  # Never continue with half-downloaded assets. Never replace the executing updater in place.
  tmp="$(mktemp -d ./.control-ops.XXXXXXXX)" || return 1
  for rel in "${assets[@]}";do
    if ! mkdir -p "$tmp/${rel%/*}" || ! curl -fsSL --connect-timeout 5 --max-time 35 "${base%/}/$rel" -o "$tmp/$rel" || [[ ! -s "$tmp/$rel" ]];then
      rm -r -- "$tmp"; echo '[preflight] operations download failed';return 1
    fi
  done
  sha="$(sha256sum "$RUNNER_PATH")";sha="${sha%% *}"
  actual_ref="$(sha256sum "$tmp/scripts/update_control_plane_site.sh")";actual_ref="${actual_ref%% *}"
  if [[ "$actual_ref" != "$sha" ]];then rm -r -- "$tmp";echo '[preflight] updater differs from selected operations revision; fetch its exact version and retry';return 1;fi
  for rel in "${assets[@]}";do
    [[ "$rel" != scripts/update_control_plane_site.sh ]] || continue
    if [[ "$rel" == scripts/* ]];then chmod 755 "$tmp/$rel" || { rm -r -- "$tmp";return 1; };fi
    mkdir -p "${rel%/*}" && mv -f -- "$tmp/$rel" "$rel" || { rm -r -- "$tmp";echo '[preflight] operations installation failed';return 1; }
  done
  rm -r -- "$tmp";echo '[preflight] operations set verified'
}


wait_control_runtime() {
  local want="$1" limit="$2" interval="$3" role="${4:-target}" cid state image running restarts oom started addr port previous="" n=0
  local deadline=$((SECONDS+limit)) path out code payload left cap sig ok
  [[ "$want" =~ ^sha256:[a-f0-9]{64}$ && "$limit" =~ ^[1-9][0-9]*$ && "$interval" =~ ^[1-9][0-9]*$ ]] || return 70
  while (( SECONDS < deadline )); do
    cid="$(timeout 5 docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" ps -q api_admin)" || return 71
    if [[ -z "$cid" ]];then n=0;sleep "$interval";continue;fi
    [[ "$cid" =~ ^[0-9a-f]{12,64}$ ]] || return 71
    state="$(timeout 5 docker inspect -f '{{.Image}}|{{.State.Status}}|{{.RestartCount}}|{{.State.OOMKilled}}|{{.State.StartedAt}}' "$cid")" || return 71
    IFS='|' read -r image running restarts oom started <<<"$state"
    { [[ "$image" == "$want" ]] || { is_id "$image" && [[ "$(image_id "$image" || :)" == "$want" ]]; }; } || { echo 'control-check: deployed image identity differs'; return 72; }
    if [[ "$oom" == true || "$running" == dead || "$running" == exited ]];then echo 'control-check: container stopped/OOM';return 73;fi
    [[ "$restarts" =~ ^[0-9]+$ && ( "$role" == previous || "$restarts" -le 1 ) ]] || { echo 'control-check: restart loop';return 73; }
    if [[ "$running" != running ]];then n=0;sleep "$interval";continue;fi
    addr="$(timeout 5 docker inspect -f '{{range (index .NetworkSettings.Ports "3000/tcp")}}{{printf "%s %s\n" .HostIp .HostPort}}{{end}}' "$cid")" || return 71
    port="$(awk '($1=="0.0.0.0" || $1=="127.0.0.1") && $2~/^[0-9]+$/ {print $2}' <<<"$addr" | sort -u)"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || { echo 'control-check: missing/ambiguous IPv4 port';return 74; }
    sig="$cid|$started|$restarts|$port"; if [[ "$sig" != "$previous" ]];then n=0;previous="$sig";fi
    ok=1
    for path in /api/health /api/public/bootstrap-status;do
      left=$((deadline-SECONDS)); (( left>0 )) || return 75; cap=$((left<3?left:3))
      if ! out="$(curl --noproxy '*' -s --connect-timeout 1 --max-time "$cap" --max-filesize 65536 -w $'\n%{http_code}' "http://127.0.0.1:$port$path")";then ok=0;break;fi
      code="${out##*$'\n'}";payload="${out%$'\n'*}"
      case "$code" in 200);; 401|403|404) echo "control-check: unexpected HTTP $code at $path";return 76;; *) ok=0;break;; esac
      if [[ "$path" == /api/health ]];then
        jq -e '.ok==true and .service=="brandbidding-phase1" and .serverMode=="control"' <<<"$payload" >/dev/null 2>&1 || { echo 'control-check: wrong health identity';return 76; }
      else
        jq -e '(.item|type)=="object" and (.item.needsBootstrap|type)=="boolean"' <<<"$payload" >/dev/null 2>&1 || { echo 'control-check: invalid bootstrap shape';return 76; }
      fi
    done
    if [[ "$ok" == 1 ]];then n=$((n+1));if ((n>=2));then echo "control-check: two consecutive verified responses for exact container";return 0;fi;else n=0;fi
    if (( SECONDS < deadline )); then sleep "$interval";fi
  done
  echo "control-check: deadline; no evidence of sustained health";return 75
}

dc() { docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"; }
image_id() { timeout 6 docker image inspect --format '{{.Id}}' "$1" 2>/dev/null; }
is_id() { [[ "$1" =~ ^sha256:[a-f0-9]{64}$ ]]; }
image_pin() {
  local raw="$1" actual ref id
  actual="$(image_id "$raw")" && is_id "$actual" || return 1
  while IFS= read -r ref; do
    [[ "${ref%@*}" == "$REPOSITORY" ]] && is_id "${ref##*@}" || continue
    id="$(image_id "$ref")" && [[ "$id" == "$actual" ]] || continue
    printf '%s\n' "${ref##*@}";return 0
  done < <(timeout 6 docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$raw" 2>/dev/null)
  return 1
}
companion_state() {
  local name id
  for name in caddy_admin postgres_btcpay btcpay_server; do
    id="$(timeout 5 docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" ps -q "$name")" && [[ "$id" =~ ^[a-f0-9]{12,64}$ ]] &&
      [[ "$(timeout 4 docker inspect -f '{{.State.Status}}' "$id")" == running ]] || return 1
  done
}
diagnose() {
  local cid="$1" phase="$2" note
  echo "[diagnostic] phase=$phase (sanitized; captured before rollback)"
  [[ "$cid" =~ ^[a-f0-9]{12,64}$ ]] || { echo '[diagnostic] target container not found'; return 0; }
  timeout 5 docker inspect -f '[diagnostic] id={{.Id}} image={{.Image}} state={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} restarts={{.RestartCount}} started={{.State.StartedAt}} finished={{.State.FinishedAt}}' "$cid" || :
  # Counts only. Application lines, stderr and response bodies must not enter the update log.
  note="$(timeout 4 docker logs --tail 120 "$cid" 2>/dev/null | awk 'BEGIN{IGNORECASE=0} {s=tolower($0);if(s~/out of memory|heap limit/)m++;if(s~/econnrefused|enotfound|econnreset/)c++;if(s~/uncaught|fatal error/)f++}END{printf "oom=%d transport=%d fatal=%d",m,c,f}')" || note='unavailable'
  echo "[diagnostic] sampled-stdout classifications=$note"
}
not_released() {
  local phase="$1" actual="" cid="" persisted="$CURRENT_TAG"
  cid="$(timeout 5 docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" ps -a -q api_admin 2>/dev/null)" || :
  diagnose "$cid" "$phase"
  if [[ "$cid" =~ ^[a-f0-9]{12,64}$ ]];then actual="$(timeout 4 docker inspect -f '{{.Image}}' "$cid" 2>/dev/null)" || :;fi
  # If a mutable name was moved by the pull, never save it as the restored reference.
  [[ "$(image_id "$REPOSITORY:$CURRENT_TAG" || :)" == "$OLD_ID" ]] || persisted="$OLD_SPEC"
  write_env IMAGE_TAG "$persisted" "$ENV_FILE" || { echo '[result] ROLLBACK_UNVERIFIED (configuration)';exit 30; }
  local cur=""
  if is_id "$actual"; then cur="$(image_id "$actual" || :)";fi
  if [[ "$cur" != "$OLD_ID" || "$(timeout 4 docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || :)" != running ]];then
    if ! IMAGE_TAG="$OLD_SPEC" dc up -d --no-deps --pull never api_admin; then echo '[result] ROLLBACK_UNVERIFIED (api restore)';exit 30;fi
  fi
  # Full stage 4 may have stopped companions before failing. Recover only missing services,
  # using the original Compose dependencies, never refreshing a mutable API reference.
  if ! companion_state; then
    if ! IMAGE_TAG="$OLD_SPEC" dc up -d --pull never postgres_btcpay btcpay_server caddy_admin;then echo '[result] ROLLBACK_UNVERIFIED (companions)';exit 30;fi
  fi
  if wait_control_runtime "$OLD_ID" "$RECOVERY_LIMIT" "$READ_INTERVAL" previous && companion_state;then
    echo '[result] NOT_RELEASED_ROLLBACK_VERIFIED (API checks passed; companions running; DB migrations are not undone)';exit 20
  fi
  echo '[result] ROLLBACK_UNVERIFIED (API checks or companion state)';exit 30
}


print_runtime_summary() {
  local cid image_id started_at digest
  cid="$(docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" ps -q api_admin 2>/dev/null || true)"
  if [[ -z "${cid}" ]]; then
    echo "[summary] api_admin container not found."
    return 0
  fi
  image_id="$(docker inspect -f '{{.Image}}' "${cid}" 2>/dev/null || true)"
  started_at="$(docker inspect -f '{{.State.StartedAt}}' "${cid}" 2>/dev/null || true)"
  digest="$(docker inspect --format='{{index .RepoDigests 0}}' "${API_IMAGE_REF}" 2>/dev/null || true)"
  echo "[summary] api_admin container=${cid}"
  echo "[summary] api_admin image_id=${image_id}"
  echo "[summary] api_admin started_at=${started_at}"
  echo "[summary] api_admin pulled_digest=${digest:-unknown}"
}

resolve_target_tag_from_channel() {
  local channel_base channel_name channel_url resolved
  channel_base="$(read_env "SELF_UPDATE_CHANNEL_BASE" "${ENV_FILE}")"
  channel_name="$(read_env "SELF_UPDATE_IMAGE_CHANNEL" "${ENV_FILE}")"
  channel_url="$(read_env "SELF_UPDATE_IMAGE_CHANNEL_URL" "${ENV_FILE}")"
  channel_base="${channel_base:-${CHANNEL_BASE_DEFAULT}}"
  channel_name="${CHANNEL_NAME_OVERRIDE:-${channel_name:-stable}}"
  # For channel aliases (stable/beta/nightly), always resolve by base+name.
  # This avoids stale fixed URL leftovers blocking channel pointer updates.
  case "${channel_name}" in
    stable|beta|nightly)
      channel_url=""
      ;;
  esac
  if [[ -z "${channel_url}" ]]; then
    channel_url="${channel_base%/}/${channel_name}"
  fi
  echo "[update] resolving channel url: ${channel_url}" >&2
  resolved="$(curl -fsSL --max-time 10 "${channel_url}" 2>/dev/null | tr -d '\r' | head -n 1 || true)"
  if [[ "${resolved}" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    TARGET_TAG="${resolved}"
    echo "[update] resolved image tag from channel (${channel_name}): ${TARGET_TAG}"
    return 0
  fi
  return 1
}

cd "${INSTALL_DIR}"

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "env file not found: ${INSTALL_DIR}/${ENV_FILE}"
  exit 1
fi

# A dry run is a capacity preflight only. No downloads, asset changes, cleanup or rollout.
if bool_true "$DRY_RUN";then
  if run_preflight_upgrade;then echo '[result] DRY_RUN_CAPACITY_OK (not a deployment or runtime verdict)';exit 0;else code=$?;echo "[result] DRY_RUN_CAPACITY_FAILED code=$code";exit "$code";fi
fi

INSTALLER_RAW_BASE="$(read_env "SELF_UPDATE_INSTALLER_RAW_BASE" "${ENV_FILE}")"
INSTALLER_RAW_BASE="${INSTALLER_RAW_BASE:-${INSTALLER_RAW_BASE_DEFAULT}}"
for cmd in jq timeout curl sha256sum; do command -v "$cmd" >/dev/null || { echo "[preflight] missing $cmd";exit 10; }; done
self_update_ops_assets "${INSTALLER_RAW_BASE}" || exit 10

CURRENT_TAG="$(read_env "IMAGE_TAG" "${ENV_FILE}")"
CURRENT_TAG="${CURRENT_TAG:-latest}"
if [[ -z "${TARGET_TAG}" ]]; then
  if ! resolve_target_tag_from_channel; then
    TARGET_TAG="$(read_env "SELF_UPDATE_IMAGE_CHANNEL_TAG" "${ENV_FILE}")"
  fi
  TARGET_TAG="${TARGET_TAG:-${CURRENT_TAG}}"
fi

IMAGE_REGISTRY="$(read_env "IMAGE_REGISTRY" "${ENV_FILE}")"
API_IMAGE="$(read_env "API_IMAGE" "${ENV_FILE}")"
IMAGE_REGISTRY="${IMAGE_REGISTRY:-ghcr.io/wd9337812}"
API_IMAGE="${API_IMAGE:-bbexchange-api}"
REPOSITORY="${IMAGE_REGISTRY}/${API_IMAGE}"
API_IMAGE_REF="${REPOSITORY}:${TARGET_TAG}"
unset IMAGE_TAG
# Bounds apply independently to the forward check and to a rollback.
FORWARD_LIMIT="${CONTROL_READY_SECONDS:-120}"; RECOVERY_LIMIT="${CONTROL_ROLLBACK_SECONDS:-120}";READ_INTERVAL="${CONTROL_PROBE_INTERVAL:-2}"
for n in "$FORWARD_LIMIT" "$RECOVERY_LIMIT";do [[ "$n" =~ ^[1-9][0-9]{0,2}$ ]] && ((n>=4 && n<=600)) || { echo '[preflight] invalid readiness budget';exit 10; };done
[[ "$READ_INTERVAL" =~ ^[1-5]$ ]] || { echo '[preflight] invalid probe interval';exit 10; }
if run_preflight_upgrade;then :;else code=$?;echo "[result] PREFLIGHT_FAILED code=$code";exit "$code";fi
old_cid="$(dc ps -q api_admin)" && [[ "$old_cid" =~ ^[0-9a-f]{12,64}$ ]] || { echo '[preflight] current API not identified';exit 10; }
old_raw="$(docker inspect -f '{{.Image}}' "$old_cid")" && is_id "$old_raw" &&
  OLD_ID="$(image_id "$old_raw")" && is_id "$OLD_ID" && OLD_PIN="$(image_pin "$old_raw")" || { echo '[preflight] no immutable local rollback image';exit 10; }
OLD_SPEC="${CURRENT_TAG%%@*}@$OLD_PIN"
[[ "$(image_id "$REPOSITORY:$OLD_SPEC" || :)" == "$OLD_ID" ]] && wait_control_runtime "$OLD_ID" "$RECOVERY_LIMIT" "$READ_INTERVAL" previous && companion_state || { echo '[preflight] prior control image or local health not verified; no rollout';exit 10; }
mkdir -p "$(dirname "$LAST_TAG_FILE")"
printf '%s\n' "$OLD_SPEC" > "$LAST_TAG_FILE"
echo "[1/6] Backup control-plane data..."
sh scripts/db_backup.sh "${COMPOSE_FILE}" "${ENV_FILE}"

echo "[2/6] Pull target api image (${TARGET_TAG})..."
before_api_id="$(image_id "$API_IMAGE_REF" || :)"
if ! IMAGE_TAG="$TARGET_TAG" dc pull api_admin;then not_released pull;fi
if ! target_pin="$(image_pin "$API_IMAGE_REF")";then not_released target-id;fi
TARGET_SPEC="${TARGET_TAG%%@*}@$target_pin";TARGET_REF="$REPOSITORY:$TARGET_SPEC"
if ! after_api_id="$(image_id "$TARGET_REF")" || ! is_id "$after_api_id";then not_released target-id;fi
if [[ "$TARGET_TAG" == latest && -n "$before_api_id" && "$before_api_id" == "$after_api_id" ]] && bool_true "$REQUIRE_NEW_IMAGE";then echo '[result] NO_NEW_IMAGE';exit 2;fi
echo "[3/6] Run db migrations from image SQL..."
if ! IMAGE_TAG="$TARGET_SPEC" SOURCE_IMAGE="$TARGET_REF" sh scripts/db_migrate.sh "$COMPOSE_FILE" "$ENV_FILE";then not_released migration;fi
echo "[4/6] Restart api + caddy + btcpay..."
if ! IMAGE_TAG="$TARGET_TAG" dc up -d --pull never --force-recreate postgres_btcpay btcpay_server api_admin caddy_admin;then not_released restart;fi
echo "[5/6] Health check..."
if ! wait_control_runtime "$after_api_id" "$FORWARD_LIMIT" "$READ_INTERVAL" target || ! companion_state;then not_released readiness;fi
if ! write_env IMAGE_TAG "$TARGET_TAG" "$ENV_FILE";then not_released record;fi
echo "[result] TARGET_VERIFIED (exact image; direct control endpoints; companions running)"


echo "[6/6] Done."
echo "[post] Sync BTCPay test/live settings..."
if [[ -x scripts/bootstrap_btcpay_payment_settings.sh ]]; then
  bash scripts/bootstrap_btcpay_payment_settings.sh "${COMPOSE_FILE}" "${ENV_FILE}" || true
else
  echo "[post] bootstrap_btcpay_payment_settings.sh missing, skipped."
fi

echo "Control-plane update complete."
echo "Current tag: ${TARGET_TAG}"
print_runtime_summary
