#!/usr/bin/env bash
# Restore this Mattermost instance from the restic repository.
#   ./restore.sh --list                       list snapshots for this instance
#   ./restore.sh --test [SNAPSHOT]            bring the snapshot up as an isolated copy; touches nothing live
#   ./restore.sh --in-place --yes [SNAPSHOT]  replace the live instance (DB, files, config, plugins) with the snapshot
# SNAPSHOT defaults to latest.
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
MODE=${1:-}; shift || true
YES=; [ "${1:-}" = --yes ] && { YES=1; shift; }
SNAP=${1:-latest}
WORK=$BACKUP_STATE_DIR/restore/$INSTANCE; mkdir -p "$WORK"
snapflags=(--tag "$INSTANCE"); [ "$SNAP" = latest ] && snapflags+=(--host "${BACKUP_HOSTNAME:-quebec}")

case "$MODE" in
--list) restic_run -- snapshots --tag "$INSTANCE" --compact ;;

--test)
  log "restore DB + config + plugins of $SNAP to $WORK (files are verified by 'restic check', not copied)"
  docker run --rm -v "$WORK:/w" alpine rm -rf /w/backup
  restic_run -v "$WORK:/target" -- restore "$SNAP" "${snapflags[@]}" --target /target \
    --include $SNAP_ROOT/db --include $SNAP_ROOT/config --include $SNAP_ROOT/plugins --include $SNAP_ROOT/client-plugins
  R=$WORK$SNAP_ROOT; cat "$R/config/versions.txt"; cat "$R/db/counts.txt"
  N=mmrestoretest-$INSTANCE
  cleanup(){ docker rm -f $N-app $N-pg >/dev/null 2>&1; docker network rm $N >/dev/null 2>&1; docker run --rm -v "$WORK:/w" alpine rm -rf /w/backup /w/files; }
  cleanup; trap cleanup EXIT
  docker network create --internal $N >/dev/null
  docker run -d --name $N-pg --network $N --network-alias postgres -e POSTGRES_USER=mmuser -e POSTGRES_PASSWORD=t -e POSTGRES_DB=mattermost "$PG_IMAGE" >/dev/null
  wait_pg $N-pg; sleep 3; wait_pg $N-pg
  docker exec -i $N-pg pg_restore -U mmuser -d mattermost --no-owner --exit-on-error < "$R/db/mattermost.dump"
  docker run --rm -v "$WORK:/w" alpine sh -c "mkdir -p /w/files && chown $APP_UID /w/files && chown -R $APP_UID /w/backup/$INSTANCE/config /w/backup/$INSTANCE/plugins /w/backup/$INSTANCE/client-plugins"
  docker run -d --name $N-app --network $N "${APP_EXTRA_ARGS[@]}" \
    -e MM_SQLSETTINGS_DRIVERNAME=postgres -e "MM_SQLSETTINGS_DATASOURCE=postgres://mmuser:t@postgres:5432/mattermost?sslmode=disable&connect_timeout=10" \
    -e MM_EMAILSETTINGS_SENDEMAILNOTIFICATIONS=false -e MM_EMAILSETTINGS_SENDPUSHNOTIFICATIONS=false -e MM_EMAILSETTINGS_SMTPSERVER=127.0.0.1 -e MM_JOBSETTINGS_RUNJOBS=false \
    -v "$R/config:/mattermost/config" -v "$WORK/files:/mattermost/data" -v "$R/plugins:/mattermost/plugins" -v "$R/client-plugins:/mattermost/client/plugins" \
    "$(grep ^app_image= "$R/config/versions.txt" | cut -d= -f2)" >/dev/null
  wait_healthy $N-app || { docker logs --tail 30 $N-app; die "restored copy did not become healthy"; }
  docker exec $N-app mmctl --local system version | head -1
  docker exec $N-app mmctl --local plugin list | sed -n '/enabled/,/disabled/p'
  log "TEST RESTORE OK: snapshot $SNAP of $INSTANCE comes up healthy"
  ;;

--in-place)
  [ -n "$YES" ] || { echo "Refusing without --yes: this replaces the live $INSTANCE database, files, config and plugins with snapshot $SNAP."; exit 2; }
  restic_run -- snapshots "${snapflags[@]}" --latest 1 --compact >/dev/null || die "snapshot $SNAP not found"
  cd "$HERE"
  log "1/6 make sure postgres runs (fresh host: creates it)"
  docker compose up -d postgres; wait_pg "$PG_CONTAINER"
  if docker exec "$PG_CONTAINER" psql -U mmuser -d mattermost -Atc 'select 1 from db_migrations limit 1' >/dev/null 2>&1; then
    log "2/6 safety dump of the current DB to $WORK/pre-restore-$(date +%Y%m%d-%H%M).dump"
    docker exec "$PG_CONTAINER" pg_dump -U mmuser -d mattermost -Fc > "$WORK/pre-restore-$(date +%Y%m%d-%H%M).dump"
  fi
  log "3/6 stop app"
  docker compose stop mattermost 2>/dev/null || true
  log "4/6 restore files, config, plugins straight into place (restic --delete) and the dump to $WORK"
  docker compose create mattermost >/dev/null 2>&1 || true
  docker run --rm -v "$WORK:/w" alpine rm -rf /w/backup
  restic_run -v "$WORK:/target" -- restore "$SNAP" "${snapflags[@]}" --target /target --include $SNAP_ROOT/db --include $SNAP_ROOT/config
  docker run --rm -v "$(mnt "$CONFIG_VOL" /c)" -v "$WORK$SNAP_ROOT/config:/s:ro" alpine sh -c "cp -a /s/config.json /c/config.json"
  # shellcheck disable=SC2046
  # target is /t with the live volumes mounted under it, so --delete can only ever touch them
  restic_run -v "$(mnt "$FILES_SRC" /t$SNAP_ROOT/files)" -v "$(mnt "$PLUGINS_VOL" /t$SNAP_ROOT/plugins)" -v "$(mnt "$CLIENT_PLUGINS_VOL" /t$SNAP_ROOT/client-plugins)" -- \
    restore "$SNAP" "${snapflags[@]}" --target /t --delete --include $SNAP_ROOT/files --include $SNAP_ROOT/plugins --include $SNAP_ROOT/client-plugins
  log "5/6 recreate database from the dump"
  docker exec "$PG_CONTAINER" psql -U mmuser -d postgres -v ON_ERROR_STOP=1 -c 'drop database if exists mattermost with (force)' -c 'create database mattermost owner mmuser'
  docker exec -i "$PG_CONTAINER" pg_restore -U mmuser -d mattermost --no-owner --exit-on-error < "$WORK$SNAP_ROOT/db/mattermost.dump"
  docker exec "$PG_CONTAINER" psql -U mmuser -d mattermost -Atc "select 'posts='||count(*) from posts union all select 'users='||count(*) from users union all select 'schema='||max(version) from db_migrations"
  echo "expected:"; cat "$WORK$SNAP_ROOT/db/counts.txt"
  log "6/6 start app"
  echo "snapshot was taken with: $(grep app_image "$WORK$SNAP_ROOT/config/versions.txt")  (compose now says: $(grep -o 'team-edition:[0-9.]*' docker-compose.yml))"
  docker compose up -d
  wait_healthy "$APP_CONTAINER" || die "app not healthy after restore"
  log "RESTORE DONE: $INSTANCE is running snapshot $SNAP"
  ;;
*) sed -n '2,6p' "$0"; exit 2 ;;
esac
