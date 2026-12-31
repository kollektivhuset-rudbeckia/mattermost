# Backup & restore

Nightly, `backup.sh` puts this instance into one encrypted, deduplicated
[restic](https://restic.net) repository shared by both Mattermost stacks on quebec
(snapshots are tagged `rudbeckia` / `05ten`).

```
snapshot /backup/<instance>/
├── db/              mattermost.dump (pg_dump -Fc), counts.txt, postgres-version.txt
├── config/          config.json, .env, docker-compose.yml, backup.conf, versions.txt
├── files/           the file store (attachments, emoji, branding)
├── plugins/         server plugins
└── client-plugins/  webapp plugins
```

Every run: dump → **test-restore the dump** into a throwaway Postgres and compare
row counts → `pg_amcheck` the live DB → snapshot → retention (14 daily, 8 weekly,
12 monthly). Sundays also verify 10% of the repository's data.

## Where things are

| What | Where |
|---|---|
| Repository + password location | `~/.config/mattermost-backup/env` |
| Repository password | `~/.config/mattermost-backup/restic-password` (**also in the password manager**; without it the backups are unreadable) |
| Logs | `~/backups/mattermost/logs/<instance>-YYYYMM.log` |
| Last result | `~/backups/mattermost/status/<instance>.json` |
| Schedule | `crontab -l` |

## Look

```bash
cat ~/backups/mattermost/status/*.json
./restore.sh --list
```

## Prove a snapshot works (touches nothing live)

```bash
./restore.sh --test            # latest
./restore.sh --test 1a2b3c4d   # a specific snapshot
```

Brings the snapshot's DB, config and plugins up as an isolated copy with no
network, waits for it to report healthy, then removes it.

## Restore the live instance

```bash
./restore.sh --list
./restore.sh --in-place --yes 1a2b3c4d
```

Takes a safety dump of the current DB first (`~/backups/mattermost/restore/<instance>/`),
then replaces DB, files, config and plugins with the snapshot and starts the app.

If the snapshot was taken with an older Mattermost than `docker-compose.yml`
names, Mattermost migrates the restored DB forward on start. To return exactly
to that version, set the image tag from `config/versions.txt` first.

## New host (quebec is gone)

```bash
git clone <this repo> ~/git/<stack> && cd ~/git/<stack>
mkdir -p ~/.config/mattermost-backup
cat > ~/.config/mattermost-backup/env <<'X'
RESTIC_REPO_PATH=/mnt/usb/restic-mattermost
X
echo '<password from the password manager>' > ~/.config/mattermost-backup/restic-password
chmod 600 ~/.config/mattermost-backup/restic-password

# .env (secrets) comes out of the snapshot:
docker run --rm -v /mnt/usb/restic-mattermost:/repo -v ~/.config/mattermost-backup/restic-password:/pw:ro \
  -v "$PWD:/out" -e RESTIC_REPOSITORY=/repo -e RESTIC_PASSWORD_FILE=/pw restic/restic:0.20.0 \
  dump --tag <instance> latest /backup/<instance>/config/.env > .env

./restore.sh --in-place --yes latest
```

05ten only: create `/opt/mattermost/data` owned by `999:995` first.

## Move the repository to another disk

```bash
# mount the disk, then copy every snapshot across and point the env at it
docker run --rm -v ~/backups/restic-mattermost:/src -v /mnt/usb/restic-mattermost:/repo \
  -v ~/.config/mattermost-backup/restic-password:/pw:ro -e RESTIC_REPOSITORY=/repo -e RESTIC_PASSWORD_FILE=/pw \
  -e RESTIC_FROM_REPOSITORY=/src -e RESTIC_FROM_PASSWORD_FILE=/pw restic/restic:0.20.0 init --copy-chunker-params
# ...same mounts...  restic/restic:0.20.0 copy
sed -i 's|^RESTIC_REPO_PATH=.*|RESTIC_REPO_PATH=/mnt/usb/restic-mattermost|' ~/.config/mattermost-backup/env
```
