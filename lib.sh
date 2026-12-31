# Shared helpers for backup.sh / restore.sh. Sourced, not run.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=backup.conf
. "$HERE/backup.conf"
# Host-wide settings: where the restic repository lives and its password.
GLOBAL_ENV=${MM_BACKUP_ENV:-$HOME/.config/mattermost-backup/env}
[ -f "$GLOBAL_ENV" ] && . "$GLOBAL_ENV"
: "${RESTIC_REPO_PATH:?set RESTIC_REPO_PATH in $GLOBAL_ENV}"
: "${RESTIC_PASSWORD_PATH:=$HOME/.config/mattermost-backup/restic-password}"
: "${BACKUP_STATE_DIR:=$HOME/backups/mattermost}"
RESTIC_IMAGE=${RESTIC_IMAGE:-restic/restic:0.20.0}
STAGE=$BACKUP_STATE_DIR/stage/$INSTANCE
mkdir -p "$STAGE" "$BACKUP_STATE_DIR/cache" "$BACKUP_STATE_DIR/logs" "$BACKUP_STATE_DIR/status"

log(){ echo "=== $(date -Is) [$INSTANCE] $*"; }
die(){ echo "!!! $(date -Is) [$INSTANCE] FAILED: $*" >&2; status FAILED "$*"; exit 1; }
status(){ printf '{"instance":"%s","time":"%s","result":"%s","detail":"%s"}\n' "$INSTANCE" "$(date -Is)" "$1" "${2:-}" > "$BACKUP_STATE_DIR/status/$INSTANCE.json"
  if [ "$1" = FAILED ] && [ -n "${BACKUP_ALERT_WEBHOOK:-}" ]; then
    curl -fsS -m 20 -H 'Content-Type: application/json' -d "{\"text\":\":rotating_light: Mattermost backup **$INSTANCE** failed on $(hostname): ${2:-}\"}" "$BACKUP_ALERT_WEBHOOK" >/dev/null || true
  fi; }

# Mount spec for something that is either a named volume or an absolute host path.
mnt(){ echo "$1:$2${3:+:$3}"; }

# Every snapshot holds /backup/<instance>/{db,config,files,plugins,client-plugins}.
SNAP_ROOT=/backup/$INSTANCE
restic_run(){ # extra docker args before --, restic args after
  local dargs=(); while [ $# -gt 0 ] && [ "$1" != -- ]; do dargs+=("$1"); shift; done; shift
  docker run --rm -i --hostname "${BACKUP_HOSTNAME:-quebec}" \
    -v "$RESTIC_REPO_PATH:/repo" -v "$RESTIC_PASSWORD_PATH:/pw:ro" \
    -e RESTIC_REPOSITORY=/repo -e RESTIC_PASSWORD_FILE=/pw -v "$BACKUP_STATE_DIR/cache:/cache" -e RESTIC_CACHE_DIR=/cache \
    "${dargs[@]}" "$RESTIC_IMAGE" "$@"; }
data_mounts(){ local ro=${1:-}; echo "-v $(mnt "$STAGE/db" $SNAP_ROOT/db $ro) -v $(mnt "$STAGE/config" $SNAP_ROOT/config $ro) -v $(mnt "$FILES_SRC" $SNAP_ROOT/files $ro) -v $(mnt "$PLUGINS_VOL" $SNAP_ROOT/plugins $ro) -v $(mnt "$CLIENT_PLUGINS_VOL" $SNAP_ROOT/client-plugins $ro)"; }
wait_pg(){ for _ in $(seq 90); do docker exec "$1" pg_isready -q -U mmuser -d "${2:-mattermost}" && return 0; sleep 2; done; return 1; }
wait_healthy(){ local s=x; for _ in $(seq 120); do s=$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null || echo gone); [ "$s" = healthy ] && return 0; sleep 5; done; echo "health=$s"; return 1; }
