#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# offsite-backup.sh — one encrypted copy of the database and the photos, off site
#
# Usage:
#   offsite-backup.sh <settings-file> [--verbose]
#   offsite-backup.sh <settings-file> --check
#
# For a daily cron job, run as root. Prints nothing on success, so the cron email
# only arrives when something is wrong. --verbose says what it does. --check
# sends one tiny object instead of a backup, proves that the storage key cannot
# list or read it, and says whether the key can put a delete marker over it.
#
# Needs offsite-lib.sh and the age binary (AGE_BIN) beside it, and Docker.
#
# Settings, one NAME=value per line, no quotes. The file must belong to root with
# mode 0600; it is read, never executed:
#   S3_ENDPOINT, S3_REGION, S3_BUCKET        any storage that speaks S3
#   S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY   a key that can add objects, nothing else
#   AGE_RECIPIENT      the public key (age1...). The private key must never be here
#   UPLOADS_DIR        the host folder mounted at /data/uploads in the API container
#   SPOOL_DIR          a root-only folder (mode 0700) that no container mounts. Only
#                      encrypted files are written there: one photo volume and the dump
# and optionally
#   VOLUME_MB          largest photo volume, 1 to 4096 (default 1024)
#   DB_CONTAINER, DB_USER, DB_NAME           (default bottlevault-db, bottlevault, bottlevault)
#   API_CONTAINER      (default bottlevault-api) its image is noted for the restore
#   AGE_BIN            (default: "age" beside this script)
#
# Each run makes one self-contained set, a folder named by time and a random
# suffix: photos-0001.age and so on, db.age, and last manifest.age. A set without
# a manifest is incomplete. Every photo the dump names is in the set, although
# photos come and go meanwhile: the photos are packed first, then the dump is
# taken, then the photos that are new in it are packed.
#
# Exit status: 0 done; 1 there is no complete new set; 2 wrong usage or settings;
# 3 the set is complete, but photos the database names were missing or damaged on
# this server already.
set -uo pipefail
umask 077

ME=offsite-backup
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
# shellcheck source=scripts/ops/offsite-lib.sh
. "$HERE/offsite-lib.sh" || { echo "$ME: offsite-lib.sh must be beside this script" >&2; exit 2; }

SETTINGS="${1:-}" MODE="${2:-}"
case "$SETTINGS" in ''|-*) refuse "usage: $0 <settings-file> [--verbose | --check]" ;; esac
case "$MODE" in ''|--verbose|--check) ;; *) refuse "usage: $0 <settings-file> [--verbose | --check]" ;; esac
[ $# -le 2 ] || refuse "usage: $0 <settings-file> [--verbose | --check]"
say() { [ -z "$MODE" ] || echo "$*"; }

[ "$(id -u)" = 0 ] || refuse "run this as root"
VOLUME_MB=1024 DB_CONTAINER=bottlevault-db DB_USER=bottlevault DB_NAME=bottlevault API_CONTAINER=bottlevault-api
AGE_BIN="$HERE/age" AGE_RECIPIENT='' UPLOADS_DIR='' SPOOL_DIR=''
load_settings "$SETTINGS" \
  "S3_ENDPOINT S3_REGION S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY AGE_RECIPIENT UPLOADS_DIR SPOOL_DIR VOLUME_MB DB_CONTAINER DB_USER DB_NAME API_CONTAINER AGE_BIN" \
  "S3_ENDPOINT S3_REGION S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY AGE_RECIPIENT UPLOADS_DIR SPOOL_DIR"
[[ "$AGE_RECIPIENT" =~ ^age1[a-z0-9]+$ ]] || refuse "AGE_RECIPIENT must be a public key that starts with age1"
[[ "$VOLUME_MB" =~ ^[1-9][0-9]{0,3}$ ]] && [ "$VOLUME_MB" -le 4096 ] || refuse "VOLUME_MB must be a whole number from 1 to 4096"
for name in DB_CONTAINER DB_USER DB_NAME API_CONTAINER; do
  [[ "${!name}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || refuse "$name is not a valid name"
done
for name in UPLOADS_DIR SPOOL_DIR; do
  # These characters are also safe in a docker volume option.
  [[ "${!name}" =~ ^/[A-Za-z0-9._/@-]+$ ]] || refuse "$name must be a full path of letters, digits and . _ - @ /"
  [ -d "${!name}" ] || refuse "$name: there is no folder '${!name}'"
  printf -v "$name" '%s' "${!name%/}"
done
info=$(stat -c '%u %a' "$SPOOL_DIR") || refuse "cannot inspect SPOOL_DIR"
if [ "${info% *}" != 0 ] || [ $((0${info#* } & 077)) -ne 0 ]; then
  refuse "SPOOL_DIR must belong to root with mode 0700: chown root: '$SPOOL_DIR' && chmod 700 '$SPOOL_DIR'"
fi
[ -x "$AGE_BIN" ] || refuse "the age binary '$AGE_BIN' is missing or cannot be run"
age_is_pinned "$AGE_BIN" || refuse "'$AGE_BIN' is not the pinned age $AGE_VERSION (its SHA-256 differs); not running it"

exec 9>>"$SPOOL_DIR/lock" || fail "cannot write in SPOOL_DIR"
if ! flock -n 9; then
  fail "another run is still going (started $(tail -n 1 "$SPOOL_DIR/lock" 2>/dev/null)); this one did nothing"
fi
date '+%Y-%m-%d %H:%M:%S' > "$SPOOL_DIR/lock"

# Error output of the tools: in memory, because it can name a photo's path.
ERRORS=$(mktemp "/dev/shm/bv-offsite.$$.XXXXXXXX") || fail "cannot create a file in /dev/shm"
# The encrypted files have fixed names, so a run that was killed leaves files that
# the next one overwrites. Nothing else is ever deleted.
cleanup() { rm -f -- "${ERRORS:?}" "${SPOOL_DIR:?}/start.age" "${SPOOL_DIR:?}/photos.age" "${SPOOL_DIR:?}/db.age" "${SPOOL_DIR:?}/manifest.age"; }
trap cleanup EXIT
trap 'echo "$ME: stopped by a signal; there is no complete new set" >&2; exit 1' HUP INT TERM

need docker tar awk sed find flock sha256sum stat df od

encrypt() { "$AGE_BIN" --encrypt --recipients-file <(printf '%s\n' "$AGE_RECIPIENT"); }
db_exec() { docker exec "$@"; }

SET="$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
[[ "$SET" =~ $SET_RE ]] || fail "cannot make a name for the set"

# upload FILE NAME — from the spool folder into this run's set. rclone sends an MD5
# along, which the storage checks before it accepts the object. It asks for
# nothing in return: the key cannot read.
upload() {
  : > "$ERRORS"
  s3 -v "$SPOOL_DIR/$1:/in/$1:ro" -- copyto --s3-no-head --no-check-dest --s3-upload-cutoff 5G \
    --retries 3 --retries-sleep "${OFFSITE_TEST_RETRY_SLEEP:-20s}" --low-level-retries 3 "/in/$1" "r:$S3_BUCKET/$SET/$2" 2>"$ERRORS" >/dev/null \
    || fail "uploading $2 failed, there is no complete new set; $(storage_problem "$ERRORS")"
}

OBJECTS=''
# add FILE NAME — uploads it and notes it for the manifest.
add() {
  local sum bytes
  sum=$(sha256sum < "$SPOOL_DIR/$1") && bytes=$(stat -c %s "$SPOOL_DIR/$1") || fail "cannot read back $1 in SPOOL_DIR"
  say "uploading $2 ($((bytes / 1024)) KB)"
  upload "$1" "$2"
  OBJECTS+="object $2 ${sum%% *} $bytes"$'\n'
}

# First something tiny: a wrong key or a missing network shows at once and with a
# clear error, not after a gigabyte.
echo "BottleVault off-site set $SET" | encrypt > "$SPOOL_DIR/start.age" 2>"$ERRORS" \
  || fail "cannot encrypt into SPOOL_DIR: $(explain "$ERRORS")"
say "uploading a first tiny object to set $SET"
upload start.age start.age

live_photos() {
  db_exec "$DB_CONTAINER" psql -X -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA \
    -c "select image_path from bottles where image_path is not null" 2>"$ERRORS"
}

if [ "$MODE" = --check ]; then
  photos=$(live_photos) || fail "cannot read the database: $(explain "$ERRORS")"
  say "database: reachable, $(count "$photos") photos named"
  # Only a refusal counts. A timeout says nothing about the key's rights.
  if s3 -- lsf --retries 1 "r:$S3_BUCKET" >/dev/null 2>"$ERRORS"; then
    fail "the storage works, but this key can also list what is stored. Use a key that can only add"
  fi
  grep -qE 'StatusCode: (401|403)|AccessDenied' "$ERRORS" \
    || fail "could not tell whether this key can list: $(explain "$ERRORS")"
  # Without --no-traverse, rclone would list the folder first, and be refused for that.
  if s3 -- cat --no-traverse --retries 1 "r:$S3_BUCKET/$SET/start.age" >/dev/null 2>"$ERRORS"; then
    fail "the storage works, but this key can also read what it stored. Use a key that can only add"
  fi
  grep -qE 'StatusCode: (401|403)|AccessDenied' "$ERRORS" \
    || fail "could not tell whether this key can read: $(explain "$ERRORS")"
  # Deletes the object this run has just made, if the key allows it. That is not
  # always wrong: at Backblaze B2 every key that can write may also delete by name,
  # which only hides the object. Whether it was hidden or destroyed depends on the
  # bucket, and this key cannot look. The restore side can.
  s3 -i -- delete --files-from-raw - --no-traverse --s3-no-head-object --retries 1 --low-level-retries 1 \
    "r:$S3_BUCKET" <<<"$SET/start.age" >/dev/null 2>"$ERRORS"
  if [ $? = 0 ]; then
    say "storage: an upload worked; listing and reading were refused, as they should be"
    say "LOOK: a delete by name was accepted. At Backblaze B2 that is normal, and harmless while the bucket keeps versions."
    say "  1. Prove that it does: on your own computer, 'offsite-restore.sh <settings-file> list' must show $SET as REMOVED OR EXPIRED."
    say "  2. Make sure at the provider that this key cannot delete versions (no deleteFiles, no s3:DeleteObjectVersion)."
    exit 0
  fi
  grep -qE 'DeleteObject.*(StatusCode: (401|403)|AccessDenied)' "$ERRORS" \
    || fail "could not tell whether this key can delete: $(explain "$ERRORS")"
  say "storage: an upload worked; listing, reading and deleting were refused, as they should be"
  exit 0
fi

PACKED='' VOLUME=0
# pack_photos "path<TAB>..." lines — packs, encrypts and uploads those that are on
# disk, and adds them to PACKED as "path<TAB>size". One that disappears meanwhile
# is left out; any other problem ends the run.
pack_photos() {
  local wanted="$1" inventory plan last v names index status changed
  [ -n "$wanted" ] || return 0
  : > "$ERRORS"
  # find follows no links, so nothing outside the folder can be picked up.
  inventory=$(find "$UPLOADS_DIR" -ignore_readdir_race -type f -printf '%P\t%s\n' 2>"$ERRORS") \
    || fail "cannot read the photos in UPLOADS_DIR: $(explain "$ERRORS")"
  plan=$({ lines "$inventory" | sed 's/^/I\t/'; lines "$wanted" | sed 's/^/W\t/'; } \
    | awk -F'\t' -v OFS='\t' -v max=$((VOLUME_MB * 1048576)) -v ok="$PHOTO_RE" '
        $1 == "I" { size[$2] = $3; next }
        ($2 in size) && !($2 in done) && $2 ~ ok {
          need = size[$2] + 1536; done[$2] = 1
          if (used > 0 && used + need > max) { volume++; used = 0 }
          used += need; print volume + 0, $2, size[$2]
        }') || fail "cannot plan the photo volumes"
  [ -n "$plan" ] || return 0
  last=$(lines "$plan" | tail -n 1 | cut -f1)
  for ((v = 0; v <= last; v++)); do
    names=$(lines "$plan" | awk -F'\t' -v v="$v" '$1 == v { print $2 }')
    : > "$ERRORS"
    # tar lists what it really packed on file descriptor 3.
    index=$({ lines "$names" | tar --create --file=- --directory="$UPLOADS_DIR" --no-recursion --format=gnu \
        --numeric-owner --verbose --index-file=/dev/fd/3 --verbatim-files-from --files-from=- 2>>"$ERRORS" \
        | encrypt > "$SPOOL_DIR/photos.age" 2>>"$ERRORS"
      echo "status ${PIPESTATUS[1]} ${PIPESTATUS[2]}" >&3; } 3>&1)
    status=$(lines "$index" | tail -n 1)
    index=$(lines "$index" | sed '$d')
    [ "${status##* }" = 0 ] || fail "cannot write the encrypted photos to SPOOL_DIR, there is no complete new set: $(explain "$ERRORS")"
    if [ "$status" != "status 0 0" ]; then
      # Deleting a photo while it is packed is normal. Nothing else is.
      if [ ! -s "$ERRORS" ] || grep -vE '^tar: .*: (Cannot (stat|open): No such file or directory|File removed before we read it|file changed as we read it)$|^tar: Exiting with failure status due to previous errors$' "$ERRORS" | grep -q .; then
        fail "cannot read every photo, there is no complete new set: $(explain "$ERRORS")"
      fi
    fi
    # One that changed under tar is not counted. If the dump names it, it is packed again.
    changed=$(sed -n 's/^tar: \(.*\): file changed as we read it$/\1/p' "$ERRORS")
    index=$({ lines "$plan" | sed 's/^/S\t/'; lines "$changed" | sed 's/^/C\t/'; lines "$index" | sed 's/^/N\t/'; } \
      | awk -F'\t' -v OFS='\t' '$1 == "S" { size[$3] = $4 } $1 == "C" { bad[$2] = 1 } $1 == "N" && !($2 in bad) { print $2, size[$2] }')
    [ -n "$index" ] || continue
    VOLUME=$((VOLUME + 1))
    [ "$VOLUME" -le 9999 ] || fail "more than 9999 photo volumes; raise VOLUME_MB"
    PACKED+="$index"$'\n'
    add photos.age "photos-$(printf %04d "$VOLUME").age"
  done
}

# not_packed "path<TAB>bytes" lines — those not in PACKED.
not_packed() {
  { lines "${PACKED%$'\n'}" | sed 's/^/K\t/'; lines "$1" | sed 's/^/W\t/'; } \
    | awk -F'\t' -v OFS='\t' '$1 == "K" { have[$2] = 1; next } !($2 in have) { print $2, $3 }'
}

DUMP=''
# Streams the dump into the spool folder, encrypted, and reads the same bytes back
# to the end with pg_restore: a dump that was cut short does not get through.
take_dump() {
  local writer
  : > "$ERRORS"
  exec 5> >(encrypt > "$SPOOL_DIR/db.age" 2>>"$ERRORS")
  writer=$!
  DUMP=$(db_exec "$DB_CONTAINER" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc 2>>"$ERRORS" | tee /dev/fd/5 \
    | db_exec -i "$DB_CONTAINER" pg_restore -f - 2>>"$ERRORS" | awk "$DUMP_READER")
  local status=$?
  exec 5>&-
  wait "$writer" || fail "cannot write the encrypted dump to SPOOL_DIR, there is no complete new set: $(explain "$ERRORS")"
  if [ "$status" != 0 ] || [ "$(lines "$DUMP" | grep -c '^E$')" != 1 ]; then
    fail "the database dump failed or is cut short, there is no complete new set: $(explain "$ERRORS")"
  fi
  # An empty database is a wrong or a lost one. Copies of it would push out the good ones.
  [ "$(lines "$DUMP" | awk -F'\t' '$1 == "T" && $2 == "users" { print $3 }')" -gt 0 ] 2>/dev/null \
    || fail "the database '$DB_NAME' holds no users: is it the right one? There is no complete new set"
}

photos=$(live_photos) || fail "cannot read the database, there is no complete new set: $(explain "$ERRORS")"

# Room for one volume and the dump, which is compressed and so smaller than the database.
db_kb=$(db_exec "$DB_CONTAINER" psql -X -U "$DB_USER" -d "$DB_NAME" -qtA -c "select pg_database_size(current_database()) / 1024" 2>"$ERRORS") \
  || fail "cannot read the database, there is no complete new set: $(explain "$ERRORS")"
# Bash runs commands that it finds in a "number", and this one comes out of a container.
[[ "$db_kb" =~ ^[0-9]{1,15}$ ]] || fail "the database gave no size, there is no complete new set"
photos_kb=$(du -sk "$UPLOADS_DIR" 2>/dev/null | cut -f1)
[ "${photos_kb:-0}" -lt $((VOLUME_MB * 1024)) ] || photos_kb=$((VOLUME_MB * 1024))
free_kb=$(df -Pk "$SPOOL_DIR" | awk 'NR == 2 { print $4 }')
if [ "$free_kb" -lt $((db_kb + photos_kb + 1024)) ]; then
  fail "the disk of SPOOL_DIR is too full: $((free_kb / 1024)) MB free, about $(((db_kb + photos_kb + 1024) / 1024 + 1)) MB needed. There is no complete new set"
fi

say "packing $(count "$photos") photos"
pack_photos "$photos"
MISSING=''
for attempt in 1 2 3 4 5; do
  say "dumping the database"
  take_dump
  dumped=$(lines "$DUMP" | field P)
  pack_photos "$(not_packed "$dumped")"
  MISSING=$(not_packed "$dumped" | cut -f1)
  [ -n "$MISSING" ] || break
  # Deleted since the dump, or really gone? The app removes a file a moment before
  # its row stops naming it, so wait that moment.
  sleep 2
  photos=$(live_photos) || fail "cannot read the database, there is no complete new set: $(explain "$ERRORS")"
  deleted=$({ lines "$photos" | sed 's/^/L\t/'; lines "$MISSING" | sed 's/^/M\t/'; } \
    | awk -F'\t' '$1 == "L" { live[$2] = 1; next } !($2 in live)')
  [ -n "$deleted" ] || break
  say "photos were deleted meanwhile, so the dump is taken again"
  [ "$attempt" -lt 5 ] || fail "photos kept being deleted during the backup; there is no complete new set. Run it again"
done
add db.age db.age

# A photo whose size is not the one the app recorded was damaged on this server.
DAMAGED=$({ lines "${PACKED%$'\n'}" | sed 's/^/K\t/'; lines "$dumped" | sed 's/^/W\t/'; } \
  | awk -F'\t' '$1 == "K" { size[$2] = $3; next } ($2 in size) && $3 > 0 && size[$2] != $3 { print $2 }')

# The image that runs now, so that a rebuild can start with the same one.
api=$(docker inspect --format '{{.Config.Image}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$API_CONTAINER" 2>/dev/null) || api=unknown
api="${api% }"
{
  echo "format 1"
  echo "set $SET"
  echo "api $api"
  echo "schema $(lines "$DUMP" | field S)"
  echo "postgres $(lines "$DUMP" | field V)"
  echo "photos $(count "$dumped")"
  printf '%s' "$OBJECTS"
  lines "$DUMP" | awk -F'\t' '$1 == "T" { print "table", $2, $3 }'
  lines "$MISSING" | sed 's/^/missing /'
  lines "$DAMAGED" | sed 's/^/damaged /'
  echo "end"
} | encrypt > "$SPOOL_DIR/manifest.age" 2>"$ERRORS" || fail "cannot write the manifest, there is no complete new set: $(explain "$ERRORS")"
say "uploading manifest.age"
upload manifest.age manifest.age
echo "$SET" > "$SPOOL_DIR/last-complete-set"
say "complete: set $SET, $(count "$dumped") photos, $(lines "$DUMP" | grep -c '^T') tables"

if [ -n "$MISSING$DAMAGED" ]; then
  # File names only: the folder is the owner's user id.
  echo "$ME: the off-site set $SET is complete, but on this server $(count "$MISSING") photo(s) that the database names are missing and $(count "$DAMAGED") have the wrong size:" \
    "$(lines "$MISSING"$'\n'"$DAMAGED" | grep . | sed 's#.*/##' | head -n 5 | tr '\n' ' ')(at most 5 shown). Older sets may still have them." >&2
  exit 3
fi
exit 0
