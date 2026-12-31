#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# offsite-lib.sh — what offsite-backup.sh and offsite-restore.sh share
#
# Not run by itself: both scripts load it from their own directory. It holds the
# pinned tools, the settings reader, the storage client and the dump reader, so
# that the two ends cannot drift apart.
# shellcheck shell=bash disable=SC2034

# rclone speaks S3 to any provider. Pinned by digest.
RCLONE_IMAGE='rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134'
# age (BSD-3-Clause) encrypts. A static binary, checked against these on every run.
AGE_VERSION=v1.4.0
AGE_SHA256_AMD64=6626cb0c408c915ed7a0142e07a372407b7026acc851ae9850bdfed17f5707af
AGE_SHA256_ARM64=e4421cf4609c8a83ed592883e4db33e52749652dd112278acadd86af89cbebec

# A set is a folder "<UTC time>-<random>" with these objects in it.
SET_RE='^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$'
# Used in awk too, and older versions of mawk do not know {4}.
OBJECT_RE='^(db|photos-[0-9][0-9][0-9][0-9])[.]age$'
# A photo path below the uploads folder. No segment can start with a dot, so none
# can lead out of it.
PHOTO_RE='^[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)*$'

# Tools must speak the same language whatever the caller's locale.
export LC_ALL=C

fail() { echo "$ME: $*" >&2; exit 1; }
refuse() { echo "$ME: $*" >&2; exit 2; }

# load_settings FILE "ALLOWED NAMES" "REQUIRED NAMES"
# Reads NAME=value lines into variables of the same name. The file is data: it is
# never sourced, and only the allowed names can be set. No message shows a value.
load_settings() {
  local file="$1" allowed=" $2 " required="$3" content line name value n=0 seen=' ' info
  [ -f "$file" ] && [ ! -L "$file" ] || refuse "the settings file '$file' does not exist or is not a plain file"
  info=$(stat -c '%u %a' "$file") || refuse "cannot read the settings file '$file'"
  if [ "${info% *}" != "$(id -u)" ] || [ $((0${info#* } & 077)) -ne 0 ]; then
    refuse "the settings file must belong to you and be closed to everyone else: chown $(id -un) '$file' && chmod 600 '$file'"
  fi
  content=$(cat "$file") || refuse "cannot read the settings file '$file'"
  case "$content" in
    *AGE-SECRET-KEY-*) refuse "the settings file holds a private key. Remove it: the private key must never be on this machine's disk" ;;
  esac
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || refuse "line $n of the settings file is not NAME=value"
    name="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
    case "$allowed" in *" $name "*) ;; *) refuse "line $n of the settings file sets '$name', which this script does not know" ;; esac
    case "$seen" in *" $name "*) refuse "the settings file sets $name twice" ;; esac
    case "$value" in *[[:space:]\"\']*) refuse "$name in the settings file has a space or a quote in it; write the bare value" ;; esac
    seen="$seen$name "
    printf -v "$name" '%s' "$value"
  done < <(printf '%s\n' "$content") # not a here-string: bash may put that in a temporary file
  for name in $required; do
    [ -n "${!name:-}" ] || refuse "the settings file does not set $name"
  done
  if ! [[ "$S3_ENDPOINT" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]]; then
    # Plain http is for the tests' stand-in storage only.
    [ "${OFFSITE_TEST_HTTP:-}" = 1 ] && [[ "$S3_ENDPOINT" =~ ^http://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] \
      || refuse "S3_ENDPOINT must look like https://s3.region.example.com"
  fi
  [[ "$S3_BUCKET" =~ ^[a-z0-9][a-z0-9.-]+[a-z0-9]$ ]] || refuse "S3_BUCKET is not a bucket name"
  [[ "$S3_REGION" =~ ^[A-Za-z0-9-]+$ ]] || refuse "S3_REGION is not a region name"
}

# need COMMAND...
need() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || refuse "'$c' is needed and not installed"; done
  docker info >/dev/null 2>&1 || fail "Docker does not answer. Is it running, and may you use it?"
}

# The pinned checksum of the age binary for this machine.
age_sha256() {
  case "$(uname -m)" in
    x86_64|amd64) echo "$AGE_SHA256_AMD64" ;;
    aarch64|arm64) echo "$AGE_SHA256_ARM64" ;;
    *) refuse "there is no pinned age binary for a $(uname -m) machine" ;;
  esac
}
age_is_pinned() { # FILE
  local want got
  want=$(age_sha256) || exit 2
  got=$(sha256sum < "$1") && [ "${got%% *}" = "$want" ]
}

# s3 [docker option...] -- RCLONE-ARGUMENT...
# The remote is "r:". The key reaches rclone through its environment: docker is
# told the names of the variables, never their values. The container gets no
# capability and a read-only root file system.
s3() {
  local options=()
  while [ "$1" != -- ]; do options+=("$1"); shift; done
  shift
  RCLONE_CONFIG_R_TYPE=s3 RCLONE_CONFIG_R_PROVIDER=Other RCLONE_CONFIG_R_FORCE_PATH_STYLE=true \
  RCLONE_CONFIG_R_ENDPOINT="$S3_ENDPOINT" RCLONE_CONFIG_R_REGION="$S3_REGION" RCLONE_CONFIG_R_NO_CHECK_BUCKET=true \
  RCLONE_CONFIG_R_ACCESS_KEY_ID="$S3_ACCESS_KEY_ID" RCLONE_CONFIG_R_SECRET_ACCESS_KEY="$S3_SECRET_ACCESS_KEY" \
  docker run --quiet --rm --network "${OFFSITE_DOCKER_NETWORK:-bridge}" --user "$(id -u):$(id -g)" \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    -e RCLONE_CONFIG_R_TYPE -e RCLONE_CONFIG_R_PROVIDER -e RCLONE_CONFIG_R_FORCE_PATH_STYLE \
    -e RCLONE_CONFIG_R_ENDPOINT -e RCLONE_CONFIG_R_REGION -e RCLONE_CONFIG_R_NO_CHECK_BUCKET \
    -e RCLONE_CONFIG_R_ACCESS_KEY_ID -e RCLONE_CONFIG_R_SECRET_ACCESS_KEY \
    "${options[@]}" "$RCLONE_IMAGE" --config "" --contimeout 30s --timeout 5m "$@"
}

# explain FILE — the end of a command's error output on one line, without the
# storage key and without the parts that only a provider's support can read. Nor
# with what tar says when the program it writes to has failed: that hides why.
explain() {
  local text
  text=$(grep -vE '^[[:space:]]*$|^tar: (-: (Wrote only|Cannot write)|Error is not recoverable|Exiting with failure)' "$1" 2>/dev/null | tail -n 2 | cut -c1-600 | tr '\n' ' ' \
    | sed -E 's/RequestID: [^,]*, //g; s/HostID: [^,]*, //g; s#[0-9]{4}/[0-9]{2}/[0-9]{2} [0-9:]{8} ##g; s/ +$//')
  [ -z "${S3_SECRET_ACCESS_KEY:-}" ] || text="${text//"$S3_SECRET_ACCESS_KEY"/[hidden]}"
  [ -z "${S3_ACCESS_KEY_ID:-}" ] || text="${text//"$S3_ACCESS_KEY_ID"/[hidden]}"
  echo "${text:-no further details}"
}

# storage_problem FILE — what an rclone error means, in words.
storage_problem() {
  local what
  if grep -qE 'NoSuchBucket' "$1"; then what="the bucket does not exist"
  elif grep -qE 'StatusCode: (401|403)|InvalidAccessKeyId|SignatureDoesNotMatch|AccessDenied' "$1"; then
    what="the storage refused the key (wrong key, secret, bucket or region, or a key that may not do this)"
  elif grep -qE 'no such host|dial tcp|connection refused|network is unreachable|no route to host|i/o timeout|deadline exceeded|connection reset|broken pipe|EOF' "$1"; then
    what="the storage cannot be reached, or the connection broke"
  else what="the storage reported an error"; fi
  echo "$what: $(explain "$1")"
}

# Reads the SQL that pg_restore prints for a whole dump and prints, tab-separated:
#   T <table> <rows>    one line per table
#   P <path> <bytes>    one line per photo a bottle names (bytes may be empty)
#   S <version>         the schema version
#   V <version>         the Postgres version it was dumped from
#   E                   the dump is complete
read -r -d '' DUMP_READER <<'AWK' || true
BEGIN { FS = OFS = "\t"; rank = -1 }
!copying && /^COPY [^ ]+ \(.*\) FROM stdin;$/ {
  table = $0; sub(/^COPY /, "", table); columns = table
  sub(/ .*/, "", table); sub(/^public\./, "", table)
  sub(/^[^(]*\(/, "", columns); sub(/\) FROM stdin;$/, "", columns)
  split("", at); n = split(columns, c, /, /)
  for (i = 1; i <= n; i++) at[c[i]] = i
  copying = 1; rows = 0; next
}
copying && $0 == "\\." { print "T", table, rows; copying = 0; next }
copying {
  rows++
  if (table == "bottles" && ("image_path" in at) && $(at["image_path"]) != "\\N") {
    bytes = ("image_bytes" in at) ? $(at["image_bytes"]) : "\\N"
    print "P", $(at["image_path"]), (bytes == "\\N" ? "" : bytes)
  }
  if (table == "flyway_schema_history" && $(at["success"]) == "t" && $(at["installed_rank"]) + 0 > rank) {
    rank = $(at["installed_rank"]) + 0; schema = $(at["version"])
  }
  next
}
/^-- Dumped from database version / { pg = $0; sub(/^-- Dumped from database version /, "", pg); sub(/ .*/, "", pg) }
/^-- PostgreSQL database dump complete/ { complete = 1 }
END {
  if (schema != "") print "S", schema
  if (pg != "") print "V", pg
  if (complete && !copying) print "E"
}
AWK

# field LETTER — the rest of the lines of that kind, from standard input.
field() { sed -n "s/^$1	//p"; }
# lines TEXT — the text with a final newline, or nothing at all when it is empty.
lines() { [ -z "$1" ] || printf '%s\n' "$1"; }
# count TEXT — how many lines it has.
count() { lines "$1" | wc -l | tr -d ' '; }
