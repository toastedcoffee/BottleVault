#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# offsite-restore.sh — list, check and fetch the sets offsite-backup.sh made
#
# Usage:
#   offsite-restore.sh <settings-file> list
#   offsite-restore.sh <settings-file> check [--max-age HOURS] [--key FILE | --no-key]
#   offsite-restore.sh <settings-file> fetch <set | latest> <empty-dir> [--key FILE]
#   Each takes --as-of 'YYYY-MM-DD HH:MM' (UTC): the storage as it was then.
#
# For another Linux machine, because the server may be gone. It needs only bash,
# the usual GNU tools and Docker, and offsite-lib.sh beside it. It fetches age
# itself when it is not beside this script. It touches no database and no
# existing folder: "fetch" fills an empty directory with bottlevault.dump,
# uploads/ and summary.txt. Loading those into a stack is up to you (DEPLOY.md).
#
#   list    every set, and whether it is complete
#   check   fails when the newest complete set is older than --max-age (default 36)
#           hours or lacks an object. With the private key it also opens the
#           manifest, which proves that this key can read the set. --no-key skips that
#   fetch   downloads one set, checks every byte of it, and unpacks it
#
# THE PRIVATE KEY MUST NOT BE ON THE SERVER. Without --key the script asks for it
# and keeps it in memory only. Key files belong on your own computer.
#
# Settings, one NAME=value per line, no quotes. The file must belong to you with
# mode 0600; it is read, never executed:
#   S3_ENDPOINT, S3_REGION, S3_BUCKET        as in the server's settings
#   S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY   a key that can list and read, nothing else
#   AGE_BIN                                  optional: where the age binary is
#
# --as-of is for the time after a break-in: whoever had the server's key can add
# newer versions over old names, but the storage keeps the originals. "list" marks
# such sets. It needs a bucket with versions (object lock switches them on).
#
# Env: DB_CONTAINER (default bottlevault-db): where a container of that name exists,
# --key is refused, because that machine may be the server. POSTGRES_IMAGE.
#
# Exit status: 0 fine; 1 failed or not fresh; 2 wrong usage or settings.
set -uo pipefail
umask 077

ME=offsite-restore
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
# shellcheck source=scripts/ops/offsite-lib.sh
. "$HERE/offsite-lib.sh" || { echo "$ME: offsite-lib.sh must be beside this script" >&2; exit 2; }

# Reads a dump back. Newer than or equal to the server's Postgres; override with
# POSTGRES_IMAGE when the database has moved to a newer major version.
POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres:16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93}"

usage() { refuse "usage: $0 <settings-file> list | check [--max-age HOURS] [--key FILE | --no-key] | fetch <set | latest> <empty-dir> [--key FILE]   (each: --as-of 'YYYY-MM-DD HH:MM')"; }
SETTINGS="${1:-}" COMMAND="${2:-}"
case "$SETTINGS" in ''|-*) usage ;; esac
shift 2 2>/dev/null || usage
SET='' TARGET='' KEY_FILE='' NO_KEY='' AS_OF='' MAX_AGE=36
case "$COMMAND" in
  list|check) ;;
  fetch) SET="${1:-}" TARGET="${2:-}"; [ -n "$SET" ] && [ -n "$TARGET" ] || usage; shift 2 ;;
  *) usage ;;
esac
while [ $# -gt 0 ]; do
  case "$1" in
    --key) KEY_FILE="${2:-}"; [ -n "$KEY_FILE" ] || usage; shift 2 ;;
    --no-key) [ "$COMMAND" = check ] || usage; NO_KEY=1; shift ;;
    --max-age) [[ "${2:-}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$COMMAND" = check ] || usage; MAX_AGE="$2"; shift 2 ;;
    --as-of) AS_OF=$(date -u -d "${2:-x}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || refuse "--as-of needs a time such as '2026-12-31 04:00' (UTC)"; shift 2 ;;
    *) usage ;;
  esac
done

AGE_BIN=''
load_settings "$SETTINGS" "S3_ENDPOINT S3_REGION S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY AGE_BIN" \
  "S3_ENDPOINT S3_REGION S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY"
need docker tar awk sed sha256sum stat date comm
if [ -n "$KEY_FILE" ] && docker container inspect "${DB_CONTAINER:-bottlevault-db}" >/dev/null 2>&1; then
  refuse "this machine runs a BottleVault database, so it may be the server, where the private key must never be on disk. Leave out --key and type the key when asked"
fi

ERRORS=$(mktemp) || fail "cannot create a temporary file"
PART='' TOOLS=''
# Removes only what this run made.
cleanup() {
  rm -f -- "$ERRORS"
  [ -z "$PART" ] || rm -rf -- "${PART:?}"
  [ -z "$TOOLS" ] || rm -rf -- "${TOOLS:?}"
}
trap cleanup EXIT
trap 'echo "$ME: stopped by a signal" >&2; exit 1' HUP INT TERM

VERSION_AT=()
[ -z "$AS_OF" ] || VERSION_AT=(--s3-version-at "$AS_OF")

# "<set>/<object><TAB><bytes>" for everything in the bucket.
OBJECTS=$(s3 -- lsf -R --files-only --format ps --separator $'\t' "${VERSION_AT[@]}" "r:$S3_BUCKET" 2>"$ERRORS") \
  || fail "cannot list the storage: $(storage_problem "$ERRORS")"
SETS=$(lines "$OBJECTS" | cut -d/ -f1 | sort -u | grep -E "$SET_RE" || true)
COMPLETE=$(lines "$OBJECTS" | cut -f1 | sed -n 's#/manifest\.age$##p' | sort -u | grep -E "$SET_RE" || true)

# Names that were written more than once: "name-v<time>.age" beside "name.age". A
# storage without versions cannot say, and then there is nothing to say.
rewritten() {
  s3 -- lsf -R --files-only --s3-versions "r:$S3_BUCKET" 2>/dev/null \
    | sed -nE 's#^([^/]+)/.*-v[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}-[0-9]{3}(\.age)?$#\1#p' | sort -u
}

if [ "$COMMAND" = list ]; then
  marked=''
  [ -n "$AS_OF" ] || marked=$(rewritten | grep -E "$SET_RE" || true)
  [ -n "$SETS$marked" ] || { echo "There are no sets in the storage."; exit 0; }
  { lines "$COMPLETE" | sed 's/^/C\t/'; lines "$marked" | sed 's/^/R\t/'; lines "$SETS" | sed 's/^/S\t/'; lines "$OBJECTS" | tr '/' '\t' | sed 's/^/O\t/'; } \
    | awk -F'\t' '
        $1 == "C" { complete[$2] = 1 } $1 == "R" { again[$2] = 1 } $1 == "S" { sets[++n] = $2 }
        $1 == "O" { objects[$2]++; bytes[$2] += $4 }
        END { for (i = 1; i <= n; i++) { s = sets[i]
          printf "%s  %-10s  %3d objects  %9.1f MB%s\n", s, (complete[s] ? "complete" : "INCOMPLETE"), objects[s], bytes[s] / 1048576,
            (again[s] ? "  WRITTEN MORE THAN ONCE" : ""); shown[s] = 1 }
          for (s in again) if (!shown[s]) printf "%s  REMOVED OR EXPIRED\n", s }'
  if [ -n "$marked" ]; then
    echo "Objects of the marked sets were written again or removed later. After a break-in, use --as-of with a time before it."
  fi
  exit 0
fi

# made_at SET — the time in its name, in seconds.
made_at() { date -u -d "${1:0:4}-${1:4:2}-${1:6:2} ${1:9:2}:${1:11:2}:${1:13:2}" +%s 2>/dev/null; }
if [ "${SET:-latest}" = latest ]; then
  SET=$(lines "$COMPLETE" | tail -n 1)
  [ -z "$SET" ] || { made=$(made_at "$SET") && [ "$made" -le $(($(date +%s) + 3600)) ]; } \
    || fail "the newest set, $SET, is dated in the future: a wrong clock, or somebody made it up. See 'list', and name the set to fetch"
fi
[ -n "$SET" ] || fail "there is no complete set in the storage"
[[ "$SET" =~ $SET_RE ]] || refuse "'$SET' is not the name of a set; see 'list'"
lines "$COMPLETE" | grep -cx -- "$SET" >/dev/null || fail "there is no complete set '$SET'; see 'list'"

if [ "$COMMAND" = check ]; then
  hours=$((($(date +%s) - made) / 3600))
  if [ "$hours" -ge "$MAX_AGE" ]; then
    fail "the newest complete set, $SET, is $hours hours old. No newer copy has arrived: look at the server's cron job"
  fi
fi

KEY=''
if [ -z "$NO_KEY" ]; then
  if [ -n "$KEY_FILE" ]; then
    KEY=$(grep -v '^#' -- "$KEY_FILE") || fail "cannot read a key in '$KEY_FILE'"
  else
    { true < /dev/tty; } 2>/dev/null || refuse "there is no terminal to ask for the private key; use --key FILE$([ "$COMMAND" != check ] || echo ' or --no-key')"
    echo "The private key must not be stored on the server. It is asked for here and kept in memory only." > /dev/tty
    printf 'Private key (AGE-SECRET-KEY-..., not shown): ' > /dev/tty
    IFS= read -rs KEY < /dev/tty
    echo > /dev/tty
  fi
  KEY=$(lines "$KEY" | tr -d ' \t\r')
  case "$KEY" in AGE-SECRET-KEY-*) ;; *) refuse "that is not a private key: it starts with AGE-SECRET-KEY-" ;; esac

  [ -n "$AGE_BIN" ] || AGE_BIN="$HERE/age"
  if [ ! -e "$AGE_BIN" ]; then
    case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; *) arch=arm64 ;; esac
    TOOLS=$(mktemp -d) || fail "cannot create a temporary folder"
    s3 -- copyurl --stdout "https://github.com/FiloSottile/age/releases/download/$AGE_VERSION/age-$AGE_VERSION-linux-$arch.tar.gz" 2>"$ERRORS" \
      | tar -xzf - -C "$TOOLS" age/age 2>/dev/null || fail "cannot download age $AGE_VERSION: $(explain "$ERRORS")"
    AGE_BIN="$TOOLS/age/age"
  fi
  age_is_pinned "$AGE_BIN" || fail "'$AGE_BIN' is not the pinned age $AGE_VERSION (its SHA-256 differs); not running it"
fi
# The key goes through a pipe: no argument, no file.
decrypt() { "$AGE_BIN" --decrypt --identity <(printf '%s\n' "$KEY"); }
download() { s3 -- cat --retries 3 --low-level-retries 3 "${VERSION_AT[@]}" "r:$S3_BUCKET/$SET/$1" 2>"$ERRORS"; }

MANIFEST=''
if [ -z "$NO_KEY" ]; then
  # Through a file-free pipe; the outer status is the first failure of either side.
  MANIFEST=$(download manifest.age | decrypt 2>"$ERRORS.age")
  status=$?
  problem=$(cat "$ERRORS.age" 2>/dev/null); rm -f -- "$ERRORS.age"
  if [ "$status" != 0 ]; then
    [ ! -s "$ERRORS" ] || fail "cannot download the manifest of set $SET: $(storage_problem "$ERRORS")"
    case "$problem" in
      *'no identity matched'*|*'incorrect identity'*) fail "this private key does not open set $SET: it is the wrong key" ;;
      *) fail "the manifest of set $SET is damaged or was changed: $(printf '%s' "$problem" | head -n 1)" ;;
    esac
  fi
  [ "$(lines "$MANIFEST" | head -n 1)" = "format 1" ] && [ "$(lines "$MANIFEST" | tail -n 1)" = end ] \
    || fail "the manifest of set $SET is not one this script can read"
  [ "$(lines "$MANIFEST" | sed -n 's/^set //p')" = "$SET" ] \
    || fail "the manifest in set $SET belongs to another set: somebody has swapped it"
  LISTED=$(lines "$MANIFEST" | sed -n 's/^object //p') # name, SHA-256, bytes
  if [ "$(lines "$LISTED" | awk -v ok="$OBJECT_RE" 'NF != 3 || $1 !~ ok || $2 !~ /^[0-9a-f]+$/ || length($2) != 64 || $3 !~ /^[0-9]+$/ || seen[$1]++' | wc -l)" != 0 ] \
    || [ "$(lines "$LISTED" | grep -c '^db\.age ')" != 1 ]; then
    fail "the manifest of set $SET is not one this script can read"
  fi
  wrong=$({ lines "$OBJECTS" | sed -n "s#^$SET/#S\t#p"; lines "$LISTED" | awk '{ print "L\t" $1 "\t" $3 }'; } \
    | awk -F'\t' '$1 == "S" { size[$2] = $3; next } size[$2] != $3 { print $2 }')
  [ -z "$wrong" ] || fail "set $SET is damaged: missing or of the wrong size: $(echo $wrong)"
fi

if [ "$COMMAND" = check ]; then
  if [ -n "$NO_KEY" ]; then
    echo "OK: the newest complete set is $SET, $hours hours old. Not opened (--no-key)."
  else
    echo "OK: the newest complete set is $SET, $hours hours old. This private key opens it; it lists $(lines "$MANIFEST" | sed -n 's/^photos //p') photos and every object is there. Only 'fetch' checks every byte."
  fi
  exit 0
fi

# --- fetch ---
if [ -e "$TARGET" ]; then
  [ -d "$TARGET" ] && [ -z "$(ls -A -- "$TARGET")" ] || refuse "'$TARGET' exists and is not an empty directory"
else
  mkdir -p -- "$TARGET" || fail "cannot create '$TARGET'"
fi
TARGET=$(cd -- "$TARGET" && pwd) || fail "cannot enter '$TARGET'"
PART=$(mktemp -d "$TARGET/.unfinished.XXXXXXXX") || fail "cannot write in '$TARGET'"
mkdir "$PART/uploads" || fail "cannot write in '$TARGET'"

# get NAME — downloads an object to $PART/object and compares it with the manifest.
get() {
  local want bytes got
  read -r want bytes < <(lines "$LISTED" | awk -v n="$1" '$1 == n { print $2, $3 }')
  echo "fetching $1 ($((bytes / 1024)) KB)"
  download "$1" > "$PART/object" || fail "cannot download $1: $(explain "$ERRORS")"
  got=$(sha256sum < "$PART/object")
  if [ "${got%% *}" != "$want" ]; then
    fail "$1 of set $SET is not the object that was backed up: it was changed, cut short or swapped. Nothing was restored"
  fi
}

get db.age
decrypt < "$PART/object" > "$PART/bottlevault.dump" 2>"$ERRORS" || fail "cannot decrypt db.age, or the disk is full: $(explain "$ERRORS")"
DUMP=$(docker run --quiet --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 70:70 \
    --entrypoint pg_restore "$POSTGRES_IMAGE" -f - < "$PART/bottlevault.dump" 2>"$ERRORS" | awk "$DUMP_READER") \
  || fail "the dump does not read back: $(explain "$ERRORS"). If it was made by a newer Postgres ($(lines "$MANIFEST" | sed -n 's/^postgres //p')), set POSTGRES_IMAGE"
[ "$(lines "$DUMP" | grep -c '^E$')" = 1 ] || fail "the dump is cut short"
[ "$(lines "$DUMP" | awk -F'\t' '$1 == "T" { print $2, $3 }' | sort)" = "$(lines "$MANIFEST" | sed -n 's/^table //p' | sort)" ] \
  || fail "the dump does not hold the rows its manifest lists"
NAMED=$(lines "$DUMP" | field P)

for name in $(lines "$LISTED" | cut -d' ' -f1 | grep '^photos-'); do
  get "$name"
  listing=$(decrypt < "$PART/object" 2>"$ERRORS" | tar --list --verbose --numeric-owner --quoting-style=escape --file=- 2>>"$ERRORS") \
    || fail "cannot read $name: $(explain "$ERRORS")"
  # Plain files below the folder and nothing else: no link, no "..", no full path.
  [ "$(lines "$listing" | awk -v ok="$PHOTO_RE" '!/^-/ || NF != 6 || $6 !~ ok' | wc -l)" = 0 ] \
    || fail "$name holds something that is not a photo. Nothing was restored"
  # Only photos the dump names. One deleted during the backup stays behind.
  wanted=$(comm -12 <(lines "$listing" | awk '{ print $6 }' | sort -u) <(lines "$NAMED" | cut -f1 | sort -u))
  [ -n "$wanted" ] || continue
  decrypt < "$PART/object" 2>"$ERRORS" | tar --extract --file=- --directory="$PART/uploads" --no-same-owner \
    --verbatim-files-from --files-from=<(lines "$wanted") 2>>"$ERRORS" || fail "cannot unpack $name, or the disk is full: $(explain "$ERRORS")"
done
rm -f -- "${PART:?}/object"

# Every photo the dump names must be here, with the size the app recorded, unless
# the backup said that the server itself had already lost or damaged it.
bad=$({ (cd "$PART/uploads" && find . -type f -printf 'F\t%P\t%s\n'); lines "$MANIFEST" | sed -nE 's/^(missing|damaged) /K\t/p'; lines "$NAMED" | sed 's/^/W\t/'; } \
  | awk -F'\t' '$1 == "F" { size[$2] = $3; next } $1 == "K" { known[$2] = 1; next } !($2 in known) && (!($2 in size) || ($3 > 0 && size[$2] != $3)) { print $2 }')
[ -z "$bad" ] || fail "$(count "$bad") photo(s) that the dump names are not in the set, or have the wrong size. Nothing was restored"
lost=$(lines "$MANIFEST" | grep -cE '^(missing|damaged) ')

{
  echo "set $SET"
  lines "$MANIFEST" | grep -E '^(api|schema|postgres|photos|table|missing|damaged) '
} > "$PART/summary.txt" && mv -- "$PART/uploads" "$PART/bottlevault.dump" "$PART/summary.txt" "$TARGET/" || fail "cannot write in '$TARGET'"
rmdir -- "$PART" && PART=''

echo "restored set $SET into $TARGET"
echo "  bottlevault.dump   schema V$(lines "$MANIFEST" | sed -n 's/^schema //p'), Postgres $(lines "$MANIFEST" | sed -n 's/^postgres //p')"
echo "  uploads/           $(find "$TARGET/uploads" -type f | wc -l | tr -d ' ') photos"
echo "  summary.txt        rows per table, and the app image that ran: $(lines "$MANIFEST" | sed -n 's/^api //p')"
if [ "$lost" != 0 ]; then
  echo "  NOTE: $lost photo(s) were already missing or damaged on the server; summary.txt lists them"
fi
echo "These files are not encrypted. Delete them when you no longer need them."
