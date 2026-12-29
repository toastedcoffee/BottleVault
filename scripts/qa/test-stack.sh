#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-stack.sh — runs qa-stack.sh for real, beside a stand-in for the live stack
#
# Usage (Linux, as root, on a machine without a BottleVault stack; needs Docker,
# python3, curl and internet access):
#   bash scripts/qa/test-stack.sh <commit-sha>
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
COMMIT=${1:?usage: test-stack.sh <commit-sha>}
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
find "$HERE" -maxdepth 1 -type f ! -name 'test-*' ! -name fakes.py ! -name '*.md' -exec install -m 600 {} "$TOOLS/" \;

# --- The stand-in for the live stack ----------------------------------------------------------
mkdir "$LIVE/db"
echo "a photo" > "$LIVE/photo.jpg"
docker network create bvqa-standin >/dev/null
docker run -d --name bvqa-standin-db --network bvqa-standin -v "$LIVE/db:/var/lib/postgresql/data" \
  -e POSTGRES_PASSWORD=made-up postgres:16-alpine >/dev/null
docker run -d --name bvqa-standin-web --network bvqa-standin -p 18090:8000 -v "$LIVE:/live:ro" \
  --entrypoint sleep postgres:16-alpine infinity >/dev/null
zfs snapshot "$POOL/live@before"
until docker exec bvqa-standin-db pg_isready -q -h 127.0.0.1; do sleep 1; done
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

# --- The life of a QA stack ------------------------------------------------------------------------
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
check "the stand-in live stack never changed" standin_same

echo
echo "real ZFS: $([ "$REAL_ZFS" = 1 ] && echo yes || echo NO, a stand-in)"
echo "passes=$PASSES fails=$FAILS"
[ "$FAILS" -eq 0 ]
