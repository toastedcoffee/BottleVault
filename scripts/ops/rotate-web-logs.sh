#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# rotate-web-logs.sh — daily rotation and retention of the web container's logs
#
# Usage:
#   rotate-web-logs.sh <log-dir> [keep-days]      keep-days defaults to 30
#
# <log-dir> is the host folder mounted at /var/log/nginx (WEB_LOG_PATH). For a
# daily cron job, run as root. Prints nothing on success, so the cron email only
# arrives when something failed.
#
# Renames access.log and error.log to access-YYYYMMDD-HHMMSS.log and
# error-YYYYMMDD-HHMMSS.log, then tells nginx to reopen its logs, so no line is
# lost. nginx creates the new files itself, so they belong to the user it runs
# as. A stopped web container needs no signal: it creates them when it starts.
#
# This script's own files are deleted once their last line is keep-days old, so
# with a daily run no line is kept much longer than keep-days + 1. Files with
# other names are left alone.
#
# Env: WEB_CONTAINER (default bottlevault-web).
set -euo pipefail

DIR="${1:-}"
KEEP="${2:-30}"
WEB_CONTAINER="${WEB_CONTAINER:-bottlevault-web}"

if [ -z "$DIR" ] || [ ! -d "$DIR" ]; then echo "usage: $0 <log-dir> [keep-days]" >&2; exit 2; fi
case "$KEEP" in ''|*[!0-9]*) echo "keep-days must be a positive whole number" >&2; exit 2 ;; esac
KEEP=$((10#$KEEP))
if [ "$KEEP" -lt 1 ]; then echo "keep-days must be a positive whole number" >&2; exit 2; fi
DIR="${DIR%/}"

# The patterns match the names written below and nothing else. Run on the way out,
# whatever happens, so that old lines go even when rotating is not possible.
prune() {
  local day='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]' time='[0-9][0-9][0-9][0-9][0-9][0-9]'
  find "$DIR" -maxdepth 1 -type f \( -name "access-$day-$time.log" -o -name "error-$day-$time.log" \) \
    -mtime +"$((KEEP - 1))" -delete
}
trap prune EXIT

# Standard output only: a warning from the docker CLI must not become part of the
# state. Errors reach the cron email by themselves.
container_state() { docker inspect -f '{{.State.Status}}' "$WEB_CONTAINER"; }

# Asked first: without an answer it is unknown whether nginx must be told to
# reopen, and a renamed file it keeps writing to would never age out.
if ! state=$(container_state); then
  echo "cannot inspect the web container '$WEB_CONTAINER', logs not rotated" >&2
  exit 1
fi

status=0
stamp=$(date +%Y%m%d-%H%M%S)
for name in access error; do
  # An empty file has nothing to set aside.
  [ -s "$DIR/$name.log" ] || continue
  if [ -e "$DIR/$name-$stamp.log" ]; then
    echo "$DIR/$name-$stamp.log already exists, $name.log not rotated" >&2
    status=1
    continue
  fi
  # -T: the web container can write to this folder, so never follow a link to a
  # directory that appears under the new name.
  mv -T "$DIR/$name.log" "$DIR/$name-$stamp.log"
done

# Signalled even when nothing was renamed: it puts right an earlier run that
# renamed a file nginx then went on writing to.
if [ "$state" = running ]; then
  if ! err=$(docker kill --signal=USR1 "$WEB_CONTAINER" 2>&1 >/dev/null); then
    # It may have stopped since it was inspected, which is fine.
    if [ "$(container_state)" = running ]; then
      echo "could not tell $WEB_CONTAINER to reopen its logs: $err" >&2
      exit 1
    fi
    exit "$status"
  fi
  for _ in $(seq 20); do
    if [ -e "$DIR/access.log" ] && [ -e "$DIR/error.log" ]; then exit "$status"; fi
    sleep 0.5
  done
  echo "nginx in $WEB_CONTAINER did not create new log files in $DIR:" \
    "is that the folder mounted at /var/log/nginx, and can the container write there?" >&2
  exit 1
fi
exit "$status"
