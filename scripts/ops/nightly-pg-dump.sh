#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# nightly-pg-dump.sh — compressed logical dump of the BottleVault database
#
# Usage:
#   nightly-pg-dump.sh <dump-dir> [keep-days]      keep-days defaults to 14
#
# For a daily cron job, run as root. Prints nothing on success, so the cron
# email only arrives when something failed. Dumps are pg_dump custom format
# (compressed; read with pg_restore), readable by their owner only. They hold
# the database, not the photos, and complement the ZFS snapshots (DEPLOY.md §4):
# a dump is portable and survives a pool rollback.
#
# After a successful dump, this script's own dumps older than keep-days are
# deleted. Files with other names are left alone.
#
# Env: DB_CONTAINER (default bottlevault-db), DB_USER, DB_NAME (default bottlevault).
set -euo pipefail

DIR="${1:-}"
KEEP="${2:-14}"
DB_CONTAINER="${DB_CONTAINER:-bottlevault-db}"
DB_USER="${DB_USER:-bottlevault}"
DB_NAME="${DB_NAME:-bottlevault}"

if [ -z "$DIR" ] || [ ! -d "$DIR" ]; then echo "usage: $0 <dump-dir> [keep-days]" >&2; exit 2; fi
case "$KEEP" in ''|*[!0-9]*|0) echo "keep-days must be a positive whole number" >&2; exit 2 ;; esac

umask 077
STAMP=$(date +%Y%m%d-%H%M)
TMP="$DIR/.bottlevault-$STAMP.dump.partial"
OUT="$DIR/bottlevault-$STAMP.dump"
trap 'rm -f "$TMP"' EXIT

docker exec "$DB_CONTAINER" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc > "$TMP"
if [ ! -s "$TMP" ]; then echo "pg_dump produced an empty file" >&2; exit 1; fi
# Reads the dump's table of contents: catches a file that is not a dump. It is
# not a restore test.
if ! docker exec -i "$DB_CONTAINER" pg_restore --list < "$TMP" > /dev/null; then
  echo "the new dump does not read back with pg_restore --list" >&2
  exit 1
fi
mv "$TMP" "$OUT"
# The patterns match the names written above and nothing else. A .partial file
# is left behind only when a run was killed (power loss), before the trap ran.
find "$DIR" -maxdepth 1 -type f \( -name 'bottlevault-????????-????.dump' \
  -o -name '.bottlevault-????????-????.dump.partial' \) -mtime +"$KEEP" -delete
