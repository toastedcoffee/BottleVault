<!--
SPDX-License-Identifier: AGPL-3.0-only
SPDX-FileCopyrightText: 2025-2026 toastedcoffee
-->
# A QA copy beside the live stack

`qa-stack.sh` runs a second BottleVault on the server that already runs the live
one. It shows what a PC cannot: real ZFS snapshots, the server's own folder
permissions, tools and Docker version. Use it to rehearse a version before you
deploy it.

It runs the real [`docker-compose.prod.yml`](../../docker-compose.prod.yml) of the
commit you name, with the images CI published for that commit, plus the small
override in [`docker-compose.qa.yml`](docker-compose.qa.yml).

| | Live | QA |
|---|---|---|
| Compose project | `bottlevault` | `bv-qa` |
| Containers | `bottlevault-*` | `bv-qa-*` |
| Data | your stack's folders | one ZFS dataset of its own |
| Port | yours | 18080, on your home network |
| Networks | `172.29.252.0/24` and automatic ones | all from `172.29.253.0/24` |
| Cloudflare Tunnel | yes | never started |
| Memory and CPU | as in the compose file | at most half |
| After a reboot | starts | stays off |

The two share the server's internet address, and the barcode providers count free
lookups by address: many lookups in QA use up live's allowance for that day.

## Set it up

You need root on the Docker host, Docker Compose 2.24.4 or later, ZFS, python3 and
curl. Start the script with `bash`, not `./`.

1. **Create a dataset** for QA and nothing else, for example
   `<pool>/bottlevault-qa`. On TrueNAS: Datasets, Add Dataset, preset **Generic**.
   Leave it empty. Keep it out of snapshot and replication tasks: a rollback
   deletes newer snapshots, and QA may hold a copy of real data for a while.
2. **Put the scripts in a root-only folder** outside that dataset, which no
   container mounts (DEPLOY.md §9.1 explains why). The script checks this.

   ```bash
   mkdir -m 700 qa && cd qa
   for f in qa-stack.sh qa-checks.sh qa_guards.py qa_shim.py qa_client.py \
     docker-compose.qa.yml docker-compose.qa-old.yml docker-compose.qa-sealed.yml; do
     curl -fsSLO "https://raw.githubusercontent.com/toastedcoffee/BottleVault/<commit-sha>/scripts/qa/$f"
   done
   chmod 600 *
   sha256sum *
   ```

   Compare each checksum with the same file in a checkout of that commit:
   `git show <commit-sha>:scripts/qa/qa-stack.sh | sha256sum`, and so on.
3. **Check, then set up:**

   ```bash
   bash qa-stack.sh check
   bash qa-stack.sh init --dataset <pool>/bottlevault-qa
   bash qa-stack.sh up <commit-sha>
   ```

`init` takes `--port` and `--subnet` if the defaults are in use. `up` needs the full
40-character SHA of a commit on `main`, some minutes after its merge, when CI has
published the images. Then open `http://<server>:18080`.

`seed` makes accounts to try things with. **For more you need an invite, and `invite.sh` works on the live stack unless you
name another container.** So do all the scripts in `scripts/` and `scripts/ops/`.
For QA, always write the container in front:

```bash
DB_CONTAINER=bv-qa-db bash invite.sh create --base-url http://<server>:18080
```

**If you run the host guard (DEPLOY.md §9), tell it about QA.** It covers only the
projects it is told about, so without this QA can reach your home network. In your
`guard.sh`, while QA runs:

- `BV_PROJECTS="bottlevault bv-qa"`
- `BV_ALLOWED_DNS`: add `1.1.1.1` and `9.9.9.9`, which QA's egress proxy asks.

Then run `./guard.sh apply`. `qa-stack.sh status` says whether QA is covered. Take
`bv-qa` out again after `down` or `destroy`: the guard warns every minute about a
project that has no networks.

## Use it

| Command | Does |
|---|---|
| `check` | Looks at everything and changes nothing |
| `up <commit-sha>` | Starts that version, or moves QA to it |
| `status`, `logs [db\|api\|web\|egress]` | As named |
| `snapshot <name>`, `rollback <name>` | Database, photos, logs and version, together. A rollback lists the newer snapshots it must delete, and asks |
| `terms <version> [<url>]`, `terms off` | Switches the age and terms check on or off. See below |
| `seed` | Three made-up accounts with bottles and photos. Their passwords are in a root-only file, whose path it prints |
| `test` | Rehearses the upgrade and checks everything, then puts QA back as it was. See below |
| `load-dump` | Puts a copy of the live database in QA, closed off. See below |
| `down` | Stops QA and keeps its data |
| `destroy` | Deletes QA, its dataset and that dataset's snapshots, once you have typed the dataset's name |

A command that was cut short can simply be run again. `status` says if there is one.

## The age and terms check

The API can ask everyone to confirm the minimum age and accept the terms
(`TERMS_URL` and `TERMS_VERSION`, DEPLOY.md §11). In QA it does not ask until you
switch it on:

```bash
bash qa-stack.sh terms 2027-01-15    # any name for the version
bash qa-stack.sh terms 2027-02-01    # a new version: everyone is asked again
bash qa-stack.sh terms off
```

The page people are asked to accept is `https://example.com/terms`, unless you give
an address after the version. It is kept until you name another or use `terms off`.
A version is 1 to 32 letters, digits, dots, underscores or dashes.

Each change starts QA again. While the check is on, whoever has not accepted that
version is signed out when the app next renews the session, within 15 minutes. If QA
is stopped, the change counts from the next `up`. The setting stays through `down` and `up`, and goes back with the data
on a `rollback`. `status` shows it.

The commit that runs must support the check. If its compose file does not hand both
settings to the API, `terms` refuses, and so does `up` while the check is on.

`seed` accepts the terms for its accounts. To see what an existing account sees, seed
first and then switch the check on.

## The test

```bash
bash qa-stack.sh up <commit-sha>     # the version you want to deploy
bash qa-stack.sh test
```

`test` sets QA's data aside in a snapshot and starts an old version (schema V9, or
`--from <commit-sha>`) with made-up data. It upgrades that as DEPLOY.md §10 says and
compares every column. It rolls back to the old version, upgrades again, and takes a
nightly dump and restores it. Then it runs the ops scripts and tries the age and
terms check, with a version and page of its own, whatever you have set. It checks the
containers' limits, and tries to reach the server's other containers from inside QA, which must
fail. That last check opens a connection to each of their ports, and sends nothing.

It takes some minutes and ends with a line `PASS`, `FAIL` or `SKIPPED` with a reason
for each check. The report in `reports/` is safe to share. The `-details.log` beside
it is not. If a test was cut short, `test --restore` puts QA back.

The ops scripts would use the live container names by default. `test` gives them QA's
names, and in place of `docker` a filter (`qa_shim.py`) that passes on only the few
calls they make, and only for QA's containers.

## A copy of the live database

A migration can behave differently on real data. This never happens by itself: you
make the dump, and `load-dump` explains how when run without a file.

```bash
bash qa-stack.sh load-dump
bash qa-stack.sh load-dump live.dump --contains-personal-data
```

QA then holds people's addresses and notes, so it is closed off before the data goes
in, and stays so after a crash or another `up`:

- The database and the API have no route out, and the egress proxy does not run.
- The web container's network has no address translation, so nothing on the internet
  can answer it.
- Only the server itself can open the site. `--lan` opens it to your home network.

Messages that may name people go to a file in the dataset, not to the screen. What
`logs` prints can name them too, so do not share it. `seed` and `test` refuse while the data is there. `rollback before-load` removes it
and opens QA again. Delete the dump file too.

## What keeps it away from the live stack

Each changing command first checks all of this, and refuses if anything is
different or cannot be found out:

- The dataset carries the ZFS property `bottlevault:role=qa`, set on it directly and
  not inherited. Only `init` sets it, and only on an empty dataset with no
  snapshots. It must hold no other dataset.
- No container outside QA mounts a folder that is, contains or lies inside the QA
  folder, links included. QA's own folders are plain folders, not links or mounts.
- QA's container and network names belong to QA. Before a start, its port and
  subnets are free as well.
- The compose file, after every override, starts only the services QA knows, under
  QA's names, on QA's networks, with QA's folders and images. A new service or
  setting in the compose file is refused until these scripts know it.
- Only root can change the scripts and the settings file. The settings are read,
  not run.
- The API gets exactly the version and address of the terms that you set, or neither.
- No other run is in progress.

Containers and networks are stopped and removed one at a time, by id, after their
project label was checked. Snapshots are deleted by exact name. The caller's
environment never reaches Docker, so a variable left in root's shell cannot
redirect anything.

Every changing command also compares all other containers before and after: id,
start time, image and state. If one changed, it says so in capitals and exits with
code 4. That can be an app that updated or restarted itself.

If QA refuses because these scripts do not know something in a newer compose file,
update the scripts: replace the files, and keep `qa-stack.conf` and `reports/`. QA's
data and snapshots stay. Do not work around a refusal.

## Remove it

```bash
bash qa-stack.sh destroy
```

The images stay on disk. The folder with the scripts is yours to delete.

## Tests

- `test-guards.sh` attacks the script on a pretend host that has a live stack under
  its real names, and kills it halfway through each command. It then switches off
  each guard in turn and expects a test to fail.
- `test-stack.sh` runs the script for real beside a stand-in stack. CI does it on a
  real ZFS pool made from a file. One part breaks things on purpose, and `test` must
  notice each. Another sets QA up with the scripts of an earlier commit and goes on
  with these.

Both need Linux and root. Do not run them on the server.
