#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# count-web-countries.sh — saves how many requests came from each country each
# day, before the web logs are deleted
#
# Usage:
#   count-web-countries.sh <log-dir> <counts-file>
#
# <log-dir> is the host folder mounted at /var/log/nginx (WEB_LOG_PATH). For a
# daily cron job, run as root, after rotate-web-logs.sh. It prints nothing on
# success. It is a script of its own so that a failure here never stops the old
# logs from being deleted.
#
# Env: KEEP_DAYS (default 30), the number of days rotate-web-logs.sh is given.
#
# The counts file is tab-separated, one row per day and country:
#
#   date  country  signed_in  page_loads  other
#
# These are requests, not people. A country is what Cloudflare said (two letters,
# T1 for Tor), "-" when it said nothing, or "invalid". A finished day with no
# logged request has one row, country "-", all zeros.
#
#   signed_in   2xx answers under /api/, except /api/auth/. The API's
#               SecurityConfig.kt opens /api/auth/** to anyone and requires a
#               valid sign-in for everything else under /api/. Two kinds of 200
#               need no sign-in and are not counted: an OPTIONS preflight, and a
#               path that nginx rewrites before passing on (/api/.., %61uth),
#               so only plain paths count: letters, digits, "_" and "-".
#   page_loads  GET answered 200 or 304 for a page of the app, by an exact list:
#               nginx answers any unknown path with the app, so a status alone
#               would count every scanner.
#   other       every other logged request.
#
# Days are those written in the log, with the offset written there, and are
# counted once, when over. A day is left out, and named on standard error, when
# rotation may already have deleted some of it: it began more than KEEP_DAYS ago
# and no older line is left. (Rotation deletes the oldest files first, so while
# an older line is there, nothing after it has gone.) Earlier rows are never
# changed.
set -euo pipefail
export LC_ALL=C
umask 077

usage() { echo "usage: $0 <log-dir> <counts-file>" >&2; exit 2; }
die() { echo "$*" >&2; exit 1; }

[ "$#" -eq 2 ] && [ -d "$1" ] && [ -n "$2" ] || usage
DIR="${1%/}"
COUNTS="$2"
KEEP="${KEEP_DAYS:-30}"
case "$KEEP" in ''|*[!0-9]*) echo "KEEP_DAYS must be a whole number, 2 or more" >&2; exit 2 ;; esac
KEEP=$((10#$KEEP))
if [ "$KEEP" -lt 2 ]; then echo "KEEP_DAYS must be a whole number, 2 or more" >&2; exit 2; fi

# The web container can write to the log folder, so the counts may not live there.
[ ! -L "$COUNTS" ] || die "$COUNTS is a link, nothing counted"
[ ! -e "$COUNTS" ] || [ -f "$COUNTS" ] || die "$COUNTS is not a regular file, nothing counted"
logs_real=$(cd -- "$DIR/" && pwd -P)
data_real=$(cd -- "$(dirname -- "$COUNTS")" && pwd -P)
case "$data_real/" in "$logs_real"/*) die "the counts file must not be inside the log folder" ;; esac
COUNTS="$data_real/$(basename -- "$COUNTS")"

exec 9>>"$COUNTS.lock"
flock -n 9 || die "another run holds $COUNTS.lock, nothing counted"

HEADER=$(printf 'date\tcountry\tsigned_in\tpage_loads\tother')
last=""
if [ -s "$COUNTS" ]; then
  first=""
  IFS= read -r first < "$COUNTS" || true
  [ "$first" = "$HEADER" ] || die "$COUNTS does not start with the header of a counts file, left alone"
  last=$(awk -F'\t' '/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\t/ { if ($1 > max) max = $1 } END { print max }' "$COUNTS")
fi

# The files rotate-web-logs.sh leaves, then the current one, which goes last: it
# may end in a half-written line.
digits8='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
digits6='[0-9][0-9][0-9][0-9][0-9][0-9]'
listing() {
  local f
  for f in "$DIR"/access-$digits8-$digits6.log "$DIR/access.log"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    stat -c '%i %n' -- "$f" || return 1
  done
}
changed="the logs changed while they were read (rotation?), nothing counted; the next run catches up"
before=$(listing) || die "$changed"
now=$(date +%s)

files=()
for f in "$DIR"/access-$digits8-$digits6.log "$DIR/access.log"; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  if [ -f "$f" ] && [ ! -L "$f" ]; then
    files+=("$f")
  elif [ "$f" = "$DIR/access.log" ]; then
    die "$f is not a regular file, nothing counted"
  else
    echo "$f is not a regular file, not read" >&2
  fi
done
[ "${#files[@]}" -gt 0 ] || die "no access log in $DIR, nothing counted"

# nofollow: never through a link, even one made just now. nonblock: a named pipe
# cannot hold the job up.
contents() {
  local f
  for f in "${files[@]}"; do
    dd if="$f" iflag=nofollow,nonblock bs=64k status=none || return 1
    echo
  done
}

# A line is  [time] "request" status bytes "referer" "browser" cc=XX  and nginx
# writes a quote inside any of those as \x22, so splitting at quotes is safe
# whatever a stranger sends. Only the country, once it has passed the test
# below, is ever copied out of a line.
count_program='
# Days since 1970-01-01, and back (the civil calendar algorithms of H. Hinnant).
function daynum(y, m, d,    era, yoe, doy) {
  if (m <= 2) y -= 1
  era = int(y / 400); yoe = y - era * 400
  doy = int((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5) + d - 1
  return era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468
}
function date_of(z,    era, doe, yoe, doy, mp, d, m) {
  z += 719468
  era = int(z / 146097); doe = z - era * 146097
  yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
  doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
  mp = int((5 * doy + 2) / 153)
  d = doy - int((153 * mp + 2) / 5) + 1
  m = mp < 10 ? mp + 3 : mp - 9
  return sprintf("%04d-%02d-%02d", yoe + era * 400 + (m <= 2), m, d)
}
# A plain path is one nginx passes on as it is: no dot, percent sign or empty
# part. The tests of it are kept simple, as a stranger chooses how long it is.
function signed_in(method, path, status) {
  return status ~ /^2/ && method ~ /^(GET|HEAD|POST|PUT|PATCH|DELETE)$/ &&
    index(path, "/api/") == 1 && length(path) > 5 &&
    path !~ /[^A-Za-z0-9_\/-]/ && path !~ /\/\// && path !~ /\/$/ &&
    path != "/api/auth" && index(path, "/api/auth/") != 1
}
# The routes of frontend/src/App.tsx.
function page_load(method, path, status,    n, part) {
  if (method != "GET" || (status != "200" && status != "304")) return 0
  if (path ~ /^\/(login|register|inventory|inventory\/add|statistics|settings)?$/) return 1
  n = split(path, part, "/")
  return part[1] == "" && part[2] == "inventory" && length(part[3]) == 36 && part[3] !~ /[^0-9a-f-]/ &&
    (n == 3 || (n == 4 && part[4] == "edit"))
}
BEGIN { FS = "\"" }
$0 == "" { next }
$1 !~ /^\[[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9][+-][0-9][0-9]:[0-9][0-9]\] $/ {
  undated++; next
}
{
  off = substr($1, 22, 2) * 3600 + substr($1, 25, 2) * 60
  if (substr($1, 21, 1) == "-") off = -off
  day = daynum(substr($1, 2, 4) + 0, substr($1, 7, 2) + 0, substr($1, 10, 2) + 0)
  t = day * 86400 + substr($1, 13, 2) * 3600 + substr($1, 16, 2) * 60 + substr($1, 19, 2) - off
  if (!dated || t < first_t) first_t = t
  if (!dated || day < first_day) first_day = day
  if (!dated || off < min_off) min_off = off
  if (!dated || off > max_off) max_off = off
  dated++

  country = "invalid"; column = "other"
  if (NF == 7 && $3 ~ /^ [0-9][0-9][0-9] [0-9]+ $/ && $7 ~ /^ cc=/) {
    shaped++
    code = substr($7, 5)
    if (code ~ /^([A-Z][A-Z]|T1|-)$/) country = code
    status = substr($3, 2, 3)
    if (split($2, req, " ") == 3 && req[3] ~ /^HTTP\//) {
      path = req[2]
      sub(/[?].*/, "", path)
      if (signed_in(req[1], path, status)) column = "signed_in"
      else if (page_load(req[1], path, status)) column = "page_loads"
    }
  }
  key = day SUBSEP country
  if (!(key in seen)) { seen[key] = 1; codes[day] = codes[day] " " country }
  n[key, column]++
}
END {
  # Lines, but none in the expected form: say so rather than record quiet days.
  if ((undated && !dated) || (dated && !shaped)) exit 3
  # With no line to give the offset, take the extremes, so that no day is called
  # over, or whole, too soon.
  if (!dated) { min_off = -43200; max_off = 50400 }
  today = int((now + min_off) / 86400)
  if (last != "") day = daynum(substr(last, 1, 4) + 0, substr(last, 6, 2) + 0, substr(last, 9, 2) + 0) + 1
  else day = dated ? first_day : today
  for (; day < today; day++) {
    start = day * 86400 - max_off
    if (!(dated && first_t < start) && start < now - keep * 86400) {
      if (lo == "") lo = date_of(day)
      hi = date_of(day)
      continue
    }
    if (!(day in codes)) { printf "%s\t-\t0\t0\t0\n", date_of(day); continue }
    count = split(codes[day], list, " ")
    for (i = 1; i <= count; i++) {
      key = day SUBSEP list[i]
      printf "%s\t%s\t%d\t%d\t%d\n", date_of(day), list[i], n[key, "signed_in"], n[key, "page_loads"], n[key, "other"]
    }
  }
  # "!" sorts before every date.
  if (lo != "") print "!" lo (hi != lo ? " to " hi : "")
}'

status=0
result=$(contents | awk -v now="$now" -v keep="$KEEP" -v last="$last" "$count_program" | sort) || status=$?
case "$status" in
  0) ;;
  3) die "no line in $DIR is in the web log's format, nothing counted" ;;
  *) die "the logs could not be read and counted, nothing written" ;;
esac
after=$(listing) || die "$changed"
[ "$after" = "$before" ] || die "$changed"

gap=""
if [[ $result == '!'* ]]; then
  gap=${result%%$'\n'*}
  gap=${gap#!}
  if [[ $result == *$'\n'* ]]; then result=${result#*$'\n'}; else result=""; fi
fi

if [ -n "$result" ]; then
  tmp=$(mktemp "$COUNTS.tmp.XXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  if [ -s "$COUNTS" ]; then
    cat -- "$COUNTS" > "$tmp"
    # A file edited by hand may lack its last newline.
    [ -z "$(tail -c 1 -- "$tmp")" ] || echo >> "$tmp"
  else
    printf '%s\n' "$HEADER" > "$tmp"
  fi
  printf '%s\n' "$result" >> "$tmp"
  sync -- "$tmp"
  mv -T -- "$tmp" "$COUNTS"
fi
[ -z "$gap" ] || echo "left out $gap: rotation may already have deleted some of those lines" >&2
