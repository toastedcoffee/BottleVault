#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# qa-checks.sh — the seed, load-dump and test commands of qa-stack.sh
#
# Not run by hand: qa-stack.sh reads it after its own checks, and it uses that
# script's functions.
# shellcheck disable=SC2154  # HERE, ROOT, TMP and others come from qa-stack.sh

# The last build before the first migration this repository added for the beta
# (schema V9): what an upgrade starts from, unless --from names another.
readonly OLD_COMMIT=1e501dc821ad81e39663cb270487116971b28a4d
readonly REPORTS=$HERE/reports
readonly OPS_SCRIPTS=(invite.sh suspend-user.sh revoke-sessions.sh delete-user.sh catalog-review.sh
  ops/match-ip.sh ops/nightly-pg-dump.sh ops/rotate-web-logs.sh ops/security-digest.sh ops/count-web-countries.sh)

# --- Talking to QA -------------------------------------------------------------------------

client() { # COMMAND...
  clean python3 -I "$HERE/qa_client.py" "$@" --port "$PORT" --accounts "$ROOT/stack/accounts.json"
}
# sql DATABASE [psql options]: the statement comes on standard input.
sql() {
  local db=$1
  shift
  dk exec -i "$(qa_container postgres)" psql -X -q -U bottlevault -d "$db" -v ON_ERROR_STOP=1 -tA "$@"
}
ask() { sql bottlevault <<<"$1"; }

# The ops scripts of the commit that runs, as DEPLOY.md §11 has them fetched.
fetch_ops() {
  local f code dir=$ROOT/stack/commits/$COMMIT/ops-scripts
  [ ! -d "$dir" ] || return 0
  rm -rf -- "$dir.new"
  mkdir -p "$dir.new/scripts/ops"
  for f in "${OPS_SCRIPTS[@]}"; do
    code=0
    curl -q -fsSL --proto '=https' --max-time 60 -o "$dir.new/scripts/$f" "$REPO_RAW/$COMMIT/scripts/$f" 2>"$TMP/curl" || code=$?
    # 22 is curl's code for an answer such as 404: this commit does not have it.
    if [ "$code" = 22 ]; then rm -f -- "$dir.new/scripts/$f"
    elif [ "$code" != 0 ]; then die "could not fetch scripts/$f"; fi
  done
  mv -T "$dir.new" "$dir"
}
ops_path() { printf '%s/stack/commits/%s/ops-scripts/scripts/%s' "$ROOT" "$COMMIT" "$1"; }
needs_script() { [ -f "$(ops_path "$1")" ] || skip "this commit has no $1"; }

# Lines of a script that name a live container other than as a default that a
# variable replaces.
live_names_in() { grep -nE 'bottlevault-(db|api|web|egress|tunnel)' "$1" | grep -vE '^[0-9]+: *#|:-bottlevault-(db|api|web|egress)\}' || true; }

# run_ops SCRIPT ARGUMENTS...: with every container name set to QA's, and with a
# `docker` in front of the real one that knows no other container.
run_ops() {
  local script=$1 real id name shim found allow=()
  shift
  [ -z "$(live_names_in "$(ops_path "$script")")" ] || die "$script names a live container. Not run"
  real=$(command -v docker)
  collect_facts
  guards mine --facts "$TMP/facts" containers > "$TMP/mine.ops"
  while read -r id name _ <&3; do allow+=("$name=$id"); done 3< "$TMP/mine.ops"
  # Where a folder is mounted noexec, bash passes over the filter without a word and
  # takes the real docker. So ask bash which one it would run.
  for shim in "$TMP/shim" "$ROOT/stack/shim"; do
    mkdir -p "$shim"
    {
      printf '#!/bin/sh\nexec python3 -I %q %q' "$HERE/qa_shim.py" "$real"
      printf ' %q' "${allow[@]}"
      printf ' -- "$@"\n'
    } > "$shim/docker"
    chmod 700 "$shim/docker"
    found=$(clean PATH="$shim:$PATH" bash -c 'command -v docker') || found=""
    [ "$found" != "$shim/docker" ] || break
  done
  [ "$found" = "$shim/docker" ] || die "programs cannot run from $TMP or $ROOT, so nothing would keep $script away from the live stack. Not run"
  clean PATH="$shim:$PATH" TMPDIR="$TMP" DB_CONTAINER=bv-qa-db API_CONTAINER=bv-qa-api \
    WEB_CONTAINER=bv-qa-web EGRESS_CONTAINER=bv-qa-egress bash "$(ops_path "$script")" "$@"
}

# An invite code where the site wants one, or nothing.
invite_code() { # [EMAIL]
  local code
  [ "$(client mode)" = invite ] || return 0
  fetch_ops
  code=$(run_ops invite.sh create ${1:+--email "$1"} | sed -n 's/^ *Code: //p')
  [ -n "$code" ] || die "invite.sh gave no code"
  printf '%s' "$code"
}
# One more made-up account.
register() { # [EMAIL]
  local code
  code=$(invite_code "$@") || return 1
  client register ${1:+--email "$1"} <<<"$code"
}

# --- Comparing data ------------------------------------------------------------------------

# One query for each column there is now: its rows, and a checksum of its values in
# the order of the rows. Asked again later, it shows which columns changed. Sessions
# come and go, so they are left out.
column_queries() { # DATABASE
  sql "$1" <<'SQL'
SELECT format('SELECT %L, count(*), md5(coalesce(string_agg(md5(coalesce((%s)::text, ''~'')), '''' ORDER BY %s), '''')) FROM %I;',
  c.table_name || '.' || c.column_name,
  -- V11 stores addresses in lower case without spaces around them.
  CASE WHEN c.table_name = 'users' AND c.column_name = 'email' THEN 'lower(trim(email))' ELSE quote_ident(c.column_name) END,
  CASE WHEN EXISTS (SELECT 1 FROM information_schema.columns i WHERE i.table_schema = 'public'
                    AND i.table_name = c.table_name AND i.column_name = 'id') THEN 'id' ELSE '1' END,
  c.table_name)
FROM information_schema.columns c JOIN information_schema.tables t USING (table_schema, table_name)
WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
  AND c.table_name NOT IN ('flyway_schema_history', 'refresh_tokens')
ORDER BY c.table_name, c.ordinal_position;
SQL
}
# changed_columns BEFORE AFTER: the names of the columns that differ.
changed_columns() { comm -3 <(sort "$1") <(sort "$2") | tr -d '\t' | cut -d'|' -f1 | sort -u; }
row_counts() { # DATABASE
  sql "$1" <<<"SELECT 'users ' || (SELECT count(*) FROM users) || ', brands ' || (SELECT count(*) FROM brands)
    || ', products ' || (SELECT count(*) FROM products) || ', bottles ' || (SELECT count(*) FROM bottles)"
}
# Photos from before V13 are encoded again in the background, once, at the start.
wait_for_photos() {
  local left end=$((SECONDS + 90))
  while [ "$SECONDS" -lt "$end" ]; do
    left=$(ask "SELECT count(*) FROM bottles b WHERE image_path IS NOT NULL AND to_jsonb(b) ? 'image_bytes' AND to_jsonb(b)->>'image_bytes' IS NULL")
    [ "$left" != 0 ] || return 0
    sleep 2
  done
  die "$left photos were not encoded again"
}

# --- seed -------------------------------------------------------------------------------------

cmd_seed() {
  local n
  [ $# -eq 0 ] || usage
  begin seed
  guard_test_over
  [ "$MODE" = normal ] || die "QA holds personal data. Made-up accounts do not belong beside it"
  qa_container frontend >/dev/null
  started
  for n in 1 2 3; do register || die "could not make account $n"; done
  finished
  say "Their addresses and passwords are in $ROOT/stack/accounts.json"
}

# --- load-dump ----------------------------------------------------------------------------------

cmd_load_dump() {
  local file="" agreed=0 lan=0 magic
  while [ $# -gt 0 ]; do
    case "$1" in
      --contains-personal-data) agreed=1 ;;
      --lan) lan=1 ;;
      -*) usage ;;
      *) [ -z "$file" ] || usage; file=$1 ;;
    esac
    shift
  done
  if [ -z "$file" ]; then
    say "This script never reads the live database. To make a dump of it yourself, run:"
    say
    say "  (umask 077; docker exec bottlevault-db pg_dump -U bottlevault -d bottlevault -Fc > $HERE/live.dump)"
    say
    say "Then: bash qa-stack.sh load-dump $HERE/live.dump --contains-personal-data"
    return 0
  fi
  [ "$agreed" = 1 ] || die "a dump of the live site holds people's addresses and notes. Add --contains-personal-data if that is what you want"
  [[ -f "$file" && ! -L "$file" && -r "$file" ]] || die "there is no plain file $file"
  file=$(readlink -f "$file")
  magic=$(head -c 5 "$file" | tr -d '\0')
  [ "$magic" = PGDMP ] || die "$file is not a dump in pg_dump's custom format (-Fc)"
  begin load-dump starting
  guard_test_over
  [ -n "$COMMIT" ] || die "first run: bash qa-stack.sh up <commit-sha>"
  if [ "$MODE" != normal ] && [ "$(head -c 40 "$UNFINISHED" 2>/dev/null)" != load-dump ]; then
    die "QA holds personal data already. First run: bash qa-stack.sh rollback before-load"
  fi
  check_room
  say "This replaces QA's database with the one in $file."
  say "QA is closed off first, so that nothing can leave it. The live photos are not copied."
  guard_typed "PERSONAL DATA" "Type PERSONAL DATA to go on:"
  if [ "$MODE" = normal ]; then
    # Left by a run that was cut short before anything was loaded.
    if grep -Fxq -- "$DATASET@$SNAP-before-load" <<<"$(own_snapshots)"; then
      [ "$(head -c 40 "$UNFINISHED" 2>/dev/null)" = load-dump ] \
        || die "there is a snapshot before-load already. First run: bash qa-stack.sh rollback before-load"
      destroy_snapshot "$DATASET@$SNAP-before-load"
    fi
    started
    zfs snapshot "$DATASET@$SNAP-before-load" || die "could not take the snapshot"
  fi
  started
  # The mark comes before the data. From here on every start is a sealed one.
  if [ "$lan" = 1 ]; then MODE=sealed-lan; else MODE=sealed; fi
  write_state
  take_down
  say "Starting QA closed off"
  fetch_commit
  start_stack
  guard_sealed
  swap_database "$file"
  finished
  say_where
  say "Delete the dump when you no longer need it: rm $file"
}

# Tried from inside, before any personal data is there: neither container reaches
# the internet, by address or through the proxy.
guard_sealed() {
  local service target
  for service in frontend backend; do
    for target in https://1.1.1.1/ http://1.1.1.1/ http://9.9.9.9/; do
      if dk exec "$(qa_container "$service")" wget -q -T 4 -O /dev/null "$target" >/dev/null 2>&1; then
        take_down
        die "the $service container can reach the internet. QA was stopped and nothing was loaded"
      fi
    done
  done
}

# Loads a dump into a new database and swaps the names, as DEPLOY.md §6 has it.
swap_database() { # FILE
  local api db dumped known
  api=$(qa_container backend) db=$(qa_container postgres)
  dk stop "$api" >/dev/null || die "could not stop the API"
  dk exec "$db" dropdb -U bottlevault --if-exists bottlevault_restore 2>/dev/null || die "could not remove an earlier attempt"
  dk exec "$db" createdb -U bottlevault -T template0 bottlevault_restore || die "could not make a new database"
  dk exec -i "$db" pg_restore -U bottlevault -d bottlevault_restore --no-owner --single-transaction < "$1" 2>> "$ROOT/stack/$PRIVATE" \
    || { say_private >&2; die "the dump could not be restored"; }
  dumped=$(sql bottlevault_restore <<<"select version from flyway_schema_history where success order by installed_rank desc limit 1")
  known=$(image_schema "$COMMIT")
  [ -n "$dumped" ] || die "the dump is not a BottleVault database"
  [ "$dumped" -le "$known" ] || die "the dump is at V$dumped and this commit only knows V$known. First run: rollback before-load. Then up with a newer commit, then load-dump again"
  column_queries bottlevault_restore > "$TMP/queries"
  sql bottlevault_restore < "$TMP/queries" > "$TMP/before"
  say "In the dump, V$dumped: $(row_counts bottlevault_restore)"
  sql postgres <<'SQL' || die "could not swap the databases"
DROP DATABASE IF EXISTS bottlevault_old;
BEGIN;
ALTER DATABASE bottlevault RENAME TO bottlevault_old;
ALTER DATABASE bottlevault_restore RENAME TO bottlevault;
COMMIT;
DROP DATABASE bottlevault_old;
SQL
  dk start "$api" >/dev/null || die "could not start the API"
  wait_healthy backend 600 || die "the API did not start on the restored data. See: qa-stack.sh logs"
  SCHEMA=$(database_schema) || die "the QA database does not answer"
  write_state
  sql bottlevault < "$TMP/queries" > "$TMP/after" || die "a column of the dump is gone after the upgrade"
  say "After the upgrade, V$SCHEMA: $(row_counts bottlevault)"
  dumped=$(changed_columns "$TMP/before" "$TMP/after" | tr '\n' ' ')
  say "Columns whose values changed: ${dumped:-none}"
}

# --- test ------------------------------------------------------------------------------------------

declare -A RESULT=()
REPORT="" DETAILS="" TARGET="" FROM="" FAILED=0

# Nothing that names this server, a person or a secret goes into the report.
scrub() {
  local text pool=${DATASET%%/*} host
  text=$(cat)
  host=$(uname -n)
  text=${text//"$ROOT"/<qa folder>}
  text=${text//"$HERE"/<scripts folder>}
  text=${text//"$DATASET"/<qa dataset>}
  text=${text//"$TMP"/<temporary folder>}
  text=${text//"/$pool/"/"/<pool>/"}
  text=${text//"$pool/"/"<pool>/"}
  if [ "${#host}" -ge 3 ]; then text=${text//"$host"/<server>}; fi
  sed -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+\.[A-Za-z0-9.-]+/<address>/g
    s/(^|[^0-9.])([0-9]{1,3}\.){3}[0-9]{1,3}(\/[0-9]+)?/\1<ip>/g
    s/([0-9a-fA-F]{1,4}:){3,}[0-9a-fA-F:]*/<ip>/g
    s/(^|[^0-9a-f:])[0-9a-f]{41,}/\1<secret>/g' <<<"$text"
}
report() { printf '%s\n' "$*" | scrub | tee -a "$REPORT"; }

# In a step: ends it as SKIPPED.
skip() { printf 'SKIP: %s\n' "$*" >&2; exit 77; }
# In a step: a line for the report, whatever the result.
note() { printf 'NOTE: %s\n' "$*"; }

# step NAME "DESCRIPTION" "NAMES OF STEPS IT NEEDS" FUNCTION
# Runs in a process of its own, so that a failure ends the step and not the test.
step() {
  local name=$1 what=$2 n rc=0 out=$TMP/step.out start=$SECONDS verdict why=""
  for n in $3; do
    if [ "${RESULT[$n]:-}" != PASS ]; then
      RESULT[$name]=SKIPPED
      report "SKIPPED  $what: an earlier check it builds on $([ "${RESULT[$n]:-}" = SKIPPED ] && echo 'was skipped' || echo 'did not pass')"
      return 0
    fi
  done
  set +e
  (
    set -e
    # Its own exit must not look like the end of the whole run.
    trap - EXIT
    read_state
    "$4"
  ) > "$out" 2>&1 < /dev/null
  rc=$?
  set -e
  { printf '\n=== %s (exit %s)\n' "$what" "$rc"; cat "$out"; } >> "$DETAILS"
  case "$rc" in
    0) verdict=PASS ;;
    77) verdict=SKIPPED why=": $(sed -n 's/^SKIP: //p' "$out" | tail -n 1)" ;;
    *) verdict=FAIL FAILED=1 why=": $({ grep -v '^NOTE: ' "$out" || true; } | sed '/^ *$/d' | tail -n 1 | cut -c 1-300)" ;;
  esac
  RESULT[$name]=$verdict
  report "$(printf '%-8s' "$verdict") $what ($((SECONDS - start)) s)$why"
  while IFS= read -r n; do report "         $n"; done < <(sed -n 's/^NOTE: //p' "$out")
  read_state
}

start_version() { # COMMIT: on whatever data is there
  COMMIT=$1
  fetch_commit
  SCHEMA=$(image_schema "$COMMIT") || die "could not tell which migrations this commit's image has"
  start_stack
}

t_old() {
  mv "$ROOT/data" "$ROOT/data-before-test"
  rm -f -- "$ROOT/stack/accounts.json"
  make_folders
  COMMIT=$FROM
  fetch_commit
  if ! has_egress; then
    # As the old containers, which ran as root, left them.
    rmdir "$ROOT/data/logs/api"
    chown 0:0 "$ROOT/data/uploads" "$ROOT/data/logs/nginx"
  fi
  start_version "$FROM"
  note "commit $FROM, schema V$SCHEMA. It runs under its own compose file, because its images cannot run under the new one"
}
t_old_seed() {
  register; register; register
  # An address as an old version could store it.
  ask "UPDATE users SET email = ' QA-' || upper(substr(email, 4)) WHERE id = (SELECT id FROM users ORDER BY created_at LIMIT 1)"
  column_queries bottlevault > "$TMP/queries"
  sql bottlevault < "$TMP/queries" > "$TMP/old"
  row_counts bottlevault
}
t_old_snapshot() {
  # Recorded again: what the snapshot holds is what counts.
  sql bottlevault < "$TMP/queries" > "$TMP/old"
  zfs snapshot "$DATASET@$SNAP-test-old"
}

# DEPLOY.md §10, steps 1 to 8.
upgrade() {
  local folder before
  before=$(ask "SELECT max(installed_rank) FROM flyway_schema_history")
  dk exec "$(qa_container postgres)" pg_dump -U bottlevault -d bottlevault -Fc > "$ROOT/dumps/before-upgrade.dump"
  [ -s "$ROOT/dumps/before-upgrade.dump" ] || die "the backup is empty"
  # Stopped, not removed: compose must replace the old networks by itself.
  stop_containers
  mkdir -p "$ROOT/data/logs/api"
  chown -hR 568:568 "$ROOT/data/uploads" "$ROOT/data/logs"
  COMMIT=$TARGET
  fetch_commit
  for folder in uploads logs/nginx logs/api; do
    dk run --rm --pull never --network none -u 568:568 --cap-drop ALL --label "com.docker.compose.project=$PROJECT" \
      --label bottlevault.qa.helper=1 --name "$PROJECT-helper-$$" -v "$ROOT/data/$folder:/probe" \
      --entrypoint sh "$IMAGES-api:$TARGET" -c 'touch /probe/.w && rm /probe/.w' || die "user 568 cannot write data/$folder"
  done
  start_version "$TARGET"
  note "migrations applied: $(ask "SELECT coalesce(string_agg('V' || version, ' ' ORDER BY installed_rank), 'none') FROM flyway_schema_history WHERE success AND installed_rank > $before")"
}
t_upgrade() { upgrade; }
t_migrations() {
  local newest bad
  newest=$(image_schema "$TARGET")
  [ "$SCHEMA" = "$newest" ] || die "the database is at V$SCHEMA and the image has V$newest"
  bad=$(ask "SELECT count(*) FROM flyway_schema_history WHERE NOT success")
  [ "$bad" = 0 ] || die "$bad migrations failed"
}
t_same_data() {
  local changed
  wait_for_photos
  sql bottlevault < "$TMP/queries" > "$TMP/new" || die "a column of the old version is gone"
  # Encoding a photo again gives it a new name.
  changed=$(changed_columns "$TMP/old" "$TMP/new" | grep -vxE 'bottles\.(image_path|updated_at)' | tr '\n' ' ') || true
  [ -z "$changed" ] || die "these columns changed: $changed"
  note "$(wc -l < "$TMP/queries") columns compared"
}
t_photos() { client photos; note "$(client photos)"; }

t_rollback() {
  local before after
  before=$(cut -d'|' -f1-3 "$TMP/old" | sort | sha256sum)
  client add
  after=$(ask 'SELECT count(*) FROM bottles')
  roll_back_to "$DATASET@$SNAP-test-old" "$(newer_than "$DATASET@$SNAP-test-old")"
  read_state
  [ "$COMMIT" = "$FROM" ] || die "the version did not go back with the data"
  start_version "$COMMIT"
  [ "$(ask 'SELECT count(*) FROM bottles')" = $((after - 1)) ] || die "the bottle added after the snapshot is still there"
  [ "$(sql bottlevault < "$TMP/queries" | sort | sha256sum)" = "$before" ] || die "the data is not what it was at the snapshot"
  [ "$(find "$ROOT/data/uploads" -type f | wc -l)" = "$(ask 'SELECT count(*) FROM bottles WHERE image_path IS NOT NULL')" ] \
    || die "photos and bottles do not match after the rollback"
}
t_upgrade_again() { upgrade; t_same_data; client photos; }

# Whatever happened before: the version under test, with made-up data.
t_current() {
  if [ "${RESULT[upgrade_again]:-}" = PASS ]; then client photos; return 0; fi
  take_down
  rm -rf -- "${ROOT:?}/data"
  rm -f -- "$ROOT/stack/accounts.json"
  make_folders
  start_version "$TARGET"
  register; register; register
  # An hour's worth of new accounts is five, counted from the API's start.
  dk restart "$(qa_container backend)" >/dev/null
  wait_healthy backend 300
  note "started on new data, because the upgrade did not get this far"
}

t_dump() {
  local file
  fetch_ops
  needs_script ops/nightly-pg-dump.sh
  run_ops ops/nightly-pg-dump.sh "$ROOT/dumps"
  file=$(find "$ROOT/dumps" -name 'bottlevault-????????-????.dump' | sort | tail -n 1)
  [ -s "$file" ] || die "there is no dump"
  [ "$(stat -c %a "$file")" = 600 ] || die "others can read the dump"
  printf '%s' "$file" > "$TMP/dump"
  column_queries bottlevault > "$TMP/queries.dump"
  sql bottlevault < "$TMP/queries.dump" > "$TMP/at-dump"
}
# DEPLOY.md §6, "Restoring a nightly dump", steps 1 and 3 to 5.
t_restore() {
  local file scratch api db end
  file=$(cat "$TMP/dump")
  scratch=$(dk run -d --pull never --network none --memory 256m --tmpfs /var/lib/postgresql/data \
    --label "com.docker.compose.project=$PROJECT" --label bottlevault.qa.helper=1 --name "$PROJECT-helper-$$" \
    -e POSTGRES_USER=bottlevault -e POSTGRES_PASSWORD=rehearsal -e POSTGRES_DB=bottlevault "$POSTGRES_IMAGE")
  end=$((SECONDS + 60))
  until dk exec "$scratch" pg_isready -q -h 127.0.0.1 -U bottlevault -d bottlevault; do
    [ "$SECONDS" -lt "$end" ] || die "the scratch database did not start"
    sleep 1
  done
  dk exec -i "$scratch" pg_restore -U bottlevault -d bottlevault --no-owner --single-transaction < "$file" || die "the rehearsal failed"
  dk exec -i "$scratch" psql -X -q -U bottlevault -d bottlevault -tA < "$TMP/queries.dump" > "$TMP/scratch"
  dk stop -t 2 "$scratch" >/dev/null; dk rm "$scratch" >/dev/null
  [ -z "$(changed_columns "$TMP/at-dump" "$TMP/scratch")" ] || die "the scratch copy differs from the original"
  # The damage that the restore puts right.
  ask "DELETE FROM bottles WHERE user_id = (SELECT id FROM users ORDER BY created_at LIMIT 1)"
  api=$(qa_container backend) db=$(qa_container postgres)
  dk stop "$api" >/dev/null
  dk exec "$db" createdb -U bottlevault -T template0 bottlevault_restore
  dk exec -i "$db" pg_restore -U bottlevault -d bottlevault_restore --no-owner --single-transaction < "$file"
  dk exec "$db" psql -q -U bottlevault -d postgres -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE bottlevault RENAME TO bottlevault_old; ALTER DATABASE bottlevault_restore RENAME TO bottlevault;"
  dk start "$api" >/dev/null
  wait_healthy backend 300
  sql bottlevault < "$TMP/queries.dump" > "$TMP/restored"
  [ -z "$(changed_columns "$TMP/at-dump" "$TMP/restored")" ] || die "the restored database differs from the dump"
  dk exec "$db" dropdb -U bottlevault bottlevault_old
  if ! client mode >/dev/null 2>&1; then
    note "the web container had to be restarted to find the API again"
    dk restart "$(qa_container frontend)" >/dev/null
    wait_healthy frontend 60
  fi
  client photos
}

# --- The ops scripts ------------------------------------------------------------------------------

t_script_names() {
  local f bad=""
  fetch_ops
  for f in "${OPS_SCRIPTS[@]}"; do
    if [ ! -f "$(ops_path "$f")" ]; then note "not in this commit: $f"
    elif [ -n "$(live_names_in "$(ops_path "$f")")" ]; then bad+=" $f"; fi
  done
  [ -z "$bad" ] || die "these name a live container that no variable replaces:$bad"
  note "every script uses the live container names unless told otherwise. Set DB_CONTAINER and the like for QA"
}
# account_id INDEX: the id of a made-up account. Its address goes in as a value.
address_of() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[int(sys.argv[2])]["email"])' "$ROOT/stack/accounts.json" "$1"; }
status_is() { # WANTED WHAT CLIENT-ARGUMENTS...
  local want=$1 what=$2 got
  shift 2
  got=$(client "$@")
  [ "$got" = "$want" ] || die "$what: HTTP $got instead of $want"
}
t_invites() {
  local out id
  needs_script invite.sh
  [ "$(client mode)" = invite ] || skip "this version does not ask for invites"
  register invited@example.com
  out=$(run_ops invite.sh create --email revoked@example.com)
  id=$(sed -n 's/^Invite \([0-9a-f]*\) .*/\1/p' <<<"$out")
  # Captured first: `| grep -q` would end the pipe early, which counts as a failure.
  out=$out$'\n'$(run_ops invite.sh list)
  grep -q "^$id .*active" <<<"$out" || die "the new invite is not in the list"
  run_ops invite.sh revoke "$id"
  if client register --email revoked@example.com <<<"$(sed -n 's/^ *Code: //p' <<<"$out")"; then die "a revoked invite still works"; fi
  out=$(run_ops invite.sh list --all)
  grep -q "^$id .*revoked" <<<"$out" || die "the invite is not shown as revoked"
}
t_suspend() {
  local who
  needs_script suspend-user.sh
  who=$(address_of 1)
  status_is 200 "sign-in before" login --index 1
  run_ops suspend-user.sh "$who" --reason "a test"
  if [ "$(client login --index 1)" = 200 ]; then die "a suspended account can still sign in"; fi
  run_ops suspend-user.sh --undo "$who"
  status_is 200 "sign-in after --undo" login --index 1
}
t_revoke() {
  local out
  needs_script revoke-sessions.sh
  client login --index 1 >/dev/null
  out=$(run_ops revoke-sessions.sh "$(address_of 1)")
  grep -Eq '^Ended [1-9][0-9]* session' <<<"$out" || die "it ended no session"
  run_ops revoke-sessions.sh --all <<<'ALL SESSIONS' >/dev/null
  [ "$(ask 'SELECT count(*) FROM refresh_tokens')" = 0 ] || die "there are sessions left"
}
t_rotate() {
  local dir=$ROOT/data/logs/nginx lines
  needs_script ops/rotate-web-logs.sh
  lines=$(cat "$dir"/access*.log | wc -l)
  run_ops ops/rotate-web-logs.sh "$dir"
  compgen -G "$dir/access-????????-??????.log" >/dev/null || die "there is no rotated log"
  [ "$(cat "$dir"/access*.log | wc -l)" -ge "$lines" ] || die "lines were lost"
  client mode >/dev/null
  sleep 1
  [ -s "$dir/access.log" ] || die "nginx does not write to the new log"
  [ "$(stat -c %u "$dir/access.log")" = 568 ] || die "the new log has another owner"
}
t_countries() {
  local dir=$ROOT/data/logs/nginx file yesterday=$TMP/log-yesterday
  needs_script ops/count-web-countries.sh
  # Finished days only are counted, so today's lines are dated back by a day.
  # Days are UTC days, in the log and in the script.
  mkdir "$yesterday"
  file=$(compgen -G "$dir/access-????????-??????.log" | head -n 1)
  [ -n "$file" ] || skip "there is no rotated log to count"
  sed -E "s/^\[[0-9-]{10}/[$(date -u -d yesterday +%F)/" "$file" > "$yesterday/access.log"
  run_ops ops/count-web-countries.sh "$yesterday" "$TMP/countries.tsv"
  awk -F'\t' 'NR > 1 {n += $3 + $4 + $5} END {exit !n}' "$TMP/countries.tsv" || die "it counted nothing"
}
t_digest() {
  local out
  needs_script ops/security-digest.sh
  client wrong >/dev/null
  sleep 1
  out=$(run_ops ops/security-digest.sh --logs "$ROOT/data/logs/api" --datasets "$DATASET")
  printf '%s\n' "$out"
  grep -Eq '^ *[1-9][0-9]* auth\.login\.failure' <<<"$out" || die "the failed sign-in is not in it"
  if grep -q 'WARNING' <<<"$out"; then die "it could not read every log"; fi
  if grep -q 'could not read the logs of' <<<"$out"; then die "it could not read the egress proxy's log"; fi
  if grep -q 'could not read the kernel log' <<<"$out"; then note "it could not read the kernel log, so it shows no host guard drops"; fi
}
t_match_ip() {
  local ip found=0
  needs_script ops/match-ip.sh
  client wrong >/dev/null
  sleep 1
  # This check comes in through the published port, so nginx sees the address that
  # this host has on one of the web container's networks.
  for ip in $(dk inspect --type container --format '{{range .NetworkSettings.Networks}}{{.Gateway}} {{end}}' "$(qa_container frontend)"); do
    if run_ops ops/match-ip.sh "$ip" --logs "$ROOT/data/logs/api" | grep -E ': [1-9][0-9]* event'; then found=1; fi
  done
  [ "$found" = 1 ] || die "no address matches the failed sign-in"
}
t_catalog() {
  local out brand product
  needs_script catalog-review.sh
  [ "$(ask "SELECT to_regclass('barcode_claims') IS NOT NULL")" = t ] || skip "this version has no catalog review"
  register catalog@example.com
  out=$(run_ops catalog-review.sh list)
  brand=$(ask "SELECT id FROM brands WHERE status = 'PENDING' ORDER BY created_at DESC LIMIT 1")
  product=$(ask "SELECT id FROM products WHERE status = 'PENDING' ORDER BY created_at DESC LIMIT 1")
  grep -Fq "$product" <<<"$out" || die "the new product is not in the list"
  run_ops catalog-review.sh approve "$brand" "$product" --yes
  [ "$(ask "SELECT status FROM products WHERE id = '$product'")" = APPROVED ] || die "the product is not approved"
  run_ops catalog-review.sh rename "$brand" 'QA Corrected' --yes
  out=$(run_ops catalog-review.sh find 'qa corrected')
  grep -Fq "$brand" <<<"$out" || die "the renamed brand is not found"
}
t_delete() {
  local who id users photos
  needs_script delete-user.sh
  register delete-me@example.com
  who=delete-me@example.com
  id=$(ask "SELECT id FROM users WHERE email = '$who'")
  [ -d "$ROOT/data/uploads/bottles/$id" ] || die "the account has no photos folder"
  users=$(ask 'SELECT count(*) FROM users')
  photos=$(find "$ROOT/data/uploads" -type f ! -path "*/$id/*" | wc -l)
  run_ops delete-user.sh "$who" --uploads-dir "$ROOT/data/uploads" <<<"$who"
  [ "$(ask 'SELECT count(*) FROM users')" = $((users - 1)) ] || die "not exactly one account is gone"
  [ ! -e "$ROOT/data/uploads/bottles/$id" ] || die "the photos are still there"
  [ "$(find "$ROOT/data/uploads" -type f | wc -l)" = "$photos" ] || die "other photos are gone too"
  if [ -f "$(ops_path catalog-review.sh)" ]; then run_ops catalog-review.sh purge-orphans --yes; fi
}

# --- The age and terms check ----------------------------------------------------------------------

# terms_on VERSION: starts QA again, asking for that version. The page is nobody's.
terms_on() { TERMS_URL=$TERMS_PAGE TERMS_VERSION=$1; start_stack; }
readonly ASKED="403 terms_required"

t_terms() {
  grep -q '^ *TERMS_VERSION:' "$ROOT/stack/commits/$COMMIT/docker-compose.prod.yml" || skip "this version has no terms check"
  status_is 200 "sign-in while the check is off" login --index 1 --decline
  client keep --index 1 --session "$TMP/session"
  status_is 200 "going on with a session while the check is off" refresh --session "$TMP/session"
  terms_on qa-1
  status_is "$ASKED" "sign-in without accepting" login --index 1 --decline
  status_is 400 "going on with a session from before" refresh --session "$TMP/session"
  [ "$(ask 'SELECT count(*) FROM users WHERE terms_version IS NOT NULL OR terms_accepted_at IS NOT NULL')" = 0 ] \
    || die "somebody counts as having accepted"
}
t_terms_stored() {
  local changed
  column_queries bottlevault > "$TMP/queries.terms"
  sql bottlevault < "$TMP/queries.terms" > "$TMP/asked"
  status_is 200 "sign-in, accepting" login --index 1
  sql bottlevault < "$TMP/queries.terms" > "$TMP/accepted"
  changed=$(changed_columns "$TMP/asked" "$TMP/accepted" | tr '\n' ' ')
  [ "$changed" = "users.terms_accepted_at users.terms_version " ] || die "accepting changed these columns: ${changed:-none}"
  [ "$(ask "SELECT count(*) FROM users WHERE terms_version = 'qa-1' AND terms_accepted_at BETWEEN NOW() - INTERVAL '10 minutes' AND NOW()")" = 1 ] \
    || die "not exactly one account has the version and the time"
  status_is 200 "the next sign-in, without being asked" login --index 1 --decline
}
t_terms_register() {
  local code users
  users=$(ask 'SELECT count(*) FROM users')
  code=$(invite_code)
  status_is "$ASKED" "registering without accepting" register --decline <<<"$code"
  [ "$(ask 'SELECT count(*) FROM users')" = "$users" ] || die "it made an account all the same"
  client register <<<"$code" || die "the invite of the refused attempt does not work any more"
  [ "$(ask "SELECT terms_version FROM users ORDER BY created_at DESC LIMIT 1")" = qa-1 ] || die "the new account has not accepted"
}
t_terms_again() {
  client keep --index 1 --session "$TMP/session"
  status_is 200 "going on with a session after accepting" refresh --session "$TMP/session"
  terms_on qa-2
  status_is "$ASKED" "sign-in after a new version" login --index 1 --decline
  status_is 400 "going on with a session from the version before" refresh --session "$TMP/session"
  status_is 200 "sign-in, accepting the new version" login --index 1
  status_is 200 "the next sign-in, without being asked" login --index 1 --decline
}
t_terms_off() {
  TERMS_URL="" TERMS_VERSION=""
  start_stack
  # The first account never accepted anything.
  status_is 200 "sign-in with the check off again" login --index 0 --decline
}

# --- Isolation ---------------------------------------------------------------------------------------

t_hardening() {
  local service id bad="" out
  has_egress || skip "this version is from before the hardened stack"
  for service in postgres backend frontend egress; do
    id=$(qa_container "$service")
    out=$(dk inspect --format '{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{if .HostConfig.PidsLimit}}{{.HostConfig.PidsLimit}}{{else}}0{{end}} {{.HostConfig.Privileged}} {{json .HostConfig.SecurityOpt}} {{.HostConfig.RestartPolicy.Name}}' "$id")
    grep -Eq '^[1-9][0-9]* [1-9][0-9]* [1-9][0-9]* false .*no-new-privileges:true.* no$' <<<"$out" || bad+=" $service:limits"
    [ "$service" != postgres ] || continue
    [ "$(dk exec "$id" id -u)" != 0 ] || bad+=" $service:root"
    dk exec "$id" grep -Eq '^CapEff:[[:space:]]+0+$' /proc/1/status || bad+=" $service:capabilities"
    [ "$service" != egress ] || continue
    [ "$(dk exec "$id" id -u)" = 568 ] || bad+=" $service:user"
    if dk exec "$id" touch /qa-probe 2>/dev/null; then bad+=" $service:writable"; fi
  done
  [ -z "$bad" ] || die "not in force:$bad"
}
t_ways_out() {
  local id name service target
  has_egress || skip "this version is from before the hardened stack"
  collect_facts
  guards mine --facts "$TMP/facts" networks > "$TMP/mine.net"
  while read -r id name <&3; do
    target=$(dk network inspect --format '{{.Internal}} {{.EnableIPv6}}' "$id")
    case "$name $target" in
      *_internal\ true\ false|*_proxy\ true\ false|*_edge\ true\ false|*_lan\ false\ false|*_egress_out\ false\ false) ;;
      *) die "the network $name is not as the compose file has it" ;;
    esac
  done 3< "$TMP/mine.net"
  for service in postgres backend; do
    if dk exec "$(qa_container "$service")" wget -q -T 5 -O /dev/null https://1.1.1.1/ >/dev/null 2>&1; then die "$service reaches the internet directly"; fi
  done
}
# From the two containers that are not on internal networks alone, to every port
# that every other container on this server offers.
t_live_out_of_reach() {
  local ids service out probe
  # shellcheck disable=SC2016  # the container's shell expands these
  probe='n=0; while read -r a p; do (nc -z -w 3 "$a" "$p" </dev/null >/dev/null 2>&1 && echo "REACHED $a $p") & n=$((n+1)); [ $((n % 16)) != 0 ] || wait; done; wait; echo "TRIED $n"'
  collect_facts
  ids=$(guards others --facts "$TMP/facts")
  [ -n "$ids" ] || skip "no other container runs here"
  # shellcheck disable=SC2016,SC2086  # Docker's own template; ids, one word each
  dk inspect --type container --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}|{{range $p, $x := .Config.ExposedPorts}}{{$p}} {{end}}{{range $p, $x := .NetworkSettings.Ports}}{{$p}} {{end}}' $ids > "$TMP/others"
  python3 -I -c '
import sys
for line in open(sys.argv[1]):
    addresses, _, ports = line.strip().partition("|")
    for a in addresses.split():
        for p in sorted(set(ports.split())):
            if a[:1].isdigit() and p.endswith("/tcp"):
                print(a, p[:-4])
' "$TMP/others" | sort -u > "$TMP/targets"
  [ -s "$TMP/targets" ] || skip "no other container offers a port"
  for service in frontend egress; do
    if [ "$service" = egress ] && ! has_egress; then continue; fi
    out=$(dk exec -i "$(qa_container "$service")" sh -c "$probe" < "$TMP/targets")
    printf '%s\n' "$out"
    grep -q "^TRIED $(wc -l < "$TMP/targets")$" <<<"$out" || die "the attempts from $service did not finish"
    if grep -q '^REACHED' <<<"$out"; then die "$service reaches $(grep -c '^REACHED' <<<"$out") ports of containers that are not QA's"; fi
  done
  # The same way of asking must be able to say yes.
  out=$(dk exec -i "$(qa_container frontend)" sh -c "$probe" <<<"backend 8080")
  grep -q '^REACHED' <<<"$out" || die "the test itself does not work: it cannot reach QA's own API"
  note "$(wc -l < "$TMP/targets") ports of $(wc -w <<<"$ids") other containers tried from each"
}
t_host_guard() {
  local out end=$((SECONDS + 75))
  out=$(host_guard)
  if [[ "$out" == *"none on this server"* ]]; then skip "there is no host guard, so QA and the live stack can reach the home network"; fi
  # The guard looks for new networks once a minute.
  while [[ "$out" == WARNING* && "$SECONDS" -lt "$end" ]]; do sleep 5; out=$(host_guard); done
  if [[ "$out" == WARNING* ]]; then
    note "to cover QA, in guard.sh: add bv-qa to BV_PROJECTS, and 1.1.1.1 and 9.9.9.9 (public DNS) to BV_ALLOWED_DNS. See README.md"
    die "the host guard does not cover QA's networks"
  fi
}
t_live_unchanged() {
  collect_facts
  [ "$(guards fingerprint --facts "$TMP/facts")" = "$OTHERS" ] || die "a container that is not QA's changed. The end of the output says which"
}

# --- Back to where QA was ---------------------------------------------------------------------------

restore_start() {
  local start=$DATASET@$SNAP-test-start newer s
  newer=$(newer_than "$start")
  while IFS= read -r s; do
    [[ -z "$s" || "$s" == "$DATASET@$SNAP-test-"* ]] \
      || die "there are newer snapshots that this test did not make. To go back and delete them: rollback test-start, then test --restore"
  done <<<"$newer"
  roll_back_to "$start" "$newer"
  destroy_snapshot "$start"
  read_state
}

cmd_test() {
  local running=0 restore=0
  FROM=$OLD_COMMIT
  while [ $# -gt 0 ]; do
    case "$1" in
      --from) FROM=${2:?--from needs a commit}; shift ;;
      --restore) restore=1 ;;
      *) usage ;;
    esac
    shift
  done
  [[ "$FROM" =~ ^$RE_SHA$ ]] || die "give the full commit SHA: 40 characters, lower case"
  begin test starting
  if [ "$restore" = 1 ]; then
    if grep -Fxq -- "$DATASET@$SNAP-test-start" <<<"$(own_snapshots)"; then restore_start; fi
    finished
    say "QA is as it was before the test, and stopped. Start it with up."
    return 0
  fi
  guard_test_over
  [ "$MODE" = normal ] || die "QA holds personal data, and the test uses made-up data only. First run: bash qa-stack.sh rollback before-load"
  [ -n "$COMMIT" ] || die "first run: bash qa-stack.sh up <commit-sha>, with the version to test"
  check_room
  TARGET=$COMMIT
  guards mine --facts "$TMP/facts" containers > "$TMP/mine"
  if grep -q ' running$' "$TMP/mine"; then running=1; fi
  mkdir -p "$REPORTS"
  REPORT=$REPORTS/$(date +%Y%m%d-%H%M%S).txt
  DETAILS=${REPORT%.txt}-details.log
  : > "$DETAILS"
  started
  zfs snapshot "$DATASET@$SNAP-test-start" || die "could not take the snapshot"
  # The old version cannot ask for terms. What was set comes back with the snapshot.
  # shellcheck disable=SC2034  # qa-stack.sh uses them
  TERMS_URL="" TERMS_VERSION=""
  write_state

  report "BottleVault QA report, $(date -u '+%F %H:%M') UTC"
  report "Docker $(dk version --format '{{.Server.Version}}'), Compose $(dk compose version --short), $(zfs version | head -n 1), bash ${BASH_VERSION%%(*}, $({ awk --version 2>/dev/null || awk -W version 2>&1; } | sed -n 1p)"
  while IFS= read -r line; do report "$line"; done < <(print_versions)
  report ""
  take_down

  step old          "The old version starts" "" t_old
  step old_seed     "Made-up accounts, bottles and photos in the old version" old t_old_seed
  step old_snapshot "Snapshot of the old version" old_seed t_old_snapshot
  step upgrade      "Upgrade as in DEPLOY.md section 10" old_snapshot t_upgrade
  step migrations   "Every migration was applied" upgrade t_migrations
  step same_data    "The old data is the same after the upgrade" upgrade t_same_data
  step photos       "Everyone can sign in, and every photo loads" same_data t_photos
  step rollback     "Rollback: database, photos and old version go back together" upgrade t_rollback
  step upgrade_again "The upgrade works again after the rollback" rollback t_upgrade_again
  step current      "The version under test runs with made-up data" "" t_current
  step dump         "nightly-pg-dump.sh writes a dump" current t_dump
  step restore      "The dump restores as in DEPLOY.md section 6" dump t_restore
  step script_names "The ops scripts can all be pointed at QA" current t_script_names
  step invites      "invite.sh: create, use, list, revoke" script_names t_invites
  step suspend      "suspend-user.sh: suspend and undo" script_names t_suspend
  step rotate       "rotate-web-logs.sh: no line lost, nginx goes on" script_names t_rotate
  step countries    "count-web-countries.sh counts a finished day" rotate t_countries
  step digest       "security-digest.sh shows a failed sign-in" script_names t_digest
  step match_ip     "match-ip.sh finds the address of a failed sign-in" script_names t_match_ip
  step catalog      "catalog-review.sh: list, approve, rename, find" script_names t_catalog
  step delete       "delete-user.sh: one account and its photos, nothing else" script_names t_delete
  step revoke       "revoke-sessions.sh: one account, then everyone" script_names t_revoke
  step terms        "Terms: an account from before must accept, its open session ends" current t_terms
  step terms_stored "Terms: accepting stores the version and the time, nothing else" terms t_terms_stored
  step terms_register "Terms: nobody registers without accepting, and no invite is lost" terms t_terms_register
  step terms_again  "Terms: a new version asks everyone again" terms t_terms_again
  step terms_off    "Terms: switched off, nobody is asked" terms t_terms_off
  step hardening    "Users, read-only disks, capabilities and limits are in force" current t_hardening
  step ways_out     "Only the web port and the egress proxy have a way out" current t_ways_out
  step out_of_reach "QA cannot reach other containers on this server" current t_live_out_of_reach
  step host_guard   "The host guard covers QA" current t_host_guard
  step unchanged    "No container outside QA changed" "" t_live_unchanged

  report ""
  report "Not covered by this test: Cloudflare, the tunnel, Turnstile with real keys, and"
  report "the emails TrueNAS sends for cron jobs. To try one email by hand: System >"
  report "Advanced Settings > Cron Jobs > Add, command: echo test, user root. Save, press"
  report "Run Now, wait for the email with the word test, then delete the job."
  report ""
  if [ "$FAILED" = 0 ]; then report "RESULT: nothing failed"; else report "RESULT: something FAILED, see above"; fi

  say
  say "Putting QA back as it was"
  read_state
  restore_start
  if [ "$running" = 1 ]; then fetch_commit; start_stack; fi
  finished
  say "The report, safe to paste into a chat: $REPORT"
  say "Everything the checks printed, NOT to be shared: $DETAILS"
  [ "$FAILED" = 0 ]
}
