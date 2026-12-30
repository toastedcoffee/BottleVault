#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-container-line.sh — the scripts that are run by hand and change data say
# which database container they work on, before they do anything with it
#
# Usage:
#   bash scripts/ops/test-container-line.sh
#
# Needs Docker. Starts its own postgres:16-alpine container under a unique name and
# removes it afterwards. All data is made up.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
MIGRATIONS="$ROOT/backend/src/main/resources/db/migration"
WORK=$(mktemp -d)
export DB_CONTAINER="bv-test-container-line-$$" DB_USER=bottlevault DB_NAME=bottlevault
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
# Without V2 and V3, which only fill in the catalog, so V8 (written in Kotlin) would
# have nothing to convert. In one go: psql reads them as one script.
find "$MIGRATIONS" -name 'V*__*.sql' | sort -V | grep -Ev '/V[23]__' | xargs cat | sql >/dev/null \
  || { echo "could not apply the migrations" >&2; exit 1; }
sql <<'SQL' || exit 1
INSERT INTO users (email, password_hash) SELECT 'user' || n || '@example.com', 'unused' FROM generate_series(1, 2) n;
INSERT INTO brands (id, display_name, normalized_name, status, owner_scope, created_by)
SELECT 'b1000000-0000-4000-8000-000000000000', 'Made Up', 'made up', 'PENDING', id, id FROM users WHERE email = 'user1@example.com';
SQL

# In front of the real docker: notes every command inside a container that starts
# before the line is on standard error.
REAL=$(command -v docker)
LINE="Working on database container '$DB_CONTAINER'."
mkdir "$WORK/bin"
cat > "$WORK/bin/docker" <<SH
#!/usr/bin/env bash
case "\$1" in
  inspect) ;;
  *) grep -Fxq -- "$LINE" "$WORK/err" || echo "\$*" >> "$WORK/early" ;;
esac
exec "$REAL" "\$@"
SH
chmod 755 "$WORK/bin/docker"

FAILS=0
# same DESCRIPTION EXPECTED ACTUAL
same() {
  if [ "$2" = "$3" ]; then echo "PASS  $1"; else printf 'FAIL  %s\n      expected: %s\n      got:      %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}
run() { # INPUT SCRIPT ARGUMENTS...
  local input=$1 script=$2
  shift 2
  : > "$WORK/early"; : > "$WORK/err"
  printf '%s\n' "$input" | PATH="$WORK/bin:$PATH" bash "$ROOT/scripts/$script" "$@" > "$WORK/out" 2>> "$WORK/err"
  STATUS=$?
}
# names EXIT_CODE INPUT SCRIPT ARGUMENTS...
names() {
  local code=$1 what="$3 $4"
  shift
  run "$@"
  same "$what: exit code" "$code" "$STATUS"
  same "$what: names the container first, once, on standard error" "$LINE|1" "$(head -n 1 "$WORK/err")|$(grep -Fc -- "$DB_CONTAINER" "$WORK/err")"
  same "$what: before anything happens in a container" '' "$(cat "$WORK/early")"
  same "$what: not on standard output" 0 "$(grep -Fc -- "$DB_CONTAINER" "$WORK/out")"
}
# quiet SCRIPT ARGUMENTS...: only reads, so nothing on standard error
quiet() { run '' "$@"; same "$1 $2: says nothing more than before" '0|' "$STATUS|$(cat "$WORK/err")"; }

names 0 '' invite.sh create --note 'made up'
quiet invite.sh list
names 0 '' invite.sh revoke "$(sql -c 'SELECT left(id::text, 8) FROM invite_codes')"
names 0 '' suspend-user.sh user1@example.com
names 0 '' suspend-user.sh --undo user1@example.com
names 0 '' revoke-sessions.sh user1@example.com
# No answer to the question: the line was there before it.
names 1 '' revoke-sessions.sh --all
names 0 'ALL SESSIONS' revoke-sessions.sh --all
names 1 '' reset-password.sh user1@example.com
names 0 $'long-enough\nlong-enough' reset-password.sh user1@example.com
names 1 '' delete-user.sh user2@example.com
names 0 user2@example.com delete-user.sh user2@example.com
quiet catalog-review.sh list
quiet catalog-review.sh find
names 1 '' catalog-review.sh approve b1000000-0000-4000-8000-000000000000
names 0 '' catalog-review.sh approve b1000000-0000-4000-8000-000000000000 --yes
names 0 '' catalog-review.sh purge-orphans

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
