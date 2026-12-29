#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-count-web-countries.sh — runs count-web-countries.sh against log lines
# written by the real web image, and against made-up ones
#
# Usage:
#   bash scripts/ops/test-count-web-countries.sh [web-image]
#
# Needs Docker on Linux (a WSL shell works; Git Bash does not) and mawk: the
# server's awk may be mawk, so every run here uses it. Without an image it
# builds frontend/Dockerfile. All countries and requests here are made up.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
COUNT="$HERE/count-web-countries.sh"
MAWK=$(command -v mawk) || { echo "mawk is needed for this test" >&2; exit 1; }
REAL_DATE=$(command -v date)
IMAGE="${1:-}"
if [ -z "$IMAGE" ]; then
  IMAGE=bv-test-count-web
  docker build -q -f "$ROOT/frontend/Dockerfile" -t "$IMAGE" "$ROOT" >/dev/null || exit 1
fi

PREFIX="bv-test-count-$$"
WORK=$(mktemp -d)
cleanup() {
  docker rm -f "$PREFIX-web" "$PREFIX-api" >/dev/null 2>&1
  docker network rm "$PREFIX-net" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

# The script's awk is mawk, and its clock is FAKE_NOW.
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexec %s "$@"\n' "$MAWK" > "$WORK/bin/awk"
printf '#!/bin/sh\nif [ "$*" = +%%s ] && [ -n "$FAKE_NOW" ]; then echo "$FAKE_NOW"; else exec %s "$@"; fi\n' \
  "$REAL_DATE" > "$WORK/bin/date"
chmod +x "$WORK/bin/awk" "$WORK/bin/date"

FAILS=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1${2:+ ($2)}"; FAILS=$((FAILS + 1)); }
# same DESCRIPTION EXPECTED ACTUAL
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi; }
# check DESCRIPTION COMMAND... — passes when the command succeeds.
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
refuse() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$what"; else pass "$what"; fi; }

# at 'YYYY-MM-DD HH:MM:SS' — that UTC time as a number, for the clock.
at() { "$REAL_DATE" -u -d "$1 UTC" +%s; }
# count ARGS... — runs the script at NOW. Sets OUT, ERR and STATUS.
count() {
  OUT=$(PATH="${SHIM:+$SHIM:}$WORK/bin:$PATH" FAKE_NOW="$NOW" timeout 60 bash "$COUNT" "$@" 2>"$WORK/err")
  STATUS=$?
  ERR=$(cat "$WORK/err")
}
run() { count "$LOGS" "$COUNTS"; }
silent_success() { same "$1: exit status" 0 "$STATUS"; same "$1: no output" "" "$OUT$ERR"; }
# A fresh log folder and data folder.
reset() {
  rm -rf "$WORK/logs" "$WORK/data"
  LOGS="$WORK/logs"; DATA="$WORK/data"; COUNTS="$DATA/web-countries.tsv"
  mkdir -p "$LOGS" "$DATA"
  SHIM=""
}
# line TIME REQUEST [STATUS] [COUNTRY] [BROWSER] — one line as nginx writes it.
# TIME without an offset is UTC.
line() {
  local t="$1"
  case "$t" in *[+-][0-9][0-9]:[0-9][0-9]) ;; *) t="$t+00:00" ;; esac
  printf '[%s] "%s" %s 100 "-" "%s" cc=%s\n' "$t" "$2" "${3:-200}" "${5:-test browser}" "${4-US}"
}
API='GET /api/bottles HTTP/1.1'
HEADER=$(printf 'date\tcountry\tsigned_in\tpage_loads\tother')
rows() { tail -n +2 "$COUNTS" 2>/dev/null; }
# rows_are DESCRIPTION ROW... — the file holds exactly these rows. Columns are
# written here with spaces.
rows_are() {
  local what="$1"; shift
  local want=""
  [ "$#" -gt 0 ] && want=$(printf '%s\n' "$@" | tr ' ' '\t')
  same "$what" "$want" "$(rows)"
}
# unchanged FILE DESCRIPTION — FILE still equals the copy taken by keep.
keep() { cp -p "$1" "$WORK/kept"; }
unchanged() { check "$2" cmp "$WORK/kept" "$1"; }
data_files() { ls -A "$DATA" | tr '\n' ' '; }

echo "== lines written by the real web image"
# Sums per country over all days: the requests may straddle midnight.
totals() {
  "$MAWK" -F'\t' 'NR > 1 && $3 + $4 + $5 > 0 { s[$2] += $3; p[$2] += $4; o[$2] += $5 }
    END { for (c in s) print c, s[c], p[c], o[c] }' "$COUNTS" | LC_ALL=C sort
}
reset
# A stand-in for the API that answers 200 to anything, so that nginx logs
# successful API requests.
printf 'server { listen 8080; location / { return 200 "ok"; } }\n' > "$WORK/api.conf"
chmod 0644 "$WORK/api.conf"; chmod 0777 "$LOGS"
docker network create "$PREFIX-net" >/dev/null || exit 1
docker run -d --name "$PREFIX-api" --network "$PREFIX-net" --network-alias backend \
  -v "$WORK/api.conf:/etc/nginx/conf.d/default.conf:ro" "$IMAGE" >/dev/null || exit 1
docker run -d --name "$PREFIX-web" --network "$PREFIX-net" --user 568:568 --read-only --tmpfs /tmp:size=64m \
  --cap-drop ALL --security-opt no-new-privileges:true -v "$LOGS:/var/log/nginx" "$IMAGE" >/dev/null || exit 1
for _ in $(seq 60); do
  docker exec "$PREFIX-web" wget -q -O /dev/null http://127.0.0.1/api/ready 2>/dev/null && break
  sleep 0.5
done

# send REQUEST-LINE [HEADER...] — sent byte for byte from a non-loopback address,
# so that it is logged; prints the answer's status. The sending side stays open
# for a moment: nginx drops a proxied request whose sender has gone.
send() {
  local request="$1"; shift
  { printf '%s\r\nHost: test\r\n' "$request"
    [ "$#" -gt 0 ] && printf '%s\r\n' "$@"
    printf 'Connection: close\r\n\r\n'
    sleep 1
  } | docker exec -i "$PREFIX-web" sh -c 'nc "$(hostname -i)" 80' | head -n 1 | cut -d' ' -f2
}
DE='CF-IPCountry: DE'
same "a page is served" 200 "$(send 'GET / HTTP/1.1' "$DE")"
same "the login page is served" 200 "$(send 'GET /login?next=%2F HTTP/1.1' "$DE")"
same "so is any path a bot asks for" 200 "$(send 'GET /wp-login.php HTTP/1.1' "$DE")"
same "the API is reached" 200 "$(send "$API" "$DE")"
same "signing in answers 200 to anyone" 200 "$(send 'POST /api/auth/login HTTP/1.1' "$DE" 'Content-Length: 0')"
same "a path that only starts like the API's serves the app" 200 "$(send 'GET /api/.. HTTP/1.1' "$DE")"
same "a disguised public path reaches the API" 200 "$(send 'GET /api/%61uth/config HTTP/1.1' "$DE")"
same "a preflight needs no sign-in" 200 "$(send 'OPTIONS /api/bottles HTTP/1.1' "$DE")"
same "a browser name posing as a country" 200 "$(send 'GET / HTTP/1.1' "$DE" 'User-Agent: x" cc=US')"
same "a referer posing as a country" 200 "$(send 'GET / HTTP/1.1' "$DE" 'Referer: http://x/" cc=US')"
send 'GET /"cc=US HTTP/1.1' "$DE" >/dev/null
same "a country header with more in it" 200 "$(send 'GET / HTTP/1.1' 'CF-IPCountry: DE cc=US')"
same "no country header" 200 "$(send 'GET / HTTP/1.1')"
NOW=$(( $("$REAL_DATE" +%s) + 2 * 86400 ))
run
silent_success "counting the real log"
same "each real request lands in its country and column" \
  "$(printf '%s\n' '- 0 1 0' 'DE 1 4 6' 'invalid 0 1 0')" "$(totals)"
same "the header names requests, not people" "$HEADER" "$(head -n 1 "$COUNTS")"
docker rm -f "$PREFIX-web" "$PREFIX-api" >/dev/null 2>&1

echo "== the lists the script relies on are still the app's"
# A public endpoint added under /api/ would be counted as signed in.
same "the API opens nothing but /api/auth/ to anyone" '"/api/auth/**"' \
  "$(grep 'permitAll' "$ROOT/backend/src/main/kotlin/com/bottlevault/config/SecurityConfig.kt" \
    | grep -o '"/api/[^"]*"' | tr -d '\r')"
# A page added to the app would be counted as other. "/" and these:
same "the pages counted are the app's routes" \
  '/inventory /inventory/:id /inventory/:id/edit /inventory/add /login /register /settings /statistics ' \
  "$(grep -o 'path="/[^"]*"' "$ROOT/frontend/src/App.tsx" | cut -d'"' -f2 | LC_ALL=C sort | tr '\n' ' ')"

echo "== what counts as what"
# is COLUMN STATUS REQUEST — a day holding this one request.
is() {
  reset
  line 2026-03-01T12:00:00 "$3" "$2" > "$LOGS/access.log"
  NOW=$(at '2026-03-02 04:00:00')
  run
  local want
  case "$1" in
    signed_in) want='2026-03-01 US 1 0 0' ;;
    page_loads) want='2026-03-01 US 0 1 0' ;;
    other) want='2026-03-01 US 0 0 1' ;;
  esac
  rows_are "$2 '$3' is $1" "$want"
}
ID=3f2b8c1e-9a4d-4e7b-8c21-5d6f7a8b9c0d
is signed_in 200 "$API"
is signed_in 201 'POST /api/bottles HTTP/1.1'
is signed_in 204 "DELETE /api/bottles/$ID HTTP/2.0"
is signed_in 200 'PUT /api/user/profile HTTP/1.1'
is signed_in 200 "PATCH /api/bottles/$ID/status HTTP/1.1"
is signed_in 200 "GET /api/bottles/$ID/image HTTP/1.1"
is signed_in 200 'GET /api/brands?search=a.b/..%2F HTTP/1.1'
is signed_in 200 'GET /api/authors HTTP/1.1'
is other 401 "$API"
is other 403 "$API"
is other 304 "$API"
is other 500 "$API"
is other 200 'GET /api/auth/config HTTP/1.1'
is other 200 'POST /api/auth/login HTTP/1.1'
is other 200 'GET /api/auth HTTP/1.1'
is other 200 'GET /api/auth?x=1 HTTP/1.1'
is other 200 'OPTIONS /api/bottles HTTP/1.1'
is other 200 'GET /api/ HTTP/1.1'
is other 200 'GET /api/.. HTTP/1.1'
is other 200 'GET /api/../index.html HTTP/1.1'
is other 200 'GET /api/x/../auth/config HTTP/1.1'
is other 200 'GET /api//auth/config HTTP/1.1'
is other 200 'GET /api/%61uth/config HTTP/1.1'
is other 200 'GET /apix/bottles HTTP/1.1'
is other 200 'GET http://example.com/api/bottles HTTP/1.1'
is other 200 'GET /api/bottles'
is page_loads 200 'GET / HTTP/1.1'
is page_loads 304 'GET / HTTP/1.1'
is page_loads 200 'GET /?utm_source=a/b.php HTTP/1.1'
for page in login register inventory inventory/add "inventory/$ID" "inventory/$ID/edit" statistics settings; do
  is page_loads 200 "GET /$page HTTP/1.1"
done
is other 404 'GET / HTTP/1.1'
is other 301 'GET /inventory HTTP/1.1'
is other 200 'HEAD / HTTP/1.1'
is other 200 'POST / HTTP/1.1'
is other 200 'GET /wp-login.php HTTP/1.1'
is other 200 'GET /wp-login.php?next=/login HTTP/1.1'
is other 200 'GET /inventory/wp-admin HTTP/1.1'
is other 200 'GET /inventory/x.php HTTP/1.1'
is other 200 "GET /inventory/$ID.php HTTP/1.1"
is other 200 'GET /inventory/../wp-login HTTP/1.1'
is other 200 'GET //login HTTP/1.1'
is other 200 'GET /Login HTTP/1.1'
is other 200 'GET /assets/index-abc123.js HTTP/1.1'
is other 400 ''
is other 400 '\x16\x03\x01'

# As long as nginx lets a stranger make them. An awk that trips over one would
# stop the counting until the line is deleted.
reset
long=$(printf '/a%.0s' $(seq 4000))
{ line 2026-03-01T12:00:00 "GET /api$long HTTP/1.1"
  line 2026-03-01T12:00:00 "GET /api$long. HTTP/1.1"
  line 2026-03-01T12:00:00 "GET /inventory$long HTTP/1.1"
  line 2026-03-01T12:00:00 "$API" 200 US "$(printf '\\x22%.0s' $(seq 30000))"
} > "$LOGS/access.log"
NOW=$(at '2026-03-02 04:00:00')
run
silent_success "very long lines"
rows_are "very long lines are counted like any other" '2026-03-01 US 2 0 2'

echo "== countries"
# country WRITTEN READ — a line ending cc=WRITTEN counts as READ.
country() {
  reset
  line 2026-03-01T12:00:00 "$API" 200 "$1" > "$LOGS/access.log"
  NOW=$(at '2026-03-02 04:00:00')
  run
  rows_are "cc=$1 counts as $2" "2026-03-01 $2 1 0 0"
}
for good in US DE XX T1 -; do country "$good" "$good"; done
for bad in us Us USA U U1 T2 -- '' 'US cc=FR' 'US ' '=HYPERLINK' '\x22US'; do country "$bad" invalid; done
reset
{ printf '[2026-03-01T12:00:00+00:00] "%s" 200 100 "-" "no country field"\n' "$API"
  line 2026-03-01T12:00:00 "$API"
} > "$LOGS/access.log"
NOW=$(at '2026-03-02 04:00:00')
run
rows_are "a line with no cc= is invalid, and not signed in" '2026-03-01 US 1 0 0' '2026-03-01 invalid 0 0 1'
reset
line 2026-03-01T12:00:00 "$API" 200 DE 'x\x22 cc=US' > "$LOGS/access.log"
run
rows_are "a browser name cannot change the country" '2026-03-01 DE 1 0 0'

echo "== days"
reset
{ line 2026-03-01T23:59:59 "$API"; line 2026-03-02T00:00:00 "$API"; } > "$LOGS/access.log"
NOW=$(at '2026-03-03 04:00:00')
run
rows_are "midnight separates two days" '2026-03-01 US 1 0 0' '2026-03-02 US 1 0 0'

reset
{ line 2026-03-01T12:00:00 "$API"; line 2026-03-02T01:00:00 "$API"; } > "$LOGS/access.log"
NOW=$(at '2026-03-02 23:59:59')
run
rows_are "today is not counted" '2026-03-01 US 1 0 0'

reset
line 2026-03-01T20:00:00-08:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-02 07:59:59')
run
silent_success "a day still running where the log was written"
refuse "it is not recorded yet" test -e "$COUNTS"
NOW=$(at '2026-03-02 08:00:00')
run
rows_are "it is once over, under its own date" '2026-03-01 US 1 0 0'

reset
line 2026-03-01T23:00:00+10:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-01 14:00:00')
run
rows_are "a day over where the log was written counts, whatever UTC says" '2026-03-01 US 1 0 0'

reset
{ line 2026-02-28T23:00:00 "$API" 200 FR; line 2026-03-01T01:00:00 "$API"; } > "$LOGS/access-20260301-034500.log"
{ line 2026-03-01T04:00:00 "$API"; line 2026-03-01T05:00:00 "GET / HTTP/1.1" 200 DE; } > "$LOGS/access.log"
for other in access.log.1 access-old.log error.log access-20260301.log other-20260301-000000.log; do
  line 2026-03-01T06:00:00 "$API" 200 JP > "$LOGS/$other"
done
NOW=$(at '2026-03-02 04:00:00')
run
silent_success "a day split over two files"
rows_are "one row per day and country, sorted, from the log files only" \
  '2026-02-28 FR 1 0 0' '2026-03-01 DE 0 1 0' '2026-03-01 US 2 0 0'
same "the file is for root only" 600 "$(stat -c %a "$COUNTS")"
same "only the counts and the lock are left" "web-countries.tsv web-countries.tsv.lock " "$(data_files)"

keep "$COUNTS"
touch -d '2001-01-01' "$COUNTS"
run
silent_success "a second run"
unchanged "$COUNTS" "a second run changes nothing"
same "not even the file's date" 2001 "$(date -r "$COUNTS" +%Y)"

reset
line 2026-03-01T12:00:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-02 04:00:00')
run
{ line 2026-03-02T12:00:00 "$API"; line 2026-03-03T12:00:00 "$API"; line 2026-03-04T12:00:00 "$API"; } >> "$LOGS/access.log"
NOW=$(at '2026-03-05 04:00:00')
keep "$COUNTS"
run
silent_success "after missed runs"
rows_are "missed days are picked up, each once" '2026-03-01 US 1 0 0' '2026-03-02 US 1 0 0' \
  '2026-03-03 US 1 0 0' '2026-03-04 US 1 0 0'
same "earlier rows stay byte for byte" "$(cat "$WORK/kept")" "$(head -c "$(stat -c %s "$WORK/kept")" "$COUNTS")"

reset
{ line 2026-03-01T12:00:00 "$API"; line 2026-03-03T12:00:00 "$API"; } > "$LOGS/access.log"
NOW=$(at '2026-03-06 04:00:00')
run
rows_are "a finished day without requests gets a row of zeros" '2026-03-01 US 1 0 0' \
  '2026-03-02 - 0 0 0' '2026-03-03 US 1 0 0' '2026-03-04 - 0 0 0' '2026-03-05 - 0 0 0'

reset
line 2026-03-01T12:00:00 "$API" > "$LOGS/access-20260302-034500.log"
NOW=$(at '2026-03-02 04:00:00')
run
silent_success "a stopped web container, which leaves no access.log"
rows_are "rotated files are read on their own" '2026-03-01 US 1 0 0'

reset
line 2026-03-02T01:00:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-02 04:00:00')
run
silent_success "a first day that is not over"
refuse "no file is made until a day is over" test -e "$COUNTS"

reset
: > "$LOGS/access.log"
run
silent_success "an empty log on a first run"
refuse "nothing is made up" test -e "$COUNTS"
printf '%s\n2026-03-01\tUS\t1\t0\t0\n' "$HEADER" > "$COUNTS"
NOW=$(at '2026-03-04 04:00:00')
run
silent_success "an empty log after earlier runs"
rows_are "with no line to say the offset, only days over everywhere count" \
  '2026-03-01 US 1 0 0' '2026-03-02 - 0 0 0'

echo "== days whose lines may already be deleted"
# The job last ran in early January. Rotation has deleted everything before the
# morning of the 20th, so that day is only partly there.
reset
printf '%s\n2026-01-01\tUS\t5\t0\t0\n' "$HEADER" > "$COUNTS"
line 2026-01-20T10:00:00 "$API" > "$LOGS/access-20260121-034500.log"
line 2026-01-21T10:00:00 "$API" > "$LOGS/access-20260122-034500.log"
line 2026-01-23T10:00:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-02-19 03:50:00')
run
same "a gap is not a failure" 0 "$STATUS"
same "nothing on standard output" "" "$OUT"
check "the days left out are named" grep -q '2026-01-02 to 2026-01-20' <<<"$ERR"
same "in one line" 1 "$(grep -c . <<<"$ERR")"
same "the partly deleted day is not recorded" 0 "$(grep -c '^2026-01-20' "$COUNTS")"
same "no day in the gap is" 0 "$(grep -cE '^2026-01-(0[2-9]|1[0-9])' "$COUNTS")"
check "the next day is whole" grep -q "^2026-01-21$(printf '\t')US$(printf '\t')1" "$COUNTS"
check "so are quiet days after it" grep -q "^2026-01-22$(printf '\t')-$(printf '\t')0" "$COUNTS"
check "up to yesterday" grep -q "^2026-02-18$(printf '\t')-$(printf '\t')0" "$COUNTS"
keep "$COUNTS"
run
silent_success "the run after"
unchanged "$COUNTS" "the gap is reported once and never filled"

reset
line 2026-03-01T12:00:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-31 00:00:00')
run
silent_success "a first day exactly as old as lines are kept"
same "it is recorded" 1 "$(grep -c '^2026-03-01' "$COUNTS")"
rm "$COUNTS"
NOW=$(at '2026-03-31 00:00:01')
run
same "a second older: left out" 0 "$(grep -c '^2026-03-01' "$COUNTS")"
check "and said so" grep -q 'left out 2026-03-01:' <<<"$ERR"

# Nothing has been deleted while an older line is still there, however old.
reset
{ line 2025-12-01T12:00:00 "$API"; line 2025-12-02T12:00:00 "$API"; } > "$LOGS/access.log"
NOW=$(at '2026-03-01 04:00:00')
run
check "the oldest day is left out" grep -q 'left out 2025-12-01:' <<<"$ERR"
same "a later old day is recorded" 1 "$(grep -c "^2025-12-02$(printf '\t')US$(printf '\t')1" "$COUNTS")"
same "so are the quiet days after it" 1 "$(grep -c '^2025-12-03' "$COUNTS")"

reset
line 2026-03-01T12:00:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-10 04:00:00')
KEEP_DAYS=7 run
check "KEEP_DAYS says how long lines are kept" grep -q 'left out 2026-03-01:' <<<"$ERR"
for bad in 0 1 -3 2.5 week; do
  KEEP_DAYS="$bad" run
  same "KEEP_DAYS '$bad' is refused" 2 "$STATUS"
done

echo "== earlier rows are never rewritten"
reset
# A hand-written note, a row with an odd ending and no last newline.
printf '%s\n# note\n2026-03-01\tUS\t1\t0\t0   ' "$HEADER" > "$COUNTS"
keep "$COUNTS"
line 2026-03-02T12:00:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-03 04:00:00')
run
silent_success "appending after a row with no newline"
same "what was there is there byte for byte" "" "$(cmp -n "$(stat -c %s "$WORK/kept")" "$WORK/kept" "$COUNTS" 2>&1)"
same "the new row starts its own line" "$(printf '2026-03-02\tUS\t1\t0\t0')" "$(tail -n 1 "$COUNTS")"

reset
line 2026-03-01T12:00:00 "$API" > "$LOGS/access.log"
: > "$COUNTS"
NOW=$(at '2026-03-02 04:00:00')
run
silent_success "an empty counts file"
same "it gets the header" "$HEADER" "$(head -n 1 "$COUNTS")"

printf 'something else\n' > "$COUNTS"
keep "$COUNTS"
run
same "a file that is not a counts file is a failure" 1 "$STATUS"
unchanged "$COUNTS" "and is left alone"

echo "== the log folder belongs to the web container"
reset
line 2026-03-01T12:00:00 "$API" 200 FR > "$WORK/outside.log"
ln -s "$WORK/outside.log" "$LOGS/access-20260301-010000.log"
mkfifo "$LOGS/access-20260301-020000.log"
mkdir "$LOGS/access-20260301-030000.log"
line 2026-03-01T12:00:00 "$API" > "$LOGS/access.log"
NOW=$(at '2026-03-02 04:00:00')
run
same "odd entries do not stop the count" 0 "$STATUS"
rows_are "a link is not followed" '2026-03-01 US 1 0 0'
same "each is reported" 3 "$(grep -c 'not a regular file' <<<"$ERR")"

for kind in link fifo; do
  reset
  if [ "$kind" = link ]; then ln -s "$WORK/outside.log" "$LOGS/access.log"; else mkfifo "$LOGS/access.log"; fi
  line 2026-03-01T12:00:00 "$API" > "$LOGS/access-20260301-010000.log"
  run
  same "access.log as a $kind is a failure" 1 "$STATUS"
  refuse "nothing is recorded from the rest" test -e "$COUNTS"
done

echo "== where the counts file may be"
reset
line 2026-03-01T12:00:00 "$API" > "$LOGS/access.log"
mkdir "$LOGS/sub" "$DATA/dir"
ln -s "$LOGS" "$DATA/way-in"
for path in "$LOGS/counts.tsv" "$LOGS/sub/counts.tsv" "$DATA/way-in/counts.tsv" "$LOGS/../logs/counts.tsv"; do
  count "$LOGS" "$path"
  same "refused: ${path#"$WORK"/}" 1 "$STATUS"
done
same "nothing was written into the log folder" "access.log sub " "$(ls -A "$LOGS" | tr '\n' ' ')"
printf '%s\n' "$HEADER" > "$DATA/target"
keep "$DATA/target"
ln -s "$DATA/target" "$DATA/linked.tsv"
count "$LOGS" "$DATA/linked.tsv"
same "a counts file that is a link is refused" 1 "$STATUS"
unchanged "$DATA/target" "what it points at is left alone"
count "$LOGS" "$DATA/dir"
same "a counts file that is a folder is refused" 1 "$STATUS"
same "nothing is moved into it" "" "$(ls -A "$DATA/dir")"
count "$LOGS" "$DATA/no-such/counts.tsv"
same "a folder that does not exist is refused" 1 "$STATUS"

echo "== failures write nothing"
# fails DESCRIPTION — the run failed, and the counts file and its folder are as
# they were.
fails() {
  same "$1: exit status" 1 "$STATUS"
  unchanged "$COUNTS" "$1: the counts are untouched"
  same "$1: no temporary file is left" "web-countries.tsv web-countries.tsv.lock " "$(data_files)"
}
# A day already counted, and one that is waiting.
waiting() {
  reset
  line 2026-03-01T12:00:00 "$API" > "$LOGS/access-20260302-034500.log"
  NOW=$(at '2026-03-02 04:00:00')
  run
  line 2026-03-02T12:00:00 "$API" > "$LOGS/access.log"
  NOW=$(at '2026-03-03 04:00:00')
  keep "$COUNTS"
  SHIM="$WORK/shim"
  rm -rf "$SHIM"; mkdir -p "$SHIM"
}
shim() { printf '#!/bin/sh\n%s\n' "$2" > "$SHIM/$1"; chmod +x "$SHIM/$1"; }

waiting
exec 8>>"$COUNTS.lock"; flock 8
run
fails "another run holds the lock"
exec 8>&-

# The log is read with dd; this one also does what rotation or pruning would.
waiting
shim dd "$(command -v dd) \"\$@\" || exit 1
[ -e '$LOGS/access-20260303-034500.log' ] || { mv '$LOGS/access.log' '$LOGS/access-20260303-034500.log'; : > '$LOGS/access.log'; }"
run
fails "a rotation while the logs are read"
check "it says so" grep -qi 'changed while' <<<"$ERR"

waiting
shim dd "$(command -v dd) \"\$@\" || exit 1
rm -f '$LOGS/access-20260302-034500.log'"
run
fails "a log file disappearing while the logs are read"

waiting
shim dd 'exit 1'
run
fails "a log that cannot be read"

# swapped COMMAND — access.log is something else, made by COMMAND, only while it
# is being read: swapped after the script has looked at it, and back before the
# script looks again.
swapped() {
  waiting
  shim dd "case \"\$1\" in */access.log)
  mv '$LOGS/access.log' '$WORK/real'; $1 '$LOGS/access.log'
  $(command -v dd) \"\$@\"; status=\$?; mv -f '$WORK/real' '$LOGS/access.log'; exit \$status ;;
esac
exec $(command -v dd) \"\$@\""
  run
}
line 2026-03-02T12:00:00 "$API" 200 FR > "$WORK/outside.log"
swapped "ln -s '$WORK/outside.log'"
fails "a link swapped in while the log is read"
swapped mkfifo
check "a named pipe swapped in does not hold the job up" test "$STATUS" -ne 124

waiting
shim mv 'exit 1'
run
fails "a counts file that cannot be replaced"

waiting
shim awk 'exit 1'
run
fails "a failing awk"
SHIM=""
run
silent_success "the run after a failure"
same "catches up" 2 "$(rows | wc -l | tr -d ' ')"

waiting
rm "$LOGS"/access*.log
run
fails "a folder with no access log"

waiting
rm "$LOGS"/access*.log
printf '192.0.2.1 - - [02/Mar/2026:12:00:00 +0000] "GET / HTTP/1.1" 200 1 "-" "x"\n' > "$LOGS/access.log"
run
fails "a log in another format"

waiting
rm "$LOGS"/access*.log
printf '[2026-03-02T12:00:00+00:00] "GET / HTTP/1.1" 200 1 "-" "x" "another field" cc=US\n' > "$LOGS/access.log"
run
fails "a format with a field added"

echo "== arguments"
reset
line 2026-03-01T12:00:00 "$API" > "$LOGS/access.log"
count
same "no arguments: usage" 2 "$STATUS"
count "$LOGS"
same "no counts file: usage" 2 "$STATUS"
count "$LOGS" "$COUNTS" extra
same "one argument too many: usage" 2 "$STATUS"
count "$WORK/does-not-exist" "$COUNTS"
same "a log folder that does not exist: usage" 2 "$STATUS"
NOW=$(at '2026-03-02 04:00:00')
(cd "$DATA" && PATH="$WORK/bin:$PATH" FAKE_NOW="$NOW" bash "$COUNT" "$LOGS/" web-countries.tsv)
rows_are "a trailing slash and a relative counts file are fine" '2026-03-01 US 1 0 0'

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
