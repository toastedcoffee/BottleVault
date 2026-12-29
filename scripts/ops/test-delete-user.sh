#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-delete-user.sh — runs delete-user.sh against a throwaway Postgres
#
# Usage:
#   bash scripts/ops/test-delete-user.sh
#
# Needs Docker. Starts its own postgres:16-alpine container under a unique name,
# applies the migrations that shape users and invite_codes, and removes the
# container afterwards. All data is made up.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
MIGRATIONS="$ROOT/backend/src/main/resources/db/migration"
export DB_CONTAINER="bv-test-delete-user-$$" DB_USER=bottlevault DB_NAME=bottlevault
# -v: the image declares a volume, which would otherwise be left behind.
trap 'docker rm -fv "$DB_CONTAINER" >/dev/null 2>&1' EXIT

docker run -d --name "$DB_CONTAINER" -e POSTGRES_USER="$DB_USER" -e POSTGRES_DB="$DB_NAME" \
  -e POSTGRES_PASSWORD=throwaway-test-only postgres:16-alpine >/dev/null || exit 1
# Over TCP: the image's first-start server listens on the socket only.
ready=""
for _ in $(seq 60); do
  if docker exec "$DB_CONTAINER" pg_isready -q -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME"; then ready=1; break; fi
  sleep 1
done
[ -n "$ready" ] || { echo "Postgres did not start" >&2; exit 1; }

sql() { docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA "$@"; }
for f in V1__initial_schema V10__invite_codes V12__user_suspension; do
  sql < "$MIGRATIONS/$f.sql" >/dev/null || { echo "could not apply $f" >&2; exit 1; }
done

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

# invite TAG EMAIL NOTE MAX_USES USE_COUNT VALID_DAYS [REVOKED_AT]
# TAG is one hex digit: it makes the id readable (aaaaaaaa-…).
id_of() { printf '%s%s%s%s%s%s%s%s-0000-0000-0000-000000000000' "$1" "$1" "$1" "$1" "$1" "$1" "$1" "$1"; }
invite() {
  sql -v "id=$(id_of "$1")" -v "hash=hash-$1" -v "email=$2" -v "note=$3" -v "max=$4" -v "used=$5" \
      -v "days=$6" -v "revoked=${7:-}" <<'SQL'
INSERT INTO invite_codes (id, code_hash, email, note, max_uses, use_count, expires_at, revoked_at)
VALUES (:'id', :'hash', NULLIF(:'email', ''), NULLIF(:'note', ''), :'max', :'used',
        NOW() + make_interval(days => :'days'), NULLIF(:'revoked', '')::timestamptz);
SQL
}
# user EMAIL INVITE_TAG
user() {
  sql -v "email=$1" -v "invite=$(id_of "$2")" <<'SQL'
INSERT INTO users (email, password_hash, invite_code_id) VALUES (:'email', 'unused', :'invite');
SQL
}
# The invite as: email|note|state. "state" is live, or revoked (today), or revoked-before.
row() {
  sql -v "id=$(id_of "$1")" <<'SQL'
SELECT COALESCE(email, '-') || '|' || COALESCE(note, '-') || '|' ||
       CASE WHEN revoked_at IS NULL THEN 'live'
            WHEN revoked_at > NOW() - INTERVAL '1 hour' THEN 'revoked'
            ELSE 'revoked-before' END
FROM invite_codes WHERE id = :'id';
SQL
}
users_named() {
  sql -v "email=$1" <<'SQL'
SELECT COUNT(*) FROM users WHERE email = :'email';
SQL
}
# delete EMAIL [WHAT_TO_TYPE] — runs the script, answering its confirmation.
delete() { OUT=$(printf '%s\n' "${2:-$1}" | bash "$ROOT/scripts/delete-user.sh" "$1" 2>&1); STATUS=$?; }

# --- One account, its own invite and every other invite that names its address
invite 1 ''                   'Alex from work' 1 1 14          # used to sign up, single use
invite 2 'User1@Example.com ' 'Alex again'     1 0 14          # still usable
invite 3 'user1@example.com'  'Alex old'       1 0 -1          # expired
invite 4 'user1@example.com'  ''               1 0 14 '2020-01-01' # revoked long ago
invite 5 'user1@example.com'  'Alex team'      3 1 14          # multi-use but bound to them
invite 6 'other@example.com'  'Sam'            1 0 14          # someone else
invite 7 ''                   'Club night'     5 0 14          # open, shared
user user1@example.com 1

delete user1@example.com 'not-the-address'
same "a wrong confirmation aborts" 1 "$STATUS"
same "a wrong confirmation changes nothing (user)" 1 "$(users_named user1@example.com)"
same "a wrong confirmation changes nothing (invite)" 'User1@Example.com |Alex again|live' "$(row 2)"
expect "preview names the invite used to sign up" 'Invite 11111111: clear note$'
expect "preview says a usable invite is revoked" 'Invite 22222222: clear email and note; revoke it'
expect "preview lists an expired invite without revoking it" 'Invite 33333333: clear email and note$'
expect "preview lists a revoked invite" 'Invite 44444444: clear email$'
refuse "preview leaves out other people's invites" 'Invite (66666666|77777777)'

delete user1@example.com
printf '%s\n' "$OUT"
same "the deletion succeeds" 0 "$STATUS"
same "the account is gone" 0 "$(users_named user1@example.com)"
same "single-use sign-up invite: note cleared, not revoked" '-|-|live' "$(row 1)"
same "usable bound invite: cleared and revoked" '-|-|revoked' "$(row 2)"
same "expired bound invite: cleared, not revoked" '-|-|live' "$(row 3)"
same "already revoked invite keeps its revocation time" '-|-|revoked-before' "$(row 4)"
same "multi-use bound invite: cleared and revoked" '-|-|revoked' "$(row 5)"
same "another address's invite is untouched" 'other@example.com|Sam|live' "$(row 6)"
same "an open invite is untouched" '-|Club night|live' "$(row 7)"
same "rows are kept" 7 "$(sql -c 'SELECT COUNT(*) FROM invite_codes')"

# --- Signed up with a shared multi-use code: its note is not about them
invite 8 '' 'Tasting club' 10 1 14
user user2@example.com 8
delete user2@example.com
same "the deletion succeeds (shared code)" 0 "$STATUS"
same "a shared multi-use invite keeps its note and stays usable" '-|Tasting club|live' "$(row 8)"
refuse "nothing to clear is not listed" 'Invite [0-9a-f]{8}'

# --- Signed up with a multi-use code bound to their address
invite 9 'user3@example.com' 'Kim' 3 1 14
user user3@example.com 9
delete user3@example.com
same "bound multi-use sign-up invite: cleared and revoked" '-|-|revoked' "$(row 9)"

# --- A typed address in another case finds the same account and invites
invite a 'user4@example.com' 'Robin' 1 1 14
user user4@example.com a
delete 'USER4@Example.com'
same "the deletion succeeds (other spelling)" 0 "$STATUS"
same "their invite is cleared (other spelling)" '-|-|live' "$(row a)"

# --- One transaction: if the account cannot be deleted, no invite changes
invite b 'user5@example.com' 'Jo' 1 0 14
invite c ''                  'Jo' 1 1 14
user user5@example.com c
sql >/dev/null <<'SQL'
CREATE FUNCTION refuse_delete() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'refused'; END $$;
CREATE TRIGGER refuse_delete BEFORE DELETE ON users FOR EACH ROW EXECUTE FUNCTION refuse_delete();
SQL
delete user5@example.com
same "a failed deletion is reported" nonzero "$([ "$STATUS" -ne 0 ] && echo nonzero || echo zero)"
refuse "no success message after a failure" '^Deleted user'
same "the account is still there" 1 "$(users_named user5@example.com)"
same "the bound invite is unchanged" 'user5@example.com|Jo|live' "$(row b)"
same "the sign-up invite is unchanged" '-|Jo|live' "$(row c)"

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
