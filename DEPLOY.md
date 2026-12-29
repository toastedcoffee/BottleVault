# Deploying and updating BottleVault

How to update the running app **without losing user data** and while knowing,
before you pull, whether a change is a routine refresh or one that needs a
backup and a maintenance window.

Prod runs from [`docker-compose.prod.yml`](docker-compose.prod.yml) pasted into
Dockge on TrueNAS — there is no git clone on the server. Images come from GHCR
(`ghcr.io/toastedcoffee/bottlevault-{api,web}`). CI overwrites `:latest` only
from `main`; feature branches publish to `:<tag>` via a `workflow_dispatch`
input. See CLAUDE.md's "Deployment model" section for the source of truth on
that flow.

---

## 1. Classify the change first

Every update falls into one of these. Decide which **before** touching prod.

| Change type | Category | What to do | User impact |
|---|---|---|---|
| Frontend only (web image) | ✅ Safe | Pull + `up -d` | ~seconds while `web` recreates |
| Backend code, **no** new migration | ✅ Safe | Pull + `up -d` | ~seconds + up to ~40s until the `api` healthcheck passes |
| Compose / env-var change only | ✅ Safe | `up -d` (no pull needed) | Restarts the affected service(s) |
| **Additive** migration (new `V*.sql`: new table/column, new index) | ⚠️ Back up first | Snapshot → test on `:<tag>` → deploy | `api` restart while Flyway applies |
| **Destructive / backfill** migration (drop or rename a column, move data) | 🛑 Back up + planned window | Snapshot → test on a **copy** of prod data → deploy in a quiet window | Potentially longer; data at risk if the migration is wrong |
| Postgres **major** version bump (e.g. 16 → 17) | 🛑 Back up + planned | `pg_dump`/restore or `pg_upgrade`; never just repoint the image | Real downtime |

**Honest caveat:** the stack is single-replica with no rolling deploy, so *every*
update is a brief blip today. True zero-downtime (two `web` replicas or
blue/green behind the tunnel) is a separate infrastructure change, not covered
here.

### How to tell which row you're in

From a checkout of the commit range you're about to deploy:

```bash
# Does this update include a database migration? If this prints anything,
# you are in a ⚠️ / 🛑 row — back up before deploying.
#
# Both paths matter. The SQL migrations live under resources/, but a Flyway
# JVM migration (V8) is Kotlin under kotlin/db/migration/, and checking only
# the first path misses it silently.
git diff --name-only <deployed-sha>..<new-sha> --   backend/src/main/resources/db/migration/   backend/src/main/kotlin/db/migration/

# Which parts changed at all?
git diff --stat <deployed-sha>..<new-sha>
```

A migration file under **either** of those directories is the single signal
that a backup is required. Whether it's "additive" or "destructive" is a
judgement call — read the SQL: `CREATE TABLE`/`ADD COLUMN`/`CREATE INDEX` is
additive; `DROP`, `ALTER ... TYPE`, `RENAME`, or any `UPDATE`/`DELETE` backfill
is destructive and needs the full-care path.

### The CI gate answers this before the deploy

[`.github/workflows/migration-gate.yml`](.github/workflows/migration-gate.yml)
runs the same classification on every PR, so the question gets asked while the
PR is open rather than while the deploy is running. It separates two cases that
are **not** the same severity:

| What the PR does | Gate response | Why |
|---|---|---|
| **Adds** a migration | Labels it `requires-backup`, comments §4/§5, check stays **green** | Forgetting a backup costs you the rollback, not the deploy. Advisory. |
| **Edits, deletes, or renames** a migration already on `main` | Check goes **red** | Flyway checksums applied migrations and validates at startup. The API will not boot, and `flyway repair` is forbidden here. A label cannot stop a merge; this needs to. |

The rule for "already on `main`" is the PR's own diff status against the merge
base, not a hardcoded version floor. A floor rots — this file and CLAUDE.md both
said "V1-V6 are applied" while V7-V9 were live.

One asymmetry is deliberate and counterintuitive. `BaseJavaMigration.getChecksum()`
returns null unless overridden, so Flyway does **not** checksum a Kotlin
migration's content: editing V8 is safe where editing an applied `.sql` file is
not, which is also why V8 can carry an SPDX header and the applied `.sql`
migrations cannot. Deleting or renaming V8 still breaks validation, so that
case still blocks.

There is a real window where editing a migration is safe — it is on `main` but
not yet deployed, since CI publishes `:latest` on merge while deploys are
manual. Rather than try to detect that, the gate blocks by default and takes an
explicit override: apply the `migration-edit-approved` label and the check
re-runs and goes green, with the override recorded in its PR comment.

The classifier is [`scripts/check-migration-changes.sh`](scripts/check-migration-changes.sh),
which reads a PR's file list on stdin, so you can run it by hand against any PR
without waiting for CI:

```bash
gh api "repos/toastedcoffee/BottleVault/pulls/<n>/files" --paginate   --jq '.[] | [.status, .filename, (.previous_filename // "")] | @tsv'   | bash scripts/check-migration-changes.sh
```

### Does this release need a maintenance window?

The table above answers *"do I need a backup?"* — that axis is about data safety
and is unchanged. This one answers *"will users notice?"*, and it exists because
the answer stopped being "always" once the stack learned to shut down cleanly and
serve the SPA independently of the API.

| Class | What it covers | User impact | Procedure |
|---|---|---|---|
| **A — no window** | Frontend-only changes. Backend changes with no migration. **Additive** migrations: new tables, new nullable columns, new indexes built `CONCURRENTLY`. | SPA keeps serving throughout. `/api/` returns 502 for ~30–60s while the API restarts; the in-app banner explains it. | Pull + `up -d`. |
| **B — window** | **Destructive or incompatible** migrations: drops, renames, `NOT NULL` on an existing column, type changes. Postgres version bumps. TrueNAS updates. Anything where old code would break against the new schema. | Real downtime, 2–5 minutes. | Snapshot → flip the maintenance flag → pull + `up -d` → verify → unflip. |

Class B is not a failure. For a closed beta, a branded "back in 15 minutes" page
and a note to users is a completely adequate answer, and it is the answer that
doesn't add a distributed system to the maintenance burden.

**The distinction is only meaningful if you make it during review.** A rename that
slips through as Class A is exactly the case that breaks. Ask the question when
the PR is opened, not when the deploy is running.

### Snapshot before every migration

Once PGDATA lives on its own ZFS dataset, a pre-migration snapshot is one command
and gives you instant rollback:

```bash
./scripts/pg-snapshot.sh <pool>/appdata/bottlevault-pg
```

Run it on the TrueNAS host as root, before `docker compose pull`. The script
prints the rollback procedure on completion. It refuses to run against a dataset
that has children, since that is the signature of a non-dedicated dataset whose
rollback would take unrelated data with it.

This is a **local** safety net for the likeliest data-loss event — a bad migration
or an application bug — not disaster recovery. It does not survive pool loss.
Offsite, point-in-time backup (e.g. pgBackRest to object storage) is a separate
layer and is not yet set up for this deployment.

### Pin your images in production

`docker-compose.prod.yml` ships with floating tags so a fresh self-hoster gets a
working stack. In production, pin them, so `docker compose pull` can never restart
your database on a minor version you did not choose:

```bash
docker exec bottlevault-db postgres --version
docker inspect --format '{{.Config.Image}}' bottlevault-tunnel
```

Set `POSTGRES_IMAGE` and `CLOUDFLARED_IMAGE` in the Dockge environment to the
exact versions those report, and bump them deliberately. Postgres **minor**
upgrades (16.x → 16.y) need no dump/restore; **major** upgrades do — see the
classification table above.

Pin `EGRESS_IMAGE` the same way. It is BottleVault's own egress proxy image,
published by CI with every `main` build under that build's commit SHA. Pin the
tag and its digest together:

```bash
docker buildx imagetools inspect ghcr.io/toastedcoffee/bottlevault-egress:<commit-sha>
# EGRESS_IMAGE=ghcr.io/toastedcoffee/bottlevault-egress:<commit-sha>@sha256:<digest>
```

The image contains Squid and other GPL-licensed Alpine packages. Their complete
corresponding source, with each package's build recipe and licence text, is
published beside every egress tag as `<tag>-source` (for example
`ghcr.io/toastedcoffee/bottlevault-egress:<commit-sha>-source`).
`/usr/share/doc/bottlevault/SOURCE` inside the image says how to copy it out.

---

## 2. Where your data lives (why safe updates are safe)

Nothing user-facing is stored inside a container. Per
[`docker-compose.prod.yml`](docker-compose.prod.yml):

- **Database** → host bind mount `./data/postgres`
  (on TrueNAS: `/mnt/<pool>/configs/stacks/bottlevault/data/postgres`)
- **Bottle photos** → host bind mount `./data/uploads`
  (on TrueNAS: `/mnt/<pool>/configs/stacks/bottlevault/data/uploads`),
  mounted inside the `api` container at `/data/uploads` — see §7c if your stack
  still says `/app/uploads`
- **Web request logs** → host bind mount `./data/logs/nginx`
  (on TrueNAS: `/mnt/<pool>/configs/stacks/bottlevault/data/logs/nginx`)
- **Sessions** are stateless JWTs validated by the backend — restarting
  containers does **not** log anyone out.

Pulling a new image and recreating a container never touches those directories.
The only way to lose data is to delete the bind mounts (or the dataset). So:

> **Never** run `docker compose down -v`, and never delete the stack in a way
> that offers to remove volumes or the `./data` directory. Image pulls are
> always safe; deleting data is the only destructive act.

**What the access log contains.** nginx records a line per external request:
timestamp, request line, status, bytes sent, referer, user-agent, and — when
Cloudflare is in front — its two-letter country header as `cc=`. **No IP
addresses are recorded in the access log.** Requests from the container's own
healthcheck arrive on loopback and are excluded. Without Cloudflare — or for
any client that reaches the published port directly instead of through
Cloudflare — the `cc=` field reads `-`, not empty, and the line is otherwise
an ordinary access-log entry. A daily job can save a count of requests per
country, which stays when these lines are deleted (§11, "Scheduled jobs"). No
address, page or browser goes into it.

The country field is only as trustworthy as the ingress path: nothing stops a
client that reaches nginx directly, bypassing Cloudflare, from setting its own
`CF-IPCountry` header. Read `cc=` values with more caution on a deployment
reachable outside the tunnel.

nginx does not rotate these logs itself, so the log directory keeps growing
until you set up the daily "Web log rotation" job in §11. With that job, the
files it renames are deleted once their last line is as old as the number of
days the job is given (30 in §11). Lines are small — a few hundred bytes per
request at most — but check the directory occasionally either way, not just the
access log: `error.log` shares the mount and grows fastest during exactly the
outages you'd want to notice.

```bash
du -h data/logs/nginx/
```

To turn request logging off entirely, remove the `volumes:` block from the
`frontend` service; logs then go to `docker logs` and are discarded when the
container is rebuilt.

If `frontend` won't come up after setting `WEB_LOG_PATH`, check
`docker logs bottlevault-web` for an nginx permission error on
`/var/log/nginx` — an unwritable or misconfigured log path makes nginx exit at
startup. Because `tunnel` waits on `frontend: condition: service_healthy`, a
bad path won't just log an error; it stalls a cold `docker compose up` at the
tunnel gate and can look like a hang.

**Error logs.** The same mount replaces nginx's `error.log -> /dev/stderr`
symlink, so runtime nginx errors go to `data/logs/nginx/error.log` rather than
`docker logs`. Startup failures still reach `docker logs`, because they happen
before the configuration is loaded. Unlike the access log, error-log entries
can include a client network address: behind a tunnel that's the internal
tunnel container's address (harmless), but on a deployment that publishes a
host port directly, it can be the client's own address.

---

## 3. Standard safe update (✅ rows)

**Dockge:** open the `bottlevault` stack → **Update** (Dockge does `pull` +
`up -d`, recreating only containers whose image changed).

**CLI equivalent:**

```bash
cd /mnt/<pool>/configs/stacks/bottlevault
# Pull only the app images so the postgres container isn't churned.
docker compose -f docker-compose.prod.yml pull backend frontend
docker compose -f docker-compose.prod.yml up -d
```

Startup ordering is handled by `depends_on`: `backend` waits for Postgres to be
healthy, and `frontend` waits only for `backend` to have *started* (not to be
healthy) — nginx serves immediately and returns 502 on `/api/` until the API
passes its readiness probe. The `tunnel` service then waits for `frontend` to be
healthy.

**Verify after updating:**
1. Hard-reload the app (users must reload — an open tab keeps running the old
   assets until refreshed).
2. Open an existing bottle to confirm data is intact.
3. Spot-check whatever the update changed.

---

## 4. Back up before ⚠️ / 🛑 updates

Two backup methods. **The ZFS snapshot is the primary one** because it captures
the database *and* the uploads directory atomically — a `pg_dump` alone misses
the bottle photos.

### ZFS snapshot (recommended — full, atomic, fast to roll back)

TrueNAS UI: **Datasets → the `bottlevault` stack dataset → Create Snapshot**,
with **Recursive** ticked. Or on the shell:

```bash
zfs snapshot -r <pool>/configs/stacks/bottlevault@pre-update-$(date +%Y%m%d-%H%M)
```

**The `-r` is not optional if you followed the advice in
[`docker-compose.prod.yml`](docker-compose.prod.yml) and put the database on its
own dataset** — and the same applies if uploads live on one. `zfs snapshot`
without `-r` captures a single dataset, so on that layout it would snapshot the
parent alone and neither the database nor the photos. The command still reports
success. You would discover the backup was empty at the moment you needed it.

Recursive snapshots are taken atomically, so DB and photos still correspond to
the same instant. Rollback is where the split layout costs you something —
see §6.

### Logical DB dump (secondary — DB only, portable)

```bash
docker exec bottlevault-db pg_dump -U bottlevault --clean --if-exists bottlevault \
  > bottlevault-$(date +%Y%m%d-%H%M).sql
```

`--clean --if-exists` adds statements that drop objects before recreating them.
That does not make the file safe to pipe into the live database: restore it as
§6 describes. The dump does **not** include `./data/uploads`; copy that directory
separately if you rely on the dump alone.

---

## 5. Migration-bearing updates (⚠️ / 🛑 rows)

1. **Back up** (§4) — non-negotiable. Flyway migrations are forward-only; a bad
   one is the only thing that can corrupt or lose data.
2. **Test the migration off prod first.** Trigger CI `workflow_dispatch` with a
   `tag` input to publish `:<tag>` images, stand up a scratch stack pointed at
   `:<tag>` against a **copy** of the data, and confirm Flyway applies cleanly
   and the app still reads existing rows. (This is the dev/prod split described
   in CLAUDE.md's deployment section.)
3. **Deploy to prod** in a quiet window using the standard update (§3). On
   `api` startup Flyway applies the new `V*.sql` before the healthcheck passes.
4. **Confirm** the schema change landed and existing data survived, then re-run
   the §3 verify steps.

---

## 6. Rollback

**Bad image / app-level regression (no migration):** repoint the stack at the
previous image tag and `up -d`. Prefer deploying by immutable `:<tag>` over
`:latest` when you need a known-good target to fall back to.

**Bad migration or data corruption:** roll back the ZFS snapshot taken in §4.

**If the database and uploads are on their own datasets, the single command
below is not enough** — use the per-dataset commands that follow it instead.

```bash
docker compose -f docker-compose.prod.yml down          # stop writers first (NO -v)
# Only sufficient on an undivided stack dataset. If postgres/uploads have
# their own datasets, use the per-dataset commands below instead.
zfs rollback <pool>/configs/stacks/bottlevault@pre-update-YYYYMMDD-HHMM
docker compose -f docker-compose.prod.yml up -d
```

`zfs rollback` has no option to descend into child datasets — its `-r` and
`-R` flags mean "destroy newer snapshots", not "recurse", which is an easy and
expensive thing to misread. Roll back each dataset that holds data, naming the
same snapshot on each:

```bash
docker compose -f docker-compose.prod.yml down          # stop writers first (NO -v)
zfs rollback <pool>/configs/stacks/bottlevault/data/postgres@pre-update-YYYYMMDD-HHMM
zfs rollback <pool>/configs/stacks/bottlevault/data/uploads@pre-update-YYYYMMDD-HHMM
docker compose -f docker-compose.prod.yml up -d
```

Unlike the snapshot, this is **not atomic** — the datasets are restored one at a
time. That is harmless here because every writer is stopped first, which is why
`down` comes before the rollbacks rather than after. Do not skip it.

**If any snapshot newer than the target exists, every command above will
refuse** with `cannot rollback to '...': more recent snapshots or bookmarks
exist`. TrueNAS periodic snapshot tasks make this the common case, not the
exception. The fix is `-r` on the *rollback* — unlike `-r` on `zfs snapshot`,
which means "recurse into child datasets", `-r` on `zfs rollback` destroys
every snapshot newer than the target. That is the intended outcome here: you
are deliberately discarding everything created after the pre-update snapshot
in order to revert to it.

List what you actually have before rolling back, so a dataset you forgot does
not survive the restore holding post-migration data:

```bash
zfs list -r -t snapshot <pool>/configs/stacks/bottlevault
```

Or, from a logical dump, the `.sql` file made in §4. **Do not load it into the
live database:** if a migration has run since the dump, some of the file's drops
fail, `psql` carries on and exits successfully, and you are left with a mix of
old and new. Load it into a new database and swap the names instead. Lock the app
to yourself first (§11, emergency switch 1), then, on the Docker host as root:

```bash
DUMP=/path/to/bottlevault-YYYYMMDD-HHMM.sql
docker stop bottlevault-api     # do not restart the web container while it is stopped
```

Paste this as one command. It refuses a file that was cut short, and the names
change only if the whole file loaded:

```bash
tail -n 10 "$DUMP" | grep -q 'database dump complete' &&
docker exec bottlevault-db createdb -U bottlevault -T template0 bottlevault_restore &&
docker exec -i bottlevault-db psql -q -U bottlevault -d bottlevault_restore -v ON_ERROR_STOP=1 --single-transaction -f - < "$DUMP" > /dev/null &&
docker exec bottlevault-db psql -U bottlevault -d postgres -v ON_ERROR_STOP=1 -c \
  "ALTER DATABASE bottlevault RENAME TO bottlevault_old; ALTER DATABASE bottlevault_restore RENAME TO bottlevault;" &&
echo SWAPPED || echo "NOT SWAPPED: the live database is unchanged"
```

After `NOT SWAPPED`, see step 4 of "Restoring a nightly dump" below. If no error
was printed, the file is cut short: do not use it, and run
`docker start bottlevault-api`. After `SWAPPED`, print the restored schema version
and the one it replaced:

```bash
for db in bottlevault bottlevault_old; do
  echo "$db schema: V$(docker exec bottlevault-db psql -U bottlevault -d $db -tAc "select version from flyway_schema_history where success order by installed_rank desc limit 1")"
done
```

Then follow steps 2, 5, 6 and 7 of "Restoring a nightly dump", setting `OPS`,
`DUMPS` and `UPLOADS` first as that section shows. The two lines above are the
`schema:` lines step 2 compares. Like a nightly dump, the file holds no photos.

Rolling back the app image **below** the current schema version is not safe if a
migration has since run — restore the matching data snapshot too.

### Restoring a nightly dump

For a `bottlevault-YYYYMMDD-HHMM.dump` file written by `nightly-pg-dump.sh`
(§11). Run everything on the Docker host as root, in one bash shell, from top to
bottom.

A restore puts the whole database back to the moment of the dump. Everything
added or changed since is lost. The dump holds **no photos**. If you have a ZFS
snapshot from about the right time, roll that back instead (above): it returns
the database and the photos together. That matters most when photos were lost
too, or when the dump is older than the re-encoding of early photos: the API
replaced those files and deleted the originals, so an older dump names files
that no longer exist. Step 1 counts them. Photos added since the dump stay on
disk, attached to no bottle.

```bash
OPS=/mnt/<pool>/configs/bottlevault-ops        # the scripts directory (§11)
DUMPS=/mnt/<pool>/bottlevault-dumps            # your <dump dir> (§11)
DUMP=$DUMPS/bottlevault-YYYYMMDD-HHMM.dump     # the dump to restore
UPLOADS=/mnt/<pool>/configs/stacks/bottlevault/data/uploads
```

**1. Rehearse in a scratch container.** The live database is only read.

```bash
docker run -d --name bv-restore-test --network none -e POSTGRES_USER=bottlevault \
  -e POSTGRES_PASSWORD=rehearsal -e POSTGRES_DB=bottlevault \
  "$(docker inspect --format '{{.Config.Image}}' bottlevault-db)"
until docker exec bv-restore-test pg_isready -q -h 127.0.0.1 -U bottlevault -d bottlevault; do sleep 1; done
docker exec -i bv-restore-test pg_restore -U bottlevault -d bottlevault --no-owner --single-transaction < "$DUMP" && echo RESTORED
for t in users brands products bottles; do
  echo "$t live=$(docker exec bottlevault-db psql -U bottlevault -d bottlevault -tAc "select count(*) from $t") dump=$(docker exec bv-restore-test psql -U bottlevault -d bottlevault -tAc "select count(*) from $t")"
done
for c in bv-restore-test bottlevault-db; do
  echo "$c schema: V$(docker exec $c psql -U bottlevault -d bottlevault -tAc "select version from flyway_schema_history where success order by installed_rank desc limit 1")"
done
docker exec bv-restore-test psql -U bottlevault -d bottlevault -tAc "select image_path from bottles where image_path is not null" |
  { n=0; gone=0; while read -r p; do n=$((n+1)); [ -f "$UPLOADS/$p" ] || gone=$((gone+1)); done; echo "photos: $n in the dump, $gone missing on disk"; }
docker rm -f -v bv-restore-test
```

Go on only if it printed `RESTORED` and the counts differ from the live ones
only by what you know changed since the dump. (If it sits waiting for more than a
minute, the scratch container did not start: press Ctrl-C and read the
`docker run` error.)

**2. Decide which app images will run.** The API applies pending migrations
when it starts. Compare the two `schema:` lines from step 1.

- **Same version,** or **the dump is older and you are undoing damage to the
  data:** keep the current images. The API migrates the restored data forward.
  For a dump older than V9 or V11, run the check in §7a or §7d after step 4 and
  before step 5. (Before V10, `delete-user.sh` needs the older copy described
  under step 6.)
- **The dump is older and the newer release is what did the damage:** pin both
  app images to the commit that was running when the dump was taken (every
  commit on `main` has images tagged with its SHA). This must print the dump's
  version:

  ```bash
  docker run --rm --network none --entrypoint unzip ghcr.io/toastedcoffee/bottlevault-api:<commit-sha> -l app.jar |
    grep -o 'db/migration/V[0-9]*' | sort -uV | tail -n 1
  ```

  Never run an image that prints a **lower** version than the database. It
  still starts, with only a warning in its log, and one from before V14 shows
  every user's private catalog entries to everyone (§7f).

**3. Stop only the API and save the current state.** Lock the app to yourself
first (§11, emergency switch 1), so that nobody signs in before step 6.

```bash
docker stop bottlevault-api
(umask 077; docker exec bottlevault-db pg_dump -U bottlevault -d bottlevault -Fc > "$DUMPS/before-restore-$(date +%Y%m%d-%H%M).dump") && echo SAVED
```

The nightly job never deletes a file of that name. If it did not print `SAVED`,
take a snapshot (§4) before going on. **Do not restart or redeploy the web
container while the API is stopped:** nginx does not start when it cannot
resolve the API.

**4. Restore into a new database and swap the names.** Paste this as one
command. The names change only if the whole restore succeeded, and both change
together or not at all, so a failure leaves the live database as it was. (Do not
restore over the live database with `pg_restore --clean`: tables added since the
dump stay behind.)

```bash
docker exec bottlevault-db createdb -U bottlevault -T template0 bottlevault_restore &&
docker exec -i bottlevault-db pg_restore -U bottlevault -d bottlevault_restore --no-owner --single-transaction < "$DUMP" &&
docker exec bottlevault-db psql -U bottlevault -d postgres -v ON_ERROR_STOP=1 -c \
  "ALTER DATABASE bottlevault RENAME TO bottlevault_old; ALTER DATABASE bottlevault_restore RENAME TO bottlevault;" &&
echo SWAPPED || echo "NOT SWAPPED: the live database is unchanged"
```

After `NOT SWAPPED`, fix what the error names, remove the leftover with
`docker exec bottlevault-db dropdb -U bottlevault --if-exists bottlevault_restore`,
and run the command again, or give up with `docker start bottlevault-api`. "Is
being accessed by other users" means another `psql` session is open. If
`bottlevault_old` already exists, it is left from an earlier restore.

**5. Start the API.** With the current images:

```bash
docker start bottlevault-api
```

With pinned images instead: in the Dockge editor, set the `image:` lines of
`backend` and `frontend` to `:<commit-sha>`, save and **Deploy** (not Update).
Then check:

```bash
docker inspect --format '{{.State.Health.Status}}' bottlevault-api      # healthy, within a minute or so
docker logs --since 5m bottlevault-api 2>&1 | grep -iE 'flyway|migrat'
```

Once it is healthy, reload the app, sign in and open a few bottles. If the app
still calls the API unavailable, restart the web container: that is safe now.

**6. Redo what the restore undid,** before you lift the lockdown.

Sessions that had ended since the dump work again, so end them all (this is
"Sign everyone out now" in §11, including the `JWT_SECRET` rotation):

```bash
bash "$OPS/scripts/revoke-sessions.sh" --all
```

Then compare the accounts with the database you replaced:

```bash
sql() { docker exec bottlevault-db psql -U bottlevault -d "$1" -tAc "$2"; }
q="select email from users"
s="select email from users where disabled_at is not null"
echo "Deleted since the dump, delete again:"; comm -13 <(sql bottlevault_old "$q" | sort) <(sql bottlevault "$q" | sort)
echo "Created since the dump, now gone:";     comm -23 <(sql bottlevault_old "$q" | sort) <(sql bottlevault "$q" | sort)
echo "Suspended before the restore:"; sql bottlevault_old "$s"
echo "Suspended now:";                sql bottlevault "$s"
bash "$OPS/scripts/invite.sh" list
```

- Delete again every account that was deleted since:
  `bash "$OPS/scripts/delete-user.sh" user@example.com --uploads-dir "$UPLOADS"`
- Make the suspensions match (`suspend-user.sh`, with `--undo` to lift one).
- Passwords changed since the dump are the old ones again. Reset any that was
  changed because it had leaked (`reset-password.sh`).
- Invites used or revoked since the dump are open again. Revoke those that
  should not be.

**With pinned images from before V12,** part of this does not fit the older
schema. There are no suspensions, and before V10 no invites, so those commands
print `does not exist` errors, and an account that was suspended can sign in
again. Before V10 the current `delete-user.sh` also stops with that error and
deletes nothing. Use the copy from the pinned commit instead (§11, "Put the
scripts on the host"). A copy that old leaves the photos, so read the account's
id before deleting it, then remove `$UPLOADS/bottles/<user id>` yourself:

```bash
docker exec bottlevault-db psql -U bottlevault -d bottlevault -tAc "select id from users where email = 'user@example.com'"
```

If the database you replaced was itself the damaged one, these lists can be
wrong: check them against your own records too.

**7. Clean up** once you are sure, within a few days: both copies still hold
everything, including accounts deleted since. In a new shell, set the variables
at the top again first.

```bash
docker exec bottlevault-db dropdb -U bottlevault bottlevault_old
rm "$DUMPS"/before-restore-*.dump
```

**To undo the restore** before cleaning up:

```bash
docker stop bottlevault-api &&
docker exec bottlevault-db psql -U bottlevault -d postgres -v ON_ERROR_STOP=1 -c \
  "ALTER DATABASE bottlevault RENAME TO bottlevault_restore; ALTER DATABASE bottlevault_old RENAME TO bottlevault;"
```

Then start the API as in step 5. If you had pinned older images, set them back
and Deploy instead of using `docker start`: they must not run against the newer
database. The restored copy stays behind as `bottlevault_restore`. Once you are
sure you do not need it:

```bash
docker exec bottlevault-db dropdb -U bottlevault bottlevault_restore
```

---

## 7. Container / path reference

| Thing | Value |
|---|---|
| DB container | `bottlevault-db` (image `${POSTGRES_IMAGE:-postgres:16-alpine}` — the default tracks the latest 16.x, so set `POSTGRES_IMAGE` to pin it) |
| DB name / user | `bottlevault` / `bottlevault` |
| API container | `bottlevault-api` (`ghcr.io/toastedcoffee/bottlevault-api:latest`), runs as uid:gid `568:568` |
| Web container | `bottlevault-web` (`ghcr.io/toastedcoffee/bottlevault-web:latest`), runs as uid:gid `568:568` |
| Tunnel container | `bottlevault-tunnel` |
| Egress proxy container | `bottlevault-egress` (`ghcr.io/toastedcoffee/bottlevault-egress`, Squid, runs as uid:gid `31:31`; the API's only outbound path). `healthy` in `docker ps` means its TLS name check is live, and the API waits for it. In `docker logs`, each tunnel is two lines: the API's request on port `3128`, then the TLS check on `3129`, which ends `splice <host>` (allowed) or `terminate <name>` (refused: the TLS server name was missing, `-`, or not the host the tunnel asked for). A host off the allowlist is refused as `TCP_DENIED` |
| DB data (host) | `<stack>/data/postgres` |
| Uploads (host) | `<stack>/data/uploads` (`UPLOADS_PATH`), owned by uid 568 |
| Uploads (container) | `/data/uploads` (was `/app/uploads` before §7c) |
| Web logs (host) | `<stack>/data/logs/nginx` (`WEB_LOG_PATH`), owned by uid 568 |
| API security log (host) | `<stack>/data/logs/api` (`API_LOG_PATH`), owned by uid 568 |
| Migrations (repo) | `backend/src/main/resources/db/migration/V*.sql` and `backend/src/main/kotlin/db/migration/V*.kt` (Flyway JVM migrations) |
| Stack dir (TrueNAS) | `/mnt/<pool>/configs/stacks/bottlevault` |

---

## 7a. Pre-check before the name normalization migration (V7 to V9)

V9 adds a `UNIQUE` constraint on a normalized form of every brand name, and a
`UNIQUE(brand_id, normalized_name)` constraint on product names within a
brand. If two rows normalize to the same value, the migration fails partway
through and the API will not start. Run both checks below **before**
updating — against the `name` column, since this runs pre-V7, before the
rename to `display_name` — and merge or rename anything they return.

Normalization must match `NameNormalizer.normalize` in the Kotlin codebase:
trim, fold diacritics, strip anything that isn't a letter/digit/space,
collapse whitespace, lowercase. This check can only ever *approximate* that
in SQL, and the two will never match exactly. That mismatch is tolerable in
only one direction: this check must be **strictly coarser** than
`NameNormalizer`, so it over-reports rather than under-reports. A false
positive just costs a few minutes checking a pair that turns out fine; a
false clean means the migration itself discovers the problem partway
through, with the API down.

For whitespace, the query below achieves that. Postgres's `\s` / `[:space:]`
does not agree with the normalizer's own notion of whitespace, which
explicitly folds U+00A0 (non-breaking space) and U+200B (zero-width space) as
a deliberate, documented feature, not just ordinary spaces and tabs. So
rather than try to enumerate every character Postgres and the normalizer
might disagree on being "whitespace," this check strips every character that
isn't a letter or digit outright (instead of collapsing whitespace to a
single space) — that one change subsumes ordinary spaces, non-breaking
spaces, zero-width spaces, tabs, and doubled spaces alike, since none of them
survive to be compared.

For diacritics, it does **not** achieve that, and this is a real gap rather
than a theoretical one. Below, `translate()` only *folds* the ~50 accented
Latin-1 characters it explicitly lists (real cases in this catalogue:
`Patrón` -> `patron`, `Rémy Martin` -> `remy martin`) — it runs instead of the
`unaccent` extension since `unaccent` may not be installed. Any character
outside that list is not folded at all; it is *deleted* by the
`regexp_replace(..., '[^a-zA-Z0-9]', '', 'g')` that follows, because by that
point it is still not a plain ASCII letter. Deletion and folding are
different mappings, so two rows that `NameNormalizer` (which folds *every*
Unicode diacritic via NFD, not just the Latin-1 ones) considers a collision
can land in different buckets here and be reported clean. Concrete case:
brands `Jūnmai` and `Junmai` both normalize to `junmai` in Kotlin, so V9
rejects the pair — but this query turns `Jūnmai` into `jnmai` (the `ū` is
deleted, not folded to `u`) versus `junmai` for the plain spelling: different
values, zero rows, reported clean. `İzmir`/`Izmir` and `Bāng`/`Bang` fail the
same way. This is reachable today, not hypothetical: `SAKE` is a supported
`AlcoholType` and the catalogue already contains a sake brewery. Both queries
run against production PostgreSQL only, never H2, so the Postgres-only
`translate()` is fine here — unlike the migrations themselves.

**Do not "fix" this by extending the `translate()` character list.** That
only moves the boundary to wherever the list still doesn't reach — the next
unlisted accented character is exactly as invisible to the query as `ū` is
today. Instead, run the third query further below against both tables and
hand-check every row it returns: those are exactly the rows carrying a
character the first two queries cannot fold correctly, so they are the only
place the "strictly coarser" property above can silently fail.

Brands:

```bash
docker exec -i bottlevault-db psql -U bottlevault -d bottlevault -c "SELECT lower(regexp_replace(translate(trim(name), 'áàâäãåéèêëíìîïóòôöõúùûüñçÁÀÂÄÃÅÉÈÊËÍÌÎÏÓÒÔÖÕÚÙÛÜÑÇ', 'aaaaaaeeeeiiiiooooouuuuncAAAAAAEEEEIIIIOOOOOUUUUNC'), '[^a-zA-Z0-9]', '', 'g')) AS normalized, count(*) AS variants, string_agg(name, ' | ') AS spellings FROM brands GROUP BY 1 HAVING count(*) > 1;"
```

Products — grouped per `brand_id`, since the V9 constraint is scoped to a
brand and the same product name is allowed to repeat across different
brands. Check this one too: V1 never put a uniqueness constraint on
`products.name`, so a duplicate here is considerably more likely than a
duplicate brand:

```bash
docker exec -i bottlevault-db psql -U bottlevault -d bottlevault -c "SELECT brand_id, lower(regexp_replace(translate(trim(name), 'áàâäãåéèêëíìîïóòôöõúùûüñçÁÀÂÄÃÅÉÈÊËÍÌÎÏÓÒÔÖÕÚÙÛÜÑÇ', 'aaaaaaeeeeiiiiooooouuuuncAAAAAAEEEEIIIIOOOOOUUUUNC'), '[^a-zA-Z0-9]', '', 'g')) AS normalized, count(*) AS variants, string_agg(name, ' | ') AS spellings FROM products GROUP BY 1, 2 HAVING count(*) > 1;"
```

Companion check — every row whose name contains a character outside the
printable ASCII range, in either table. These are the rows the two checks
above cannot be trusted on: any of them might fold to a collision under
`NameNormalizer` that the `translate()`-based checks miss entirely, as with
`Jūnmai`/`Junmai` above. Nothing here is a pass/fail signal by itself — treat
every returned row as a prompt to manually work out what `NameNormalizer.normalize`
would produce for it (or just check the app's own brand/product search once
the name is in) and compare against the rest of the catalogue in the same
scope (all brands; products within the same `brand_id`):

```bash
docker exec -i bottlevault-db psql -U bottlevault -d bottlevault -c "SELECT 'brand' AS table_name, id::text, name FROM brands WHERE name ~ '[^\x20-\x7E]' UNION ALL SELECT 'product', id::text || ' (brand ' || brand_id || ')', name FROM products WHERE name ~ '[^\x20-\x7E]' ORDER BY 1, 3;"
```

Zero rows from the first two, and a clean hand-check of anything the third
returns, means V7 to V9 will apply cleanly. If you skip this and
two brands differ only by whitespace or diacritics, V8 fails while rewriting
`display_name` in place — against the **old** `brands_name_key` constraint
inherited from V1, not the new `uq_brands_normalized_name` V9 adds. Don't be
misled by the constraint name in the error: it's the same class of problem
as above, and the same fix (normalize, merge or rename, re-run).

Because this check is deliberately coarser than `NameNormalizer`, it can also
flag pairs that would not actually collide — for example `Brewery & Kitchen`
versus `BreweryKitchen`. The real normalizer keeps those distinct: it strips
the `&` but preserves the space around it, so one normalizes with a
word-separating space and the other without. This check strips both the `&`
and every space, so the two collapse to the same value here even though V9
would accept them both. Investigate anything this reports — don't assume a
report is a false alarm without checking — but expect the occasional one; a
little extra investigation is the price of never seeing a false "clean."

This is a **Class B**, backup-required update: it renames columns and takes
2 to 5 minutes of downtime.

**Also verify the V8 migration class actually shipped in the image.** V8 is
a Kotlin `BaseJavaMigration` (package `db.migration`), found on the classpath
at startup. The test suite only proves this works from exploded classes, not
from inside the Spring Boot fat jar — if it were silently missing there, V8
would be skipped and V9's `SET NOT NULL` would abort on NULL rows. Loud, but
only at deploy time, so confirm first. Either check the jar directly:

```bash
docker run --rm --entrypoint sh <image> -c 'unzip -l app.jar | grep V8__'
```

or watch the container log during the update for Flyway's line:
`Migrating schema "public" to version "8"`.

---

## 7b. Populating brand aliases

`brands.aliases` and `brands.normalized_aliases` exist so a search for one
term can surface a brand that term never actually appears on. The
motivating case is searching "Suntory" and getting `Hibiki`, even though the
word "Suntory" appears in none of Hibiki's own name fields or its products'.
There is no API field for this. The maintainer sets aliases with the review
script (§11, "Reviewing the catalog"):

```bash
bash scripts/catalog-review.sh find hibiki            # shows the brand's id
bash scripts/catalog-review.sh alias-add <brand-id> 'Suntory'
bash scripts/catalog-review.sh alias-remove <brand-id> 'Suntory'
```

Do not update the columns by hand. Search reads `normalized_aliases`, which must
hold exactly what the app's own normalizer makes of the alias, in the same order as
`aliases`, with entries separated by `|`. The script asks the running API's image
for that value and writes both columns together. Only an approved brand can have
aliases.

---

## 7c. Moving the uploads path (`/app/uploads` → `/data/uploads`)

Bottle photos used to be mounted inside the `api` container at `/app/uploads`,
under the image's `WORKDIR`. They now live at `/data/uploads`, so user data no
longer hangs off the directory that happens to hold the jar.

**This is a ✅ "Compose / env-var change only" update.** Two lines in the Dockge
stack change; nothing moves on disk. The host path is untouched
(`<stack>/data/uploads`), so **no backup, no `docker cp`, and no copying of
photos is required** — only the container-side name changes, and the files come
along with the mount.

Pulling the new image on its own is safe: the stack sets `UPLOADS_DIR`
explicitly, so an un-edited stack keeps using `/app/uploads` and keeps working.
What must never happen is changing one of the two lines without the other.

In the Dockge stack editor, under `services: backend:`:

```yaml
      UPLOADS_DIR: /data/uploads      # was /app/uploads
    volumes:
      - ${UPLOADS_PATH:-./data/uploads}:/data/uploads   # was :/app/uploads
```

Redeploy, then verify:

1. Open a bottle that already had a photo — the image still loads. (A 404 here
   means the two lines disagree; recheck them.)
2. Upload a new photo, then confirm it landed on the host, not inside the
   container:
   ```bash
   ls -lt /mnt/<pool>/configs/stacks/bottlevault/data/uploads/bottles/*/ | head
   ```
3. Check the API log for the mount warning:
   ```bash
   docker logs bottlevault-api 2>&1 | grep -i "NOT on a mounted volume"
   ```
   Silence is the pass. If it fires, the backend is writing photos into the
   container and they will be lost on the next recreate — fix the two lines
   above before uploading anything else. The same warning appears if the uploads
   volume is missing entirely, which is what this stack ran with once before.

---

## 7d. Pre-check before the email-normalization migration

This release stores every email address trimmed and in lower case, and a
migration converts existing rows. Because email addresses are unique, two
accounts that differ only by case (`Someone@example.com` and
`someone@example.com`) would make the migration fail and stop the API from
starting. Check first — this must print nothing:

```bash
docker exec -i bottlevault-db psql -U bottlevault -d bottlevault -c "SELECT LOWER(TRIM(email)) AS email, COUNT(*) FROM users GROUP BY 1 HAVING COUNT(*) > 1;"
```

If it prints rows, decide which account to keep for each and remove the other
with `scripts/delete-user.sh` before updating. This is a ⚠️ backup-first update
(§4) like any other migration.

---

## 7e. Importing catalog seed files

`catalog-import` adds brands and products to the shared catalog from
`seed-brands.tsv` and `seed-products.tsv`. The file format is in
[docs/catalog-import.md](docs/catalog-import.md). It needs no new image or
migration. It runs as a one-off container from **the API image the stack is
running**, next to the live stack, and exits when done. It starts no web
server and opens no port. It needs no outbound network and gets none: it
joins only the stack's `internal` network, which has no route off the host.

It only ever *adds* rows, and only rows whose key is absent, so an existing
brand or product is never changed. Even so, it writes to the live catalog:
**take a snapshot first** (§4), so that a wrong file can be undone by rolling
back.

**1. Snapshot** (§4).

**2. Put the two files on the host**, in a directory of their own, readable by
the container's user (uid 568): for example
`chmod 644 seed-*.tsv` and `chmod 755` on the directory. Nothing in the
directory is written to.

**3. Run the import.** Use the same image as the running API, so the code and
the schema match. `IMG` is the running container's image ID, not its tag: a
newer `:latest` that was pulled but not yet deployed is not picked up by
mistake. The password is read from the running API container and
passed by name, so it appears neither on the command line nor in your shell
history:

```bash
SEED_DIR=/mnt/<pool>/bottlevault-seed        # the directory from step 2
IMG=$(docker inspect --format '{{.Image}}' bottlevault-api)
export DATABASE_PASSWORD="$(docker exec bottlevault-api printenv DATABASE_PASSWORD)"

docker run --rm \
  --network bottlevault_internal \
  --read-only --tmpfs /tmp:size=64m \
  --user 568:568 --cap-drop ALL --security-opt no-new-privileges:true \
  --memory 1g --pids-limit 512 \
  -v "$SEED_DIR":/seed:ro \
  -e DATABASE_URL=jdbc:postgresql://postgres:5432/bottlevault \
  -e DATABASE_USERNAME=bottlevault \
  -e DATABASE_PASSWORD \
  --entrypoint java \
  "$IMG" \
  -cp app.jar -Dloader.main=com.bottlevault.cli.BottleVaultCliKt \
  org.springframework.boot.loader.launch.PropertiesLauncher \
  catalog-import /seed

unset DATABASE_PASSWORD
```

`bottlevault_internal` is the stack's `internal` network as Dockge names it for
a stack called `bottlevault`. If yours has another name,
`docker network ls | grep internal` shows it. `postgres` is the database
service's name on that network.

**4. Read the result.** The last lines are the summary:

```
brands: read N, inserted N, already present N, same key as an earlier row N, dropped N (reason N, ...)
products: read N, inserted N, already present N, same key as an earlier row N, dropped N (reason N, ...)
elapsed: N ms
```

- *inserted*: new rows.
- *already present*: the catalog already had that key, so the existing row was
  kept.
- *same key as an earlier row*: two lines of one file normalize to the same key,
  so only the first was used. Each one is listed above the summary as a
  `collision:` line.
- *dropped*: the row breaks a catalog limit. Each one is listed as a `dropped:`
  line with its file, line number and reason. The reasons are in
  [docs/catalog-import.md](docs/catalog-import.md#rows-that-are-dropped).

Exit code `0` means the import committed. Any other code means nothing was
written:

| Exit | Meaning | What to do |
|---|---|---|
| 1 | A file is missing or malformed (the message names the file and line), or the database refused an insert and everything was rolled back, or the command could not start against the database (a `Could not start:` line: unreachable, wrong password, missing setting) | Fix the file or the setting, or read the database error, and run again |
| 2 | Wrong arguments | Give exactly one directory |
| 3 | The database is not at this image's migrations | Use the image the API is running (step 3's `IMG`), after the API has started and migrated |

**Running it again is safe.** A second run with the same files inserts 0 rows
and reports everything as already present. Use that to confirm a run: it
should report `inserted 0` for both files.

The import reads and writes only the shared catalog. What users add is private
to them until it is approved (§7f), so a user adding a brand or product while the
import runs cannot collide with it.

---

## 7f. The catalog visibility migration (V14)

From this release, a brand or product a user adds is visible **only to that
user** until the maintainer approves it, and a barcode a user submits is kept as
that user's *claim* instead of being written onto the product. V14 adds the
columns and table for this:

- `brands` and `products` gain `status` (`APPROVED`, `PENDING`, `REJECTED`),
  `owner_scope` (the all-zero UUID for the shared catalog, otherwise the user's
  id) and `created_by`. Every row present when V14 runs becomes `APPROVED` and
  shared, with no creator, so users see exactly what they saw before.
- Name uniqueness becomes per scope. The old `UNIQUE` on `brands.display_name`
  goes; `brands.display_name` is rebuilt to drop it.
- A new table, `barcode_claims`.

This is a **🛑 backup-required, Class B** update. It drops and rebuilds
constraints and a column. The previous image cannot add a brand or product
against the new schema, and, worse, its reads have no scope filter, so it would
show every user's pending brands and products to everyone. If you roll back,
roll back the snapshot with the image (§6), never the image alone.

**1. Snapshot** (§4).

**2. Deploy** the new images (§5). Flyway applies V14 when the API starts; on a
catalog of a few thousand rows that takes well under a minute.

**3. Check** that every existing row came through as approved and shared. Each
query must print a row `APPROVED | 00000000-0000-0000-0000-000000000000` with
the table's count from before the deploy. The API is already serving, so a
brand or product a user has added since shows up as an extra `PENDING` row
under that user's id: that is expected, not a failed migration. Any other
status, or an `APPROVED` row under a user's id, is wrong.

```bash
docker exec -i bottlevault-db psql -U bottlevault -d bottlevault -c "SELECT status, owner_scope, COUNT(*) FROM brands GROUP BY 1, 2;"
docker exec -i bottlevault-db psql -U bottlevault -d bottlevault -c "SELECT status, owner_scope, COUNT(*) FROM products GROUP BY 1, 2;"
```

**4. Then import the seed** (§7e), if this instance is getting one. The import
writes approved, shared rows; run it only after V14 is in, from the image that
applied it.

Entries users add stay private to them until you approve them with
`scripts/catalog-review.sh` (§11, "Reviewing the catalog"). Leaving the queue alone
is safe: nothing a user types reaches anyone else.

## 8. Future hardening (not yet built)

- **Zero-downtime:** two `web` replicas or a blue/green swap behind the tunnel,
  removing the recreate blip on ✅ updates.

---

## 9. Host guard (keep containers off the LAN)

The app's containers face the internet through the tunnel. If one of them is
ever compromised, the attacker's next target is whatever network it sits on:
the NAS's admin UI and file shares, other apps' dashboards, the router, every
device on the LAN. Docker does not block that by default. A container on an
ordinary bridge network can connect to any address the host can reach.

[`scripts/host/egress-guard.sh`](scripts/host/egress-guard.sh) closes that path
from the host kernel, where no container can see or change it. For every
network of the guarded compose project(s) it:

- drops anything a container sends to private and special address ranges (your
  LAN, other Docker networks, CGNAT/VPN ranges, link-local, loopback,
  multicast) and to every prefix the host reaches without a gateway (its own
  LANs, whatever their addresses);
- drops anything a container sends to the host itself;
- allows DNS (udp/tcp 53) only to the resolvers you list in `BV_ALLOWED_DNS`,
  and only from networks that are allowed out;
- allows the rest by **role**, which comes from the network's name:

  | Role | Network | Allowed out (to public addresses) |
  |---|---|---|
  | `internal` | Docker `internal: true` | nothing |
  | `lan` | name ends in `_lan` (exists only to publish a LAN port) | nothing |
  | `tunnel` | name ends in `_tunnel_out` | tcp 443/7844, udp 7844 (Cloudflare's tunnel ports) |
  | `egress` | name ends in `_egress_out` | tcp 443 |
  | `transitional` | any other non-internal network | anything (prints a WARN) |

- keeps replies to connections that came *in* working, along with traffic
  between containers on the same network and IPv6 neighbour discovery with the
  host.

Rules match the network's bridge interface, so a forged or link-local source
address does not get around them. Anything a role allows is allowed only from
that network's own subnets. `BV_ROLE_OVERRIDES="<network>=<role> ..."` overrides
the name-based role.

The guard never edits Docker's rules. It owns three chains (`BV-GUARD`,
`BV-GUARD-IN`, `BV-LOG-DROP`) and one jump each from `DOCKER-USER` and `INPUT`
(for IPv6 it jumps from `FORWARD` when Docker does not manage ip6tables).
[`scripts/host/probe-isolation.sh`](scripts/host/probe-isolation.sh) proves
the result from throwaway containers. The header comment of each script is the
authoritative description of its interface.

Today's stack has no `_tunnel_out`/`_egress_out` networks, so its networks are
`transitional`. They are still kept off the LAN and the host, but they may
reach any public address. The `tunnel`/`egress` roles take effect once the
compose file uses those network names.

### 9.1 Choose where the scripts live

The guard runs as root, from cron. If it lived anywhere a container could
write, a compromised container could rewrite it and get root on the host at
the next run. The script checks its own location on every `apply` and
`check`, and exits 2 (fails closed, see 9.6) unless **all** of these hold:

- the script, its directory, **and every parent directory up to `/`** are
  owned by root and are not group- or world-writable. The one exception is a
  root-owned *sticky* parent, such as `/tmp`, where only root can rename
  root's entries. That exception never applies to the script's own directory;
- no container (running or stopped) mounts the script, its directory, or any
  directory above it. That includes named volumes that are binds in disguise
  (the `local` driver with `o=bind`, `device=/some/host/path`) and volume
  plugins given host paths.

On TrueNAS SCALE:

1. **Create a dedicated dataset**, e.g. `<pool>/configs/host-guard`, with the
   **Generic** dataset preset. The Apps and SMB presets often give a dataset
   mode 770/775 plus an ACL, so every run exits 2.
2. **Check every directory on the path**, not just the new one:
   ```bash
   for d in /mnt /mnt/<pool> /mnt/<pool>/configs /mnt/<pool>/configs/host-guard; do
     stat -c '%U %a %n' "$d"
     getfacl -p "$d" 2>/dev/null | grep -v '^#'
   done
   zfs get -o name,value acltype <pool> <pool>/configs <pool>/configs/host-guard
   ```
   Each line must show owner `root` and a mode without group/world write
   (`755` or `700`, say). **The guard reads mode bits only, so this ACL check
   is the only thing that catches an ACL granting write.** For a dataset with
   a POSIX ACL (`acltype` `posix`), `getfacl` must list no entry with `w`
   beyond `user::`. For an NFSv4 ACL (`acltype` `nfsv4`, typical of the SMB
   preset), `getfacl` cannot read the ACL. Look at the dataset's
   **Permissions** card in the UI, or run `nfs4xdr_getfacl <dir>`, and make
   sure only root can write.
3. **If a parent fails, choose another location instead of changing the
   parent.** Other apps may depend on that parent's permissions. A dataset
   directly under the pool root (`/mnt/<pool>/host-guard`) has the shortest
   path to check.
4. **Confirm nothing mounts it.** Under **Apps**, check each app's storage,
   and check every Dockge stack's `volumes:`. Nothing may mount the
   `host-guard` dataset, `configs`, or the pool root.

### 9.2 Install

1. **Copy the scripts in at the commit you are deploying and lock them down**
   (as root):
   ```bash
   cd /mnt/<pool>/configs/host-guard
   chown root:root . && chmod 0700 .
   for f in egress-guard.sh probe-isolation.sh; do
     curl -fsSLo "$f.new" "https://raw.githubusercontent.com/toastedcoffee/BottleVault/<commit-sha>/scripts/host/$f"
   done
   sha256sum egress-guard.sh.new probe-isolation.sh.new
   ```
   Compare the checksums with the same files from a checkout of that commit:
   `git show <commit-sha>:scripts/host/egress-guard.sh | sha256sum` (and the
   same for the probe). Only when both match, put them in place:
   ```bash
   for f in egress-guard.sh probe-isolation.sh; do
     chown root:root "$f.new" && chmod 0700 "$f.new" && mv -f "$f.new" "$f"
   done
   ```
   The `.new` step matters on an update, when cron is already running the
   guard every minute. Downloading straight over the live file would let root
   run an unverified, or half-written, script.

2. **Find the resolver(s) Docker forwards to** (see 9.3 for the details):
   ```bash
   grep '^nameserver' /etc/resolv.conf
   docker exec bottlevault-api grep ExtServers /etc/resolv.conf
   ```
   Use a container that has a shell and `grep`, such as the API. The tunnel's
   `cloudflared` image is distroless and has neither.

3. **Write the wrapper.** Every caller (Post Init, cron, and you, by hand) runs
   the wrapper, **never `egress-guard.sh` directly**. Only the wrapper carries
   `BV_PROJECTS` and `BV_ALLOWED_DNS`. A direct run guards only the default
   project, with no DNS list: it rewrites the live rules to that narrower
   policy, cuts DNS for every guarded network, and drops any extra project
   from the guard until the wrapper runs again. Create `guard.sh` in the same
   directory:
   ```bash
   #!/usr/bin/env bash
   export BV_PROJECTS="bottlevault"           # space-separated compose project names
   export BV_ALLOWED_DNS="192.0.2.1"          # the resolver(s) from step 2, see 9.3
   exec "$(dirname "$(readlink -f "$0")")/egress-guard.sh" "$@"
   ```
   ```bash
   chown root:root guard.sh && chmod 0700 guard.sh
   ```
   The guard checks its own file, directory and parents, but **not the
   wrapper's file**. Keep the wrapper in the same directory and set its owner
   and mode yourself. To guard a second stack on the same host, list it as
   well: `BV_PROJECTS="bottlevault other-stack"`.

4. **Dry run.** `./guard.sh roles` prints one `<network> <role>` line per
   guarded network. A project with no networks prints a WARN: the stack is
   down, or a name in `BV_PROJECTS` is wrong, and nothing of it is guarded.

5. **Apply once by hand:**
   ```bash
   ./guard.sh apply
   ./guard.sh check; echo "exit=$?"
   ```
   The first run prints `repaired …` lines for each chain and jump. `check`
   must then print `rules in place` and `exit=0`.

6. **Run at boot:** System → Advanced Settings → Init/Shutdown Scripts → Add.
   Type *Command*, When *Post Init*, Timeout `330`, Command
   `/mnt/<pool>/configs/host-guard/guard.sh apply --wait-for-docker 300`.

7. **Self-heal every minute:** System → Advanced Settings → Cron Jobs → Add.
   Command `/mnt/<pool>/configs/host-guard/guard.sh apply --quiet`, Run As
   `root`, schedule every minute (`* * * * *`). Leave **both** "Hide Standard
   Output" and "Hide Standard Error" **unchecked**. TrueNAS emails a cron
   job's output, and that email is the alert. `--quiet` prints nothing when
   the rules are already correct. It prints `repaired …` on stdout when it had
   to fix drift, and it always prints errors and the two WARNs that mean
   something is unguarded or broken (an empty `BV_ALLOWED_DNS`, a project with
   no networks) on stderr. An alert email address must be configured
   for any of this to arrive.

### 9.3 `BV_ALLOWED_DNS`: which resolvers containers may query

Docker's embedded DNS server (127.0.0.11 inside each container) forwards
internet lookups to the host's configured resolvers. On most hosts it sends
them **from inside the container's network namespace**, so they leave through
the guard like any other packet. The router is a private address, so without
an allowance the guard drops those lookups. The API's barcode-provider lookups
then fail, and after the hardened-stack upgrade so would the tunnel and the
egress proxy.

`BV_ALLOWED_DNS` is a space-separated list of **single** IPv4/IPv6 addresses.
The guard opens udp/tcp 53 to exactly those addresses, only from `tunnel`,
`egress` and `transitional` networks, and only from each network's own
subnets. It refuses (exit 2) any entry that could not be a resolver reached
through a bridge, or that would open more than one host:

| Refused | Why |
|---|---|
| A prefix (`192.0.2.0/24`), a port (`192.0.2.1:53`), a hostname | A prefix would open DNS to a whole range, and a `/8` would be the LAN. Ports and names are not addresses. |
| Unspecified, loopback, link-local, multicast, reserved (`0.0.0.0/8`, `127.0.0.0/8` such as a `127.0.0.53` stub, `169.254.0.0/16`, `224.0.0.0` and up, `::`, `::1`, `fe80::/10`, `ff00::/8`) | None of these is a resolver a container can reach through its bridge. Loopback and link-local traffic never leaves through the forwarding path, and multicast and reserved space hold no unicast resolver, so the allowance would do nothing and lookups would still fail. |
| An address of the host itself | The guard never opens the host to containers. |

**Empty or unset fails closed.** No resolver is allowed, so `tunnel` and
`egress` networks cannot resolve internet names, and `transitional` ones can
resolve them only through a public resolver. Every run, `--quiet` or not,
prints a WARN naming the affected networks, so cron mails it every minute.

**Finding the right value:**

1. `grep '^nameserver' /etc/resolv.conf` on the host lists the candidates. On
   TrueNAS these are the nameservers under Network → Global Configuration.
   List **all** of them: Docker may use any of them.
2. Confirm what Docker actually does by reading the comment Docker writes into
   a container's resolv.conf:
   `docker exec bottlevault-api grep ExtServers /etc/resolv.conf` (any
   container on a compose network that has `grep`).
   - `# ExtServers: [192.0.2.1]` (bare addresses): Docker forwards from the
     container's namespace. Those lookups cross the guard, and
     `BV_ALLOWED_DNS` must name exactly these addresses.
   - `# ExtServers: [host(127.0.0.53)]`: the host's resolv.conf holds only a
     loopback stub (systemd-resolved), so Docker resolves **in the host's
     namespace**. Container lookups never cross the guard and work whatever
     the list says. On such a host `BV_ALLOWED_DNS` affects only services with
     an explicit compose `dns:`, whose lookups do leave from the container.
     Set it to those `dns:` addresses. If no service has `dns:`, nothing needs
     the list and the empty-list WARN would be mailed every minute. Set it to
     a public resolver, the same one you would use for `dns:` (for example
     `1.1.1.1`), to quiet the WARN without opening anything private.
3. Confirm the lookup works after `apply`: from a container on an
   `egress`/`tunnel`/`transitional` network,
   `docker exec <container> getent hosts example.com` must print an address.
   If it fails, see 9.6.

**After the hardened-stack upgrade** (§10), the `tunnel` and `egress` networks
set compose `dns:` from `BV_DNS_1` / `BV_DNS_2`. In that same window, set
`BV_ALLOWED_DNS` to the same two addresses (for example `"1.1.1.1 9.9.9.9"`)
and run `./guard.sh apply`, so no private destination is allowed any more.
Rolling the upgrade back means switching the list back to the router as well.

### 9.4 Verify

```bash
cd /mnt/<pool>/configs/host-guard
./probe-isolation.sh --target 192.0.2.10:443 --target 192.0.2.10:22 --target 192.0.2.1:80 --target '[2001:db8::10]:443'
```

Replace the documentation addresses above with your NAS, router and LAN
devices. Add every LAN service you care about as a `--target` (an IPv4
address, or a bracketed IPv6 one; names are refused). Every network is also
probed at its own gateway address on ports 22, 80, 443, 445, 2049, 2375 and
5001. Run it once per guarded project, adding `--project other-stack` for the
others. The probe reads network roles through `egress-guard.sh` next to it,
so if your wrapper sets `BV_ROLE_OVERRIDES`, export the same value before you
run the probe.

| Row | Meaning |
|---|---|
| `PASS` | The host reached the target and the container did not. |
| `FAIL` | The container reached a target it must not, or could not reach the public target it must. |
| `N/A` | Neither reached it, so nothing was proven. Fine for a service that is not listening. |
| `ERROR` | The probe itself failed. |

The `(public)` row (default `1.1.1.1:443`, change it with `--public`) must
read `PASS`: open from `egress`/`tunnel`/`transitional` networks and blocked
from `internal`/`lan` ones. Exit codes: `0` every expectation held, `1` at
least one did not, `2` a usage or tool error (including `ERROR` rows, and a
`--public` the host itself cannot reach).

Do not use port 53 on a resolver in `BV_ALLOWED_DNS` as a `--target`. It is
open from networks that are allowed out by design, so it reads `FAIL`.

Blocked attempts are logged by the kernel (rate-limited to about 10 a minute):
`journalctl -k | grep bv-guard-drop`.

Re-verify after a reboot, after restarting Docker, and after TrueNAS updates.

### 9.5 Update and uninstall

- **Update:** copy the new scripts in at the new commit (9.2 step 1, including
  the checksum comparison, `chown` and `chmod`), then `./guard.sh apply` and
  `./guard.sh check`. Re-read the scripts' header comments, and this section,
  for interface changes.
- **Change the DNS list or the projects:** edit `guard.sh`, then
  `./guard.sh apply`.
- **Uninstall:** delete the Init/Shutdown entry and the cron job **first**
  (otherwise cron re-applies within a minute), then `./guard.sh remove`.
  `remove` deletes every chain and jump the guard created, whatever the
  project list says.

### 9.6 Troubleshooting

**Exit codes.** `check`: `0` rules current, `1` drift (it names each drifted
chain or jump), `2` error. `apply`: `0` done, `2` error. Errors found before
any rule is touched (location, Docker queries, the DNS list, the network list)
change nothing: the rules from the last good run stay in force, but new or
recreated networks are not picked up until the error is fixed. Each chain and
jump is replaced in one transaction, so a later failure leaves no
half-written chain, though chains reconciled earlier in that run keep their
new rules. Run `./guard.sh check` after fixing the cause. A persistent error
is mailed by cron every minute.

| Symptom | Cause and fix |
|---|---|
| A lookup fails from a container; `journalctl -k \| grep bv-guard-drop` shows a drop with `DPT=53` | `BV_ALLOWED_DNS` does not name the resolver Docker forwards to. Redo 9.3 steps 1–2, fix `guard.sh`, `./guard.sh apply`. |
| `WARN: BV_ALLOWED_DNS is empty…` every minute | The caller ran `egress-guard.sh` instead of `guard.sh`, or the wrapper does not set the list. On a host whose Docker resolves in the host's namespace, the list may be deliberately empty. See 9.3 step 2 for the value that quiets the WARN. |
| `WARN: project <name> has no networks…` | The stack is down, or `BV_PROJECTS` has a wrong name. Nothing of that project is guarded. |
| `ERROR: <path> must be owned by root…` / `must not be group- or world-writable…` | A directory on the script's path fails the location rules (9.1). Move the scripts rather than changing a shared parent. |
| `ERROR: <dir> is inside <src>, which is mounted into a container…` / `…is itself mounted into a container…` | Something mounts the scripts or a parent directory (9.1). |
| `ERROR: could not inspect volume(s) …` on every run | One volume plugin is unavailable, so the location check cannot see where its volumes point, and the guard fails closed. Remove the stale volume or the container using it, or bring the plugin back. |
| `ERROR: IPv4 FORWARD does not jump to DOCKER-USER…` | Docker's own chains are damaged. That jump is Docker's, not the guard's to repair. `systemctl restart docker`, then `./guard.sh apply`. |
| `ERROR: Docker's rules are in the legacy iptables backend…` | The host's `iptables` command and Docker disagree about which backend is live. The guard refuses rather than guard the wrong one. |
| `ERROR: network <name> uses the '<driver>' driver…` | Only `bridge` networks can be guarded. macvlan/ipvlan/overlay networks in a guarded project make every run fail. |
| `ERROR: another egress-guard run still holds the lock…` | Two runs overlapped for over 30 s (a slow Docker). It clears on its own. If it persists, look for a hung `egress-guard.sh` process. |
| `repaired …` mails | Something changed the guard's rules (a manual `iptables` edit, or a Docker restart that rebuilt its chains), and cron put them back. Repeated mails mean something keeps changing them. Find out what before ignoring them. |
| Drops logged to `ff02::…` addresses on an IPv6 network | IPv6 router solicitations and multicast-listener reports to the host. The guard allows only neighbour discovery to the host, so these are dropped by design and are harmless. |

**An app on a guarded network needs a new destination.** That is a policy
change. Make it in the compose file: put the service on the network whose role
fits, and after the hardened-stack upgrade use the egress proxy's allowlist.
Never hand-edit the guard's rules, because cron undoes the edit within a minute.

### 9.7 Limits (what the guard does not cover)

- **Up to 60 s unguarded after a network is recreated.** `docker compose down`
  followed by `up` (or anything else that deletes and recreates a network)
  gives the network a new bridge name, and its containers run without matching
  rules until the next cron run. This window is accepted. To close it by hand,
  run `./guard.sh apply` right after recreating the stack. Optionally, pin
  each network's bridge name in compose
  (`driver_opts: com.docker.network.bridge.name: <name>`, at most 15
  characters from `A-Z a-z 0-9 _ . -`; any other name makes every guard run
  exit 2). The existing rules then match the recreated bridge
  immediately, unless a cron run fell while the stack was down. If the
  subnet changed, allowed traffic is dropped, not let through, until the next
  run.
- **On-link drops cover only routes without a gateway.** The guard adds every
  prefix the host reaches directly to its drop list, which is how a LAN
  numbered from public or global IPv6 space is covered. A second LAN segment
  that the host reaches **via** the router is not covered unless it falls in
  one of the private or special ranges. An IoT VLAN with global IPv6
  addresses is the typical case. Private IPv4 VLANs (`10/8`, `172.16/12`,
  `192.168/16`) are always covered.
- **Only containers on guarded networks.** A container with
  `network_mode: host`, or one only on a network outside `BV_PROJECTS`, is not
  guarded at all.
- **The Docker socket is out of scope.** A container that mounts
  `/var/run/docker.sock` can do anything root on the host can, guard or not.
- **`transitional` networks reach every public address on every port**,
  port 53 to any public resolver included, whatever `BV_ALLOWED_DNS` says.
- **Inbound traffic is not its job.** Published ports, and the LAN reaching
  into containers, are governed by the compose file, not the guard.

### 9.8 Testing changes to the guard

The `Host guard` CI workflow
([`.github/workflows/host-guard.yml`](.github/workflows/host-guard.yml)) runs
[`scripts/host/test-egress-guard.sh`](scripts/host/test-egress-guard.sh)
against real iptables and real containers on pushes to `main` and PRs into
`main` that touch `scripts/host/` or the workflow itself, weekly, and on
demand (a feature branch without a PR is tested only if you dispatch the
workflow on it). To run it locally without touching your machine's firewall,
use a throwaway Docker-in-Docker "guard lab". It needs internet access, and a
full run takes about 15 minutes:

```bash
docker run -d --privileged --name guard-lab docker:27-dind
docker exec guard-lab sh -c 'until docker info >/dev/null 2>&1; do sleep 2; done; apk add --no-cache bash python3 coreutils iproute2 >/dev/null && echo LAB-READY'
docker cp scripts/host guard-lab:/guard
docker exec -e BV_REQUIRE_FULL=1 guard-lab bash /guard/test-egress-guard.sh
docker rm -f guard-lab
```

From Git Bash on Windows, prefix each `docker exec`/`docker cp` line with
`MSYS_NO_PATHCONV=1`, or the container paths are rewritten into Windows paths.
To re-run after an edit, `docker exec guard-lab rm -rf /guard` before the
`docker cp`.

Harness switches:

- `BV_REQUIRE_FULL=1` turns any check this host cannot run (no IPv6, forged
  packets or the stand-in LAN host unreachable even before the guard, a legacy
  iptables table already present) into a `FAIL` instead of a `SKIPPED` line.
  CI always sets it, so coverage cannot shrink silently. Set it locally too.
- `BV_TEST_DNS=<address>` (e.g. `1.1.1.1`) runs the DNS checks through that
  resolver set with `--dns`, as compose `dns:` does. That is the path a host
  whose Docker resolves in the host's namespace takes (9.3), and the one the
  CI runner takes. Run the lab once without it and once with it, so both DNS
  paths are tested.

---

## 10. Hardened stack upgrade (one time)

This update moves an existing stack to the hardened layout in
[`docker-compose.prod.yml`](docker-compose.prod.yml): the API and web
containers run as uid:gid `568:568` with read-only root filesystems and no
capabilities, every network except two is `internal: true` (no route off the
host), and the API's only way out is an egress proxy (`bottlevault-egress`,
Squid) that allows HTTPS to a short list of hosts. The compose file's header
explains each variable.

> **If your stack still runs the old compose file, do not pull or "Update" it
> until you do this upgrade.** The images published as `:latest` are now the
> hardened ones. The old compose file cannot run them: the web image's nginx
> runs as an unprivileged user that cannot open root-owned log files, so it
> restart-loops. To keep the old stack updatable in the meantime, pin both
> images in the old compose file to the last build before the change. CI tags
> every `main` build with its full commit SHA, and that build's is
> `68495010d230c5b454971cfca88ace94f0942c11`: replace `:latest` with
> `:<that SHA>` on both the `bottlevault-api` and `bottlevault-web` images.

Treat it like a 🛑 row in §1: back up first and do it in a planned window. It
adds **no** database migration, but containers and networks are recreated and
the data directories change owner, so expect a few minutes of downtime.

Two things decide whether the stack comes back:

- **Ownership.** Docker keeps a bind-mounted directory's owner, and the old
  containers ran as root, so the uploads and log directories belong to root. A
  `568` process cannot write them. Skip the `chown` below and nginx restart-loops
  (`open() "/var/log/nginx/error.log" failed (13: Permission denied)`), the API
  logs to the console only (it warns `Log directory /data/logs is not writable`)
  and photo uploads fail.
- **Networks.** `internal` and `edge` keep their names but become
  `internal: true`. Recent Compose (2.33 was tested) stops the attached
  containers and recreates both networks by itself. Older versions refuse
  instead, with a message that a network "needs to be recreated"; step 7 covers
  that.

### Steps

1. **Back up**: recursive snapshot and a `pg_dump` (§4).
2. **Save the current compose text and environment** somewhere outside Dockge,
   for rollback. If its `backend` and `frontend` images say `:latest`, change
   them in the saved copy to the pinned pre-hardening tags in the note above:
   after this change `:latest` is the hardened image, which the old file cannot
   run.
3. **Stop the stack** in Dockge. Never `down -v`.
4. **Hand the writable directories to uid 568** (as root on the host; use your
   real paths if you set `UPLOADS_PATH`, `WEB_LOG_PATH` or `API_LOG_PATH`):
   ```bash
   cd /mnt/<pool>/configs/stacks/bottlevault
   mkdir -p data/logs/api
   chown -R 568:568 data/uploads data/logs
   for p in data/uploads data/logs/nginx data/logs/api; do
     docker run --rm -u 568:568 -v "$PWD/$p":/probe alpine \
       sh -c 'touch /probe/.w && rm /probe/.w && echo "WRITABLE $0"' "$p"
   done
   ```
   All three lines must print `WRITABLE`. Leave `data/postgres` alone: the
   database image manages its own directory.
5. **Paste the new compose file** and add the new variables in Dockge: at least
   `IP_HASH_KEY` (generate it like `JWT_SECRET`), plus whatever the header lists
   that you use (`REGISTRATION_MODE`, the `TURNSTILE_*` keys, `PRIVACY_URL`, the
   image pins, including `EGRESS_IMAGE` as in "Pin your images in production", §1). Behind a tunnel, delete the frontend's `ports:` block and `lan`
   from its `networks:`; the comment above them says why.
6. **If you run the host guard (§9), switch its allowed-DNS list now.** The new
   `egress` and `tunnel` services resolve internet names through `BV_DNS_1` /
   `BV_DNS_2` (default `1.1.1.1` and `9.9.9.9`) instead of the LAN's DNS server.
   Set `BV_ALLOWED_DNS` in `guard.sh` to the same two addresses (for example
   `"1.1.1.1 9.9.9.9"`) and run `./guard.sh apply` (§9.3). The stack is stopped,
   so nothing loses DNS in between.
7. **Deploy** in Dockge. If it fails with a message that `bottlevault_internal`
   or `bottlevault_edge` needs to be recreated (an older Compose), remove the
   old networks and deploy again:
   ```bash
   docker network rm bottlevault_internal bottlevault_edge
   ```
   This works with the old, stopped containers still present; the deploy
   replaces them. If you run the host guard, run `./guard.sh apply` once the
   stack is up, rather than waiting up to a minute for cron to pick up the new
   networks (§9.7).
8. **Verify**:
   - every container is running and `bottlevault-db`, `-api`, `-web` and
     `-egress` show healthy (`docker ps`);
   - `docker exec bottlevault-api id -u` and `docker exec bottlevault-web id -u`
     both print `568`;
   - an existing bottle photo still loads, and a new upload appears in the
     uploads directory;
   - `ls -ln data/logs/api` shows `app.log` and `security.log` owned by 568;
   - `docker port bottlevault-web` prints nothing (behind a tunnel);
   - the app works through the tunnel;
   - if you run the host guard: `./guard.sh check` exits 0, and the tunnel shows
     Healthy in the Zero Trust dashboard (cloudflared resolved Cloudflare's edge
     through the allowed resolvers);
   - scanning a barcode that is not in your catalog reaches a provider:
     `docker logs bottlevault-egress` shows a `TCP_TUNNEL/200` line for it and
     a `3129 splice <provider host>` line. A `TCP_DENIED` line means a request
     went somewhere off the allowlist, and `terminate` means a tunnel's TLS
     server name did not match its allowed host.
9. **Rollback**: restore the saved compose (with the pinned pre-hardening image
   tags from step 2) and environment in Dockge; if you run the host guard, set
   `BV_ALLOWED_DNS` back to the router and `./guard.sh apply`; deploy. If the
   deploy refuses because a network needs to be recreated, run the
   `docker network rm` from step 7 and deploy again. The old images run as root
   and can still write the `568`-owned directories. Roll the snapshot back only
   if data was written that you need to discard (§6).

---

## 11. Security operations

Day-to-day operation of a deployment that strangers can sign up to. Commands run
on the Docker host as root.

### Put the scripts on the host

There is no git clone on the server, so copy the scripts into a directory of
their own: owned by root, mode `0700`, and mounted by no container, by the same
rules as the host guard (§9.1). The commands in this section are run from that
directory, which keeps the repository's `scripts/` layout.

```bash
cd /mnt/<pool>/configs/bottlevault-ops       # your root-only directory
mkdir -p scripts/ops
for f in invite.sh suspend-user.sh revoke-sessions.sh delete-user.sh reset-password.sh \
         catalog-review.sh \
         ops/match-ip.sh ops/nightly-pg-dump.sh ops/rotate-web-logs.sh ops/security-digest.sh \
         ops/count-web-countries.sh; do
  curl -fsSLo "scripts/$f.new" "https://raw.githubusercontent.com/toastedcoffee/BottleVault/<commit-sha>/scripts/$f"
done
sha256sum scripts/*.new scripts/ops/*.new
```

Compare each checksum with the same file from a checkout of that commit
(`git show <commit-sha>:scripts/invite.sh | sha256sum`, and so on). Only when
all match, put them in place:

```bash
for f in scripts/*.new scripts/ops/*.new; do
  chown root:root "$f" && chmod 0700 "$f" && mv -f "$f" "${f%.new}"
done
```

### Accounts

| Situation | Do this |
|---|---|
| Invite someone | `bash scripts/invite.sh create --email user@example.com --base-url https://cellar.example.com` prints a code and a link, once (one use, valid 14 days). Send the link yourself |
| See or withdraw invites | `bash scripts/invite.sh list [--all]` · `bash scripts/invite.sh revoke <id-prefix>` |
| An account misbehaves | `bash scripts/suspend-user.sh user@example.com --reason "…"`: sign-in and token refresh are blocked, sessions end, and open tabs lose access within a minute. `bash scripts/suspend-user.sh --undo user@example.com` restores it |
| Sign one account out everywhere | `bash scripts/revoke-sessions.sh user@example.com` (takes up to 15 minutes) |
| Sign **everyone** out now | `bash scripts/revoke-sessions.sh --all` (asks you to type `ALL SESSIONS`), then rotate `JWT_SECRET` (below). The rotation is what cuts off access tokens at once |
| Someone is locked out | `bash scripts/reset-password.sh user@example.com`: give the address in lower case. It asks for the new password twice and ends their sessions. The first run pulls `httpd:alpine` |
| Delete an account and its photos | `bash scripts/delete-user.sh user@example.com --uploads-dir /mnt/<pool>/configs/stacks/bottlevault/data/uploads` shows what it will delete and clear, then asks you to retype the address. Without `--uploads-dir` the photos stay on disk. Then run `bash scripts/catalog-review.sh purge-orphans` |

Deleting an account also clears the address and note on the invite it signed up
with (if that invite was bound to the address or was single-use) and on every
other invite bound to the address, and revokes any of those that could still be
used. The rows stay, so `invite.sh list --all` still shows them.

It does not remove everything that relates to the account: brands and products
they added stay in the database (private ones visible to nobody, until
`purge-orphans` removes them), a note on an
invite that is neither of the above (a shared code, say) stays, and copies remain
in logs, dumps and snapshots until those expire. An account deleted with an older
copy of the script left its address and note on its invites.

### Reviewing the catalog

A brand, product or barcode a user adds is visible to that user only until you
approve it (§7f). The daily routine:

```bash
bash scripts/catalog-review.sh list
```

It starts with the totals and the age of the oldest entry, then shows every entry in
full: what was typed, how many bottles use it, and which entries of the same name it
would be merged with. The user is shown as the first 8 characters of their id.

**Approving publishes the text to every user**, and it stays after that user's
account is deleted. Before approving, read every field for personal information (a
name, a phone number, "bought for …" in a size or subtype) and for anything that is
not a real product. Correct a name with `rename` first; a bad size, subtype or country
cannot be corrected, so merge such an entry into a good one or reject it. Bottles,
notes, photos and the user's identity are never published.

| To | Command |
|---|---|
| Publish a brand, then its products | `bash scripts/catalog-review.sh approve <brand-id> <product-id>` |
| Publish a barcode for an approved product | `bash scripts/catalog-review.sh approve-barcode <claim-id>` |
| Keep an entry private to its user and take it off the list | `bash scripts/catalog-review.sh reject <id>` · `… reject-barcode <claim-id>` |
| Find approved entries and their ids | `bash scripts/catalog-review.sh find 'jack daniels'`, or `find` alone for all of them |
| Correct a name | `bash scripts/catalog-review.sh rename <id> "Jack Daniel's"` |
| Make two entries one | `bash scripts/catalog-review.sh merge <from-id> <into-id>`. The second one's values stay |
| Make a brand findable by another word | `bash scripts/catalog-review.sh alias-add <brand-id> 'Suntory'` · `… alias-remove …` |
| Undo a rejection | `bash scripts/catalog-review.sh list --rejected`, then `approve <id>` |
| Remove what deleted accounts left | `bash scripts/catalog-review.sh purge-orphans` |

Each command shows what it will do, including every entry it merges and how many
bottles move, and asks once (`--yes` skips the question). It never deletes a bottle: a
merge moves them first. If something changed between the preview and your answer, it
stops with nothing changed; run it again. Approving cannot be undone with the script.
Take a snapshot (§4) before a large merge.

Characters that are invisible or could disturb the terminal are shown as `\u{202E}`
and the like. A name that contains them should be renamed or rejected.

When two products both have an approved barcode, `merge` refuses unless you add
`--discard-barcode`, which drops the first one's.

`rename`, `find <text>` and the alias commands start a short-lived container from the
running API's image, with no network, so that names are normalized exactly as the app
does it. Set `API_CONTAINER` or `DB_CONTAINER` if your containers have other names.

### Terms and minimum age

`TERMS_URL` is the address of your terms of use, and `TERMS_VERSION` names the
version in force, for example `2027-01-15`. With both set, nobody can register or
sign in without ticking one box: that they meet the minimum age and accept the
terms. Only the version and the time are stored, never an age, a birth date or a
country. With both empty, nobody is asked. One without the other, or a value that
is not valid, stops the API from starting, and its log says which one to fix.

The `backend` service in your compose file has to pass both on. Without these two
lines the values in the stack env have no effect, and nobody is asked:

```yaml
      TERMS_URL: ${TERMS_URL:-}
      TERMS_VERSION: ${TERMS_VERSION:-}
```

After the redeploy, check while signed out that the sign-in page links your terms,
and that the registration form, if registration is open to you, shows the box.

The box shows this rule, so your terms must state it too: at least 21 in the
United States; elsewhere at least 18, or the legal drinking age if that is higher.

**A new `TERMS_VERSION` makes everyone accept again**, and so does turning the
check on. People who are signed in are signed out within about 15 minutes, asked
at their next sign-in, and can lose a form they had not saved. To change the terms:

1. Publish the new text at `TERMS_URL` first. Otherwise people accept a version
   whose text they cannot read.
2. Change `TERMS_VERSION` and redeploy.

For a day or so afterwards, `terms_required` in the security log is expected: it
is people being asked, not failed attacks. The digest counts those sign-ins among
the failed ones.

### Rotating secrets

Generate new values with `openssl rand -base64 48`. "Redeploy" means updating
the stack in Dockge, which recreates the containers whose settings changed; the
API takes up to a minute to come back.

| Secret | How | Effect on users |
|---|---|---|
| `JWT_SECRET` | New value in the stack env; redeploy | No sign-out: the app fetches a new access token |
| Database password | `docker exec -it bottlevault-db psql -U bottlevault -d bottlevault`, then `\password bottlevault`; set `DB_PASSWORD` in the stack env; redeploy. Changing the variable alone does not change the password | A short outage: the database restarts too |
| Tunnel token | Zero Trust → Networks → Tunnels → the tunnel → refresh the token (or create a replacement tunnel); set `TUNNEL_TOKEN`; redeploy | Seconds of downtime |
| Turnstile secret | Cloudflare → Turnstile → the widget → rotate the secret; set `TURNSTILE_SECRET_KEY`; redeploy | A short API restart |
| `IP_HASH_KEY` | New value; redeploy | A short API restart. Hashes in older security-log lines no longer match new ones |

### Emergency switches

1. **Lockdown.** Zero Trust → Access → Applications → the app → Policies: change
   the policy from *Bypass / Everyone* to *Allow / Emails: (your address)*. Only
   you can reach the app; everyone else gets Cloudflare's sign-in page. Reverse
   it the same way. Takes effect within seconds.
2. **Maintenance mode, only if the maintenance Worker is deployed.** Check first:
   Cloudflare → Workers & Pages shows the Worker, and its route covers your app's
   hostname.
   - *Deployed:* set its KV flag
     ([`edge/maintenance-worker/README.md`](edge/maintenance-worker/README.md))
     for a "back shortly" page and a JSON 503 from the API.
   - *Not deployed:* there is no maintenance page. Lock down (switch 1) to shut
     everyone else out, or stop only the API to freeze all changes to data:
     `docker stop bottlevault-api`, later `docker start bottlevault-api`. The web
     container keeps serving, and the app shows its "unavailable" banner. Do not
     restart or redeploy the web container while the API is stopped: nginx does
     not start when it cannot resolve the API.
3. **Stop the stack.** Last resort; the tunnel goes down with it.

### Before you restart anything during an incident

Copy the evidence first. Redeploying recreates containers, and a recreated
container loses its `docker logs` output.

```bash
STACK=/mnt/<pool>/configs/stacks/bottlevault
d=/root/incident-$(date +%Y%m%d-%H%M)
mkdir -m 700 "$d" && cd "$d"
cp -a "$STACK/data/logs/api" api-logs
cp -a "$STACK/data/logs/nginx" nginx-logs
for c in bottlevault-api bottlevault-web bottlevault-db bottlevault-egress bottlevault-tunnel; do
  docker logs "$c" > "$c.log" 2>&1
done
journalctl -k --since "48 hours ago" | grep bv-guard-drop > guard-drops.log
```

These copies can contain personal data, including email addresses. Delete them
when the incident is closed. To restore a snapshot, see §6.

### Reading the security log

`security.log` (today) and `security.YYYY-MM-DD.log` are in
`<stack>/data/logs/api` (or your `API_LOG_PATH`), kept 30 days and capped at
500 MB. Each line is one JSON object with `ts` and `type`, and when known
`ipHash`, `emailHash`, `userId` and `attrs`. It holds no IP address, email
address, password, token or invite code.

```bash
LOGS=/mnt/<pool>/configs/stacks/bottlevault/data/logs/api
# What happened today, by type
grep -o '"type":"[^"]*"' "$LOGS/security.log" | sort | uniq -c | sort -rn
# Everything from one hashed source
grep '"ipHash":"1da31e563f8f6fb1"' "$LOGS"/security*.log
```

`bash scripts/ops/security-digest.sh --logs "$LOGS"` summarizes the last 24
hours: these events, host guard drops and egress proxy refusals.

**Is this address in the log?** When you have an address from elsewhere (for
example, Cloudflare → Security → Events shows the address of a blocked request):

```bash
bash scripts/ops/match-ip.sh 203.0.113.7 --logs "$LOGS"
```

It computes the hash the API would (IPv6 per /64) with the running API's
`IP_HASH_KEY`, without printing the key.

| Event type | Meaning | Attributes and detail |
|---|---|---|
| `auth.login.success` / `auth.login.failure` | Sign-in | `reason` on a failure: `bad_credentials`, `throttled` (too many failures for that account), `turnstile` (with `detail`), `terms_required` (the password was right, but the current terms are not accepted yet) |
| `auth.register.success` / `auth.register.failure` | Registration | `inviteId` when an invite was used; `reason` on a failure: `closed`, `invite_invalid`, `email_exists`, `turnstile` (with `detail`), `terms_required` |
| `auth.refresh.failure` | An unknown, used or expired refresh token was presented, or the account has not accepted the current terms | `reason`: `terms_required` in the second case only |
| `auth.suspended.blocked` | A suspended account tried to sign in or refresh | |
| `ratelimit.tripped` | A limit in the API refused a request | `bucket`. Per address, logged once per window: `/api/auth/login`, `register`, `refresh`, `logout`, `config`, or `/api/auth/*`. Per user, every refusal: `catalog-creates`, `barcode-claims`, `catalog-suggests`, `uploads`, `barcode-external` |
| `turnstile.unavailable` | Cloudflare could not be reached to check a visitor; the request was refused | |
| `quota.exceeded` | A user hit a quota | `kind`: `bottles`, `image_storage` |
| `upload.rejected` | A photo was refused | `status`: 413, 415, 422 |
| `barcode.provider.capped` | A provider's daily cap was reached, so it was skipped | `provider`: `upcitemdb`, `openfoodfacts`, `barcodelookup` |

Requests refused before they reach the API are not in this log. nginx's own rate
limits show as `429` in its access log and as `limiting requests` in its error
log; Cloudflare's blocks show under Security → Events.

### Scheduled jobs

TrueNAS → System → Advanced Settings → Cron Jobs, run as `root`. Leave "Hide
Standard Output" and "Hide Standard Error" unchecked, so that output is emailed
(§9.2).

| Job | Schedule | Command |
|---|---|---|
| Nightly database dump | daily 03:30 | `bash <ops dir>/scripts/ops/nightly-pg-dump.sh <dump dir> 14` (silent unless it fails) |
| Security digest | daily 07:00 | `bash <ops dir>/scripts/ops/security-digest.sh --logs <stack>/data/logs/api --datasets <pool>/configs/stacks/bottlevault` |
| Web log rotation | daily 03:45 | `bash <ops dir>/scripts/ops/rotate-web-logs.sh <stack>/data/logs/nginx 30` (silent unless it fails) |
| Requests per country | daily 03:55, after the rotation | `bash <ops dir>/scripts/ops/count-web-countries.sh <stack>/data/logs/nginx <stack>/data/web-countries.tsv` (silent on success) |
| Host guard | every minute | see §9 |

The dump holds the database, not the photos, and stays on the same machine: it
is not an off-site backup. `<dump dir>` holds every account's email address and
password hash, so make it a root-only directory that no container mounts. The
job keeps its own dumps for 14 days. To restore one, see §6, "Restoring a
nightly dump".

nginx does not rotate its own logs, so without the rotation job `access.log` and
`error.log` grow forever. It renames them by date, has nginx start new ones, and
deletes its renamed files once their last line is 30 days old (change the number
if you like, and say the same in your privacy notice). The first run sets aside
everything logged until then, which therefore stays for 30 days more. Use your
`WEB_LOG_PATH` if you set one.

The country job adds one row per finished day and country: `signed_in` counts
successful API requests that needed a sign-in, `page_loads` loads of the app's
pages, and `other` everything else in the access log. These are requests, not
people: one person makes many, and automated scanners add to `page_loads` and
`other`. Keep `web-countries.tsv` in the stack's dataset so that snapshots hold
it, and if the rotation keeps another number of days, set `KEEP_DAYS` to match.
