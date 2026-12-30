#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-catalog-review.sh — runs catalog-review.sh against a throwaway Postgres
# that the real API image migrated, and against that API
#
# Usage:
#   bash scripts/ops/test-catalog-review.sh [part...]
#   Parts: read approve reject merge names aliases concurrent setup api (default: all)
#
# Needs Docker and curl. Builds the API image, unless CATALOG_TEST_IMAGE names one
# that is already built from this checkout: the schema has a Kotlin migration, so
# only the API can create it. Starts its own containers and network under unique
# names and removes them afterwards. All data is made up.
#
# After every run of the script it checks that every bottle is still there with
# nothing but its product changed, and that nobody's bottle, claim or product sits
# on a row they cannot see. The parts run at the same time, each in a database of
# its own.
set -uo pipefail
# Git Bash on Windows would rewrite container paths and names that start with /.
export MSYS_NO_PATHCONV=1

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SCRIPT="$ROOT/scripts/catalog-review.sh"
PREFIX="bv-test-catalog-$$"
export DB_CONTAINER="$PREFIX-db" API_CONTAINER="$PREFIX-api" DB_USER=bottlevault DB_NAME=bottlevault
IMAGE="${CATALOG_TEST_IMAGE:-}"
BUILT=""
WORK=$(mktemp -d)
cleanup() {
  # -v: the postgres image declares a volume, which would otherwise be left behind.
  docker rm -fv "$API_CONTAINER" "$DB_CONTAINER" >/dev/null 2>&1
  docker network rm "$PREFIX-net" >/dev/null 2>&1
  if [ -n "$BUILT" ]; then docker rmi "$BUILT" >/dev/null 2>&1; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

if [ -z "$IMAGE" ]; then
  echo "building the API image"
  IMAGE="$PREFIX-api:test" BUILT="$PREFIX-api:test"
  (cd "$ROOT" && docker build -q -f backend/Dockerfile -t "$IMAGE" .) >/dev/null || { echo "the API image does not build" >&2; exit 1; }
fi

docker network create "$PREFIX-net" >/dev/null || exit 1
docker run -d --name "$DB_CONTAINER" --network "$PREFIX-net" --network-alias postgres -e POSTGRES_USER="$DB_USER" \
  -e POSTGRES_DB="$DB_NAME" -e POSTGRES_PASSWORD=throwaway-test-only postgres:16-alpine >/dev/null || exit 1
# Over TCP: the image's first-start server listens on the socket only.
wait_for() { # SECONDS COMMAND...
  local end=$((SECONDS + $1)); shift
  until "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 0.3; done
}
wait_for 60 docker exec "$DB_CONTAINER" pg_isready -q -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" \
  || { echo "Postgres did not start" >&2; exit 1; }
docker run -d --name "$API_CONTAINER" --network "$PREFIX-net" -p 127.0.0.1::8080 \
  -e DATABASE_URL="jdbc:postgresql://postgres:5432/$DB_NAME" -e DATABASE_USERNAME="$DB_USER" \
  -e DATABASE_PASSWORD=throwaway-test-only -e REGISTRATION_MODE=open \
  -e JWT_SECRET=throwaway-secret-long-enough-for-hmac-sha256-0123456789abcdef "$IMAGE" >/dev/null || exit 1
API="http://$(docker port "$API_CONTAINER" 8080/tcp | head -1)"
wait_for 120 curl -fs "$API/actuator/health/readiness" \
  || { docker logs --tail 40 "$API_CONTAINER"; echo "the API did not start" >&2; exit 1; }

sql() { docker exec -i -e PGCLIENTENCODING=UTF8 "$DB_CONTAINER" psql -X -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA "$@"; }

# A copy of the migrated schema, plus helpers, as the template for each part. Ids
# are readable: t.id('b1') is b1000000-0000-4000-8000-000000000000.
sql <<'SQL' >/dev/null || exit 1
CREATE DATABASE t_template;
SQL
docker exec "$DB_CONTAINER" sh -c "pg_dump -U $DB_USER --schema-only $DB_NAME | psql -X -U $DB_USER -d t_template -v ON_ERROR_STOP=1 -q" >/dev/null || exit 1
DB_NAME=t_template sql <<'SQL' >/dev/null || exit 1
CREATE SCHEMA t;
CREATE FUNCTION t.id(tag text) RETURNS uuid LANGUAGE sql IMMUTABLE AS
  $$ SELECT CASE tag WHEN 'shared' THEN '00000000-0000-0000-0000-000000000000' ELSE rpad(tag, 8, '0') || '-0000-4000-8000-000000000000' END::uuid $$;
-- STATE is "shared", or "<user> pending" / "<user> rejected" with the user's tag.
CREATE FUNCTION t.scope(state text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT t.id(split_part(state, ' ', 1)) $$;
CREATE FUNCTION t.status(state text) RETURNS text LANGUAGE sql IMMUTABLE AS
  $$ SELECT CASE state WHEN 'shared' THEN 'APPROVED' ELSE upper(split_part(state, ' ', 2)) END $$;
CREATE FUNCTION t.brand(tag text, state text, name text, norm text, country text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  INSERT INTO brands (id, display_name, normalized_name, country, status, owner_scope, created_by)
  VALUES (t.id(tag), name, norm, country, t.status(state), t.scope(state), CASE WHEN state <> 'shared' THEN (SELECT id FROM users WHERE id = t.scope(state)) END) $$;
CREATE FUNCTION t.product(tag text, brand text, state text, name text, norm text, barcode text DEFAULT NULL,
                          size text DEFAULT NULL, abv numeric DEFAULT NULL, type text DEFAULT 'BOURBON', subtype text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  INSERT INTO products (id, brand_id, display_name, normalized_name, barcode, size, abv, type, subtype, status, owner_scope, created_by)
  VALUES (t.id(tag), t.id(brand), name, norm, barcode, size, abv, type, subtype, t.status(state), t.scope(state),
          CASE WHEN state <> 'shared' THEN (SELECT id FROM users WHERE id = t.scope(state)) END) $$;
CREATE FUNCTION t.claim(tag text, product text, usr text, barcode text, status text DEFAULT 'PENDING') RETURNS void LANGUAGE sql AS
  $$ INSERT INTO barcode_claims (id, product_id, user_id, barcode, status) VALUES (t.id(tag), t.id(product), t.id(usr), barcode, status) $$;
CREATE FUNCTION t.bottles(usr text, product text, n int DEFAULT 1) RETURNS void LANGUAGE sql AS
  $$ INSERT INTO bottles (product_id, user_id, notes, rating) SELECT t.id(product), t.id(usr), 'note ' || g, 4 FROM generate_series(1, n) g $$;
CREATE FUNCTION t.reset() RETURNS void LANGUAGE sql AS $$
  DELETE FROM users; DELETE FROM brands;
  INSERT INTO users (id, email, password_hash)
  SELECT t.id(tag), 'person-' || tag || '@example.com', 'unused' FROM unnest(ARRAY['aa', 'bb', 'cc']) tag $$;
CREATE TABLE t.before (id uuid, rest text);
CREATE FUNCTION t.bottle_rest(b bottles) RETURNS text LANGUAGE sql AS $$ SELECT (to_jsonb(b) - 'product_id')::text $$;
-- Everything the script could change, as one value.
CREATE FUNCTION t.print() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat((SELECT string_agg(b::text, E'\n' ORDER BY id) FROM brands b), '/', (SELECT string_agg(p::text, E'\n' ORDER BY id) FROM products p), '/',
                    (SELECT string_agg(c::text, E'\n' ORDER BY id) FROM barcode_claims c), '/', (SELECT string_agg(o::text, E'\n' ORDER BY id) FROM bottles o))) $$;
CREATE FUNCTION t.snap() RETURNS text LANGUAGE sql AS $$
  DELETE FROM t.before; INSERT INTO t.before SELECT b.id, t.bottle_rest(b) FROM bottles b; SELECT t.print() $$;
CREATE FUNCTION t.broken() RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(what, ', '), 'intact') FROM (
    SELECT 'a bottle is gone or changed' AS what WHERE EXISTS (SELECT 1 FROM t.before o LEFT JOIN bottles b USING (id) WHERE b.id IS NULL OR t.bottle_rest(b) <> o.rest)
    UNION ALL SELECT 'a bottle on a row its owner cannot see' WHERE EXISTS (
      SELECT 1 FROM bottles o JOIN products p ON p.id = o.product_id JOIN brands b ON b.id = p.brand_id
      WHERE p.owner_scope NOT IN (t.id('shared'), o.user_id) OR b.owner_scope NOT IN (t.id('shared'), o.user_id))
    UNION ALL SELECT 'a claim on a row its owner cannot see' WHERE EXISTS (
      SELECT 1 FROM barcode_claims o JOIN products p ON p.id = o.product_id WHERE p.owner_scope NOT IN (t.id('shared'), o.user_id))
    UNION ALL SELECT 'a product under a brand its viewers cannot see' WHERE EXISTS (
      SELECT 1 FROM products p JOIN brands b ON b.id = p.brand_id WHERE b.owner_scope NOT IN (t.id('shared'), p.owner_scope))) x $$;
SQL

# --- Checks -------------------------------------------------------------------------
FAILS=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILS=$((FAILS + 1)); }
# same DESCRIPTION EXPECTED ACTUAL
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1"; printf '      expected: %s\n      got:      %s\n' "$2" "$3"; fi; }
OUT="" STATUS=0 BEFORE="" AFTER=""
# has / hasnt DESCRIPTION FIXED_TEXT — looks in the output of the last run
has() { if [[ "$OUT" == *"$2"* ]]; then pass "$1"; else fail "$1 (missing: $2)"; printf '%s\n' "$OUT" | sed 's/^/      | /'; fi; }
hasnt() { if [[ "$OUT" != *"$2"* ]]; then pass "$1"; else fail "$1 (present: $2)"; printf '%s\n' "$OUT" | sed 's/^/      | /'; fi; }
# The first call must not read the test data that waits on standard input.
given() { sql -c "SELECT t.reset()" </dev/null >/dev/null && sql >/dev/null || fail "the test data did not load"; }
id() { printf '%-8s-0000-4000-8000-000000000000' "$1" | tr ' ' 0; }
ANSWER=""   # what to type at the question; empty means --yes
run() {
  BEFORE=$(sql -c "SELECT t.snap()")
  if [ -n "$ANSWER" ]; then OUT=$(printf '%s\n' "$ANSWER" | bash "$SCRIPT" "$@" 2>&1); STATUS=$?
  else OUT=$(bash "$SCRIPT" --yes "$@" </dev/null 2>&1); STATUS=$?; fi
  local after
  after=$(sql -c "SELECT t.broken() || '|' || t.print()")
  AFTER=${after#*|}
  [ "${after%%|*}" = intact ] || fail "after '$1': ${after%%|*}"
}
done_ok() { same "$1" "0 changed" "$STATUS $([ "$BEFORE" = "$AFTER" ] && echo same || echo changed)"; }
# refused DESCRIPTION TEXT — a non-zero exit, that message, and no change at all
refused() {
  same "$1: refused, nothing changed" "failed same" "$([ "$STATUS" -ne 0 ] && echo failed || echo ok) $([ "$BEFORE" = "$AFTER" ] && echo same || echo changed)"
  has "$1: says why" "$2"
}
# rows: "tag name state" per brand and product; where a product is, and who has how many bottles on it
brand() { sql -v "id=$(id "$1")" <<'SQL'
SELECT COALESCE((SELECT display_name || '|' || normalized_name || '|' || status || '|' || left(owner_scope::text, 2) FROM brands WHERE id = :'id'), 'gone');
SQL
}
product() { sql -v "id=$(id "$1")" <<'SQL'
SELECT COALESCE((SELECT display_name || '|' || left(brand_id::text, 2) || '|' || status || '|' || left(owner_scope::text, 2) || '|' || COALESCE(barcode, '-') FROM products WHERE id = :'id'), 'gone');
SQL
}
claims() { sql -c "SELECT COALESCE(string_agg(left(id::text, 2) || ':' || left(product_id::text, 2) || ':' || status, ' ' ORDER BY id), 'none') FROM barcode_claims"; }
# bottles per product: "f1=aa2,bb1 f2=..."
bottles() { sql -c "SELECT COALESCE(string_agg(p || '=' || u, ' ' ORDER BY p), 'none') FROM (SELECT p, string_agg(o || n, ',' ORDER BY o) u FROM (SELECT left(product_id::text, 2) p, left(user_id::text, 2) o, count(*) n FROM bottles GROUP BY 1, 2) x GROUP BY p) y"; }

# --- Part 1: list and find ----------------------------------------------------------
part_read() {
  given </dev/null
  run list
  same "list: an empty queue" "0" "$STATUS"
  has "list: says it is empty" "Waiting for review: 0 brands, 0 products, 0 barcode claims."

  LONG=$(printf 'Long name %.0s' $(seq 25))end
  given <<SQL
SELECT t.brand('b1', 'shared', 'Hibiki', 'hibiki'), t.brand('b2', 'aa pending', '$LONG', 'long', 'Phone 555 0100'),
       t.brand('b3', 'bb rejected', 'LONG', 'long'), t.brand('b4', 'dd pending', 'Left behind', 'left behind');
SELECT t.product('f1', 'b1', 'shared', '12 Year', '12 year', '4901777000001'),
       t.product('f2', 'b1', 'aa pending', '12 YEAR', '12 year', NULL, '750 ml, call me', 43.5, 'SCOTCH', 'sherry for Kim'),
       t.product('f3', 'b2', 'aa pending', 'Under it', 'under it');
SELECT t.claim('c1', 'f1', 'aa', '11111111'), t.claim('c2', 'f3', 'aa', '22222222'), t.claim('c3', 'f3', 'bb', '33333333', 'REJECTED');
SELECT t.bottles('aa', 'f2', 2), t.bottles('aa', 'f3');
UPDATE brands SET created_at = NOW() - INTERVAL '3 days 1 hour' WHERE id = t.id('b2');
SQL
  # c3 is a claim by somebody who cannot see the product: drop it, it only proves the check works.
  same "the visibility check itself works" "a claim on a row its owner cannot see" "$(sql -c "SELECT t.snap()" >/dev/null; sql -c "SELECT t.broken()")"
  sql -c "DELETE FROM barcode_claims WHERE id = t.id('c3')"
  run list
  same "list changes nothing" "0 $BEFORE" "$STATUS $AFTER"
  has "list: totals and the oldest entry" "Waiting for review: 2 brands, 2 products, 2 barcode claims. The oldest is 3 days old."
  has "list: a long name in full" "name: \"$LONG\""
  has "list: country" 'country: "Phone 555 0100"'
  has "list: subtype" 'subtype: "sherry for Kim"'
  has "list: size" 'size: "750 ml, call me"'
  has "list: abv" 'abv: "43.50"'
  has "list: type" 'type: "SCOTCH"'
  has "list: submitter and bottles" 'by user aa000000; 2 bottles'
  hasnt "list: never an email" '@example.com'
  has "list: brand's products and bottles" '1 product, 1 bottle'
  has "list: the shared row it would merge with" "approving merges it with product $(id f1) \"12 Year\" of brand \"Hibiki\" (shared), 0 bottles"
  has "list: another user's row it would merge with" "approving merges it with brand $(id b3) \"LONG\" (user bb000000, rejected), 0 bottles"
  has "list: a product that must wait for its brand" '(user aa000000, pending): approve it first'
  has "list: an entry of a deleted account" 'user dd000000, account deleted'
  has "list: orphan total" 'Left by deleted accounts, waiting or rejected: 1.'
  has "list: a claim that cannot be approved" 'cannot be approved: the product already has barcode "4901777000001"'
  hasnt "list: rejected rows are not in the queue" "$(id b3)
    name"
  run list --rejected
  has "list --rejected finds the id to approve again" "$(id b3)
    name: \"LONG\""

  # Terminal escapes, a bidi override, a zero-width space, a line break, a quote and a backslash
  given <<'SQL'
SELECT t.brand('b1', 'aa pending', E'Evil\x1B[2J\u202Egnp\u200B\nforged "x" \\', 'evil', E'\u009B1m\u2066');
SELECT t.product('f1', 'b1', 'aa pending', E'A\x07', 'a', NULL, E'\u00A0', NULL, 'GIN', E'\U000E0041\uFEFF');
SELECT t.claim('c1', 'f1', 'aa', E'1\r2');
SQL
  run list
  has "escapes: name" 'name: "Evil\u{1B}[2J\u{202E}gnp\u{200B}\u{A}forged \"x\" \\"'
  has "escapes: country" 'country: "\u{9B}1m\u{2066}"'
  has "escapes: product name" 'name: "A\u{7}"'
  has "escapes: size" 'size: "\u{A0}"'
  has "escapes: subtype" 'subtype: "\u{E0041}\u{FEFF}"'
  has "escapes: barcode" 'barcode: "1\u{D}2"'
  same "no control byte reaches the terminal" "" "$(printf '%s' "$OUT" | LC_ALL=C tr -d '\n\040-\176\200-\377')"
  run approve "$(id b1)"
  has "escapes: approve preview" 'name: "Evil\u{1B}[2J\u{202E}'
  sql -c "UPDATE products SET owner_scope = t.id('bb') WHERE id = t.id('f1')" >/dev/null
  given <<'SQL'
SELECT t.brand('b1', 'aa pending', E'Evil\x1B[2J', 'evil'), t.product('f1', 'b1', 'aa pending', 'A', 'a');
SQL
  run approve "$(id f1)"
  refused "escapes in an error message" 'Evil\u{1B}[2J'

  given <<'SQL'
SELECT t.brand('b1', 'shared', 'Hibiki', 'hibiki', 'Japan'), t.brand('b2', 'shared', 'Jack Daniel''s', 'jack daniels'),
       t.brand('b3', 'aa pending', 'Hibiki Secret', 'hibiki secret'), t.brand('b4', 'shared', 'Patrón', 'patron');
UPDATE brands SET aliases = 'Suntory', normalized_aliases = 'suntory' WHERE id = t.id('b1');
SELECT t.product('f1', 'b1', 'shared', '12 Year', '12 year', '4901777000001', '700 ml', 43), t.product('f2', 'b1', 'aa pending', 'Private 12', 'private 12'),
       t.product('f3', 'b2', 'shared', 'Old No. 7', 'old no 7');
SELECT t.bottles('aa', 'f1', 2), t.bottles('bb', 'f1');
SQL
  run find
  same "find changes nothing" "0 $BEFORE" "$STATUS $AFTER"
  has "find: all, without text" '3 brands, 2 products found.'
  has "find: a brand line" "$(id b1)  \"Hibiki\"  country \"Japan\"  aliases \"Suntory\"  1 product  3 bottles"
  has "find: a product line" "$(id f1)  \"Hibiki\" / \"12 Year\"  BOURBON  \"700 ml\"  43.00%  barcode \"4901777000001\"  3 bottles"
  hasnt "find: no private row" 'Secret'
  hasnt "find: no private product" 'Private 12'
  run find "JACK DANIEL'S"
  has "find: matches as the app does" '1 brand, 1 product found.'
  run find 'hibiki 12'
  has "find: brand and product together" '0 brands, 1 product found.'
  run find 4901777000001
  has "find: by barcode" '0 brands, 1 product found.'
  run find suntory
  has "find: by alias" "$(id b1)  \"Hibiki\""
  run find 'PATRÓN'
  has "find: accents" "$(id b4)  \"Patrón\""
  run find '%'
  refused "find: text without a letter or digit" 'needs a letter or a digit'
}

# --- Part 2: approve ----------------------------------------------------------------
part_approve() {
  given <<'SQL'
SELECT t.brand('b1', 'aa pending', 'Patrón', 'patron', 'Mexico'), t.brand('b2', 'bb pending', 'PATRON', 'patron'), t.brand('b3', 'cc rejected', 'patron', 'patron');
SELECT t.product('f1', 'b1', 'aa pending', 'Silver', 'silver'), t.product('f2', 'b2', 'bb pending', 'SILVER', 'silver'), t.product('f3', 'b3', 'cc rejected', 'Gold', 'gold');
SELECT t.bottles('aa', 'f1', 2), t.bottles('bb', 'f2'), t.bottles('cc', 'f3', 3), t.claim('c1', 'f3', 'cc', '33333333', 'REJECTED');
SQL
  ANSWER=n run approve "$(id b1)"
  refused "answering no" 'Nothing changed.'
  has "preview: what is published" 'Every user will see:'
  has "preview: every field" 'country: "Mexico"'
  has "preview: bottles" '2 bottles. Every user'
  has "preview: the rows it merges" "merge brand $(id b2) \"PATRON\" (user bb000000, pending)"
  has "preview: a rejected row too" "merge brand $(id b3) \"patron\" (user cc000000, rejected)"
  has "preview: how many bottles move" 'moves 3 bottles'
  ANSWER=" " run approve "$(id b1)"
  refused "an empty answer" 'Nothing changed.'
  ANSWER=y run approve "$(id b1)"
  done_ok "approve a brand after a yes"
  same "the brand is shared" 'Patrón|patron|APPROVED|00' "$(brand b1)"
  same "the pending twin is merged" gone "$(brand b2)"
  same "the rejected twin is merged" gone "$(brand b3)"
  same "its own product stays pending" 'Silver|b1|PENDING|aa|-' "$(product f1)"
  same "another user's product moves and stays theirs, though it has the same name" 'SILVER|b1|PENDING|bb|-' "$(product f2)"
  same "a product rejected with its brand waits again" 'Gold|b1|PENDING|cc|-' "$(product f3)"
  same "and so does its claim" 'c1:f3:PENDING' "$(claims)"
  same "every bottle is where it was" 'f1=aa2 f2=bb1 f3=cc3' "$(bottles)"
  run approve "$(id b1)"
  refused "approving twice" 'is already approved'
  run approve "$(id f1)" "$(id f3)"
  done_ok "approve several products at once"
  same "both users' bottles are on the approved row" 'f1=aa2,bb1 f3=cc3' "$(bottles)"
  same "one shared product is left" 'Silver|b1|APPROVED|00|-' "$(product f1)"
  same "the twin is gone" gone "$(product f2)"

  given <<'SQL'
SELECT t.brand('b1', 'shared', 'Hibiki', 'hibiki'), t.brand('b2', 'aa pending', 'HIBIKI, my phone is 555 0100', 'hibiki'), t.brand('b3', 'bb pending', 'Other', 'other');
SELECT t.product('f1', 'b1', 'shared', '12 Year', '12 year', '4901777000001', '700 ml', 43), t.product('f2', 'b2', 'aa pending', '12 YEAR', '12 year', NULL, '750 ml', 43),
       t.product('f3', 'b3', 'bb pending', 'Thing', 'thing');
SELECT t.bottles('aa', 'f2', 2), t.bottles('bb', 'f1'), t.bottles('bb', 'f3');
SQL
  run approve "$(id f3)"
  refused "a product under a pending brand" "Approve brand $(id b3) \"Other\" first"
  run approve "$(id b1)" "$(id b3)"
  refused "one bad id among several" 'is already approved'
  run approve "$(id b2)"
  done_ok "approve a brand the shared catalog already has"
  has "it says nothing new is published" 'nothing new is published'
  has "both sizes are shown" 'size differs: "750 ml" is dropped, "700 ml" stays'
  hasnt "equal values are not listed" 'abv differs'
  same "it is merged" gone "$(brand b2)"
  same "the shared name stays" 'Hibiki|hibiki|APPROVED|00' "$(brand b1)"
  same "its product met the shared one" 'f1=aa2,bb1 f3=bb1' "$(bottles)"
  same "the shared product keeps its values" '12 Year|b1|APPROVED|00|4901777000001' "$(product f1)"
  run approve "$(id b3)" "$(id f3)"
  done_ok "approve a brand and its product in one command"
  same "the product is shared" 'Thing|b3|APPROVED|00|-' "$(product f3)"
  run approve "$(id dead)"
  refused "an id that does not exist" 'there is no entry'

  given <<'SQL'
SELECT t.brand('b1', 'aa rejected', 'Back', 'back'), t.product('f1', 'b1', 'aa rejected', 'One', 'one'), t.bottles('aa', 'f1');
SELECT t.brand('b2', 'dd pending', 'Orphan', 'orphan'), t.brand('b3', 'aa pending', 'Twin', 'twin'), t.brand('b4', 'bb pending', 'twin', 'twin');
SQL
  run approve "$(id b1)"
  done_ok "approve reverses a rejection"
  same "its product waits again" 'One|b1|PENDING|aa|-' "$(product f1)"
  run approve "$(id b2)"
  refused "text of a deleted account is not published" 'account that added this was deleted'
  run approve "$(id b3)" "$(id b4)"
  refused "an id that an earlier one absorbs" 'it was merged there'

}

# --- Part 3: reject, and barcode claims ---------------------------------------------
part_reject() {
  given <<'SQL'
SELECT t.brand('b1', 'aa pending', 'Kept', 'kept'), t.brand('b2', 'aa pending', 'Unused', 'unused'), t.brand('b3', 'shared', 'Shared', 'shared');
SELECT t.product('f1', 'b1', 'aa pending', 'Used', 'used'), t.product('f2', 'b1', 'aa pending', 'Unused', 'unused'), t.product('f3', 'b1', 'aa pending', 'Claimed', 'claimed'),
       t.product('f4', 'b2', 'aa pending', 'Unused', 'unused'), t.product('f5', 'b3', 'bb pending', 'Mine', 'mine'), t.product('f6', 'b3', 'shared', 'All', 'all');
SELECT t.bottles('aa', 'f1', 2), t.bottles('bb', 'f5'), t.claim('c1', 'f3', 'aa', '11111111');
SQL
  run reject "$(id b1)"
  done_ok "reject a brand in use"
  same "it stays, private to its creator" 'Kept|kept|REJECTED|aa' "$(brand b1)"
  same "its product with bottles is rejected too" 'Used|b1|REJECTED|aa|-' "$(product f1)"
  same "its unused product is removed" gone "$(product f2)"
  same "a product with only a claim is kept" 'Claimed|b1|REJECTED|aa|-' "$(product f3)"
  same "the claim leaves the queue" 'c1:f3:REJECTED' "$(claims)"
  run reject "$(id b2)"
  done_ok "reject an unused brand"
  same "it is removed" "gone gone" "$(brand b2) $(product f4)"
  run reject "$(id f5)"
  done_ok "reject a product"
  same "it stays, private to its creator" 'Mine|b3|REJECTED|bb|-' "$(product f5)"
  run reject "$(id f5)"
  refused "rejecting twice" 'is already rejected'
  run reject "$(id f6)"
  refused "rejecting an approved product" 'is approved'
  run reject "$(id b3)"
  refused "rejecting an approved brand" 'is approved'

  # --- Barcodes
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'Hibiki', 'hibiki');
SELECT t.product('f1', 'b1', 'shared', 'One', 'one'), t.product('f2', 'b1', 'shared', 'Two', 'two', '22222222'), t.product('f3', 'b1', 'aa pending', 'Three', 'three'), t.product('f4', 'b1', 'shared', 'Four', 'four');
SELECT t.claim('c1', 'f1', 'aa', '11111111'), t.claim('c2', 'f1', 'bb', '11111111', 'REJECTED'), t.claim('c3', 'f4', 'cc', '11111111'),
       t.claim('c4', 'f2', 'aa', '44444444'), t.claim('c5', 'f3', 'aa', '55555555'), t.claim('c6', 'f4', 'aa', '22222222'), t.claim('c7', 'f4', 'bb', '77777777');
SQL
  run approve-barcode "$(id c5)"
  refused "a claim on a pending product" 'is not approved'
  run approve-barcode "$(id c4)"
  refused "a claim on a product with a barcode" 'already has another barcode, "22222222"'
  run approve-barcode "$(id c6)"
  refused "a claim of a barcode on another product" 'is already on product'
  run approve "$(id c1)"
  refused "approve with a claim's id" 'use approve-barcode'
  run approve-barcode "$(id f1)"
  refused "approve-barcode with a product's id" 'not a barcode claim'
  run approve-barcode "$(id c1)"
  done_ok "approve a barcode"
  has "it names the conflict" "conflict: claim $(id c3)"
  same "the product has it" 'One|b1|APPROVED|00|11111111' "$(product f1)"
  same "claims of it on this product are settled, the conflict stays" 'c3:f4:PENDING c4:f2:PENDING c5:f3:PENDING c6:f4:PENDING c7:f4:PENDING' "$(claims)"
  run reject-barcode "$(id c3)" "$(id c4)"
  done_ok "reject two barcodes"
  same "they are kept for their users, out of the queue" 'c3:f4:REJECTED c4:f2:REJECTED c5:f3:PENDING c6:f4:PENDING c7:f4:PENDING' "$(claims)"
  run reject-barcode "$(id c3)"
  refused "rejecting a barcode twice" 'is already rejected'
  run reject-barcode "$(id c7)"
  run approve-barcode "$(id c7)"
  done_ok "approve a rejected barcode"
}

# --- Part 4: merge, purge-orphans ---------------------------------------------------
part_merge() {
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'From', 'from'), t.brand('b2', 'shared', 'Into', 'into', 'Japan'), t.brand('b3', 'aa pending', 'Mine', 'mine'), t.brand('b4', 'bb pending', 'Theirs', 'theirs'), t.brand('b5', 'aa rejected', 'Mine too', 'mine too');
UPDATE brands SET aliases = 'Old|Into|Süß', normalized_aliases = 'old|into|suß' WHERE id = t.id('b1');
UPDATE brands SET aliases = 'OLD', normalized_aliases = 'old' WHERE id = t.id('b2');
SELECT t.product('f1', 'b1', 'shared', 'Same', 'same', '11111111'), t.product('f2', 'b2', 'shared', 'SAME', 'same'),
       t.product('f3', 'b1', 'aa pending', 'Priv', 'priv'), t.product('f4', 'b2', 'aa rejected', 'PRIV', 'priv'),
       t.product('f5', 'b1', 'bb pending', 'priv', 'priv'), t.product('f6', 'b1', 'cc pending', 'same', 'same'), t.product('f7', 'b1', 'shared', 'Only here', 'only here', '77777777'),
       t.product('f8', 'b3', 'aa pending', 'Eight', 'eight'), t.product('f9', 'b5', 'aa rejected', 'Eight', 'eight');
SELECT t.bottles('aa', 'f1'), t.bottles('bb', 'f1', 2), t.bottles('aa', 'f3'), t.bottles('aa', 'f4'), t.bottles('bb', 'f5'), t.bottles('cc', 'f6', 2), t.bottles('cc', 'f7'), t.bottles('aa', 'f8'), t.bottles('aa', 'f9');
SELECT t.claim('c1', 'f2', 'cc', '11111111'), t.claim('c2', 'f6', 'cc', '66666666'), t.claim('c3', 'f4', 'aa', '33333333', 'REJECTED');
SQL
  run merge "$(id b1)" "$(id b3)"
  refused "an approved brand into a private one" 'the target must be approved'
  run merge "$(id b3)" "$(id b4)"
  refused "one user's brand into another's" 'the target must be approved'
  run merge "$(id f1)" "$(id f3)"
  refused "an approved product into a private one" 'the target must be approved'
  run merge "$(id f3)" "$(id f5)"
  refused "one user's product into another's" 'the target must be approved'
  run merge "$(id b1)" "$(id f1)"
  refused "a brand into a product" 'only two brands or two products'
  run merge "$(id b1)" "$(id b1)"
  refused "an entry into itself" 'both ids are the same'
  run merge "$(id b1)" "$(id b2)"
  done_ok "merge two approved brands"
  same "the source is gone" gone "$(brand b1)"
  same "a shared match: bottles moved, another user's private twin too, private rows by scope" 'f2=aa1,bb2,cc2 f4=aa2 f5=bb1 f7=cc1 f8=aa1 f9=aa1' "$(bottles)"
  same "the approved barcode moved with it" 'SAME|b2|APPROVED|00|11111111' "$(product f2)"
  same "no match: the product moved, barcode and all" 'Only here|b2|APPROVED|00|77777777' "$(product f7)"
  same "a private product moved and stays private" 'priv|b2|PENDING|bb|-' "$(product f5)"
  same "pending met rejected in one user's scope: it waits for review" 'PRIV|b2|PENDING|aa|-' "$(product f4)"
  same "the claim the moved barcode made needless is gone, the others live" 'c2:f2:PENDING c3:f4:PENDING' "$(claims)"
  same "aliases came along, without the target's own name or a repeat" 'OLD|Süß/old|suß' "$(sql -c "SELECT aliases || '/' || normalized_aliases FROM brands WHERE id = t.id('b2')")"
  has "differences are shown" 'country differs: (none) here, "Japan" stays'
  run merge "$(id b5)" "$(id b3)"
  done_ok "merge two private brands of one user"
  same "rejected into pending: pending" 'Eight|b3|PENDING|aa|-' "$(product f8)"
  same "both bottles are on it" 'f8=aa2' "$(bottles | grep -o 'f8=[^ ]*')"
  run merge "$(id f8)" "$(id f2)"
  done_ok "merge a private product into an approved one of another brand"

  # --- Barcodes on both sides
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'From', 'from'), t.brand('b2', 'shared', 'Into', 'into');
SELECT t.product('f1', 'b1', 'shared', 'Same', 'same', '11111111'), t.product('f2', 'b2', 'shared', 'Same', 'same', '22222222'), t.bottles('aa', 'f1'), t.bottles('bb', 'f2');
SQL
  run merge "$(id f1)" "$(id f2)"
  refused "two approved barcodes" '--discard-barcode'
  run merge "$(id b1)" "$(id b2)"
  refused "two approved barcodes under merged brands" 'both products have an approved barcode'
  run merge "$(id b1)" "$(id b2)" --discard-barcode
  done_ok "merge with --discard-barcode"
  has "it names the barcode it drops" 'barcode "11111111" is discarded, "22222222" stays'
  same "the target keeps its own" 'Same|b2|APPROVED|00|22222222' "$(product f2)"

  # --- Merge rule 4: one user cannot hold one barcode twice, so no claims can collide
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'X', 'x'), t.product('f1', 'b1', 'shared', '1', '1'), t.product('f2', 'b1', 'shared', '2', '2'), t.claim('c1', 'f1', 'aa', '11111111');
SQL
  OUT=$(sql -c "SELECT t.claim('c2', 'f2', 'aa', '11111111')" 2>&1)
  has "the schema refuses a second claim of a barcode by one user" 'uq_barcode_claims_barcode_user'
  sql -c "SELECT t.claim('c2', 'f2', 'bb', '11111111')" >/dev/null
  run merge "$(id f1)" "$(id f2)"
  same "two users' claims of one barcode both survive a merge" 'c1:f2:PENDING c2:f2:PENDING' "$(claims)"

  # --- A failure halfway changes nothing
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'From', 'from'), t.brand('b2', 'shared', 'Into', 'into'), t.brand('b3', 'aa pending', 'Fine', 'fine');
SELECT t.product('f1', 'b1', 'shared', 'Same', 'same', '11111111'), t.product('f2', 'b2', 'shared', 'Same', 'same'), t.bottles('aa', 'f1'), t.bottles('bb', 'f2');
CREATE SEQUENCE t.deletes;
CREATE FUNCTION t.break_brand_delete() RETURNS trigger LANGUAGE plpgsql AS $$
  BEGIN IF nextval('t.deletes') = 2 THEN RAISE EXCEPTION 'broken on purpose'; END IF; RETURN OLD; END $$;
CREATE TRIGGER break_brand_delete BEFORE DELETE ON brands FOR EACH ROW EXECUTE FUNCTION t.break_brand_delete();
SQL
  run merge "$(id b1)" "$(id b2)"
  refused "a failure at the last step, after the preview went well" 'broken on purpose'
  sql -c "ALTER SEQUENCE t.deletes RESTART" >/dev/null
  run approve "$(id b3)" "$(id b2)"
  refused "a bad second id" 'is already approved'
  sql -c "DROP TRIGGER break_brand_delete ON brands" >/dev/null

  # --- purge-orphans
  given <<'SQL'
SELECT t.brand('b1', 'dd pending', 'Gone', 'gone'), t.brand('b2', 'dd rejected', 'Gone too', 'gone too'), t.brand('b3', 'shared', 'Stays', 'stays'), t.brand('b4', 'aa pending', 'Alive', 'alive');
SELECT t.product('f1', 'b1', 'dd pending', '1', '1'), t.product('f2', 'b3', 'dd rejected', '2', '2'), t.product('f3', 'b3', 'shared', '3', '3'), t.product('f4', 'b4', 'aa pending', '4', '4'), t.product('f5', 'b3', 'aa rejected', '5', '5');
SELECT t.bottles('aa', 'f3');
SQL
  ANSWER=n run purge-orphans
  refused "purge-orphans, answered no" 'In total: 2 products and 2 brands.'
  run purge-orphans
  done_ok "purge-orphans"
  same "orphans are gone, whether pending or rejected" 'gone gone gone gone' "$(brand b1) $(brand b2) $(product f1) $(product f2)"
  same "shared and living users' rows stay, even unused" '2 3' "$(sql -c 'SELECT (SELECT count(*) FROM brands) || $$ $$ || (SELECT count(*) FROM products)')"
  ANSWER=n run purge-orphans
  same "nothing to purge: no question, no error" "0 Working on database container '$DB_CONTAINER'."$'\n'"Nothing to purge." "$STATUS $OUT"
}

# --- Part 5: rename, hostile names --------------------------------------------------
part_names() {
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'JACK DANIELS', 'jack daniels'), t.brand('b2', 'shared', 'Hibiki', 'hibiki'), t.brand('b3', 'aa pending', 'Hibikki', 'hibikki'), t.brand('b4', 'bb pending', 'Suntory', 'suntory');
SELECT t.product('f1', 'b1', 'shared', 'OLD NO 7', 'old no 7'), t.product('f2', 'b1', 'shared', 'Honey', 'honey'), t.product('f3', 'b1', 'aa pending', 'Hony', 'hony'), t.bottles('aa', 'f3');
SQL
  run rename "$(id b1)" "Jack  Daniel's "
  done_ok "rename with the same key"
  same "only the shown name changed, spaces collapsed" "Jack Daniel's|jack daniels|APPROVED|00" "$(brand b1)"
  run rename "$(id b1)" "Jack Daniel's"
  refused "a rename to the same name" 'already its name'
  run rename "$(id b1)" 'Patrón'
  done_ok "rename with a new free key, accents and all"
  same "both columns changed" 'Patrón|patron|APPROVED|00' "$(brand b1)"
  run rename "$(id b1)" '山崎 12年'
  same "a non-Latin name" '山崎 12年|山崎 12年|APPROVED|00' "$(brand b1)"
  run rename "$(id b1)" 'HIBIKI!'
  refused "a brand name that is taken" "merge $(id b1) $(id b2)"
  run rename "$(id f1)" 'honey'
  refused "a product name that is taken" "merge $(id f1) $(id f2)"
  run rename "$(id b1)" 'Suntory'
  done_ok "a name only a private row has"
  has "it says so" '1 private row of other users with this name: approving merges them'
  run rename "$(id b3)" 'Hibiki'
  done_ok "a private row renamed to a shared name"
  has "it says approving will merge" "approving the entry will merge it into $(id b2)"
  run rename "$(id f3)" 'Honey'
  has "the same for a product" "approving the entry will merge it into $(id f2)"
  N255=$(printf 'x%.0s' $(seq 255))
  run rename "$(id b1)" "$N255"
  done_ok "a name of 255 characters"
  run rename "$(id b1)" "${N255}x"
  refused "a name of 256 characters" 'at most 255 characters'
  # Each syllable becomes three letters once normalized.
  run rename "$(id b1)" "$(printf '각%.0s' $(seq 100))"
  refused "a name whose normalized form is too long" 'at most 255 characters'
  run rename "$(id b1)" '!!!'
  refused "a name with nothing left" 'needs a letter or a digit'
  run rename "$(id b1)" $'Two\nLines'
  refused "a name with a line break" 'line break'
  run rename "$(id b1)" $'Bad\xF3'
  refused "a name that is not UTF-8" 'not valid UTF-8'
  same "too many words" 2 "$(bash "$SCRIPT" rename "$(id b1)" Two Words >/dev/null 2>&1; echo $?)"

  EVIL="'; DROP TABLE bottles; -- \$(touch $WORK/pwned) \`id\` \\ :'op' \"q\" | & %s"
  run rename "$(id b1)" "$EVIL"
  done_ok "quotes, SQL, shell characters"
  same "are stored as typed" "$EVIL" "$(sql -c "SELECT display_name FROM brands WHERE id = t.id('b1')")"
  same "and ran nothing" absent "$([ -e "$WORK/pwned" ] && echo present || echo absent)"
  run rename "$(id b1)" $'Esc\e[2J\xE2\x80\xAE'
  has "escape codes in a new name are shown as escapes" 'to "Esc\u{1B}[2J\u{202E}"'
  run rename -- "$(id b1)" '-dash'
  same "a name that starts with a dash" '-dash|dash|APPROVED|00' "$(brand b1)"

}

# --- Part 6: aliases ----------------------------------------------------------------
part_aliases() {
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'Hibiki', 'hibiki'), t.brand('b2', 'aa pending', 'Mine', 'mine'), t.product('f1', 'b1', 'shared', 'X', 'x');
SQL
  aliases() { sql -c "SELECT COALESCE(aliases, '-') || '/' || COALESCE(normalized_aliases, '-') FROM brands WHERE id = t.id('b1')"; }
  run alias-add "$(id b1)" 'Suntory'
  done_ok "alias-add"
  run alias-add "$(id b1)" 'Màison'
  same "both columns, in step" 'Suntory|Màison/suntory|maison' "$(aliases)"
  # The app's own test: normalized_aliases LIKE '%<normalized text>%'
  same "a search does not match across two aliases" 0 "$(sql -c "SELECT count(*) FROM brands WHERE normalized_aliases LIKE '%suntory maison%' OR normalized_aliases LIKE '%suntorymaison%'")"
  run alias-add "$(id b1)" 'SUNTORY'
  refused "an alias it has" 'already has the alias "Suntory"'
  run alias-add "$(id b1)" 'hibiki'
  refused "its own name as an alias" 'the name of the brand itself'
  run alias-add "$(id b1)" 'a|b'
  refused "the separator in an alias" 'cannot hold the character |'
  run alias-add "$(id b2)" 'Alias'
  refused "an alias on a pending brand" 'only an approved brand'
  run alias-add "$(id f1)" 'Alias'
  refused "an alias on a product" 'only brands have aliases'
  sql -c "UPDATE brands SET aliases = 'Suntory|' || repeat('y', 480), normalized_aliases = 'suntory|' || repeat('y', 480) WHERE id = t.id('b1')" >/dev/null
  run alias-add "$(id b1)" 'twelve chars'
  refused "aliases past 500 characters" 'no longer fit in 500 characters'
  run alias-add "$(id b1)" 'eleven char'
  done_ok "aliases of exactly 500 characters"
  run alias-remove "$(id b1)" 'nope'
  refused "removing an alias it does not have" 'has no alias "nope"'
  run alias-remove "$(id b1)" "$(printf 'Y%.0s' $(seq 480))"
  done_ok "alias-remove"
  same "the other two are left" 'Suntory|eleven char/suntory|eleven char' "$(aliases)"
  run alias-remove "$(id b1)" 'suntory'
  run alias-remove "$(id b1)" 'eleven char'
  same "removing the last one empties both columns" '-/-' "$(aliases)"
  sql -c "UPDATE brands SET aliases = 'A|B', normalized_aliases = 'a' WHERE id = t.id('b1')" >/dev/null
  run alias-add "$(id b1)" 'C'
  refused "columns that are out of step" 'do not hold the same number'
}

# --- Part 7: a second session at the same time --------------------------------------
part_concurrent() {
  local f="$WORK/second"
  waiting() { [ "$(sql -c "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = '$1' AND wait_event LIKE '$2'")" -gt 0 ]; }
  data() { given <<'SQL'
SELECT t.brand('b1', 'shared', 'From', 'from'), t.brand('b2', 'shared', 'Into', 'into');
SELECT t.product('f1', 'b1', 'shared', 'Same', 'same'), t.product('f2', 'b2', 'shared', 'Same', 'same'), t.product('f3', 'b1', 'shared', 'Moves', 'moves');
SELECT t.bottles('aa', 'f1'), t.bottles('bb', 'f3');
SQL
  }

  # The other session's insert comes first and is not committed yet.
  data
  sql -c "SELECT t.snap()" >/dev/null
  sql -c "BEGIN" -c "SELECT t.bottles('cc', 'f1')" -c "SELECT pg_sleep(3)" -c "COMMIT" >"$f" 2>&1 &
  local other=$!
  wait_for 10 waiting Timeout PgSleep
  bash "$SCRIPT" --yes merge "$(id b1)" "$(id b2)" >"$f.out" 2>&1 &
  local script=$!
  wait_for 10 waiting Lock '%'; same "second session first: the script waits for it" 0 $?
  wait "$other"; wait "$script"; same "the script then succeeds" 0 $?
  same "its bottle moved with the rest" 'f2=aa1,cc1 f3=bb1' "$(bottles)"
  same "nothing is broken" intact "$(sql -c 'SELECT t.broken()')"

  # The insert arrives while the merge is about to delete the row it points at. A test
  # trigger holds the merge open there; the sequence skips the preview's own delete.
  sql >/dev/null <<'SQL'
CREATE SEQUENCE t.holds;
CREATE FUNCTION t.hold() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF nextval('t.holds') = 2 THEN PERFORM pg_sleep(2.5); END IF; RETURN OLD; END $$;
CREATE TRIGGER hold BEFORE DELETE ON products FOR EACH ROW EXECUTE FUNCTION t.hold();
SQL
  data
  # data() deletes products as well.
  sql -c "ALTER SEQUENCE t.holds RESTART" -c "SELECT t.snap()" >/dev/null
  bash "$SCRIPT" --yes merge "$(id b1)" "$(id b2)" >"$f.out" 2>&1 &
  script=$!
  wait_for 10 waiting Timeout PgSleep; same "the merge is held open before its delete" 0 $?
  sql -c "SELECT t.bottles('cc', 'f1')" >"$f" 2>&1 &
  other=$!
  sql -c "SELECT t.bottles('cc', 'f3')" >"$f.moved" 2>&1 &
  local moved=$!
  wait_for 2 waiting Lock '%'; same "the second session waits for the merge" 0 $?
  wait "$script"; same "the merge succeeds" 0 $?
  wait "$other"; same "an insert on the merged product fails, it is not swallowed" failed "$([ $? -ne 0 ] && echo failed || echo succeeded)"
  OUT=$(cat "$f"); has "with a foreign key error" 'violates foreign key constraint'
  wait "$moved"; same "an insert on the moved product succeeds" 0 $?
  same "every committed bottle exists" 'f2=aa1 f3=bb1,cc1' "$(bottles)"
  same "nothing is broken after that" intact "$(sql -c 'SELECT t.broken()')"
  sql -c "DROP TRIGGER hold ON products" >/dev/null

  # A bottle is added while the question is on the screen.
  data
  sql -c "SELECT t.snap()" >/dev/null
  : >"$f.out"
  { wait_for 10 grep -q 'Moves' "$f.out"; sleep 0.3; sql -c "SELECT t.bottles('cc', 'f1')" >/dev/null; echo y; } \
    | bash "$SCRIPT" merge "$(id b1)" "$(id b2)" >"$f.out" 2>&1
  same "a bottle added after the preview stops the merge" 1 $?
  OUT=$(cat "$f.out"); has "it says why" 'the catalog changed after the preview'
  same "and nothing moved" 'f1=aa1,cc1 f3=bb1' "$(bottles)"
}

# --- Part 8: the wrong containers, and the command line -----------------------------
part_setup() {
  given <<'SQL'
SELECT t.brand('b1', 'shared', 'Hibiki', 'hibiki');
SQL
  API_CONTAINER="$PREFIX-missing" run rename "$(id b1)" 'New'
  refused "no API container" "There is no API container '$PREFIX-missing'"
  API_CONTAINER="$DB_CONTAINER" run rename "$(id b1)" 'New'
  refused "a container that is not the API" "Could not normalize the name with the image of container '$DB_CONTAINER'"
  API_CONTAINER="$PREFIX-missing" run list
  same "list needs no API container" 0 "$STATUS"
  OUT=$(DB_CONTAINER="$PREFIX-missing" bash "$SCRIPT" list 2>&1); STATUS=$?
  same "no database container" 1 "$STATUS"
  has "no database container: says so" "Database container '$PREFIX-missing' is not running"
  OUT=$(DB_NAME=postgres bash "$SCRIPT" list 2>&1); STATUS=$?
  same "a database before V14" 1 "$STATUS"
  has "a database before V14: says so" 'migration V14'

  # The connection breaks after the server committed: a docker that does the work of
  # the applying call and then fails, as a killed docker exec would.
  mkdir "$WORK/bin"
  cat >"$WORK/bin/docker" <<SH
#!/usr/bin/env bash
"$(command -v docker)" "\$@"; status=\$?
for arg in "\$@"; do case "\$arg" in plan=?*) exit 137 ;; esac; done
exit "\$status"
SH
  chmod +x "$WORK/bin/docker"
  PATH="$WORK/bin:$PATH" run rename "$(id b1)" 'Committed'
  same "a connection lost after the commit is an error" "1 Committed|committed|APPROVED|00" "$STATUS $(brand b1)"
  has "it says the outcome is unknown" 'may or may not have been done'
  hasnt "it does not claim that nothing changed" 'Nothing changed'

  wrong() { OUT=$(bash "$SCRIPT" "${@:2}" 2>&1 </dev/null); same "usage: $1" 2 $?; }
  wrong "no command"
  wrong "an unknown command" delete "$(id b1)"
  wrong "an unknown option" list --force
  wrong "no id" approve
  wrong "a short id" approve b1000000
  has "a short id: says so" 'Not an id: b1000000'
  wrong "SQL as an id" approve "b1' OR true --"
  wrong "an id with an escape code" approve $'\e[2J'
  hasnt "an id with an escape code: not printed raw" $'\e'
  wrong "one id for a merge" merge "$(id b1)"
  wrong "--discard-barcode elsewhere" approve "$(id b1)" --discard-barcode
}

# --- Part 9: through the app --------------------------------------------------------
part_api() {
  DB_NAME=bottlevault
  call() { # METHOD PATH TOKEN [JSON]
    curl -s -X "$1" "$API$2" -H "Authorization: Bearer $3" -H 'Content-Type: application/json; charset=utf-8' ${4:+--data-binary "$4"}
  }
  account() { curl -s "$API/api/auth/register" -H 'Content-Type: application/json' -d "{\"email\":\"$1@example.com\",\"password\":\"Throwaway-Test-0nly!\"}" | grep -o '"accessToken":"[^"]*"' | cut -d'"' -f4; }
  first_id() { grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4; }
  local a b brand product shot
  a=$(account first) b=$(account second)
  [ -n "$a" ] && [ -n "$b" ] || { fail "could not register two accounts"; return; }
  brand=$(call POST /api/brands "$a" '{"name":"Quiet Cellar","country":"Japan"}' | first_id)
  product=$(call POST /api/products "$a" "{\"name\":\"Quiet Twelve\",\"brandId\":\"$brand\",\"type\":\"GIN\",\"barcode\":\"12345678\"}" | grep -o '"id":"[^"]*"' | cut -d'"' -f4 | grep -v "$brand" | head -1)
  call POST /api/bottles "$a" "{\"productId\":\"$product\"}" >/dev/null
  same "app: before approval the other user finds nothing" '[]' "$(call GET '/api/brands?search=quiet' "$b")"
  bash "$SCRIPT" --yes approve "$brand" "$product" >"$WORK/api" 2>&1 || { fail "approve through the script"; cat "$WORK/api"; }
  OUT=$(call GET '/api/brands?search=quiet' "$b"); has "app: after approval they find the brand" "$brand"
  OUT=$(call GET "/api/products?brandId=$brand" "$b"); has "app: and the product" "$product"
  has "app: without the marker" '"pending":false'
  bash "$SCRIPT" --yes approve-barcode "$(sql -c 'SELECT id FROM barcode_claims')" >"$WORK/api" 2>&1 || { fail "approve-barcode through the script"; cat "$WORK/api"; }
  OUT=$(call GET /api/barcode/12345678 "$b"); has "app: and their scan of its barcode" "$product"

  brand=$(call POST /api/brands "$a" '{"name":"Loud Cellar"}' | first_id)
  product=$(call POST /api/products "$a" "{\"name\":\"Loud One\",\"brandId\":\"$brand\",\"type\":\"GIN\"}" | grep -o '"id":"[^"]*"' | cut -d'"' -f4 | grep -v "$brand" | head -1)
  call POST /api/bottles "$a" "{\"productId\":\"$product\"}" >/dev/null
  bash "$SCRIPT" --yes reject "$brand" >"$WORK/api" 2>&1 || { fail "reject through the script"; cat "$WORK/api"; }
  OUT=$(call GET '/api/brands?search=loud' "$a"); has "app: after a rejection its creator still sees it" "$brand"
  has "app: with the usual marker" '"pending":true'
  OUT=$(call GET /api/bottles "$a"); has "app: and still has the bottle" "$product"
  same "app: the other user does not see it" '[]' "$(call GET '/api/brands?search=loud' "$b")"
  bash "$SCRIPT" --yes rename "$brand" 'Patrón Çelik' >"$WORK/api" 2>&1
  OUT=$(call GET '/api/brands?search=patron%20celik' "$a"); has "app: a renamed entry is found by the app's own normalizer" 'Patrón Çelik'
  shot=$(sql -c "SELECT count(*) FROM bottles")
  same "app: both bottles exist" 2 "$shot"
}

# Each part in a subshell with its own database, all at the same time.
PARTS="${*:-read approve reject merge names aliases concurrent setup api}"
for part in $PARTS; do
  [ "$part" = api ] || sql -c "CREATE DATABASE t_$part TEMPLATE t_template" >/dev/null || exit 1
done
for part in $PARTS; do
  (DB_NAME="t_$part"; SECONDS=0; "part_$part"; echo "($SECONDS s)"; echo "$FAILS" >"$WORK/$part.fails") >"$WORK/$part.log" 2>&1 &
done
wait
TOTAL=0 PASSED=0
for part in $PARTS; do
  echo "--- $part"
  cat "$WORK/$part.log"
  PASSED=$((PASSED + $(grep -c '^PASS' "$WORK/$part.log")))
  TOTAL=$((TOTAL + $(cat "$WORK/$part.fails" 2>/dev/null || echo 1)))
done
echo
if [ "$TOTAL" -gt 0 ]; then echo "$PASSED passed, $TOTAL check(s) failed"; exit 1; fi
echo "all $PASSED checks passed"
