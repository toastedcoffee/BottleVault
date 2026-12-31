#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# qa-stack.sh — a QA copy of BottleVault on the server that also runs the live one
#
# Usage:
#   qa-stack.sh check                      read-only: is everything in place?
#   qa-stack.sh init --dataset <pool>/<name> [--port N] [--subnet A.B.C.0/24]
#   qa-stack.sh up <commit-sha>            run that commit (40 characters)
#   qa-stack.sh status
#   qa-stack.sh logs [db|api|web|egress]
#   qa-stack.sh down                       stop QA, keep its data
#   qa-stack.sh snapshot <name>
#   qa-stack.sh rollback <name>            data, photos and version go back together
#   qa-stack.sh terms <version> [<url>]    ask for the minimum age and these terms
#   qa-stack.sh terms off                  do not ask (as after init)
#   qa-stack.sh seed                       made-up accounts, bottles and photos
#   qa-stack.sh test [--from <commit-sha>] rehearse an upgrade and check everything
#   qa-stack.sh test --restore             undo a test that was cut short
#   qa-stack.sh load-dump [<file> --contains-personal-data [--lan]]
#   qa-stack.sh destroy                    remove QA and everything in its dataset
#
# QA runs the real docker-compose.prod.yml of the commit under test, plus
# docker-compose.qa.yml: its own containers (bv-qa-*), networks, port, secrets
# and one ZFS dataset. The tunnel is never started.
#
# The live stack is only ever looked at. Every command that changes something
# first checks that the dataset is marked as QA's own, that nothing else uses
# QA's names, port, subnets or folder, and that every container it is about to
# touch carries QA's project label. Any doubt is a refusal. See README.md.
#
# Requirements: root; bash, python3, curl, util-linux, iproute2; Docker with
# Compose 2.24.4 or later; ZFS. Start it as `bash qa-stack.sh`.
#
# Exit codes: 0 done, 1 refused or failed, 2 usage, 4 something outside QA
# changed while the command ran.
set -euo pipefail
shopt -s inherit_errexit
umask 077
export LC_ALL=C

readonly PROJECT=bv-qa
readonly REPO_RAW=https://raw.githubusercontent.com/toastedcoffee/BottleVault
readonly IMAGES=ghcr.io/toastedcoffee/bottlevault
readonly POSTGRES_TAG=postgres:16-alpine
readonly LIVE_DB=bottlevault-db
readonly PROPERTY=bottlevault:role
readonly SNAP=bvqa
readonly LOCK=/run/bv-qa-stack.lock
readonly MIN_MEMORY_MB=2048
readonly MIN_DISK_MB=5120
readonly MIN_IMAGE_MB=3072
HERE=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
readonly HERE
readonly FILES=(qa-stack.sh qa-checks.sh qa_guards.py qa_shim.py qa_client.py docker-compose.qa.yml docker-compose.qa-old.yml docker-compose.qa-sealed.yml)
readonly CONF=$HERE/qa-stack.conf
readonly UNFINISHED=$HERE/.unfinished
readonly PRIVATE=private.log
readonly TERMS_PAGE=https://example.com/terms    # reserved for examples: nobody's terms

DATASET="" PORT=18080 SUBNET=172.29.253.0/24     # settings file
ROOT=""                                          # the dataset's folder, asked from ZFS
COMMIT="" SCHEMA="" POSTGRES_IMAGE=""            # the state file in the dataset
# normal, or while QA holds personal data: sealed (this server only can open the
# site) or sealed-lan (the home network can). It goes back with the data.
MODE=normal
# What the API gets under these names; both empty: it asks nobody. In the state file
# while the check is on, so this goes back with the data too.
TERMS_URL="" TERMS_VERSION=""
TMP="" OTHERS="" CHANGING=""

say() { printf '%s\n' "$*"; }
die() { printf 'qa-stack: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '/^# Usage:/,/^#$/p' "$HERE/qa-stack.sh" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# --- Talking to Docker ----------------------------------------------------------------
# A clean environment, always: compose prefers a variable of the calling shell to
# its --env-file, so a PG_DATA_PATH or COMPOSE_PROJECT_NAME left over in root's
# shell could otherwise point QA at the live data. The socket is named for the
# same reason (DOCKER_HOST, docker contexts).
clean() { env -i PATH="$PATH" HOME="${HOME:-/root}" LC_ALL=C DOCKER_HOST=unix:///var/run/docker.sock "$@"; }
dk() { clean docker "$@"; }

qa_compose() {
  local extra=()
  if ! has_egress; then extra+=(-f "$HERE/docker-compose.qa-old.yml"); fi
  if [ "$MODE" != normal ]; then extra+=(-f "$HERE/docker-compose.qa-sealed.yml"); fi
  dk compose --project-name "$PROJECT" --project-directory "$ROOT/stack" --env-file "$ROOT/stack/qa.env" \
    -f "$ROOT/stack/commits/$COMMIT/docker-compose.prod.yml" -f "$HERE/docker-compose.qa.yml" "${extra[@]}" "$@"
}

guards() { python3 -I "$HERE/qa_guards.py" "$@"; }

# What is on this host, for qa_guards.py. Only the fields it needs: a full
# `docker inspect` would copy the live stack's secrets into a file.
collect_facts() {
  local try
  local container='{"id":{{json .Id}},"name":{{json .Name}},"image":{{json .Image}},"labels":{{json .Config.Labels}},"mounts":{{json .Mounts}},"ports":{{json .HostConfig.PortBindings}},"started":{{json .State.StartedAt}},"status":{{json .State.Status}}}'
  mkdir -p "$TMP/facts"
  for try in 1 2 3; do
    if collect_docker_facts "$container"; then
      ip -4 route show table all > "$TMP/facts/routes.txt" || die "could not list this host's routes"
      ss -Hltn > "$TMP/facts/listening.txt" || die "could not list the ports in use"
      return 0
    fi
    # Something disappeared between listing and inspecting: ask again.
    [ "$try" = 3 ] || sleep 1
  done
  die "could not get a complete answer from Docker. Nothing was changed after this point."
}
collect_docker_facts() {
  local ids
  ids=$(dk ps -aq --no-trunc) || return 1
  : > "$TMP/facts/containers.jsonl"
  # shellcheck disable=SC2086  # ids, one word each
  if [ -n "$ids" ]; then dk inspect --type container --format "$1" $ids > "$TMP/facts/containers.jsonl" || return 1; fi
  ids=$(dk network ls -q --no-trunc) || return 1
  : > "$TMP/facts/networks.jsonl"
  # shellcheck disable=SC2086
  if [ -n "$ids" ]; then dk network inspect --format '{{json .}}' $ids > "$TMP/facts/networks.jsonl" || return 1; fi
  ids=$(dk volume ls -q) || return 1
  : > "$TMP/facts/volumes.jsonl"
  # shellcheck disable=SC2086
  if [ -n "$ids" ]; then dk volume inspect --format '{{json .}}' $ids > "$TMP/facts/volumes.jsonl" || return 1; fi
}

# The id of QA's container for a compose service, found by its labels, never by name.
qa_container() {
  local ids
  ids=$(dk ps -aq --no-trunc --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.service=$1")
  [ "$(wc -w <<<"$ids")" = 1 ] || die "there is no single QA container for $1"
  printf '%s' "$ids"
}

# --- Files with KEY=VALUE lines: read, never sourced -------------------------------------
# read_values FILE "KEY REGEX" ...   sets the variables named KEY. "?KEY" may be absent.
read_values() {
  local file=$1 line key value rule found seen=" "
  shift
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*} value=${line#*=} found=""
    for rule in "$@"; do
      rule=${rule#\?}
      if [ "${rule%% *}" = "$key" ] && [[ "$line" == *=* ]]; then found=${rule#* }; fi
    done
    [ -n "$found" ] || die "$file has a line it should not have. Refusing to use it."
    [[ "$seen" != *" $key "* ]] || die "$file names $key twice. Refusing to use it."
    [[ "$value" =~ ^($found)$ ]] || die "$file has a bad value for $key. Refusing to use it."
    seen+="$key "
    printf -v "$key" '%s' "$value"
  done < "$file"
  for rule in "$@"; do
    [[ "$rule" != \?* ]] || continue
    [[ "$seen" == *" ${rule%% *} "* ]] || die "$file has no ${rule%% *}. Refusing to use it."
  done
}

readonly RE_DATASET='[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)+'
readonly RE_PORT='[1-9][0-9]{3,4}'
readonly RE_SUBNET='[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.0/24'
readonly RE_SHA='[0-9a-f]{40}'
readonly RE_PG='postgres@sha256:[0-9a-f]{64}'
# A part of what the API accepts (Terms.kt): nothing that a shell, compose or the
# files here could read as more than text, and no version that looks like an option.
readonly RE_TERMS_VERSION='[A-Za-z0-9._][A-Za-z0-9._-]{0,31}'
readonly RE_LABEL='([A-Za-z0-9-]*[A-Za-z0-9])?'
readonly RE_BYTE='(25[0-5]|2[0-4][0-9]|1?[0-9]{1,2})'
readonly RE_TERMS_URL="https?://(([A-Za-z0-9]$RE_LABEL\\.)*[A-Za-z]$RE_LABEL|($RE_BYTE\\.){3}$RE_BYTE)(:[0-9]{1,5})?(/([A-Za-z0-9._~+,=:@/?&-]|%[0-9A-Fa-f]{2})*)?"

read_state() {
  COMMIT="" SCHEMA="" POSTGRES_IMAGE="" MODE=normal TERMS_URL="" TERMS_VERSION=""
  [ -e "$ROOT/stack/state" ] || return 0
  { only_root_writes "$ROOT" && only_root_writes "$ROOT/stack" && only_root_writes "$ROOT/stack/state"; } \
    || die "the QA folder can be changed by someone other than root. Refusing to use it"
  read_values "$ROOT/stack/state" "COMMIT $RE_SHA" "SCHEMA [0-9]*" "POSTGRES_IMAGE $RE_PG" \
    "MODE normal|sealed|sealed-lan" "?TERMS_URL $RE_TERMS_URL" "?TERMS_VERSION $RE_TERMS_VERSION"
  [ "${TERMS_URL:+set}" = "${TERMS_VERSION:+set}" ] \
    || die "$ROOT/stack/state has only one of TERMS_URL and TERMS_VERSION. Refusing to use it"
}
write_state() {
  {
    printf '%s\n' "COMMIT=$COMMIT" "SCHEMA=$SCHEMA" "POSTGRES_IMAGE=$POSTGRES_IMAGE" "MODE=$MODE"
    if [ -n "$TERMS_VERSION" ]; then printf '%s\n' "TERMS_URL=$TERMS_URL" "TERMS_VERSION=$TERMS_VERSION"; fi
  } > "$ROOT/stack/state.new"
  mv -f "$ROOT/stack/state.new" "$ROOT/stack/state"
}

# --- Guards -------------------------------------------------------------------------------
# One function each, so that test-guards.sh can switch one off and check that a
# test notices.

guard_root() { [ "$(id -u)" = 0 ] || die "run this as root"; }

# Everything this script runs or reads as root may be changed by root only.
guard_files() {
  local f dir mode
  for f in "${FILES[@]}" qa-stack.conf; do
    f=$HERE/$f
    if [ "$f" = "$CONF" ] && [ ! -e "$f" ] && [ ! -L "$f" ]; then continue; fi
    [[ -f "$f" && ! -L "$f" ]] || die "$f must be a plain file"
    only_root_writes "$f" || die "$f can be changed by someone other than root. Fix: chown root:root and chmod 600"
  done
  only_root_writes "$HERE" || die "$HERE can be changed by someone other than root. Fix: chown root:root and chmod 700"
  dir=$HERE
  while [ "$dir" != / ]; do
    dir=$(dirname "$dir")
    # In a sticky folder (/tmp) nobody can rename what root put there.
    mode=$(stat -c %a "$dir")
    if ! only_root_writes "$dir" && ! { [ "$(stat -c %u "$dir")" = 0 ] && [ $((0$mode & 01000)) -ne 0 ]; }; then
      die "$dir can be changed by someone other than root. Put these scripts somewhere else"
    fi
  done
}
only_root_writes() { [ "$(stat -c %u "$1")" = 0 ] && [ $((0$(stat -c %a "$1") & 022)) -eq 0 ]; }

guard_settings() {
  [ -e "$CONF" ] || die "there is no $CONF yet. Run init first"
  read_values "$CONF" "DATASET $RE_DATASET" "PORT $RE_PORT" "SUBNET $RE_SUBNET"
  guard_values
}
guard_values() {
  [[ "$DATASET" =~ ^$RE_DATASET$ ]] || die "'$DATASET' is not a dataset below a pool, such as <pool>/bottlevault-qa"
  [[ "$PORT" =~ ^$RE_PORT$ && "$PORT" -ge 1024 && "$PORT" -le 65535 ]] || die "the port must be between 1024 and 65535"
  guards subnets --block "$SUBNET" > "$TMP/subnets" 2>/dev/null \
    || die "the subnet must be a private /24, such as 172.29.253.0/24, and not the live stack's 172.29.252.0/24"
}

guard_lock() {
  exec 9>>"$LOCK" || die "cannot open $LOCK"
  # Children keep the lock: while a killed run's `docker compose` is still
  # working, the next run is refused.
  flock -n 9 || die "another qa-stack.sh is still running. Wait for it to finish"
}

# The dataset exists under exactly this name and is what is mounted at its folder.
guard_dataset() {
  local name type mounted mountpoint mount
  IFS=$'\t' read -r name type mounted mountpoint \
    < <(zfs list -H -t filesystem -o name,type,mounted,mountpoint "$DATASET" 2>/dev/null) \
    || die "there is no dataset $DATASET"
  [[ "$name" = "$DATASET" && "$type" = filesystem ]] || die "$DATASET is not a dataset with files"
  [ "$mounted" = yes ] || die "$DATASET is not mounted"
  [[ "$mountpoint" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "the folder of $DATASET has characters these scripts do not accept"
  [ "$(readlink -f "$mountpoint")" = "$mountpoint" ] || die "$mountpoint is reached through a link"
  mount=$(findmnt -n -o SOURCE,FSTYPE --mountpoint "$mountpoint" | awk '{print $1, $2}') || true
  [ "$mount" = "$DATASET zfs" ] || die "$mountpoint is not where $DATASET is mounted"
  [[ "$HERE/" != "$mountpoint/"* ]] || die "these scripts are inside $DATASET, which rollback and destroy empty. Move them out"
  ROOT=$mountpoint
}

# Set by init, on an empty dataset only. A child of a marked dataset inherits the
# value, so the source counts too.
guard_mark() {
  [ "$(zfs get -H -o value,source "$PROPERTY" "$DATASET")" = $'qa\tlocal' ] \
    || die "$DATASET is not marked as the QA dataset (zfs property $PROPERTY). Refusing to touch it"
}

guard_alone() {
  [ "$(zfs list -H -o name -r -t filesystem,volume "$DATASET")" = "$DATASET" ] \
    || die "$DATASET contains other datasets. Refusing to touch it"
}

# QA's folders are plain folders. This script gives some of them another owner and
# would follow a link or a mount to somebody else's.
guard_folders() {
  local f mounts
  for f in stack stack/commits dumps data data/postgres data/uploads data/logs data/logs/nginx data/logs/api; do
    f=$ROOT/$f
    if [ -L "$f" ] || { [ -e "$f" ] && [ ! -d "$f" ]; }; then die "$f is not a plain folder. Refusing to use it"; fi
  done
  mounts=$(findmnt -n -r -o TARGET) || die "could not list this host's mounts"
  while IFS= read -r f; do
    # ZFS mounts a snapshot under .zfs when somebody looks into it.
    if [[ "$f" == "$ROOT/"* && "$f" != "$ROOT/.zfs/"* ]]; then die "something else is mounted at $f. Refusing to use it"; fi
  done <<<"$mounts"
}

# guard_host [starting]: nothing else uses QA's names or folder; before a start,
# nor its port and subnets.
guard_host() {
  local out extra=()
  collect_facts
  if [ "${1:-}" = starting ]; then extra=(--starting); fi
  out=$(guards host --facts "$TMP/facts" --root "$ROOT" --port "$PORT" --block "$SUBNET" "${extra[@]}") || {
    printf '%s\n' "$out" >&2
    die "the QA copy is not clearly separate from the rest of this host. Nothing was changed"
  }
}

# What compose would really create, after every variable and override.
guard_config() {
  local out extra=()
  if [ "$MODE" != normal ]; then extra=(--sealed); fi
  qa_compose config --format json > "$TMP/config.json" || die "compose does not accept the files"
  out=$(guards config --root "$ROOT" --port "$PORT" --bind "$(bind)" --block "$SUBNET" --sha "$COMMIT" \
    --postgres-image "$POSTGRES_IMAGE" --services "$(services)" "${extra[@]}" < "$TMP/config.json") || {
    printf '%s\n' "$out" >&2
    die "this commit's compose file would reach outside QA. Not started"
  }
  guard_terms
}

# The API gets exactly the two settings chosen here. A commit from before the check
# would run without it and say nothing.
guard_terms() {
  local hint="The scripts may need an update"
  if [ -n "$TERMS_VERSION" ]; then
    hint="That takes a commit from after both were added to it. If the check is on, switch it off first: bash qa-stack.sh terms off"
  fi
  guards terms --url "$TERMS_URL" --version "$TERMS_VERSION" < "$TMP/config.json" >&2 \
    || die "this commit's compose file does not hand TERMS_URL and TERMS_VERSION to the API as they are set here. $hint"
}

# guard_typed WORD PROMPT: anything but the exact word, or no answer, stops here.
guard_typed() {
  local answer=""
  printf '%s ' "$2"
  read -r answer || true
  [ "$answer" = "$1" ] || die "that is not it. Nothing was changed"
}

# Every changing command starts here. Order: may I run, is it the right dataset,
# is it alone.
begin() {
  guard_root
  guard_files
  guard_settings
  guard_lock
  guard_dataset
  guard_mark
  guard_alone
  guard_folders
  guard_host "${2:-}"
  read_state
  OTHERS=$(guards fingerprint --facts "$TMP/facts")
  CHANGING=$1
}
# Called once the user has agreed and the first change is about to happen.
started() { printf '%s\n' "$CHANGING" > "$UNFINISHED"; }
finished() { rm -f "$UNFINISHED"; }

# Whatever happened, say whether anything outside QA changed meanwhile.
at_exit() {
  local status=$? now
  trap - EXIT
  if [ -n "$CHANGING" ]; then
    if now=$(collect_facts && guards fingerprint --facts "$TMP/facts"); then
      if [ "$now" != "$OTHERS" ]; then
        {
          say
          say "############ SOMETHING OUTSIDE QA CHANGED WHILE THIS RAN ############"
          say "Before (<) and after (>): name, id, start time, image, state"
          comm -23 <(sort <<<"$OTHERS") <(sort <<<"$now") | sed 's/^/< /'
          comm -13 <(sort <<<"$OTHERS") <(sort <<<"$now") | sed 's/^/> /'
          say "This script does not do that. Check whether an app updated or restarted itself."
        } >&2
        status=4
      fi
    else
      say "WARNING: could not check that the other containers are unchanged" >&2
      [ "$status" -ne 0 ] || status=1
    fi
  fi
  if [ -n "$TMP" ]; then rm -rf -- "$TMP"; fi
  exit "$status"
}

# --- Building blocks ------------------------------------------------------------------------

# A commit from before the hardened stack has no egress proxy.
has_egress() { grep -q '^  egress:' "$ROOT/stack/commits/$COMMIT/docker-compose.prod.yml"; }
services() {
  printf 'postgres,backend,frontend'
  if [ "$MODE" = normal ] && has_egress; then printf ',egress'; fi
}
bind() { if [ "$MODE" = sealed ]; then printf 127.0.0.1; else printf 0.0.0.0; fi; }

make_folders() {
  install -d -o root -g root -m 0700 "$ROOT/stack" "$ROOT/stack/commits" "$ROOT/dumps"
  install -d -o root -g root -m 0755 "$ROOT/data" "$ROOT/data/logs"
  # The database image takes over its own folder; the app runs as 568.
  [ -d "$ROOT/data/postgres" ] || install -d -m 0700 "$ROOT/data/postgres"
  install -d -o 568 -g 568 -m 0755 "$ROOT/data/uploads" "$ROOT/data/logs/nginx" "$ROOT/data/logs/api"
}

random_hex() { head -c "$1" /dev/urandom | od -An -v -tx1 | tr -d ' \n'; }

make_secrets() {
  local f=$ROOT/stack/secrets
  [ ! -e "$f" ] || return 0
  printf '%s\n' "DB_PASSWORD=$(random_hex 24)" "JWT_SECRET=$(random_hex 48)" "IP_HASH_KEY=$(random_hex 32)" > "$f.new"
  mv "$f.new" "$f"
}

write_env() {
  local DB_PASSWORD="" JWT_SECRET="" IP_HASH_KEY=""
  only_root_writes "$ROOT/stack/secrets" || die "$ROOT/stack/secrets can be changed by someone other than root"
  read_values "$ROOT/stack/secrets" "DB_PASSWORD [0-9a-f]{48}" "JWT_SECRET [0-9a-f]{96}" "IP_HASH_KEY [0-9a-f]{64}"
  {
    printf '%s\n' "DB_PASSWORD=$DB_PASSWORD" "JWT_SECRET=$JWT_SECRET" "IP_HASH_KEY=$IP_HASH_KEY" \
      "TUNNEL_TOKEN=unused-qa-starts-no-tunnel" "REGISTRATION_MODE=invite" \
      "TERMS_URL=$TERMS_URL" "TERMS_VERSION=$TERMS_VERSION" \
      "POSTGRES_IMAGE=$POSTGRES_IMAGE" "EGRESS_IMAGE=$IMAGES-egress:$COMMIT" \
      "PG_DATA_PATH=$ROOT/data/postgres" "UPLOADS_PATH=$ROOT/data/uploads" \
      "WEB_LOG_PATH=$ROOT/data/logs/nginx" "API_LOG_PATH=$ROOT/data/logs/api" \
      "BV_QA_COMMIT=$COMMIT" "BV_QA_PORT=$PORT" "BV_QA_BIND=$(bind)"
    sed 's/^NET_EDGE=/BV_EDGE_SUBNET=/; s/^TUNNEL_IP=/BV_TUNNEL_IP=/; s/^NET_/BV_QA_NET_/' "$TMP/subnets"
  } > "$ROOT/stack/qa.env.new"
  mv -f "$ROOT/stack/qa.env.new" "$ROOT/stack/qa.env"
}

# The digest of the live database's image, so that QA rehearses on the same build;
# without a live one, of the image the compose file asks for. Never re-pull the tag
# when it is there: that would move it, and the live stack's next deploy would
# change its database version.
pin_postgres() {
  local image digests digest
  image=$(dk inspect --type container --format '{{.Image}}' "$LIVE_DB" 2>/dev/null) || image=$POSTGRES_TAG
  if ! dk image inspect "$image" >/dev/null 2>&1; then dk pull -q "$image" >/dev/null || die "could not pull $image"; fi
  digests=$(dk image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image") || die "could not read the image $image"
  while read -r digest; do
    if [[ "$digest" =~ ^$RE_PG$ ]]; then POSTGRES_IMAGE=$digest; return 0; fi
  done <<<"$digests"
  die "the Postgres image $image has no digest"
}

# Images before files: CI publishes images for commits of this repository's main
# only, while GitHub's raw address also serves commits of anybody's fork.
fetch_commit() {
  local part dir=$ROOT/stack/commits/$COMMIT
  for part in api web; do fetch_image "$part"; done
  # After a rollback this can be an older build than the live one. A pull by digest
  # moves no tag.
  dk image inspect "$POSTGRES_IMAGE" >/dev/null 2>&1 || dk pull -q "$POSTGRES_IMAGE" >/dev/null \
    || die "could not pull $POSTGRES_IMAGE"
  if [ ! -d "$dir" ]; then fetch_compose "$dir"; fi
  if has_egress; then fetch_image egress; fi
}
fetch_image() {
  dk image inspect "$IMAGES-$1:$COMMIT" >/dev/null 2>&1 || dk pull -q "$IMAGES-$1:$COMMIT" >/dev/null \
    || die "could not get the $1 image of this commit. If the registry says it is unknown: CI publishes images for commits on main, some minutes after the merge"
}
fetch_compose() {
  local dir=$1
  mkdir -p "$dir.new"
  curl -q -fsSL --proto '=https' --max-time 60 -o "$dir.new/docker-compose.prod.yml" "$REPO_RAW/$COMMIT/docker-compose.prod.yml" \
    || die "could not fetch this commit's compose file"
  [ -s "$dir.new/docker-compose.prod.yml" ] || die "this commit's compose file is empty"
  mv -T "$dir.new" "$dir"
}

# The newest migration inside the API image.
image_schema() {
  local list
  list=$(dk run --rm --pull never --network none --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --label "com.docker.compose.project=$PROJECT" --label bottlevault.qa.helper=1 --name "$PROJECT-helper-$$" \
    --entrypoint unzip "$IMAGES-api:$1" -l app.jar) || die "could not read the API image"
  grep -o 'db/migration/V[0-9]*' <<<"$list" | sed 's/.*V//' | sort -n | tail -n 1
}

database_schema() {
  dk exec "$(qa_container postgres)" psql -U bottlevault -d bottlevault -tAc \
    "select version from flyway_schema_history where success order by installed_rank desc limit 1"
}

check_memory() {
  local memory
  memory=$(($(free_memory_mb) + $(own_memory_mb)))
  [ "$memory" -ge "$MIN_MEMORY_MB" ] || die "only $memory MB of memory is free and QA wants $MIN_MEMORY_MB MB. Not started, for the live stack's sake"
}
# What QA itself uses now, and gives back when its containers are replaced.
own_memory_mb() {
  local ids
  ids=$(dk ps -q --no-trunc --filter "label=com.docker.compose.project=$PROJECT") || ids=""
  [ -n "$ids" ] || { echo 0; return 0; }
  # shellcheck disable=SC2086  # ids, one word each
  dk stats --no-stream --format '{{.MemUsage}}' $ids \
    | awk '$1 ~ /GiB$/ {mb += $1 * 1024} $1 ~ /MiB$/ {mb += $1} END {printf "%d\n", mb}'
}
check_room() {
  local disk images
  check_memory
  disk=$(( $(zfs get -H -p -o value available "$DATASET") / 1048576 ))
  [ "$disk" -ge "$MIN_DISK_MB" ] || die "only $disk MB is free in $DATASET and QA wants $MIN_DISK_MB MB"
  images=$(df -Pm "$(dk info --format '{{.DockerRootDir}}')" | awk 'NR == 2 {print $4}')
  [ "$images" -ge "$MIN_IMAGE_MB" ] || die "only $images MB is free where Docker keeps its images and QA wants $MIN_IMAGE_MB MB"
}
# ZFS gives back its cache on demand, but Linux does not count it as available.
free_memory_mb() {
  local arc=/proc/spl/kstat/zfs/arcstats
  [ -r "$arc" ] || arc=/dev/null
  awk '$1 == "MemAvailable:" {kb = $2} $1 == "size" {size = $3} $1 == "c_min" {min = $3}
       END {if (size > min) kb += (size - min) / 1024; printf "%d\n", kb / 1024}' /proc/meminfo "$arc"
}

wait_healthy() { # SERVICE SECONDS
  local id state end=$((SECONDS + $2))
  id=$(qa_container "$1")
  while :; do
    state=$(dk inspect --type container --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$id")
    case "$state" in
      "running healthy") return 0 ;;
      running*|created*) ;;
      *) break ;;
    esac
    [ "$SECONDS" -lt "$end" ] || break
    sleep 2
  done
  if [ "$MODE" = normal ]; then
    say "$1 is not healthy ($state). Its last lines:" >&2
    dk logs --tail 25 "$id" 2>&1 | sed 's/^/  | /' >&2
  else
    say "$1 is not healthy ($state)." >&2
    dk logs --tail 25 "$id" >> "$ROOT/stack/$PRIVATE" 2>&1
    say_private >&2
  fi
  return 1
}

# An error about personal data can quote it. It goes to a file in the dataset, which
# a rollback removes with the data, and not to a screen that may be shared.
say_private() { say "The messages may name people, so they are only in $ROOT/stack/$PRIVATE. Do not share that file."; }

start_stack() {
  local service
  write_env
  guard_config
  write_state
  # --pull never: every image was fetched by name above.
  qa_compose up -d --pull never --remove-orphans --quiet-pull 2>&1 | sed 's/^/  /' || die "compose could not start QA. Run down, then up again"
  for service in $(services | tr , ' '); do
    wait_healthy "$service" 300 || die "QA did not become healthy. See: qa-stack.sh logs"
  done
  SCHEMA=$(database_schema) || die "the QA database does not answer. See: qa-stack.sh logs db"
  write_state
}

# Stops and removes QA's containers and networks, one by one and by id. Compose's
# own `down` would need the files of whatever ran last, which a half-finished run
# may not have.
take_down() {
  local id name service state
  stop_containers
  while read -r id name service state <&3; do
    # A helper removes itself.
    dk rm "$id" >/dev/null 2>&1 || [ "$service" = helper ] || die "could not remove $name"
  done 3< "$TMP/mine"
  guards mine --facts "$TMP/facts" networks > "$TMP/mine"
  while read -r id name <&3; do
    dk network rm "$id" >/dev/null || die "could not remove the network $name"
  done 3< "$TMP/mine"
}

# Leaves the list in $TMP/mine.
stop_containers() {
  local id name service state
  # The answer to a prompt may have taken a while, so ask again whose is whose.
  guard_host
  guards mine --facts "$TMP/facts" containers > "$TMP/mine"
  while read -r id name service state <&3; do
    case "$state" in
      exited|created|dead) ;;
      *) dk stop "$id" >/dev/null || [ "$service" = helper ] || die "could not stop $name" ;;
    esac
  done 3< "$TMP/mine"
}

own_snapshots() { zfs list -H -t snapshot -o name -s createtxg -d 1 "$DATASET" | awk -v p="$DATASET@" 'index($0, p) == 1'; }

snapshot_name() {
  [[ "${1:-}" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die "a snapshot name is 1 to 40 lower-case letters, digits and dashes"
  printf '%s@%s-%s' "$DATASET" "$SNAP" "$1"
}

destroy_snapshot() {
  # Exactly one snapshot of exactly this dataset.
  [[ "$1" == "$DATASET@"* && "$1" != *[,%]* ]] || die "refusing to delete $1"
  zfs destroy "$1" || die "could not delete the snapshot $1"
}

print_versions() {
  local part
  say "Commit    $COMMIT"
  say "Schema    V$SCHEMA"
  for part in api web egress; do
    if [ "$part" = egress ] && ! has_egress; then continue; fi
    say "$(printf '%-9s ' "$part")$(dk image inspect --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}{{.Id}} (built here, never published){{end}}' "$IMAGES-$part:$COMMIT")"
  done
  say "database  $POSTGRES_IMAGE"
}

# Does the host guard (scripts/host/egress-guard.sh) cover QA's networks? It covers
# only the projects it is told about, and is looked at here, never changed.
host_guard() {
  local rules id name open=""
  collect_facts
  guards mine --facts "$TMP/facts" networks > "$TMP/mine"
  [ -s "$TMP/mine" ] || return 0
  if ! rules=$(iptables -w 5 -S BV-GUARD 2>/dev/null); then
    say "Host guard: none on this server. QA can reach your home network (DEPLOY.md, section 9)."
    return 0
  fi
  while read -r id name <&3; do
    grep -Fq -- "-i br-${id:0:12} " <<<"$rules" || open+=" $name"
  done 3< "$TMP/mine"
  if [ -z "$open" ]; then say "Host guard: covers QA's networks"; return 0; fi
  say "WARNING: the host guard does not cover$open."
  say "  If its BV_PROJECTS names $PROJECT, it does so within a minute: see status. If not, see README.md."
}

# --- Commands -------------------------------------------------------------------------------

cmd_check() {
  local missing=0 v tool
  ok() { printf 'OK       %s\n' "$*"; }
  bad() { printf 'MISSING  %s\n' "$*"; missing=1; }
  # try DESCRIPTION COMMAND...: in a subshell, so that a refusal is one line here.
  try() {
    local what=$1 out
    shift
    if out=$( (trap - EXIT; "$@") 2>&1 ); then ok "$what"; else bad "$what"; printf '%s\n' "$out" | sed 's/^/           /'; fi
  }
  try "running as root" guard_root
  try "only root can change these scripts" guard_files
  for tool in docker zfs python3 curl flock findmnt ip ss awk sed comm install; do
    command -v "$tool" >/dev/null || bad "the program $tool"
  done
  ok "bash ${BASH_VERSION%%(*}"
  v=$(awk --version 2>/dev/null || awk -W version 2>&1) || true
  ok "awk: $(head -n 1 <<<"$v")"
  ok "$(python3 -I --version 2>&1)"
  if v=$(dk version --format '{{.Server.Version}}' 2>/dev/null); then ok "Docker $v"; else bad "Docker does not answer"; fi
  v=$(dk compose version --short 2>/dev/null) || v=0
  v=${v#v}
  if [ "$(printf '%s\n' 2.24.4 "$v" | sort -V | head -n 1)" = 2.24.4 ]; then ok "Compose $v"
  else bad "Compose 2.24.4 or later (this is $v)"; fi
  if v=$(zfs version 2>/dev/null); then ok "ZFS $(head -n 1 <<<"$v")"; else bad "ZFS does not answer"; fi
  v=$(free_memory_mb)
  v=$((v + $(own_memory_mb)))
  if [ "$v" -ge "$MIN_MEMORY_MB" ]; then ok "free memory: $v MB"; else bad "free memory: $v MB, QA wants $MIN_MEMORY_MB MB"; fi

  if [ ! -e "$CONF" ]; then
    say
    say "QA is not set up yet. Checking the default port and subnet:"
    try "port $PORT and subnet $SUBNET are free" guard_host starting
    [ "$missing" = 0 ] || return 1
    say
    say "Next: create an empty dataset for QA (README.md), then: bash qa-stack.sh init --dataset <pool>/<name>"
    return 0
  fi
  v=$missing
  try "the settings file" guard_settings
  [ "$missing" = "$v" ] || return 1
  read_values "$CONF" "DATASET $RE_DATASET" "PORT $RE_PORT" "SUBNET $RE_SUBNET"
  try "the dataset $DATASET" guard_dataset
  [ "$missing" = "$v" ] || return 1
  guard_dataset
  try "it is marked as the QA dataset" guard_mark
  try "it contains no other dataset" guard_alone
  try "its folders are plain folders" guard_folders
  try "names, port, subnets and folder are QA's alone" guard_host starting
  try "enough memory and disk" check_room
  [ "$missing" = 0 ]
}

cmd_init() {
  local entries property
  DATASET=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dataset) DATASET=${2:?--dataset needs a name}; shift ;;
      --port) PORT=${2:?--port needs a number}; shift ;;
      --subnet) SUBNET=${2:?--subnet needs a range}; shift ;;
      *) usage ;;
    esac
    shift
  done
  [ -n "$DATASET" ] || usage
  guard_root
  guard_files
  guard_values
  guard_lock
  [ ! -e "$CONF" ] || die "QA is set up already ($CONF). To start over, run destroy first"
  guard_dataset
  guard_alone
  guard_folders
  property=$(zfs get -H -o value,source "$PROPERTY" "$DATASET")
  if [ "$property" != $'qa\tlocal' ]; then
    # The first time: only an empty dataset without history can become QA's.
    entries=$(find "$ROOT" -mindepth 1 -maxdepth 1 -print -quit)
    [ -z "$entries" ] || die "$DATASET is not empty. QA needs a new, empty dataset of its own"
    [ -z "$(own_snapshots)" ] || die "$DATASET has snapshots, so it is not new. QA needs a new, empty dataset of its own"
  fi
  guard_host starting
  OTHERS=$(guards fingerprint --facts "$TMP/facts")
  CHANGING=init
  # Marked first: a run that is cut short after this can simply be repeated.
  zfs set "$PROPERTY=qa" "$DATASET" || die "could not mark $DATASET"
  guard_mark
  { chown root:root "$ROOT" && chmod 0700 "$ROOT"; } \
    || die "could not make $ROOT root-only. Create the dataset again with the Generic preset"
  make_folders
  make_secrets
  printf '%s\n' "# Written by qa-stack.sh init. To change it: destroy, then init again." \
    "DATASET=$DATASET" "PORT=$PORT" "SUBNET=$SUBNET" > "$CONF.new"
  mv "$CONF.new" "$CONF"
  say "QA is set up in $DATASET, port $PORT, subnet $SUBNET."
  say "Next: bash qa-stack.sh up <commit-sha>"
}

cmd_up() {
  local sha=${1:-} newest
  [ $# -eq 1 ] || usage
  [[ "$sha" =~ ^$RE_SHA$ ]] || die "give the full commit SHA: 40 characters, lower case"
  begin up starting
  guard_test_over
  check_room
  started
  COMMIT=$sha
  pin_postgres
  say "Fetching the images and the compose file of $COMMIT"
  fetch_commit
  newest=$(image_schema "$COMMIT") || die "could not tell which migrations this commit's image has"
  if [ -n "$SCHEMA" ] && [ "$newest" -lt "$SCHEMA" ]; then
    finished
    die "QA's database is at V$SCHEMA and this commit only knows V$newest. Roll back to a snapshot from before the newer version first"
  fi
  # Written before the start: if this is cut short, the migrations may have run.
  SCHEMA=$newest
  make_folders
  # An older version ran as root and left its files with root (DEPLOY.md §10).
  if has_egress; then chown -hR 568:568 "$ROOT/data/uploads" "$ROOT/data/logs/nginx" "$ROOT/data/logs/api"; fi
  say "Starting QA"
  start_stack
  finished
  print_versions
  host_guard
  say_where
}

say_where() {
  case "$MODE" in
    normal) say "QA is running on port $PORT of this server (http, home network only)." ;;
    sealed) say "QA is running on port $PORT, for this server itself only." ;;
    sealed-lan) say "QA is running on port $PORT of this server (http, home network only)." ;;
  esac
  if [ -n "$TERMS_VERSION" ]; then say_terms; fi
  say_personal
}
say_personal() {
  [ "$MODE" != normal ] || return 0
  say "QA HOLDS PERSONAL DATA, copied from the live site. Nothing can leave it: barcode"
  say "lookups do not work. To remove the data: bash qa-stack.sh rollback before-load"
}

# Not in print_versions: that goes into the report, and the address may name a site.
say_terms() {
  if [ -n "$TERMS_VERSION" ]; then say "Terms     version $TERMS_VERSION, $TERMS_URL"; else say "Terms     not asked"; fi
}

cmd_terms() {
  local version=${1:-} url=${2:-} running=0
  [[ $# -eq 1 || $# -eq 2 ]] || usage
  case "${version,,}" in
    on) usage ;;
    off) [ $# -eq 1 ] || usage; version="" ;;
    *)
      [[ "$version" =~ ^($RE_TERMS_VERSION)$ ]] || die "the version must be 1 to 32 letters, digits, dots, underscores or dashes, and not start with a dash"
      if [ $# -eq 2 ]; then
        [[ "$url" =~ ^($RE_TERMS_URL)$ ]] || die "the address must be a plain http or https address, such as $TERMS_PAGE"
      fi ;;
  esac
  begin terms starting
  guard_test_over
  [ -n "$COMMIT" ] || die "first run: bash qa-stack.sh up <commit-sha>"
  if [ -z "$version" ]; then TERMS_URL=""; else TERMS_URL=${url:-${TERMS_URL:-$TERMS_PAGE}}; fi
  TERMS_VERSION=$version
  guards mine --facts "$TMP/facts" containers > "$TMP/mine"
  if grep -q ' running$' "$TMP/mine"; then running=1 && check_memory; fi
  write_env
  guard_config
  started
  if [ "$running" = 1 ]; then
    say "Starting QA with the new setting"
    fetch_commit
    start_stack
  else
    write_state
  fi
  finished
  say_terms
  if [ "$running" = 0 ]; then say "QA is stopped. This counts from the next up."; fi
  say_personal
}

cmd_status() {
  guard_root
  guard_files
  guard_settings
  guard_dataset
  guard_mark
  collect_facts
  read_state
  if [ -e "$UNFINISHED" ] && [ "$(head -c 4 "$UNFINISHED")" != test ]; then say "NOTE: the last '$(head -c 40 "$UNFINISHED")' did not finish. Run it again."; fi
  if [ -n "$COMMIT" ]; then print_versions; else say "QA has never been started."; fi
  say "Port      $PORT"
  say_terms
  say_personal
  if grep -Fxq -- "$DATASET@$SNAP-test-start" <<<"$(own_snapshots)"; then say "NOTE: a test did not finish. Run: bash qa-stack.sh test --restore"; fi
  say "Containers:"
  guards mine --facts "$TMP/facts" containers | awk '{printf "  %-14s %s\n", $2, $4; n++} END {if (!n) print "  none"}'
  host_guard
  say "Snapshots:"
  own_snapshots | awk -v p="$DATASET@" '{print "  " substr($0, length(p) + 1); n++} END {if (!n) print "  none"}'
}

cmd_logs() {
  local service
  case "${1:-}" in
    ''|api) service=backend ;;
    db) service=postgres ;;
    web) service=frontend ;;
    egress) service=egress ;;
    *) usage ;;
  esac
  guard_root
  guard_files
  dk logs --tail 200 "$(qa_container "$service")"
}

cmd_down() {
  [ $# -eq 0 ] || usage
  begin down
  started
  take_down
  finished
  say "QA is stopped. Its data is kept in $DATASET."
}

cmd_snapshot() {
  local snap
  [ $# -eq 1 ] || usage
  begin snapshot
  guard_test_over
  snap=$(snapshot_name "$1")
  [[ "$1" != test-* && "$1" != before-load ]] || die "the names test-... and before-load are QA's own. Choose another"
  zfs snapshot "$snap" || die "could not take the snapshot"
  say "Snapshot $1 taken: database, photos, logs and version together."
}

cmd_rollback() {
  local snap newer now
  [ $# -eq 1 ] || usage
  begin rollback starting
  snap=$(snapshot_name "$1")
  # Captured first: `| grep -q` would end the pipe early, which pipefail reports as a failure.
  newer=$(own_snapshots)
  grep -Fxq -- "$snap" <<<"$newer" || die "there is no snapshot $1. See: qa-stack.sh status"
  # Asked first: QA is started afterwards, and the data must not go back for nothing.
  check_memory
  newer=$(newer_than "$snap")
  say "This returns the whole QA dataset to the snapshot $1. Everything in QA since then is lost."
  if [ -n "$newer" ]; then
    say "ZFS can only do that by deleting these newer snapshots of $DATASET:"
    printf '  %s\n' "${newer//$'\n'/$'\n  '}"
  fi
  guard_typed "$1" "Type the snapshot's name to go on:"
  started
  roll_back_to "$snap" "$newer"
  read_state
  if [ -n "$COMMIT" ]; then
    say "Starting QA as it was"
    fetch_commit
    start_stack
    print_versions
    host_guard
    say_personal
  else
    say "No version had been started when it was taken, so QA is not started now."
  fi
  # Used up: the personal data is gone, and the next load-dump takes a new one.
  if [ "$1" = before-load ]; then destroy_snapshot "$snap"; fi
  finished
  say "QA is back at the snapshot $1."
}
# After a test that was cut short, QA holds the test's data. Nothing builds on that.
guard_test_over() {
  local all
  all=$(own_snapshots)
  if grep -Fxq -- "$DATASET@$SNAP-test-start" <<<"$all"; then
    die "the last test did not finish. First run: bash qa-stack.sh test --restore"
  fi
}
newer_than() { own_snapshots | awk -v s="$1" 'found; $0 == s {found = 1}'; }

# roll_back_to SNAPSHOT "NEWER SNAPSHOTS, AS SHOWN"
roll_back_to() {
  local s
  take_down
  # Asked again, now that it matters.
  guard_dataset
  guard_mark
  guard_alone
  [ "$(newer_than "$1")" = "$2" ] || die "the list of newer snapshots has changed. Run rollback again"
  while IFS= read -r s <&3; do
    [ -z "$s" ] || destroy_snapshot "$s"
  done 3<<<"$2"
  # No flags: ZFS itself refuses if anything newer is left.
  zfs rollback "$1" || die "ZFS could not roll back"
}

cmd_destroy() {
  local s snapshots
  [ $# -eq 0 ] || usage
  guard_root
  guard_files
  guard_settings
  if ! zfs list -H -o name "$DATASET" >/dev/null 2>&1 && zfs list -H -o name "${DATASET%%/*}" >/dev/null 2>&1; then
    guard_lock
    collect_facts
    [ -z "$(guards mine --facts "$TMP/facts" containers)" ] || die "$DATASET is gone but QA containers are still there. Remove them by hand"
    rm -f -- "$CONF" "$UNFINISHED"
    say "$DATASET is gone already. Removed the settings file."
    return 0
  fi
  begin destroy
  snapshots=$(own_snapshots)
  say "This deletes the QA copy for good:"
  say "  its containers and networks"
  say "  the dataset $DATASET with the QA database, photos, logs, dumps and secrets"
  say "  $(grep -c . <<<"$snapshots" || true) snapshot(s) of that dataset"
  guard_typed "$DATASET" "Type the dataset's name to go on:"
  started
  cd /
  take_down
  guard_dataset
  guard_mark
  guard_alone
  [ "$(own_snapshots)" = "$snapshots" ] || die "the list of snapshots has changed. Run destroy again"
  while IFS= read -r s <&3; do
    [ -z "$s" ] || destroy_snapshot "$s"
  done 3<<<"$snapshots"
  # No flags: ZFS itself refuses if anything else depends on it.
  zfs destroy "$DATASET" || die "ZFS could not delete $DATASET. Close every shell that is inside its folder and run destroy again"
  rm -f -- "$CONF"
  finished
  say "QA is gone. The images stay on disk; 'docker images' lists them."
}

main() {
  local cmd=${1:-}
  [ -n "$cmd" ] || usage
  shift
  TMP=$(mktemp -d)
  trap at_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  case "$cmd" in
    check|init|up|status|logs|down|snapshot|rollback|terms|destroy) "cmd_$cmd" "$@" ;;
    seed|test|load-dump)
      # Read only once it is known that nobody else could have written it.
      guard_root
      guard_files
      # shellcheck source=scripts/qa/qa-checks.sh
      . "$HERE/qa-checks.sh"
      "cmd_${cmd/-/_}" "$@" ;;
    *) usage ;;
  esac
}

main "$@"
