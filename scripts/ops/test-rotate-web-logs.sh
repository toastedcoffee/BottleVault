#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-rotate-web-logs.sh — runs rotate-web-logs.sh against the real web image
#
# Usage:
#   bash scripts/ops/test-rotate-web-logs.sh [web-image]
#
# Needs Docker on Linux (a WSL shell works; Git Bash does not): the point is the
# real file behaviour of a bind-mounted log folder. Without an image it builds
# frontend/Dockerfile. The container runs the way docker-compose.prod.yml runs
# it: uid 568, read-only root filesystem, no capabilities. Run it as root (as
# cron does, and as CI does) to have the log folder owned by 568 too.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
ROTATE="$HERE/rotate-web-logs.sh"
IMAGE="${1:-}"
if [ -z "$IMAGE" ]; then
  IMAGE=bv-test-rotate-web
  docker build -q -f "$ROOT/frontend/Dockerfile" -t "$IMAGE" "$ROOT" >/dev/null || exit 1
fi

export WEB_CONTAINER="bv-test-rotate-$$"
WORK=$(mktemp -d)
LOGS="$WORK/logs"
trap 'docker rm -f "$WEB_CONTAINER" >/dev/null 2>&1; rm -rf "$WORK"' EXIT
mkdir -p "$LOGS" "$WORK/elsewhere" "$WORK/bin"
if [ "$(id -u)" = 0 ]; then chown 568:568 "$LOGS"; else chmod 0777 "$LOGS"; fi

FAILS=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1${2:+ ($2)}"; FAILS=$((FAILS + 1)); }
# same DESCRIPTION EXPECTED ACTUAL
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi; }
# check DESCRIPTION COMMAND... — passes when the command succeeds.
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
refuse() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$what"; else pass "$what"; fi; }

wait_until_serving() {
  for _ in $(seq 60); do
    if docker exec "$WEB_CONTAINER" wget -q -O /dev/null http://127.0.0.1/ 2>/dev/null; then return 0; fi
    sleep 0.5
  done
  echo "the web container never answered" >&2; docker logs "$WEB_CONTAINER" >&2; exit 1
}
# A request the access log keeps (loopback ones are healthchecks and are left
# out). Under /api/ there is no backend here, so it also writes to the error log.
request() { docker exec "$WEB_CONTAINER" sh -c 'wget -q -O /dev/null "http://$(hostname -i)$1"' _ "$1" 2>/dev/null; true; }
# lines_with TEXT FILE... — how many lines name it.
# With no files at all cat would wait on stdin, so it is given an empty one.
lines_with() { local text="$1"; shift; cat "$@" </dev/null 2>/dev/null | grep -c -- "$text"; }
rotated() { find "$LOGS" -maxdepth 1 -name "$1-[0-9]*.log" | sort; }
rotate() { OUT=$(bash "$ROTATE" "$@" 2>&1); STATUS=$?; }
silent_success() { same "$1: exit status" 0 "$STATUS"; same "$1: no output" "" "$OUT"; }
# aged NAME DURATION — a file in the log folder last written that long ago.
aged() { echo old > "$LOGS/$1" && touch -d "$2 ago" "$LOGS/$1"; }

docker run -d --name "$WEB_CONTAINER" --user 568:568 --read-only --tmpfs /tmp:size=64m \
  --cap-drop ALL --security-opt no-new-privileges:true --add-host backend:127.0.0.1 \
  -v "$LOGS:/var/log/nginx" "$IMAGE" >/dev/null || exit 1
wait_until_serving

echo "== rotating a running container"
request /marker-before
request /api/error-before
rotate "$LOGS"
silent_success "rotation"
request /marker-after
request /api/error-after
same "one access log set aside" 1 "$(rotated access | wc -l | tr -d ' ')"
same "one error log set aside" 1 "$(rotated error | wc -l | tr -d ' ')"
same "the earlier request is in it" 1 "$(lines_with marker-before $(rotated access))"
same "the earlier request is not in the new log" 0 "$(lines_with marker-before "$LOGS/access.log")"
same "the later request is in the new log" 1 "$(lines_with marker-after "$LOGS/access.log")"
same "the later request is not in the old one" 0 "$(lines_with marker-after $(rotated access))"
check "the earlier error is in the old error log" grep -q error-before $(rotated error)
check "the later error is in the new error log" grep -q error-after "$LOGS/error.log"
refuse "the later error is not in the old error log" grep -q error-after $(rotated error)
for f in access.log error.log; do
  same "new $f belongs to uid 568" 568 "$(stat -c %u "$LOGS/$f")"
  check "new $f is writable by its owner" test $(( 0$(stat -c %a "$LOGS/$f") & 0200 )) -ne 0
done

echo "== no line is lost while requests keep coming"
rm -f "$LOGS"/access-*.log "$LOGS"/error-*.log
# Requests run until told to stop, and then print how many there were.
docker exec "$WEB_CONTAINER" sh -c 'u="http://$(hostname -i)"; i=0; while [ ! -e /tmp/stop ]; do i=$((i+1)); wget -q -O /dev/null "$u/load-$i" || echo "failed $i"; done; echo "sent $i"' \
  > "$WORK/load.out" 2>&1 &
load=$!
for round in 1 2 3; do
  sleep 1.1
  rotate "$LOGS"
  silent_success "rotation $round under load"
done
sleep 0.5
docker exec "$WEB_CONTAINER" touch /tmp/stop
wait "$load"
sent=$(sed -n 's/^sent //p' "$WORK/load.out")
check "requests were made" test "${sent:-0}" -gt 100
same "every request succeeded" "" "$(grep failed "$WORK/load.out")"
same "every request is logged" "$sent" "$(cat "$LOGS"/access*.log | grep -o 'GET /load-[0-9]* ' | sort -u | wc -l | tr -d ' ')"
same "no request is logged twice" "$sent" "$(lines_with 'GET /load-' "$LOGS"/access*.log)"
check "the load really spanned the rotations" test "$(grep -l 'GET /load-' "$LOGS"/access*.log | wc -l)" -ge 4

echo "== retention"
rm -f "$LOGS"/access-*.log "$LOGS"/error-*.log
aged access-20200101-000000.log '31 days'
aged error-20200101-000000.log '721 hours'
aged access-20200102-000000.log '719 hours'
aged error-20200102-000000.log '8 days'
for f in access.log.1 access-old.log error-20200101.log other-20200101-000000.log notes.txt; do aged "$f" '400 days'; done
rotate "$LOGS"
silent_success "rotation with old files"
refuse "an access log past 30 days is deleted" test -e "$LOGS/access-20200101-000000.log"
refuse "an error log past 30 days is deleted" test -e "$LOGS/error-20200101-000000.log"
check "one just inside 30 days is kept" test -e "$LOGS/access-20200102-000000.log"
for f in access.log.1 access-old.log error-20200101.log other-20200101-000000.log notes.txt; do
  check "a file it did not make is kept: $f" test -e "$LOGS/$f"
done
rotate "$LOGS" 7
silent_success "rotation keeping 7 days"
refuse "keep-days is honoured" test -e "$LOGS/error-20200102-000000.log"
rm -f "$LOGS"/access.log.1 "$LOGS"/access-old.log "$LOGS"/error-20200101.log "$LOGS"/other-* "$LOGS"/notes.txt

echo "== a rotated file is never overwritten"
rm -f "$LOGS"/access-*.log "$LOGS"/error-*.log
printf '#!/bin/sh\necho 20300101-000000\n' > "$WORK/bin/date"
chmod +x "$WORK/bin/date"
echo "already here" > "$LOGS/access-20300101-000000.log"
request /marker-clash
PATH="$WORK/bin:$PATH" rotate "$LOGS"
same "a name clash is a failure" 1 "$STATUS"
same "the earlier file is untouched" "already here" "$(cat "$LOGS/access-20300101-000000.log")"
same "the current log keeps its lines" 1 "$(lines_with marker-clash "$LOGS/access.log")"

echo "== a docker that also prints a warning"
rm -f "$LOGS"/access-*.log "$LOGS"/error-*.log
mkdir -p "$WORK/noisy"
printf '#!/bin/sh\necho "WARNING: something about the docker config" >&2\nexec %s "$@"\n' "$(command -v docker)" > "$WORK/noisy/docker"
chmod +x "$WORK/noisy/docker"
request /marker-noisy-before
PATH="$WORK/noisy:$PATH" rotate "$LOGS"
same "rotation still succeeds" 0 "$STATUS"
request /marker-noisy-after
same "nginx was still told to reopen" 1 "$(lines_with marker-noisy-after "$LOGS/access.log")"

echo "== a directory link appearing under the new name"
# The log folder is writable by the web container, and this script runs as root.
rotate "$LOGS" # whatever happened above, nginx now writes to the current files
rm -f "$LOGS"/access-*.log "$LOGS"/error-*.log
sleep 1.1 # that run used this second's names
mkdir -p "$WORK/trap" "$WORK/target"
printf '#!/bin/sh\nfor last; do :; done\nln -s %s "$last"\nexec %s "$@"\n' "$WORK/target" "$(command -v mv)" > "$WORK/trap/mv"
chmod +x "$WORK/trap/mv"
request /marker-link
PATH="$WORK/trap:$PATH" rotate "$LOGS"
same "nothing is moved into the linked folder" "" "$(ls -A "$WORK/target")"
same "the log is set aside under its own name" 1 "$(lines_with marker-link $(rotated access))"

echo "== a stopped web container"
rm -f "$LOGS"/access-*.log "$LOGS"/error-*.log
request /marker-stopping
docker stop "$WEB_CONTAINER" >/dev/null
aged access-20200101-000000.log '31 days'
rotate "$LOGS"
silent_success "rotation while stopped"
same "its last lines are set aside" 1 "$(lines_with marker-stopping $(rotated access))"
refuse "no empty log is left in its place" test -e "$LOGS/access.log"
refuse "old files are still deleted" test -e "$LOGS/access-20200101-000000.log"
rotate "$LOGS"
silent_success "a second run while stopped"
docker start "$WEB_CONTAINER" >/dev/null
wait_until_serving
request /marker-restarted
same "after a start, requests are logged again" 1 "$(lines_with marker-restarted "$LOGS/access.log")"
same "the new log belongs to uid 568" 568 "$(stat -c %u "$LOGS/access.log")"

echo "== things that must be reported"
rm -f "$LOGS"/access-*.log "$LOGS"/error-*.log
aged access-20200101-000000.log '31 days'
request /marker-missing
WEB_CONTAINER="bv-test-no-such-$$" rotate "$LOGS"
same "a container that does not exist is a failure" 1 "$STATUS"
check "it says which" grep -q "bv-test-no-such-$$" <<<"$OUT"
same "nothing was renamed" 1 "$(lines_with marker-missing "$LOGS/access.log")"
refuse "old files are deleted even then" test -e "$LOGS/access-20200101-000000.log"
rotate "$WORK/elsewhere"
same "a folder nginx does not write to is a failure" 1 "$STATUS"
check "it says nginx made no new files" grep -qi "did not create" <<<"$OUT"

echo "== arguments"
rotate
same "no folder: usage" 2 "$STATUS"
rotate "$WORK/does-not-exist"
same "a folder that does not exist: usage" 2 "$STATUS"
for bad in 0 00 -1 3.5 week; do
  rotate "$LOGS" "$bad"
  same "keep-days '$bad' is refused" 2 "$STATUS"
done
rotate "$LOGS/" 030
silent_success "a trailing slash and a leading zero are fine"

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
