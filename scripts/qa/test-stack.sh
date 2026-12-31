#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-stack.sh — runs qa-stack.sh for real, beside a stand-in for the live stack
#
# Usage (Linux, as root, on a machine without a BottleVault stack; needs Docker,
# python3, curl and internet access):
#   bash scripts/qa/test-stack.sh <commit-sha> [life|checks|broken|sealed|older]
#
# life: init to destroy. checks: seed and test. broken: test must notice what is
# broken on purpose. sealed: load-dump. older: a QA that was set up by the scripts
# of an earlier commit. Without a name: all five, one by one. Side by side they need
# a machine each, because QA's names are fixed.
#
# The commit must have published images. With a ZFS kernel module it makes a pool
# from a file and tests on real ZFS; without one it uses the folder-copying
# stand-in from fakes.py, says so, and fails if BVQA_REQUIRE_ZFS=1.
#
# The stand-in stack has its own container names. It must be the same afterwards,
# down to its start times and files.
set -uo pipefail
export LC_ALL=C

HERE=$(dirname "$(readlink -f "$0")")
COMMIT=${1:?usage: test-stack.sh <commit-sha> [life|checks|broken|sealed|older]}
PART=${2:-all}
case "$PART" in life|checks|broken|sealed|older|all) ;; *) echo "there is no part $PART" >&2; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { echo "run this as root" >&2; exit 2; }
if docker ps -a --format '{{.Names}}' | grep -E '^(bottlevault-|bv-qa-)'; then
  echo "this machine has a BottleVault stack: not testing here" >&2; exit 2
fi

BASE=$(mktemp -d /var/lib/bvqa-test.XXXXXX)
TOOLS=$BASE/tools POOL=bvqatest$$ PORT=18080 REAL_ZFS=0
STANDIN=(bvqa-standin-db bvqa-standin-web)
PASSES=0 FAILS=0 OUT="" RC=0
pass() { PASSES=$((PASSES + 1)); echo "PASS  $*"; }
fail() { FAILS=$((FAILS + 1)); echo "FAIL  $*"; }
check() { local what=$1; shift; if "$@"; then pass "$what"; else fail "$what"; fi; }
not() { ! "$@"; }

cleanup() {
  local ids
  ids=$(docker ps -aq --filter label=com.docker.compose.project=bv-qa)
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker rm -f $ids >/dev/null 2>&1
  ids=$(docker network ls -q --filter label=com.docker.compose.project=bv-qa)
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker network rm $ids >/dev/null 2>&1
  docker rm -fv "${STANDIN[@]}" bv-qa-db >/dev/null 2>&1
  docker network rm bvqa-standin >/dev/null 2>&1
  if [ "$REAL_ZFS" = 1 ]; then zpool destroy "$POOL"; fi
  if mountpoint -q "$BASE/noexec"; then umount "$BASE/noexec"; fi
  rm -rf "$BASE"
}
trap cleanup EXIT

# --- Storage ------------------------------------------------------------------------------
mkdir -m 755 "$BASE/mnt" "$BASE/bin"; chmod 755 "$BASE"
modprobe zfs 2>/dev/null
if [ -e /dev/zfs ] && command -v zpool >/dev/null; then
  truncate -s 12G "$BASE/pool.img"
  if zpool create -O mountpoint="$BASE/mnt/$POOL" "$POOL" "$BASE/pool.img"; then REAL_ZFS=1; fi
fi
if [ "$REAL_ZFS" = 1 ]; then
  echo "INFO  real ZFS: $(zfs version | head -n 1)"
  zfs create "$POOL/live"; zfs create "$POOL/qa"
else
  echo "INFO  no ZFS here: using a stand-in that copies folders"
  [ "${BVQA_REQUIRE_ZFS:-0}" != 1 ] || fail "real ZFS was required"
  mkdir -p "$BASE/state" "$BASE/mnt/$POOL/live" "$BASE/mnt/$POOL/qa"
  for tool in zfs findmnt; do
    printf '#!/bin/sh\nexec python3 -I %s %s %s "$@"\n' "$HERE/fakes.py" "$BASE/state" "$tool" > "$BASE/bin/$tool"
    chmod 755 "$BASE/bin/$tool"
  done
  printf '{"datasets": {"%s": {"mountpoint": "%s"}, "%s": {"mountpoint": "%s"}, "%s": {"mountpoint": "%s"}}, "snapshots": []}' \
    "$POOL" "$BASE/mnt/$POOL" "$POOL/live" "$BASE/mnt/$POOL/live" "$POOL/qa" "$BASE/mnt/$POOL/qa" > "$BASE/state/zfs.json"
  export PATH="$BASE/bin:$PATH"
fi
QA=$POOL/qa ROOT=$BASE/mnt/$POOL/qa LIVE=$BASE/mnt/$POOL/live

install -d -m 700 "$TOOLS"
install_tools() { find "$HERE" -maxdepth 1 -type f ! -name 'test-*' ! -name fakes.py ! -name '*.md' -exec install -m 600 {} "$TOOLS/" \;; }
install_tools

# --- The stand-in for the live stack ----------------------------------------------------------
mkdir "$LIVE/db"
echo "a photo" > "$LIVE/photo.jpg"
docker network create bvqa-standin >/dev/null
docker run -d --name bvqa-standin-db --network bvqa-standin -v "$LIVE/db:/var/lib/postgresql/data" \
  -e POSTGRES_PASSWORD=made-up postgres:16-alpine >/dev/null
docker run -d --name bvqa-standin-web --network bvqa-standin -p 18090:8000 -v "$LIVE:/live:ro" \
  --entrypoint sleep postgres:16-alpine infinity >/dev/null
until docker exec bvqa-standin-db pg_isready -q -h 127.0.0.1; do sleep 1; done
zfs snapshot "$POOL/live@before" || { echo "could not set up the stand-in" >&2; exit 1; }
docker exec bvqa-standin-db psql -U postgres -qc "create table t as select 'live data' as x"
standin() {
  docker inspect --format '{{.Id}} {{.Image}} {{.State.StartedAt}} {{.State.Status}} {{.RestartCount}} {{json .NetworkSettings.Networks}}' "${STANDIN[@]}"
  # Docker lists a container's mounts in no fixed order.
  docker inspect --format '{{range .Mounts}}{{json .}}{{println}}{{end}}' "${STANDIN[@]}" | sort
  docker network inspect --format '{{.Id}} {{json .IPAM}}' bvqa-standin
  docker exec bvqa-standin-db psql -U postgres -tAc 'select * from t'
  cat "$LIVE/photo.jpg"
  zfs list -H -t snapshot -o name -s createtxg -d 1 "$POOL/live"
}
STANDIN_BEFORE=$(standin)
standin_same() { [ "$(standin)" = "$STANDIN_BEFORE" ] || { diff <(echo "$STANDIN_BEFORE") <(standin); return 1; }; }

# --- Helpers --------------------------------------------------------------------------------------
qa() { # ANSWER COMMAND...
  local answer=$1; shift
  OUT=$(printf '%s\n' "$answer" | bash "$TOOLS/qa-stack.sh" "$@" 2>&1); RC=$?
  # shellcheck disable=SC2001
  sed 's/^/      | /' <<<"$OUT"
}
does() { # DESCRIPTION ANSWER COMMAND...
  local what=$1 start=$SECONDS; shift
  qa "$@"; check "$what ($((SECONDS - start)) s)" [ "$RC" = 0 ]
}
refuses() { # DESCRIPTION PATTERN ANSWER COMMAND...
  local what=$1 pattern=$2; shift 2
  qa "$@"
  if [ "$RC" != 0 ] && grep -Eq -- "$pattern" <<<"$OUT"; then pass "$what"; else fail "$what"; fi
}
health() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$PORT$1"; }
sql() { docker exec bv-qa-db psql -U bottlevault -d bottlevault -tAc "$1"; }
qa_things() { docker ps -aq --filter label=com.docker.compose.project=bv-qa; docker network ls -q --filter label=com.docker.compose.project=bv-qa; }
has() { docker inspect --format "$2" "$1" | grep -Eq -- "$3"; }

# Ready to use, with the commit under test.
begin_part() {
  echo; echo "== $1"
  zfs list -H -o name "$QA" >/dev/null 2>&1 || new_dataset
  does "init" "" init --dataset "$QA"
  does "up" "" up "${2:-$COMMIT}"
}
end_part() { does "destroy" "$QA" destroy; }
new_dataset() {
  if [ "$REAL_ZFS" = 1 ]; then zfs create "$QA"; return; fi
  mkdir -p "$ROOT"
  python3 -I -c 'import json,sys
f, name, folder = sys.argv[1:]
x = json.load(open(f)); x["datasets"][name] = {"mountpoint": folder}; json.dump(x, open(f, "w"))' "$BASE/state/zfs.json" "$QA" "$ROOT"
}
# What a killed run had started goes on for a while, and holds the lock meanwhile.
let_go() { flock -w 240 /run/bv-qa-stack.lock true || fail "the killed run never let go of the lock"; }
report_file() { find "$TOOLS/reports" -name '????????-??????.txt' | sort | tail -n 1; }
# What the site says it asks for: "<version> <address>", or "null null".
terms() { curl -s --max-time 10 "http://127.0.0.1:$PORT/api/auth/config" | python3 -I -c 'import json,sys; x = json.load(sys.stdin); print(x.get("termsVersion") or "null", x.get("termsUrl") or "null")'; }
accepted() { sql "select count(*) from users where terms_version = '$1' and terms_accepted_at is not null"; }
counts() { sql "select (select count(*) from users) || ' ' || (select count(*) from bottles) || ' ' || (select count(*) from marker)"; }

# --- life: init to destroy ------------------------------------------------------------------------
part_life() {
does "check before init" "" check
docker run -d --name bv-qa-db --entrypoint sleep postgres:16-alpine infinity >/dev/null
refuses "init refuses while a container holds a QA name" 'bv-qa-db exists but does not belong' "" init --dataset "$QA"
docker rm -f bv-qa-db >/dev/null
refuses "init refuses the live dataset" 'is not empty' "" init --dataset "$POOL/live"
refuses "init refuses a port in use" 'port 18090 belongs to container' "" init --dataset "$QA" --port 18090
does "init" "" init --dataset "$QA"
does "check after init" "" check
does "up" "" up "$COMMIT"

check "the web page answers on the QA port" [ "$(health /)" = 200 ]
check "the API answers through it" [ "$(health /api/auth/config)" = 200 ]
check "four containers, no tunnel" [ "$(docker ps -q --filter label=com.docker.compose.project=bv-qa | wc -l)" = 4 ]
for c in db api web egress; do
  check "bv-qa-$c does not restart by itself" has "bv-qa-$c" '{{.HostConfig.RestartPolicy.Name}}' '^no$'
  check "bv-qa-$c has half of live's memory at most" [ "$(docker inspect --format '{{.HostConfig.Memory}}' "bv-qa-$c")" -le 536870912 ]
done
check "the API ran out of no memory" has bv-qa-api '{{.State.OOMKilled}} {{.RestartCount}}' '^false 0$'
check "secrets are readable by root only" [ "$(stat -c '%a %u' "$ROOT/stack/secrets" "$ROOT/stack/qa.env" | sort -u)" = "600 0" ]
check "no secret was printed" not grep -Fq "$(sed -n 's/^JWT_SECRET=//p' "$ROOT/stack/secrets")" <<<"$OUT"
check "the photos folder belongs to 568" [ "$(stat -c %u "$ROOT/data/uploads")" = 568 ]
does "up again changes nothing" "" up "$COMMIT"
does "status" "" status
does "logs" "" logs db

sql "create table marker as select 1 as n" >/dev/null
echo "photo 1" > "$ROOT/data/uploads/one.jpg"
does "snapshot" "" snapshot one
sql "update marker set n = 2" >/dev/null
echo "photo 2" > "$ROOT/data/uploads/two.jpg"
does "a second snapshot" "" snapshot two
refuses "rollback stops without the right answer" 'Nothing was changed' yes rollback one
check "and QA still has the newer data" [ "$(sql 'select n from marker')" = 2 ]
does "rollback, past a newer snapshot" one rollback one
check "the database went back" [ "$(sql 'select n from marker')" = 1 ]
check "the photos went back with it" [ "$(cat "$ROOT"/data/uploads/*.jpg)" = "photo 1" ]
check "the page answers after the rollback" [ "$(health /)" = 200 ]

does "down" "" down
check "nothing of QA is left in Docker" [ -z "$(qa_things)" ]
check "the data is still there" [ -s "$ROOT/data/postgres/PG_VERSION" ]
does "up after down" "" up "$COMMIT"
check "with the same data" [ "$(sql 'select n from marker')" = 1 ]

if [ "$REAL_ZFS" = 1 ]; then
  zfs create "$QA/child"
  refuses "destroy refuses a dataset with another one inside" 'contains other datasets' "$QA" destroy
  sed -i "s#^DATASET=.*#DATASET=$QA/child#" "$TOOLS/qa-stack.conf"
  refuses "an inherited mark does not count" 'not marked as the QA dataset' "$QA/child" destroy
  sed -i "s#^DATASET=.*#DATASET=$QA#" "$TOOLS/qa-stack.conf"
  zfs destroy "$QA/child"
fi
sed -i "s#^DATASET=.*#DATASET=$POOL/live#" "$TOOLS/qa-stack.conf"
refuses "destroy refuses the live dataset" 'not marked as the QA dataset' "$POOL/live" destroy
sed -i "s#^DATASET=.*#DATASET=$QA#" "$TOOLS/qa-stack.conf"

refuses "destroy stops without the right answer" 'Nothing was changed' yes destroy
does "destroy" "$QA" destroy
check "nothing of QA is left in Docker" [ -z "$(qa_things)" ]
check "the QA dataset is gone" not zfs list -H -o name "$QA"
check "the live dataset is not" zfs list -H -o name "$POOL/live"
}

# --- checks: seed and test ------------------------------------------------------------------------
part_checks() {
  local before report
  begin_part checks
  sql "create table marker as select 1 as n" >/dev/null
  refuses "seed takes no arguments" 'Usage' "" seed --now
  check "nobody is asked for terms" [ "$(terms)" = "null null" ]
  does "terms: on" "" terms 2027-01-15 https://qa.example.net/our-terms
  check "the site asks for them" [ "$(terms)" = "2027-01-15 https://qa.example.net/our-terms" ]
  does "seed" "" seed
  check "the three accounts have accepted" [ "$(accepted 2027-01-15)" = 3 ]
  check "three accounts with two bottles each" [ "$(counts)" = "3 6 1" ]
  check "every bottle has its photo" [ "$(find "$ROOT/data/uploads" -type f | wc -l)" = 6 ]
  check "the passwords are readable by root only" [ "$(stat -c '%a %u' "$ROOT/stack/accounts.json")" = "600 0" ]
  check "no address or password was printed" not grep -Eq '@example|"password"' <<<"$OUT"
  before=$(counts; sha256sum "$ROOT/stack/accounts.json")
  # As on a server whose /tmp does not let programs run.
  mkdir -p "$BASE/noexec"; mount -t tmpfs -o noexec,mode=700 none "$BASE/noexec"
  TMPDIR=$BASE/noexec does "test" "" test
  umount "$BASE/noexec"
  report=$(report_file)
  check "the report ends well" grep -q '^RESULT: nothing failed' "$report"
  # The two that need something this machine may not have.
  check "nothing but the host guard was skipped" [ "$(grep '^SKIPPED' "$report" | grep -vc 'The host guard')" = 0 ]
  check "all 32 checks are in it" [ "$(grep -Ec '^(PASS|FAIL|SKIPPED) ' "$report")" = 32 ]
  check "it does not name the page with the terms" not grep -q 'our-terms\|qa\.example' "$report"
  check "it names no address, dataset, folder or host" not grep -Eq "@example|$POOL|$BASE|$(uname -n)|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+" "$report"
  check "and no secret" not grep -Fqf <(sed 's/^[A-Z_]*=//' "$ROOT/stack/secrets") "$report"
  check "QA has its own data back" [ "$(counts; sha256sum "$ROOT/stack/accounts.json")" = "$before" ]
  check "and runs again, asking for its own terms" [ "$(terms)" = "2027-01-15 https://qa.example.net/our-terms" ]
  check "no snapshot of the test is left" [ -z "$(zfs list -H -t snapshot -o name -s createtxg -d 1 "$QA")" ]

  # Cut short in the middle, with SIGKILL.
  (bash "$TOOLS/qa-stack.sh" test > "$BASE/cut.log" 2>&1 & echo $! > "$BASE/cut.pid")
  until grep -q 'Made-up accounts' "$BASE/cut.log"; do sleep 1; kill -0 "$(cat "$BASE/cut.pid")" || break; done
  kill -9 "$(cat "$BASE/cut.pid")"
  let_go
  refuses "up refuses after a test that was cut short" 'test --restore' "" up "$COMMIT"
  refuses "so does snapshot" 'test --restore' "" snapshot now
  refuses "so does seed" 'test --restore' "" seed
  refuses "so does another test" 'test --restore' "" test
  does "status" "" status
  check "status says so" grep -q 'a test did not finish' <<<"$OUT"
  does "test --restore" "" test --restore
  does "up" "" up "$COMMIT"
  check "QA has its own data back again" [ "$(counts; sha256sum "$ROOT/stack/accounts.json")" = "$before" ]
  end_part
}

# --- broken: what test must notice ------------------------------------------------------------------
part_broken() {
  local report
  begin_part broken
  # After the upgrade one note is lost, one photo is gone, the API has a way out, and
  # a script names a live container. Accepting the terms changes a name as well, a
  # refused registration costs its invite, and a new version of the terms asks nobody.
  python3 -I - "$TOOLS/qa-checks.sh" <<'PY'
import sys
f = sys.argv[1]; s = open(f).read()
def put(after, new):
    global s
    assert s.count(after) == 1, after
    s = s.replace(after, after + new)
put('t_upgrade() { upgrade; ', 'ask "UPDATE bottles SET notes = NULL WHERE id = (SELECT id FROM bottles ORDER BY created_at LIMIT 1)"; ')
put('t_upgrade_again() { ', 'rm -f -- "$(find "$ROOT/data/uploads" -type f | head -n 1)"; ')
put('t_ways_out() {\n', '  dk network connect bv-qa_egress_out "$(qa_container backend)"\n')
put('t_script_names() {\n', '  fetch_ops; echo "docker stop bottlevault-db" >> "$(ops_path delete-user.sh)"\n')
put('t_dump() {\n', '  false\n')
put('"sign-in, accepting" login --index 1\n', '  ask "UPDATE users SET display_name = \'x\' WHERE terms_version IS NOT NULL"\n')
put('register --decline <<<"$code"\n', '  ask "UPDATE invite_codes SET use_count = max_uses"\n')
put('  terms_on qa-2\n', '  ask "UPDATE users SET terms_version = \'qa-2\', terms_accepted_at = now()"\n')
open(f, "w").write(s)
PY
  qa "" test
  check "test fails" [ "$RC" = 1 ]
  report=$(report_file)
  says() { check "$1" grep -Eq "$2" "$report"; }
  says "a lost note is noticed, by its column" '^FAIL +The old data is the same.*bottles\.notes'
  says "a lost photo is noticed" '^FAIL +The upgrade works again'
  says "a way out is noticed" '^FAIL +Only the web port'
  says "a script with a live name is noticed" '^FAIL +The ops scripts can all.*delete-user'
  says "and the scripts are not run then" '^SKIPPED +delete-user'
  says "a failing dump is noticed" '^FAIL +nightly-pg-dump'
  says "more than the acceptance changing is noticed, by its column" '^FAIL +Terms: accepting stores.*users\.display_name'
  says "a lost invite is noticed" '^FAIL +Terms: nobody registers'
  says "a new version that asks nobody is noticed" '^FAIL +Terms: a new version.*HTTP 200 instead'
  says "checks after a failure still run" '^PASS +Users, read-only'
  says "the result says so" '^RESULT: something FAILED'
  check "QA runs again" [ "$(health /api/auth/config)" = 200 ]
  end_part
}

# --- sealed: load-dump ---------------------------------------------------------------------------------
part_sealed() {
  local dump=$TOOLS/made-up.dump users pid
  begin_part sealed 1e501dc821ad81e39663cb270487116971b28a4d
  does "seed on the old version" "" seed
  sql "update users set display_name = 'from the dump'" >/dev/null
  docker exec bv-qa-db pg_dump -U bottlevault -d bottlevault -Fc > "$dump"
  sql "insert into flyway_schema_history values (999, '999', 'x', 'SQL', 'x', 1, 'x', now(), 1, true)" >/dev/null
  docker exec bv-qa-db pg_dump -U bottlevault -d bottlevault -Fc > "$dump.newer"
  sql "delete from flyway_schema_history where installed_rank = 999; update users set display_name = 'QA'" >/dev/null
  does "up to the commit under test" "" up "$COMMIT"

  does "load-dump alone only explains" "" load-dump
  check "with the command to make a dump" grep -q 'docker exec bottlevault-db pg_dump' <<<"$OUT"
  refuses "load-dump wants the option" 'contains-personal-data' "" load-dump "$dump"
  echo "select 1" > "$BASE/plain.sql"
  refuses "and a dump" 'not a dump' "" load-dump "$BASE/plain.sql" --contains-personal-data
  refuses "and the right words" 'Nothing was changed' yes load-dump "$dump" --contains-personal-data
  check "nothing is sealed yet" grep -q '^MODE=normal$' "$ROOT/stack/state"

  # Cut short while it loads.
  (printf 'PERSONAL DATA\n' | bash "$TOOLS/qa-stack.sh" load-dump "$dump" --contains-personal-data > "$BASE/cut.log" 2>&1 & echo $! > "$BASE/cut.pid")
  pid=$(cat "$BASE/cut.pid")
  until grep -q 'Container bv-qa-web  Started' "$BASE/cut.log"; do sleep 0.5; kill -0 "$pid" || break; done
  kill -9 "$pid"
  let_go
  does "status after a load that was cut short" "" status
  check "says that QA holds personal data" grep -q 'HOLDS PERSONAL DATA' <<<"$OUT"
  does "load-dump again" "PERSONAL DATA" load-dump "$dump" --contains-personal-data
  check "it migrated the data" grep -q 'In the dump, V9: users 3' <<<"$OUT"
  check "it shows no address" not grep -q '@' <<<"$OUT"
  users=$(sql "select count(*) from users where display_name = 'from the dump'")
  check "the data is the dump's" [ "$users" = 3 ]
  check "nothing can leave" sealed_off 127.0.0.1
  check "the site answers on this machine" [ "$(health /api/auth/config)" = 200 ]
  does "up again" "" up "$COMMIT"
  check "it stays closed off" sealed_off 127.0.0.1
  refuses "seed refuses" 'personal data' "" seed
  refuses "test refuses" 'personal data' "" test
  refuses "a second load refuses" 'personal data already' "PERSONAL DATA" load-dump "$dump" --contains-personal-data

  does "rollback before-load" before-load rollback before-load
  check "the personal data is gone" [ "$(sql "select count(*) from users where display_name = 'from the dump'")" = 0 ]
  check "no snapshot of it is left" [ -z "$(zfs list -H -t snapshot -o name -s createtxg -d 1 "$QA")" ]
  check "QA is open again" [ "$(docker inspect --format '{{(index (index .HostConfig.PortBindings "80/tcp") 0).HostIp}}' bv-qa-web)" = 0.0.0.0 ]
  check "with its egress proxy" has bv-qa-egress '{{.State.Status}}' '^running$'

  # An error that names a person, as a migration's can: two accounts, one address.
  docker exec -i bv-qa-db psql -qX -U bottlevault -d postgres -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
CREATE DATABASE spoiled;
SQL
  docker exec -i bv-qa-db pg_restore -U bottlevault -d spoiled --no-owner < "$dump"
  docker exec -i bv-qa-db psql -qX -U bottlevault -d spoiled -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
UPDATE users SET email = 'Jane@example.org' WHERE id = (SELECT min(id::text)::uuid FROM users);
UPDATE users SET email = 'jane@example.org' WHERE id = (SELECT max(id::text)::uuid FROM users);
SQL
  docker exec bv-qa-db pg_dump -U bottlevault -d spoiled -Fc > "$dump.spoiled"
  docker exec bv-qa-db dropdb -U bottlevault spoiled
  refuses "a dump that cannot be migrated is refused" 'The messages may name people' "PERSONAL DATA" load-dump "$dump.spoiled" --contains-personal-data
  check "the screen does not show who" not grep -qi 'jane' <<<"$OUT"
  check "the file does" grep -qi 'jane' "$ROOT/stack/private.log"
  check "only root can read it" [ "$(stat -c '%a %u' "$ROOT/stack/private.log")" = "600 0" ]
  does "rollback before-load" before-load rollback before-load
  check "the file is gone too" [ ! -e "$ROOT/stack/private.log" ]

  refuses "a dump from a newer version is refused" 'only knows V.*First run: rollback before-load' "PERSONAL DATA" load-dump "$dump.newer" --contains-personal-data --lan
  check "QA stays closed off after that, on the home network" sealed_off 0.0.0.0
  does "rollback before-load" before-load rollback before-load
  end_part
}
# No egress proxy, one address, and no answer from outside in any container.
sealed_off() { # ADDRESS
  local c
  [ -z "$(docker ps -aq --filter name=bv-qa-egress)" ] || return 1
  [ "$(docker inspect --format '{{(index (index .HostConfig.PortBindings "80/tcp") 0).HostIp}}' bv-qa-web)" = "$1" ] || return 1
  for c in bv-qa-web bv-qa-api bv-qa-db; do
    if docker exec "$c" wget -q -T 5 -O /dev/null http://1.1.1.1/ >/dev/null 2>&1; then return 1; fi
    if docker exec "$c" wget -q -T 5 -O /dev/null http://example.com/ >/dev/null 2>&1; then return 1; fi
  done
  # Without the seal the same question gets an answer, or this proves nothing.
  docker exec bvqa-standin-web wget -q -T 10 -O /dev/null http://1.1.1.1/ >/dev/null 2>&1
}

# --- older: set up by the scripts of an earlier commit ----------------------------------------------------
# From before QA could ask for terms. The compose file of that commit cannot either.
everything() { counts; cat "$ROOT/stack/state" "$TOOLS/qa-stack.conf"; sha256sum "$ROOT/stack/accounts.json"; }
part_older() {
  local old=a200d28858caf314c58acffd820c04c9302ddacc f before report
  for f in "$TOOLS"/*; do
    curl -fsSL --proto '=https' --max-time 60 -o "$f" "https://raw.githubusercontent.com/toastedcoffee/BottleVault/$old/scripts/qa/${f##*/}" || fail "could not fetch $f"
  done
  check "these are the older scripts" not grep -q TERMS "$TOOLS/qa-stack.sh"
  begin_part older "$old"
  sql "create table marker as select 1 as n" >/dev/null
  does "seed" "" seed
  does "snapshot" "" snapshot by-old
  before=$(everything)

  install_tools
  check "these are the new ones" grep -q TERMS "$TOOLS/qa-stack.sh"
  does "status" "" status
  check "it says that nobody is asked" grep -Eq '^Terms +not asked' <<<"$OUT"
  does "up" "" up "$old"
  check "data, settings and state are the same" [ "$(everything)" = "$before" ]
  refuses "that commit cannot ask for terms" 'does not hand.*to the API' "" terms v1
  check "and still asks for none" [ "$(terms)" = "null null" ]
  does "test" "" test
  report=$(report_file)
  check "all 32 checks are in the report" [ "$(grep -Ec '^(PASS|FAIL|SKIPPED) ' "$report")" = 32 ]
  check "those about terms were skipped" [ "$(grep -c '^SKIPPED  *Terms: ' "$report")" = 5 ]
  check "with the reason" grep -q 'this version has no terms check' "$report"
  check "data, settings and state are the same" [ "$(everything)" = "$before" ]

  does "up to the commit under test" "" up "$COMMIT"
  does "terms: on" "" terms v1
  check "the site asks for them" [ "$(terms)" = "v1 https://example.com/terms" ]
  does "seed" "" seed
  check "only the new accounts have accepted" [ "$(accepted v1) $(counts)" = "3 6 12 1" ]
  does "rollback to the older scripts' snapshot" by-old rollback by-old
  check "data, settings and state are the same" [ "$(everything)" = "$before" ]
  check "nobody is asked for terms" [ "$(terms)" = "null null" ]
  end_part
}

if [ "$PART" = all ]; then
  for part in life checks broken sealed older; do "part_$part"; done
else "part_$PART"; fi
check "the stand-in live stack never changed" standin_same

echo
echo "real ZFS: $([ "$REAL_ZFS" = 1 ] && echo yes || echo NO, a stand-in)"
echo "passes=$PASSES fails=$FAILS"
[ "$FAILS" -eq 0 ]
