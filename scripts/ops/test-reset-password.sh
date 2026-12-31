#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-reset-password.sh — runs reset-password.sh against a throwaway Postgres
#
# Usage:
#   bash scripts/ops/test-reset-password.sh
#
# Needs Docker. Starts its own postgres:16-alpine container under a unique name and
# removes it afterwards. Everything is tried twice: at V9, which stores an address
# as it was typed, and at the newest schema, which stores it trimmed and in lower
# case. All data is made up.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
MIGRATIONS="$ROOT/backend/src/main/resources/db/migration"
WORK=$(mktemp -d)
export DB_CONTAINER="bv-test-reset-password-$$" DB_USER=bottlevault DB_NAME=bottlevault
# -v: the image declares a volume, which would otherwise be left behind.
trap 'docker rm -fv "$DB_CONTAINER" >/dev/null 2>&1; rm -rf "$WORK"' EXIT

docker run -d --name "$DB_CONTAINER" -e POSTGRES_USER="$DB_USER" -e POSTGRES_DB="$DB_NAME" \
  -e POSTGRES_PASSWORD=throwaway-test-only postgres:16-alpine >/dev/null || exit 1
# Over TCP: the image's first-start server listens on the socket only.
ready=""
for _ in $(seq 60); do
  if docker exec "$DB_CONTAINER" pg_isready -q -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME"; then ready=1; break; fi
  sleep 1
done
[ -n "$ready" ] || { echo "Postgres did not start" >&2; exit 1; }

sql() { docker exec -i "$DB_CONTAINER" psql -X -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA "$@"; }

# migrate LAST: brings an empty database to that version. Without V2 and V3, which only
# fill in the catalog, so V8 (written in Kotlin) would have nothing to convert.
migrate() {
  local n
  for n in $(seq "$1"); do
    case "$n" in 2|3|8) continue ;; esac
    sql < "$(echo "$MIGRATIONS/V${n}__"*.sql)" >/dev/null || { echo "could not apply V$n" >&2; return 1; }
  done
  # To check a password against its stored hash.
  sql -c "CREATE EXTENSION pgcrypto"
}
NEWEST=$(find "$MIGRATIONS" -name 'V*__*.sql' | sed -E 's#.*/V([0-9]+)__.*#\1#' | sort -n | tail -n 1)

FAILS=0
# same DESCRIPTION EXPECTED ACTUAL
same() {
  if [ "$2" = "$3" ]; then echo "PASS  $1"; else printf 'FAIL  %s\n      expected: %s\n      got:      %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}
OUT=""
expect() {
  if grep -Eq -- "$2" <<<"$OUT"; then echo "PASS  $1"; else echo "FAIL  $1 (no line matches: $2)"; FAILS=$((FAILS + 1)); fi
}
refuse() {
  if grep -Eq -- "$2" <<<"$OUT"; then echo "FAIL  $1 (a line matches: $2)"; FAILS=$((FAILS + 1)); else echo "PASS  $1"; fi
}

# user EMAIL_AS_STORED: an account with two sessions and the password "before-the-reset"
user() {
  sql -v "email=$1" <<'SQL'
WITH u AS (
  INSERT INTO users (email, password_hash, updated_at)
  VALUES (:'email', crypt('before-the-reset', gen_salt('bf', 4)), '2020-01-01') RETURNING id
)
INSERT INTO refresh_tokens (user_id, token_hash, expires_at)
SELECT u.id, md5(u.id::text || n) || md5(n::text), NOW() + INTERVAL '30 days' FROM u, generate_series(1, 2) n;
SQL
}
# state EMAIL_AS_STORED PASSWORD: "<does it work> <sessions>"
state() {
  sql -v "email=$1" -v "password=$2" <<'SQL'
SELECT CASE WHEN password_hash = crypt(:'password', password_hash) THEN 'works' ELSE 'refused' END || ' ' ||
       (SELECT COUNT(*) FROM refresh_tokens t WHERE t.user_id = u.id)
FROM users u WHERE email = :'email';
SQL
}
# Every account and session, except those of one account.
others() {
  sql -v "email=${1:-}" <<'SQL'
SELECT md5(COALESCE(string_agg(u::text || COALESCE((SELECT string_agg(t::text, ',' ORDER BY t.id) FROM refresh_tokens t WHERE t.user_id = u.id), ''), ';' ORDER BY u.id), ''))
FROM users u WHERE email <> :'email';
SQL
}
# In front of docker and the other programs the script could hand the password to:
# each notes what it was started with, arguments and environment, in $SPY.
mkdir "$WORK/bin"
for name in docker env printf sed tr wc; do
  cat > "$WORK/bin/$name" <<SH
#!$BASH
{ builtin printf '%s\n' "$name" "\$@"; "$(type -P env)"; } >> "\$SPY"
exec "$(type -P "$name")" "\$@"
SH
done
chmod 755 "$WORK/bin/"*

# reset EMAIL PASSWORD [CONFIRMATION]
reset() {
  : > "$WORK/$DB_NAME.spy"
  # A UTF-8 locale, where a password has fewer characters than bytes if it has accents.
  OUT=$(printf '%s\n' "$2" "${3:-$2}" |
    SPY="$WORK/$DB_NAME.spy" PATH="$WORK/bin:$PATH" LC_ALL=C.UTF-8 bash "$ROOT/scripts/reset-password.sh" "$1" 2>&1); STATUS=$?
}
# changes DESCRIPTION STORED TYPED PASSWORD: it works, for that account and no other
changes() {
  local before
  before=$(others "$2")
  reset "$3" "$4"
  same "$1: it succeeds" 0 "$STATUS"
  same "$1: the new password works and the sessions are gone" 'works 0' "$(state "$2" "$4")"
  same "$1: no other account changes" "$before" "$(others "$2")"
  same "$1: the hashing program was watched" yes "$(grep -Fxq htpasswd "$WORK/$DB_NAME.spy" && echo yes)"
  same "$1: the password is in no argument and no environment" 0 "$(grep -Fc -- "$4" "$WORK/$DB_NAME.spy")"
}
# refuses DESCRIPTION PATTERN TYPED PASSWORD [CONFIRMATION]: it says so and changes nothing
refuses() {
  local before what=$1 pattern=$2
  shift 2
  before=$(others)
  reset "$@"
  same "$what: it fails" 1 "$STATUS"
  expect "$what: it says why" "$pattern"
  same "$what: nothing changes" "$before" "$(others)"
  refuse "$what: no success message" 'reset successfully'
}

# part LAST_MIGRATION STORED_1 STORED_2: as that version stores the two addresses
part() {
  local before
  migrate "$1" || { FAILS=$((FAILS + 1)); return; }
  user "$2"; user "$3"; user "o'neil@example.com"; user bystander@example.com; user "Twin@example.com"; user "twin@example.com"

  changes "typed in lower case" "$2" user1@example.com 'new-password-1'
  changes "typed with capitals" "$2" USER1@Example.com 'new-password-2'
  changes "typed with spaces around it" "$3" '  User2@Example.com ' 'new-password-3'
  same "the change is dated" t "$(sql -c "SELECT bool_and(updated_at > NOW() - INTERVAL '1 hour') FROM users WHERE LOWER(TRIM(email)) IN ('user1@example.com', 'user2@example.com')")"
  same "the hash looks like the app's own" t "$(sql -c "SELECT bool_and(password_hash LIKE '\$2a\$10\$%') FROM users WHERE LOWER(TRIM(email)) IN ('user1@example.com', 'user2@example.com')")"
  # shellcheck disable=SC2016  # a password with characters that shells and SQL care about
  changes "an address with a quote" "o'neil@example.com" "O'Neil@example.com" 'a'\''b"c$d\ e:f'

  # As when the shell that starts the script already has variables of these names.
  PASSWORD=left-over PASSWORD_CONFIRM=left-over changes "with PASSWORD already exported" "$2" user1@example.com 'new-password-exported'

  # The app keeps spaces and tabs around a password, so the script has to as well.
  changes "spaces in front" "$2" user1@example.com '   spaces-in-front'
  same "spaces in front: it does not work without them" 'refused 0' "$(state "$2" 'spaces-in-front')"
  changes "spaces at the end" "$2" user1@example.com 'spaces-at-the-end   '
  same "spaces at the end: it does not work without them" 'refused 0' "$(state "$2" 'spaces-at-the-end')"
  changes "a tab at each end" "$2" user1@example.com $'\ttabs-around-it\t'
  same "a tab at each end: it does not work without them" 'refused 0' "$(state "$2" 'tabs-around-it')"
  changes "short but for its spaces" "$2" user1@example.com '   abc   '
  refuses "two that differ by a space" 'do not match' bystander@example.com 'new-password-4' 'new-password-4 '
  # The app refuses a blank password at sign-in, so setting one would lock them out.
  refuses "only spaces" 'only spaces or tabs' bystander@example.com '          '
  refuses "only spaces and tabs" 'only spaces or tabs' bystander@example.com $'    \t    '

  # bcrypt reads 72 bytes and the app refuses more. An accented letter is two.
  local long accented
  long=$(printf 'a%.0s' {1..72})
  accented=$(printf 'é%.0s' {1..36})
  changes "72 bytes" "$2" user1@example.com "$long"
  same "72 bytes: the last one counts" 'refused 0' "$(state "$2" "${long%?}")"
  changes "72 bytes of accented letters" "$2" user1@example.com "$accented"
  refuses "73 bytes" 'at most 72 bytes' bystander@example.com "${long}a"
  refuses "73 bytes in 37 characters" 'at most 72 bytes' bystander@example.com "${accented}a"

  refuses "an address that nobody has" 'No user found' nobody@example.com 'new-password-4'
  refuses "SQL in the address" 'No user found' "x' OR '1'='1" 'new-password-4'
  refuses "a backslash and a quote" 'No user found' "x\\' OR 1=1 --" 'new-password-4'
  refuses "a wildcard" 'No user found' 'bystander@example.%' 'new-password-4'
  refuses "two accounts with that address" '2 accounts' twin@example.com 'new-password-4'
  refuse "two accounts: it does not ask for a password" 'New password'
  refuses "two different passwords" 'do not match' bystander@example.com 'new-password-4' 'new-password-5'
  refuses "a short password" 'at least 8' bystander@example.com 'short'

  # The password and the sessions change together or not at all.
  sql <<'SQL'
CREATE FUNCTION stop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'stopped'; END $$;
CREATE TRIGGER stop BEFORE DELETE ON refresh_tokens FOR EACH ROW EXECUTE FUNCTION stop();
SQL
  before=$(others)
  reset bystander@example.com 'new-password-4'
  same "a failure halfway is reported" nonzero "$([ "$STATUS" -ne 0 ] && echo nonzero || echo zero)"
  refuse "a failure halfway: no success message" 'reset successfully'
  same "a failure halfway changes nothing" "$before" "$(others)"
  # As when the account is deleted while the script waits for the password.
  sql <<'SQL'
DROP TRIGGER stop ON refresh_tokens;
CREATE FUNCTION gone() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
CREATE TRIGGER gone BEFORE UPDATE ON users FOR EACH ROW EXECUTE FUNCTION gone();
SQL
  refuses "the account is gone by then" 'Nothing changed' bystander@example.com 'new-password-4'
}

# At the same time, each in a database of its own.
run_part() { # LAST_MIGRATION STORED_1 STORED_2
  sql -c "CREATE DATABASE reset_v$1" || exit 1
  # "fails" is written last, so a part that ends early counts as failed.
  (DB_NAME="reset_v$1"; part "$@"; echo "$FAILS" > "$WORK/$1.fails") > "$WORK/$1.log" 2>&1 &
}
run_part 9 ' User1@Example.COM ' 'User2@Example.com'
run_part "$NEWEST" user1@example.com user2@example.com
wait
for v in 9 "$NEWEST"; do
  echo "== V$v"
  cat "$WORK/$v.log"
  FAILS=$((FAILS + $(cat "$WORK/$v.fails" 2>/dev/null || echo 1)))
done

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
