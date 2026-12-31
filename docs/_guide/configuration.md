---
title: Configuration
description: YAML-first setup, generated config, deploy mount, secrets, local overrides, and optional settings.
nav_order: 3
---

## Generate the backup config

Run:

```sh
bundle exec kamal-backup init
```

`init` creates `config/kamal-backup.yml` if it is missing, then prints the accessory block to add to `config/deploy.yml`. It does not edit `config/deploy.yml`, and it does not create `config/kamal-backup.local.yml`.

The generated backup config looks like this:

```yaml
app: your-app
accessory: backup
databases:
  - name: app
    adapter: postgres
    url: postgres://your-app@your-db:5432/your_app_production
    password:
      secret: DATABASE_PASSWORD
paths:
  - /data/storage
restic:
  repository: s3:https://s3.example.com/your-app-backups
  password:
    secret: RESTIC_PASSWORD
  init_if_missing: true
backup:
  schedule: 1d
```
{: data-title="config/kamal-backup.yml"}

Edit that file for production. It is the main backup configuration: app name, database sources, restic repository, file paths, and schedule.

File backups are opt-in. `kamal-backup` snapshots files only when `paths` is explicitly configured; it never infers `storage` or another file path from Rails. Omit `paths` (or set `paths: []`) for a database-only backup.

`kamal-backup.yml` uses the grouped shape shown above. Older flat YAML keys such as `database_adapter`, `backup_paths`, and `restic_repository` are rejected so configuration stays explicit. See [Upgrading](/upgrading/) when moving from 0.2.

## Default options

- `accessory`: the Kamal accessory name. The default is `backup`.
- `app`: the app tag used on restic snapshots.
- `databases`: one or more PostgreSQL, MySQL/MariaDB, or SQLite databases to back up.
- `paths`: optional filesystem paths to snapshot from mounted volumes. Entries can be strings or mappings with `path` and `exclude`. No files are backed up when this is omitted or empty.
- `restic.repository`: the restic repository location, such as S3-compatible storage, SFTP, rclone, a restic REST server, or a filesystem path.
- `restic.password.secret`: the Kamal secret env var that contains the restic password.
- `restic.rest.username` and `restic.rest.password`: optional restic REST server credentials. These become `RESTIC_REST_USERNAME` and `RESTIC_REST_PASSWORD`.
- `restic.s3.access_key_id` and `restic.s3.secret_access_key`: optional S3 credentials under any secret name. These become `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`, which restic and the R2 mirror both use. An `AWS_ACCESS_KEY_ID` or `AWS_SECRET_ACCESS_KEY` already set in the accessory env takes precedence.
- `restic.init_if_missing`: run `restic init` when the repository has not been initialized yet.
- `backup.schedule`: how often the accessory runs backups. `1d` means once per day.
- `backup.enabled`: whether the accessory takes scheduled backups. Defaults to `true`. Set it to `false` to bring an accessory up that can restore, list and check, but will never write a backup of its own. See [Migrating to a new host](/migrating-hosts/).
- `r2`: optional mirror of a Cloudflare R2 bucket to AWS S3 after each backup. See [Mirroring a Cloudflare R2 bucket to AWS S3](#mirroring-a-cloudflare-r2-bucket-to-aws-s3).

For MySQL, change the database settings:

```yaml
databases:
  - name: app
    adapter: mysql
    url: mysql2://app@app-mysql:3306/app_production
    password:
      secret: DATABASE_PASSWORD
```
{: data-title="config/kamal-backup.yml"}

For SQLite, point at the database file inside the accessory:

```yaml
databases:
  - name: app
    adapter: sqlite
    path: /data/storage/production.sqlite3
```
{: data-title="config/kamal-backup.yml"}

That path should be the live SQLite database file as mounted into the backup accessory. The SQLite adapter creates its own temporary backup file before sending it to restic.

When a configured SQLite database file lives under a configured file backup path, `kamal-backup` automatically excludes that database file plus its `-wal` and `-shm` sidecar files from the restic file snapshot. The SQLite database backup still runs separately through `sqlite3 .backup`.

You can also declare path-level excludes explicitly. These only apply to the restic file backup, not to database dump backups:

```yaml
databases:
  - name: app
    adapter: sqlite
    path: /rails/storage/production.sqlite3
paths:
  - path: /rails/storage
    exclude:
      - /rails/storage/*.sqlite3
      - /rails/storage/*.sqlite3-wal
      - /rails/storage/*.sqlite3-shm
```
{: data-title="config/kamal-backup.yml"}

For a live SQLite database in WAL mode, mount the storage volume read-write in the backup accessory so SQLite can open the database, WAL, and shared-memory files normally:

```yaml
volumes:
  - "your_app_storage:/data/storage"
  - "your_app_backup_state:/var/lib/kamal-backup"
```
{: data-title="config/deploy.yml"}

If you require the backup accessory to have no write access to app storage, do not point it at a live WAL database over a read-only mount. Have the writer create a WAL-less snapshot, then point the SQLite database `path` at that snapshot. That is an advanced hardening tradeoff, not the normal SQLite setup.

## Add the accessory

Copy the accessory block printed by `init` into your Kamal deploy config, then mount the generated backup config with `files:`.

```yaml
accessories:
  backup:
    image: ghcr.io/meceo/kamal-backup:master
    host: chatwithwork.com
    files:
      - config/kamal-backup.yml:/app/config/kamal-backup.yml:ro
    env:
      secret:
        - DATABASE_PASSWORD
        - RESTIC_PASSWORD
        - AWS_ACCESS_KEY_ID
        - AWS_SECRET_ACCESS_KEY
    volumes:
      - "chatwithwork_storage:/data/storage"
      - "chatwithwork_backup_state:/var/lib/kamal-backup"
```
{: data-title="config/deploy.yml"}

The `files:` line is what keeps non-secret backup settings out of environment variables. Kamal uploads `config/kamal-backup.yml` and mounts it read-only into the accessory.
The storage volume is writable so production file restores and live SQLite WAL backups can work. For a backup-only
accessory, append `:ro`; remove it and reboot the accessory before running `restore production`.

## Secrets

Keep secrets in Kamal secrets:

```sh
RESTIC_PASSWORD=...
DATABASE_PASSWORD=...
AWS_ACCESS_KEY_ID=...
AWS_SECRET_ACCESS_KEY=...
```

If the repository URL contains credentials, declare it as a secret reference instead:

```yaml
restic:
  repository:
    secret: RESTIC_REPOSITORY
```
{: data-title="config/kamal-backup.yml"}

For a restic REST server, prefer keeping credentials out of the repository URL:

```yaml
restic:
  repository: rest:https://backup.example.com/prod
  rest:
    username:
      secret: RESTIC_REST_USER
    password:
      secret: RESTIC_REST_PASSWORD
```
{: data-title="config/kamal-backup.yml"}

## Repository backends

The accessory passes restic's supported backend environment variables through to restic. Choose the repository
prefix and supply its credentials as Kamal secrets:

| Repository | Prefix or form | Typical configuration |
| --- | --- | --- |
| Filesystem | `/path/to/repository` | Mount persistent storage at that path. |
| REST server | `rest:https://…` | `RESTIC_REST_USERNAME`, `RESTIC_REST_PASSWORD` |
| S3-compatible | `s3:https://…` or `s3:region:bucket` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, or other secret names through `restic.s3.access_key_id` and `restic.s3.secret_access_key` |
| SFTP | `sftp:user@host:/path` | Dedicated SSH key and verified `known_hosts` |
| Backblaze B2 | `b2:bucket:path` | `B2_ACCOUNT_ID`, `B2_ACCOUNT_KEY` |
| Azure Blob Storage | `azure:container:/path` | The applicable `AZURE_*` variables |
| Google Cloud Storage | `gs:bucket:/path` | The applicable `GOOGLE_*` variables |
| OpenStack Swift | `swift:container:/path` | The applicable `OS_*`, `ST_*`, or `HP_*` variables |
| rclone | `rclone:remote:path` | An rclone config file or `RCLONE_CONFIG_<REMOTE>_*` variables |

Consult [restic's repository guide](https://restic.readthedocs.io/en/v0.18.1/030_preparing_a_new_repo.html)
for the backend-specific variables. Never put credentials directly in `config/kamal-backup.yml`.

## Rclone repositories

The accessory includes rclone, and restic officially supports using it to reach services outside restic's native
backends. Once a remote named `archive` works in rclone, use it directly:

```yaml
restic:
  repository: rclone:archive:kamal-backup/your-app
  password:
    secret: RESTIC_PASSWORD
```
{: data-title="config/kamal-backup.yml"}

For an existing rclone config, mount only that file and tell rclone where it is:

```yaml
accessories:
  backup:
    env:
      clear:
        RCLONE_CONFIG: /run/kamal-backup/rclone.conf
      secret:
        - RCLONE_CONFIG_PASS
    volumes:
      - "/etc/kamal-backup/rclone.conf:/run/kamal-backup/rclone.conf:ro"
```
{: data-title="config/deploy.yml"}

`RCLONE_CONFIG_PASS` is needed only when the config file is encrypted. Keep the config file outside the app
repository when it contains tokens or credentials. You can instead configure a remote entirely through Kamal env,
using rclone's `RCLONE_CONFIG_<REMOTE>_TYPE` and backend-specific variables; `kamal-backup` passes every
`RCLONE_*` variable through to restic and redacts secret values in its own output.

Restic starts and stops `rclone serve restic --stdio` itself—do not run a separate rclone daemon. See restic's
[rclone backend documentation](https://restic.readthedocs.io/en/v0.18.1/030_preparing_a_new_repo.html#other-services-via-rclone)
and the official [rclone backend announcement](https://restic.net/blog/2018-04-01/rclone-backend/).

## Mirroring a Cloudflare R2 bucket to AWS S3

Add an `r2` section to mirror an R2 bucket into a prefix of an AWS S3 bucket with `rclone sync` after each backup:

```yaml
r2:
  endpoint: https://ACCOUNT_ID.r2.cloudflarestorage.com
  bucket: production
  access_key_id:
    secret: R2_ACCESS_KEY_ID
  secret_access_key:
    secret: R2_SECRET_ACCESS_KEY
  destination: my-backups/r2-production
  region: eu-central-1
```
{: data-title="config/kamal-backup.yml"}

Add `R2_ACCESS_KEY_ID` and `R2_SECRET_ACCESS_KEY` to the accessory's Kamal secrets. The S3 side uses
`AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`, and `region` is the S3 bucket's region. `bucket` is the whole R2
bucket's name, without a path. The sync runs after the restic backup is recorded, so a failed sync never loses that
backup. The `r2` section needs the `ghcr.io/meceo/kamal-backup:master` image: `ghcr.io/crmne/kamal-backup` rejects
it as an unknown key, whatever its version.

Take the local gem from the same fork, because the `kamal-backup` gem on RubyGems also rejects the `r2` section, and
commands run from your machine stop when the local version does not match the accessory's:

```ruby
gem "kamal-backup", github: "meceo/kamal-backup", branch: "master"
```
{: data-title="Gemfile"}

After the accessory pulls a newer `master` image, run `bundle update kamal-backup` so both run the same code.

The mirror uses the same AWS credentials as restic. To give it its own, for example when the restic repository is not
on AWS, add `destination_access_key_id` and `destination_secret_access_key` to `r2`, each as `{ secret: NAME }`.

To keep the AWS credentials under other secret names, map them in `restic.s3`:

```yaml
restic:
  s3:
    access_key_id:
      secret: KAMAL_BACKUP_AWS_ACCESS_KEY_ID
    secret_access_key:
      secret: KAMAL_BACKUP_AWS_SECRET_ACCESS_KEY
```
{: data-title="config/kamal-backup.yml"}

Remove `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` from the accessory env when you do, because values set there
take precedence over `restic.s3`.

`destination` must be `bucket/prefix`. The sync deletes objects under that prefix that are not in R2, so keep the
restic repository and other apps' mirrors in their own folders, such as `my-backups/restic` next to
`my-backups/r2-production`. Before each sync, `kamal-backup` refuses to sync when a restic repository (a folder with a
`config` file and a `keys/` folder) is in a folder above the destination or at it. That check lists every object
directly in each of those folders, so with a flat layout such as Active Storage's it lists the whole mirror before
each sync. On the first sync to a destination,
it also lists the whole destination and the whole R2 bucket, and refuses a restic repository anywhere below the
destination or anywhere in R2, because the mirror does not copy restic repositories. It remembers that check in the
state directory, so later syncs skip those full listings until `bucket`, `endpoint`, `destination` or
`restic.repository` (or the contents of `restic.repository_file`) changes: a restic repository put below the destination or into R2 in any other way is not caught. These checks work however `restic.repository` is written, and they also apply when the accessory env sets
`R2_SYNC_DESTINATION` directly. The AWS credentials need `s3:ListBucket` on the whole destination bucket. A policy that
limits listing to the destination prefix with an `s3:prefix` condition makes every sync stop with an access error.

The sync also stops when the R2 bucket lists no objects but the mirror has some, because it would empty the mirror, for
example after a typo in `bucket`. If R2 is empty on purpose, empty the mirror prefix yourself. It stops as well when an
earlier sync to the `destination`, to a folder below it or to the nearest folder above it came from another `bucket` or
`endpoint` and that mirror still has objects, because the sync would replace them with another bucket's files. The
state directory remembers which bucket each `destination` was last synced from. To mirror another bucket, give it its
own `destination` outside the earlier ones, or delete `r2_checked.json` from the state directory if the change is on
purpose, which forgets every earlier `destination`. This check needs the state directory on a volume, as in the
accessory examples.

`kamal-backup validate` run inside the accessory checks the `r2` secrets and the folders above and at the destination
without syncing, so with a flat layout it also lists the whole mirror. Those listings stop at the sync limit below, half
of `backup.schedule`. It also reports another `bucket` or `endpoint` for a mirror that has objects, skips the full
listings and does not contact R2. Run from your machine, it checks that the `r2` secrets are set.

A sync may run for at most half of `backup.schedule`, 12 hours with `1d`, and the checks before it count toward
that limit. When the checks reach it, including a listing still running, the mirror stops without syncing and the
backup command reports it. rclone also lists a folder in both buckets before it copies from it, and Active Storage
keeps every object in one folder, so with that layout each sync lists the mirror twice and R2 once, and the first sync
to a destination lists each of them once more. Those two full listings may run for the whole `backup.schedule`: when
they finish after the sync limit, the backup command reports it and the next backup syncs. Choose a `backup.schedule`
whose half is long enough for the listings of each sync, or the mirror never copies anything. The scheduler counts
`backup.schedule` from the start of each backup, so a sync that stops at its limit does not postpone the next database
backup as long as the restic backup before it takes less than half of `backup.schedule`: with `1d`, backups stay 24
hours apart. A backup that runs past the next slot skips it and waits for the slot after, and so does a first sync
whose full listings run that long, so no database backup is taken in that slot. When the sync stops at its limit, it
deletes nothing, the backup command reports the stop,
and the next backup continues the copy. The first sync of a large bucket can take more than one backup to finish.
rclone does not retry a failed sync within the same backup, so a retry never extends that limit: the next backup
retries instead. An object that takes longer than the limit to copy starts over each time and is never mirrored, and
nothing is deleted until a sync finishes, so choose a `backup.schedule` at least twice as long as the
largest object takes to copy.

rclone copies objects larger than 200 MiB to S3 as multipart uploads. When a sync stops at its limit, or the accessory
is stopped or rebooted while a sync runs, an unfinished upload can leave its parts in the bucket: S3 bills for them,
but no listing shows them. Add a lifecycle rule to the destination bucket that aborts incomplete multipart uploads
after a few days.

If a `{ secret: NAME }` in `restic.s3` is not set, a backup stops with an error that names it before restic runs, and
the scheduler does not start. When `restic.repository` is set and is neither `s3:` nor `rclone:`, restic does not use
the `restic.s3` secrets, so a missing one does not stop the backup: it is taken and recorded, and the mirror then stops
on that secret unless `r2` sets its own `destination_access_key_id` and `destination_secret_access_key`. If a `{ secret: NAME }`
in `r2` is not set, the backup is also taken and recorded, and the mirror stops with an error that names it instead of
running rclone without credentials. `backup`, `schedule` and `validate` require the `restic.s3` secrets when backups
are enabled, and `backup --force` does even with `backup.enabled: false`. Restores and the other commands do not, so they can use AWS
credentials from elsewhere, such as `~/.aws/credentials`. Enable versioning on the S3 bucket to
keep deleted or overwritten objects.

Each run compares the modification times rclone lists, without reading every object's metadata, so unchanged objects
cost no extra requests. An object changed in R2 after its last copy is copied again, unless it kept the same size and R2 has no MD5 for it, as with a multipart upload. An object replaced in R2 while
the mirror is copying its old version can keep that old version until it changes again. Keys that are never
overwritten, such as Active Storage's, are not affected.

## SFTP repositories

The accessory image includes an SSH client, so restic can use an SFTP repository:

```yaml
restic:
  repository: sftp:backup@backups.example.com:/srv/restic/your-app
  password:
    secret: RESTIC_PASSWORD
```
{: data-title="config/kamal-backup.yml"}

Restic's SFTP backend needs non-interactive SSH authentication. Create a dedicated key for this accessory, authorize
its public key for a restricted account on the repository host, and bind-mount only that private key and a verified
`known_hosts` file:

```yaml
accessories:
  backup:
    volumes:
      - "/etc/kamal-backup/ssh/id_ed25519:/root/.ssh/id_ed25519:ro"
      - "/etc/kamal-backup/ssh/known_hosts:/root/.ssh/known_hosts:ro"
```
{: data-title="config/deploy.yml"}

Create those files on every Kamal host that can run the accessory, and verify the repository host's fingerprint before
adding it to `known_hosts`. Do not mount the Kamal host's entire `.ssh` directory: a dedicated key limits what a
compromised accessory can reach. SSH authentication setup and key rotation remain the operator's responsibility.

`RESTIC_PASSWORD` encrypts the restic repository; it is not the SSH account password. Password-prompt authentication
is unsuitable for unattended backups, so the image does not include `sshpass`.

If you do not want the restic password value in the process environment, point restic at a mounted file instead:

```yaml
restic:
  password:
    file: /run/secrets/restic-password
```
{: data-title="config/kamal-backup.yml"}

The same works for the repository string when needed:

```yaml
restic:
  repository_file: /run/secrets/restic-repository
```
{: data-title="config/kamal-backup.yml"}

`dump` uses that path from the accessory's mounted config. It does not read the file on your machine or pass the path on the SSH command line.

## Validate before boot

Run this before booting or rebooting the accessory:

```sh
bundle exec kamal-backup validate
```

With a normal `config/deploy.yml`, `validate` checks the backup accessory config before the accessory has to be running. It catches missing app, database, and restic settings, invalid configured backup paths, and required Kamal secrets that resolve to empty values.

## Local restores

`restore local` and `drill local` infer:

- production source settings from `config/kamal-backup.yml`
- local database settings from `config/database.yml`
- local state under `tmp/kamal-backup`

File paths are never inferred. If production `paths` are configured, add `config/kamal-backup.local.yml` with the local targets in the same order. Database-only backups do not need local file paths.

```yaml
databases:
  - name: app
    adapter: postgres
    url: postgres://localhost/chatwithwork_development
paths:
  - storage
state:
  path: tmp/kamal-backup
```
{: data-title="config/kamal-backup.local.yml"}

## Useful options

These options are supported but not included in the generated default config:

```yaml
restic:
  check_after_backup: true
  check_read_data_subset: 5%
  forget_after_backup: true
  retention:
    keep_last: 7
    keep_daily: 7
    keep_weekly: 4
    keep_monthly: 6
    keep_yearly: 2
```
{: data-title="config/kamal-backup.yml"}

`restic.forget_after_backup` defaults to enabled unless explicitly set to a falsey value such as `false`, `0`, `no`, `n`, or `off`.

You can also apply the same retention policy manually with `kamal-backup prune`. Pruning runs `restic forget --prune` for each configured database and file snapshot group, so database snapshots and file snapshots retain their own history. If a stale lock blocks prune, run `kamal-backup unlock`, then retry.

Environment variables can still override YAML values when you need an emergency override, but the clean setup is YAML for configuration and Kamal secrets for secrets.
