#!/usr/bin/env bash
# Nightly backup of this Mattermost instance into the shared restic repository.
#   ./backup.sh            dump + verify + snapshot + retention
#   ./backup.sh --check    also verify 10% of the repository's data (cron: Sundays)
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
exec > >(tee -a "$BACKUP_STATE_DIR/logs/$INSTANCE-$(date +%Y%m).log") 2>&1
trap 'die "line $LINENO: $BASH_COMMAND"' ERR
status RUNNING

if [ "${1:-}" = --init ]; then
  [ -s "$RESTIC_PASSWORD_PATH" ] || { mkdir -p "$(dirname "$RESTIC_PASSWORD_PATH")"; umask 077; head -c 32 /dev/urandom | base64 > "$RESTIC_PASSWORD_PATH"; }
  mkdir -p "$RESTIC_REPO_PATH"; [ -f "$RESTIC_REPO_PATH/config" ] || restic_run -- init
  status OK "repository initialised"; exit 0
fi
[ -f "$RESTIC_REPO_PATH/config" ] || die "no restic repository at $RESTIC_REPO_PATH (run: ./backup.sh --init once)"

log "1/5 pg_dump"
docker run --rm -v "$STAGE:/s" alpine rm -rf /s/db /s/config; mkdir -p "$STAGE/db" "$STAGE/config"
docker exec "$PG_CONTAINER" pg_dump -U mmuser -d mattermost -Fc > "$STAGE/db/mattermost.dump"
docker exec "$PG_CONTAINER" psql -U mmuser -d mattermost -Atc \
  "select 'posts='||count(*) from posts union all select 'users='||count(*) from users union all select 'schema='||max(version) from db_migrations" > "$STAGE/db/counts.txt"
docker exec "$PG_CONTAINER" postgres --version > "$STAGE/db/postgres-version.txt"

log "2/5 test-restore the dump into a throwaway $PG_IMAGE"
T=mmbk-verify-$INSTANCE; docker rm -f $T >/dev/null 2>&1 || true
docker run -d --name $T --network none -e POSTGRES_USER=mmuser -e POSTGRES_PASSWORD=x -e POSTGRES_DB=mattermost "$PG_IMAGE" >/dev/null
wait_pg $T || { docker rm -f $T; die "verify pg did not start"; }
sleep 3; wait_pg $T
if ! docker exec -i $T pg_restore -U mmuser -d mattermost --no-owner --exit-on-error < "$STAGE/db/mattermost.dump"; then docker rm -f $T >/dev/null; die "dump does not restore"; fi
got=$(docker exec $T psql -U mmuser -d mattermost -Atc "select 'posts='||count(*) from posts union all select 'users='||count(*) from users union all select 'schema='||max(version) from db_migrations")
docker rm -f $T >/dev/null
[ "$got" = "$(cat "$STAGE/db/counts.txt")" ] || die "restored counts differ: $got vs $(tr '\n' ' ' < "$STAGE/db/counts.txt")"
echo "$got" | tr '\n' ' '; echo

log "3/5 pg_amcheck on the live database"
docker exec "$PG_CONTAINER" pg_amcheck -U mmuser -d mattermost --install-missing --heapallindexed || die "pg_amcheck found corruption in the live DB"

log "4/5 restic snapshot"
docker run --rm -v "$(mnt "$CONFIG_VOL" /c ro)" -v "$STAGE/config:/out" alpine sh -c "cp -a /c/. /out/ && chown -R $(id -u):$(id -g) /out"
cp -a "$HERE/.env" "$HERE/docker-compose.yml" "$HERE/backup.conf" "$STAGE/config/" 2>/dev/null || true
{ echo "repo_commit=$(git -C "$HERE" rev-parse HEAD 2>/dev/null)"; echo "app_image=$(docker inspect -f '{{.Config.Image}}' "$APP_CONTAINER")"; echo "pg_image=$PG_IMAGE"; } > "$STAGE/config/versions.txt"
# shellcheck disable=SC2046
restic_run $(data_mounts ro) -- backup --tag "$INSTANCE" --host "${BACKUP_HOSTNAME:-quebec}" --exclude-caches $SNAP_ROOT

log "5/5 retention"
restic_run -- forget --tag "$INSTANCE" --group-by host,tags --keep-daily 14 --keep-weekly 8 --keep-monthly 12 --prune
if [ "${1:-}" = --check ]; then log "repository check (10% of data)"; restic_run -- check --read-data-subset=10%; fi
restic_run -- snapshots --tag "$INSTANCE" --latest 1 --compact
status OK "$(tr '\n' ' ' < "$STAGE/db/counts.txt")"
log "DONE"
