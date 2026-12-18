#!/usr/bin/env bash
# BBexchange read-only checks. Only the new private report is written.
set -uo pipefail
umask 077
export LC_ALL=C
cd /opt/brandbidding || exit 1
out=$(mktemp "/tmp/bbx-disk-draft-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX.log") || exit 1
run() { timeout 40s "$@" 2>/dev/null || echo '[unavailable or timed out]'; }
size() { if [[ -d "$1" && ! -L "$1" ]]; then run nice -n 18 du -sx -B1 "$1"; fi; }
{
echo 'BBX read-only v1 (bytes unless specified)'
date -u
df -hT / .; df -i / .
run docker system df
root=$(timeout 8s docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)
if [[ "$root" == /* && "$root" != / ]]; then df -hT "$root"; df -i "$root"; fi
echo '--- app images (shared layers are not additive) ---'
timeout 55s docker system df -v 2>/dev/null | awk '/^Containers space usage:/ {exit} /SHARED SIZE/ || /bbexchange-(api|worker)/'
echo '--- service / driver / log bytes ---'
for svc in api worker caddy postgres redis; do
  name=bbexchange-$svc
  run docker inspect --format '{{.Name}} {{.Image}} {{.HostConfig.LogConfig.Type}} {{index .HostConfig.LogConfig.Config "max-size"}} {{index .HostConfig.LogConfig.Config "max-file"}}' "$name"
  log=$(docker inspect --format '{{.LogPath}}' "$name" 2>/dev/null || true)
  if [[ -n "$log" && -f "$log" ]]; then stat -c '%s' "$log"; fi
done
for name in current_verified_image_tag previous_verified_image_tag last_good_image_tag update_attempt; do
  f=apps/backend/data/$name.txt
  if [[ -f "$f" ]]; then printf '%s ' "$name"; grep -Eo 'sha-[a-f0-9]{10,40}' "$f" | head -3; echo; fi
done
echo '--- directory totals (nested, do not add) ---'
for d in apps/backend/data apps/backend/data/backups/postgres apps/backend/data/backups/files apps/backend/data/backups/upgrade /tmp /var/log /var/lib/containerd; do size "$d"; done
if [[ "$root" == /* && "$root" != / ]]; then for d in volumes containers overlay2; do size "$root/$d"; done; fi
run journalctl --disk-usage
if command -v lsof >/dev/null; then timeout 12s lsof -nP +L1 2>/dev/null | awk '$5=="REG" && !seen[$6,$9]++ {n++; s+=$7} END {printf "open deleted files %d bytes %.0f\n",n,s}'; fi
echo '--- DB sizes and local draft commands ---'
timeout 35s docker exec -i bbexchange-postgres sh -c 'exec psql -X -q -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-bb}" -d "${POSTGRES_DB:-bbexchange}"' <<'SQL'
BEGIN READ ONLY;
SET LOCAL statement_timeout='8s';
SET LOCAL lock_timeout='1s';
SELECT pg_database_size(current_database()) db_bytes;
SELECT relname,pg_total_relation_size(relid) total_bytes, pg_indexes_size(relid) index_bytes FROM pg_stat_user_tables ORDER BY 2 DESC LIMIT 12;
SELECT mode,epoch FROM google_ads_execution_state WHERE id=1;
WITH cmds AS (
 SELECT t.task_code,nullif(trim(t.ads_campaign_id),'') IS NOT NULL bound,q.status,q.recovery_error_code reason,q.recovery_attempts attempts,
        q.write_permitted_at IS NOT NULL permitted,q.lease_until>now() leased,
        EXISTS(SELECT 1 FROM google_ads_script_cooperative_runs r WHERE r.id=q.cooperative_run_id AND r.finished_at IS NULL AND r.deadline>now()) live,
        q.mode_epoch=(SELECT epoch FROM google_ads_execution_state WHERE id=1) current_mode,
        (q.payload->>'recoveryOf') IS NOT NULL child,q.created_at
 FROM tasks t LEFT JOIN google_ads_script_commands q ON q.task_id=t.id AND q.kind='CREATE_SEARCH_CAMPAIGN'
 WHERE t.status='draft' AND t.creation_archive_requested_at IS NULL
)
SELECT * FROM cmds ORDER BY created_at DESC NULLS LAST LIMIT 150;
SELECT t.task_code,q.kind,q.status,count(*) FROM tasks t JOIN google_ads_script_commands q ON q.task_id=t.id
WHERE t.status='draft' AND q.status IN ('leased','uncertain','pending') GROUP BY 1,2,3 ORDER BY 1 LIMIT 200;
ROLLBACK;
SQL
echo "database_check_exit=$?"
echo '--- end ---'
} >"$out" 2>&1
printf 'REPORT=%s\n' "$out"
