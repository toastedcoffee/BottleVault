#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
# catalog-review.sh — review what users add to the BottleVault catalog
#
# Usage:
#   catalog-review.sh list [--rejected]            what waits for review (or was rejected)
#   catalog-review.sh find [text]                  approved brands and products, with their ids
#   catalog-review.sh approve <id>...              publish a brand or product to every user
#   catalog-review.sh approve-barcode <claim-id>...
#   catalog-review.sh reject <id>...               keep it private to the user who added it
#   catalog-review.sh reject-barcode <claim-id>...
#   catalog-review.sh merge <from-id> <into-id> [--discard-barcode]
#   catalog-review.sh rename <id> <new name>
#   catalog-review.sh alias-add <brand-id> <alias>
#   catalog-review.sh alias-remove <brand-id> <alias>
#   catalog-review.sh purge-orphans                remove what deleted accounts left behind
#
# Every changing command shows what it will do and asks once; --yes skips the
# question. Put -- before a name that starts with a dash.
#
# The preview runs the real change and rolls it back. After the answer each id is
# done in a transaction of its own, which stops, with nothing changed, if it would
# no longer do exactly what the preview showed.
#
# Text that users typed is shown in double quotes. Control characters and invisible
# characters in it are shown as \u{HEX}, a quote as \" and a backslash as \\.
#
# Requirements: run on the Docker host as root; the stack must be running. rename,
# find <text> and the alias commands also start a short-lived container from the
# API's own image, with no network, to normalize the name the way the app does.
# Env: DB_CONTAINER (default bottlevault-db), DB_USER, DB_NAME (default bottlevault),
#      API_CONTAINER (default bottlevault-api).

set -euo pipefail

DB_CONTAINER="${DB_CONTAINER:-bottlevault-db}"
DB_USER="${DB_USER:-bottlevault}"
DB_NAME="${DB_NAME:-bottlevault}"
API_CONTAINER="${API_CONTAINER:-bottlevault-api}"

die() { printf '%s\n' "$*" >&2; exit 1; }
usage() { sed -n '/^# Usage:/,/^#$/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
# An argument as typed, safe to print: LC_ALL=C makes %q escape every byte that is not plain ASCII.
shown() { LC_ALL=C printf '%q' "$1"; }

# Code points shown as \u{HEX}: controls, invisible formatting (bidi overrides,
# joiners, tags, variation selectors), blanks other than a plain space, and private
# use, which has no agreed glyph.
INVISIBLE="0000-001F 007F-00A0 00AD-00AD 034F-034F 0600-0605 061C-061C 06DD-06DD 070F-070F
  0890-0891 08E2-08E2 115F-1160 1680-1680 17B4-17B5 180B-180F 2000-200F 2028-202F 205F-206F
  2800-2800 3000-3000 3164-3164 E000-F8FF FE00-FE0F FEFF-FEFF FFA0-FFA0 FFF0-FFFC FFFE-FFFF
  110BD-110BD 110CD-110CD 13430-13455 1BCA0-1BCA3 1D173-1D17A E0000-10FFFF"
invisible_ranges() { # the same as a Postgres int4multirange literal
  local r out=""
  for r in $INVISIBLE; do out+="${out:+,}[$((16#${r%-*})),$((16#${r#*-}))]"; done
  printf '{%s}' "$out"
}

# --- The review logic ---------------------------------------------------------------
# Functions in pg_temp: they exist only in the connection that sends them. Values
# reach them as parameters, from psql's :'name' quoting, never as SQL text.
sql_functions() {
  cat <<'SQL'
\set VERBOSITY terse
SET client_min_messages = warning;
SET lock_timeout = '15s';
SET timezone = 'UTC';
DO $$ BEGIN
  IF to_regclass('barcode_claims') IS NULL THEN
    RAISE EXCEPTION 'Refused: this database has no catalog review columns yet (migration V14). Deploy that release first.';
  END IF;
END $$;
CREATE TEMP TABLE review_out (step int, n bigint GENERATED ALWAYS AS IDENTITY, line text);
SELECT set_config('review.step', '1', false), set_config('review.invisible', :'invisible', false) \g /dev/null

CREATE FUNCTION pg_temp.shared() RETURNS uuid LANGUAGE sql IMMUTABLE AS
  $$ SELECT '00000000-0000-0000-0000-000000000000'::uuid $$;

CREATE FUNCTION pg_temp.say(p_line text) RETURNS void LANGUAGE sql AS
  $$ INSERT INTO pg_temp.review_out (step, line) VALUES (current_setting('review.step')::int, p_line) $$;

CREATE FUNCTION pg_temp.refuse(p_why text) RETURNS void LANGUAGE plpgsql AS
  $$ BEGIN RAISE EXCEPTION 'Refused: %', p_why; END $$;

-- User text for a terminal: quoted, with everything invisible made visible.
CREATE FUNCTION pg_temp.q(p text) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p IS NULL THEN '(none)' ELSE '"' || COALESCE((
    SELECT string_agg(
             CASE WHEN c IN ('\', '"') THEN '\' || c
                  WHEN ascii(c) <@ r.hidden THEN '\u{' || upper(to_hex(ascii(c))) || '}'
                  ELSE c END, '' ORDER BY n)
    FROM (SELECT current_setting('review.invisible')::int4multirange AS hidden) r,
         string_to_table(p, NULL) WITH ORDINALITY AS t(c, n)
  ), '') || '"' END
$$;

-- ' LABEL "text"' for a one-line listing, or nothing.
CREATE FUNCTION pg_temp.opt(p_label text, p text) RETURNS text LANGUAGE sql STABLE AS
  $$ SELECT CASE WHEN p IS NULL THEN '' ELSE '  ' || p_label || pg_temp.q(p) END $$;

CREATE FUNCTION pg_temp.num(p_count bigint, p_what text) RETURNS text LANGUAGE sql IMMUTABLE AS
  $$ SELECT p_count || ' ' || p_what || CASE WHEN p_count = 1 THEN '' ELSE 's' END $$;

-- Whose row it is: 8 characters of the user id, never the email.
CREATE FUNCTION pg_temp.owner(p_scope uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p_scope = pg_temp.shared() THEN 'shared'
              WHEN EXISTS (SELECT 1 FROM users WHERE id = p_scope) THEN 'user ' || left(p_scope::text, 8)
              ELSE 'user ' || left(p_scope::text, 8) || ', account deleted' END
$$;

CREATE FUNCTION pg_temp.brand_label(p_id uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT 'brand ' || id || ' ' || pg_temp.q(display_name) || ' (' || pg_temp.owner(owner_scope) ||
         CASE WHEN status = 'APPROVED' THEN '' ELSE ', ' || lower(status) END || ')'
  FROM brands WHERE id = p_id
$$;

CREATE FUNCTION pg_temp.product_label(p_id uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT 'product ' || p.id || ' ' || pg_temp.q(p.display_name) || ' of brand ' || pg_temp.q(b.display_name) ||
         ' (' || pg_temp.owner(p.owner_scope) ||
         CASE WHEN p.status = 'APPROVED' THEN '' ELSE ', ' || lower(p.status) END || ')'
  FROM products p JOIN brands b ON b.id = p.brand_id WHERE p.id = p_id
$$;

CREATE FUNCTION pg_temp.brand_bottles(p_id uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT pg_temp.num(count(*), 'bottle') FROM bottles bo JOIN products p ON p.id = bo.product_id WHERE p.brand_id = p_id
$$;
CREATE FUNCTION pg_temp.product_bottles(p_id uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT pg_temp.num(count(*), 'bottle') FROM bottles WHERE product_id = p_id
$$;

-- Every field a row carries besides its ids, whoever filled it in.
CREATE FUNCTION pg_temp.brand_fields(p_id uuid) RETURNS TABLE (ord int, field text, val text) LANGUAGE sql STABLE AS $$
  SELECT f.* FROM brands b, LATERAL (VALUES
    (1, 'name', b.display_name), (2, 'country', b.country), (3, 'website', b.website), (4, 'aliases', b.aliases)
  ) AS f WHERE b.id = p_id
$$;
CREATE FUNCTION pg_temp.product_fields(p_id uuid) RETURNS TABLE (ord int, field text, val text) LANGUAGE sql STABLE AS $$
  SELECT f.* FROM products p, LATERAL (VALUES
    (1, 'name', p.display_name), (2, 'type', p.type), (3, 'subtype', p.subtype), (4, 'size', p.size),
    (5, 'abv', p.abv::text), (6, 'description', p.description), (7, 'image', p.image_url), (8, 'barcode', p.barcode)
  ) AS f WHERE p.id = p_id
$$;

CREATE FUNCTION pg_temp.say_fields(p_kind text, p_id uuid, p_indent text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM pg_temp.brand_fields(p_id) WHERE p_kind = 'brand'
           UNION ALL SELECT * FROM pg_temp.product_fields(p_id) WHERE p_kind = 'product' ORDER BY ord LOOP
    IF r.val IS NOT NULL THEN PERFORM pg_temp.say(p_indent || r.field || ': ' || pg_temp.q(r.val)); END IF;
  END LOOP;
END $$;

-- What a merge drops: the target's values stay. Barcodes and aliases have lines of their own.
CREATE FUNCTION pg_temp.say_differences(p_kind text, p_from uuid, p_into uuid, p_indent text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT f.ord, f.field, f.val AS old, t.val AS kept
      FROM pg_temp.brand_fields(p_from) f JOIN pg_temp.brand_fields(p_into) t USING (ord) WHERE p_kind = 'brand'
    UNION ALL
    SELECT f.ord, f.field, f.val, t.val
      FROM pg_temp.product_fields(p_from) f JOIN pg_temp.product_fields(p_into) t USING (ord) WHERE p_kind = 'product'
    ORDER BY ord
  LOOP
    IF r.field NOT IN ('barcode', 'aliases') AND r.old IS DISTINCT FROM r.kept THEN
      PERFORM pg_temp.say(p_indent || r.field || ' differs: ' || pg_temp.q(r.old) || CASE WHEN r.old IS NULL THEN ' here, ' ELSE ' is dropped, ' END || pg_temp.q(r.kept) || ' stays');
    END IF;
  END LOOP;
END $$;

-- FOR UPDATE makes a concurrent insert of a bottle, claim or product that points at a
-- locked row wait. Once this transaction commits, that insert goes on if the row is
-- still there and fails if it is gone: it can never be swallowed by ON DELETE CASCADE.
-- Always brands first, then products, each by id.
CREATE FUNCTION pg_temp.lock_brands(p_ids uuid[], p_with_products boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM 1 FROM brands WHERE id = ANY (p_ids) ORDER BY id FOR UPDATE;
  IF p_with_products THEN
    PERFORM 1 FROM products WHERE brand_id = ANY (p_ids) ORDER BY id FOR UPDATE;
  END IF;
END $$;
CREATE FUNCTION pg_temp.lock_products(p_ids uuid[]) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.lock_brands(ARRAY(SELECT brand_id FROM products WHERE id = ANY (p_ids)), false);
  PERFORM 1 FROM products WHERE id = ANY (p_ids) ORDER BY id FOR UPDATE;
END $$;

-- The only two places a catalog row is deleted. Its foreign keys are ON DELETE
-- CASCADE, so both count what still points at the row, after it was locked.
CREATE FUNCTION pg_temp.product_uses(p_id uuid) RETURNS bigint LANGUAGE sql VOLATILE AS $$
  SELECT (SELECT count(*) FROM bottles WHERE product_id = p_id) + (SELECT count(*) FROM barcode_claims WHERE product_id = p_id)
$$;
CREATE FUNCTION pg_temp.delete_product(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF pg_temp.product_uses(p_id) > 0 THEN PERFORM pg_temp.refuse('product ' || p_id || ' is still in use; not deleted.'); END IF;
  DELETE FROM products WHERE id = p_id;
END $$;
CREATE FUNCTION pg_temp.delete_brand(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM products WHERE brand_id = p_id) THEN PERFORM pg_temp.refuse('brand ' || p_id || ' still has products; not deleted.'); END IF;
  DELETE FROM brands WHERE id = p_id;
END $$;

-- Undoes a rejection: the row and what was rejected under it wait for review again.
CREATE FUNCTION pg_temp.reopen_product(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE products SET status = 'PENDING', updated_at = NOW() WHERE id = p_id AND status = 'REJECTED';
  IF FOUND THEN UPDATE barcode_claims SET status = 'PENDING' WHERE product_id = p_id AND status = 'REJECTED'; END IF;
END $$;
CREATE FUNCTION pg_temp.reopen_brand(p_id uuid, p_indent text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_n bigint;
BEGIN
  UPDATE brands SET status = 'PENDING', updated_at = NOW() WHERE id = p_id AND status = 'REJECTED';
  IF NOT FOUND THEN RETURN; END IF;
  UPDATE barcode_claims SET status = 'PENDING'
   WHERE status = 'REJECTED' AND product_id IN (SELECT id FROM products WHERE brand_id = p_id AND status = 'REJECTED');
  UPDATE products SET status = 'PENDING', updated_at = NOW() WHERE brand_id = p_id AND status = 'REJECTED';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n > 0 THEN
    PERFORM pg_temp.say(p_indent || 'back in the queue: ' || pg_temp.num(v_n, 'rejected product') || ' of brand ' || p_id);
  END IF;
END $$;

-- Aliases: entries of the two columns are separated by |, which normalized text
-- never holds, so a search cannot match across two of them.
CREATE FUNCTION pg_temp.alias_list(p_id uuid) RETURNS TABLE (n bigint, shown text, norm text) LANGUAGE plpgsql AS $$
DECLARE a text[]; b text[];
BEGIN
  SELECT string_to_array(NULLIF(aliases, ''), '|'), string_to_array(NULLIF(normalized_aliases, ''), '|') INTO a, b FROM brands WHERE id = p_id;
  IF COALESCE(cardinality(a), 0) <> COALESCE(cardinality(b), 0) THEN
    PERFORM pg_temp.refuse('aliases and normalized_aliases of brand ' || p_id || ' do not hold the same number of entries. Correct them by hand first.');
  END IF;
  RETURN QUERY SELECT u.ord, u.s, u.m FROM unnest(a, b) WITH ORDINALITY AS u(s, m, ord);
END $$;
CREATE FUNCTION pg_temp.alias_store(p_id uuid, p_shown text[], p_norm text[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE a text := NULLIF(array_to_string(p_shown, '|'), ''); b text := NULLIF(array_to_string(p_norm, '|'), '');
BEGIN
  IF char_length(a) > 500 OR char_length(b) > 500 THEN
    PERFORM pg_temp.refuse('the aliases of brand ' || p_id || ' would no longer fit in 500 characters.');
  END IF;
  UPDATE brands SET aliases = a, normalized_aliases = b, updated_at = NOW() WHERE id = p_id;
END $$;
CREATE FUNCTION pg_temp.alias_append(p_id uuid, p_shown text, p_norm text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.alias_store(p_id,
    ARRAY(SELECT shown FROM pg_temp.alias_list(p_id) ORDER BY n) || p_shown,
    ARRAY(SELECT norm FROM pg_temp.alias_list(p_id) ORDER BY n) || p_norm);
END $$;

-- Merge rule 1: into the shared catalog, or within one user's private rows. Anything
-- else would put bottles on text their owner is not allowed to see.
CREATE FUNCTION pg_temp.check_direction(p_from uuid, p_into uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_into <> pg_temp.shared() AND p_into <> p_from THEN
    PERFORM pg_temp.refuse('the target must be approved, or belong to the same user as the entry merged into it.');
  END IF;
END $$;

-- Both products must be locked.
CREATE FUNCTION pg_temp.merge_products(p_from uuid, p_into uuid, p_discard boolean, p_indent text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE f products; t products; v_n bigint;
BEGIN
  SELECT * INTO STRICT f FROM products WHERE id = p_from;
  SELECT * INTO STRICT t FROM products WHERE id = p_into;
  PERFORM pg_temp.check_direction(f.owner_scope, t.owner_scope);
  PERFORM pg_temp.say(p_indent || 'merge ' || pg_temp.product_label(f.id));
  PERFORM pg_temp.say(p_indent || ' into ' || pg_temp.product_label(t.id));
  PERFORM pg_temp.say(p_indent || '  moves ' || pg_temp.product_bottles(f.id));
  PERFORM pg_temp.say_differences('product', f.id, t.id, p_indent || '  ');
  -- The result is rejected only if both were.
  IF f.status <> t.status THEN PERFORM pg_temp.reopen_product(f.id), pg_temp.reopen_product(t.id); END IF;

  UPDATE bottles SET product_id = t.id WHERE product_id = f.id;
  UPDATE barcode_claims SET product_id = t.id WHERE product_id = f.id;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n > 0 THEN PERFORM pg_temp.say(p_indent || '  moves ' || pg_temp.num(v_n, 'barcode claim')); END IF;

  IF f.barcode IS NOT NULL THEN
    IF t.barcode IS NOT NULL AND NOT p_discard THEN
      PERFORM pg_temp.refuse('both products have an approved barcode: ' || pg_temp.q(f.barcode) || ' on ' || f.id || ', ' ||
        pg_temp.q(t.barcode) || ' on ' || t.id || '. To drop the first one, merge them with --discard-barcode.');
    END IF;
    -- products.barcode is unique in the whole table, so it leaves the source first.
    UPDATE products SET barcode = NULL WHERE id = f.id;
    IF t.barcode IS NULL THEN
      UPDATE products SET barcode = f.barcode, updated_at = NOW() WHERE id = t.id;
      PERFORM pg_temp.say(p_indent || '  barcode ' || pg_temp.q(f.barcode) || ' moves to the target');
    ELSE
      PERFORM pg_temp.say(p_indent || '  barcode ' || pg_temp.q(f.barcode) || ' is discarded, ' || pg_temp.q(t.barcode) || ' stays');
    END IF;
  END IF;
  DELETE FROM barcode_claims c USING products p WHERE p.id = t.id AND c.product_id = p.id AND c.barcode = p.barcode;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n > 0 THEN PERFORM pg_temp.say(p_indent || '  ' || pg_temp.num(v_n, 'claim') || ' of the barcode the target already has: no longer needed, removed'); END IF;

  PERFORM pg_temp.delete_product(f.id);
END $$;

-- Both brands and every product under them must be locked.
CREATE FUNCTION pg_temp.merge_brands(p_from uuid, p_into uuid, p_discard boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE f brands; t brands; p products; a record; v_match uuid;
BEGIN
  SELECT * INTO STRICT f FROM brands WHERE id = p_from;
  SELECT * INTO STRICT t FROM brands WHERE id = p_into;
  PERFORM pg_temp.check_direction(f.owner_scope, t.owner_scope);
  PERFORM pg_temp.say('merge ' || pg_temp.brand_label(f.id));
  PERFORM pg_temp.say(' into ' || pg_temp.brand_label(t.id));
  PERFORM pg_temp.say('  moves ' || pg_temp.brand_bottles(f.id));
  PERFORM pg_temp.say_differences('brand', f.id, t.id, '  ');
  IF f.status <> t.status THEN
    PERFORM pg_temp.reopen_brand(f.id, '  ');
    PERFORM pg_temp.reopen_brand(t.id, '  ');
  END IF;
  FOR a IN SELECT * FROM pg_temp.alias_list(f.id) ORDER BY n LOOP
    IF a.norm <> t.normalized_name AND NOT EXISTS (SELECT 1 FROM pg_temp.alias_list(t.id) WHERE norm = a.norm) THEN
      PERFORM pg_temp.alias_append(t.id, a.shown, a.norm);
      PERFORM pg_temp.say('  alias ' || pg_temp.q(a.shown) || ' moves to the target');
    END IF;
  END LOOP;

  -- Shared products first: a private one of the same name then finds its shared
  -- match. Two users' private rows are never matched with each other.
  FOR p IN SELECT * FROM products WHERE brand_id = f.id ORDER BY owner_scope <> pg_temp.shared(), id LOOP
    SELECT id INTO v_match FROM products
     WHERE brand_id = t.id AND normalized_name = p.normalized_name AND owner_scope IN (pg_temp.shared(), p.owner_scope)
     ORDER BY owner_scope <> pg_temp.shared() LIMIT 1;
    IF v_match IS NOT NULL THEN
      PERFORM pg_temp.merge_products(p.id, v_match, p_discard, '  ');
    ELSE
      UPDATE products SET brand_id = t.id, updated_at = NOW() WHERE id = p.id;
      PERFORM pg_temp.say('  move ' || pg_temp.product_label(p.id) || ' to the target: ' || pg_temp.product_bottles(p.id));
    END IF;
  END LOOP;

  PERFORM pg_temp.delete_brand(f.id);
END $$;

CREATE FUNCTION pg_temp.check_not_orphan(p_scope uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM users WHERE id = p_scope) THEN
    PERFORM pg_temp.refuse('the account that added this was deleted, so its text is not published. purge-orphans removes it.');
  END IF;
END $$;

CREATE FUNCTION pg_temp.approve_brand(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE b brands; o record; v_ids uuid[]; v_target uuid;
BEGIN
  v_ids := ARRAY(SELECT id FROM brands WHERE normalized_name = (SELECT normalized_name FROM brands WHERE id = p_id));
  PERFORM pg_temp.lock_brands(v_ids, true);
  SELECT * INTO STRICT b FROM brands WHERE id = p_id;
  IF b.status = 'APPROVED' THEN PERFORM pg_temp.refuse('brand ' || p_id || ' is already approved.'); END IF;
  PERFORM pg_temp.check_not_orphan(b.owner_scope);
  SELECT id INTO v_target FROM brands WHERE id = ANY (v_ids) AND owner_scope = pg_temp.shared();
  IF v_target IS NULL THEN
    PERFORM pg_temp.say('approve ' || pg_temp.brand_label(p_id));
    PERFORM pg_temp.say('  ' || pg_temp.brand_bottles(p_id) || '. Every user will see:');
    PERFORM pg_temp.say_fields('brand', p_id, '    ');
    PERFORM pg_temp.reopen_brand(p_id, '  ');
    UPDATE brands SET status = 'APPROVED', owner_scope = pg_temp.shared(), updated_at = NOW() WHERE id = p_id;
    v_target := p_id;
  ELSE
    PERFORM pg_temp.say('approve ' || pg_temp.brand_label(p_id));
    PERFORM pg_temp.say('  The shared catalog already has this name, so nothing new is published:');
    PERFORM pg_temp.merge_brands(p_id, v_target, false);
  END IF;
  FOR o IN SELECT id FROM brands WHERE id = ANY (v_ids) AND id NOT IN (p_id, v_target) ORDER BY id LOOP
    PERFORM pg_temp.merge_brands(o.id, v_target, false);
  END LOOP;
END $$;

CREATE FUNCTION pg_temp.approve_product(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE p products; b brands; o record; v_ids uuid[]; v_target uuid; v_n bigint;
BEGIN
  v_ids := ARRAY(SELECT x.id FROM products x JOIN products me ON me.id = p_id
                 WHERE x.brand_id = me.brand_id AND x.normalized_name = me.normalized_name);
  PERFORM pg_temp.lock_products(v_ids);
  SELECT * INTO STRICT p FROM products WHERE id = p_id;
  SELECT * INTO STRICT b FROM brands WHERE id = p.brand_id;
  IF p.status = 'APPROVED' THEN PERFORM pg_temp.refuse('product ' || p_id || ' is already approved.'); END IF;
  IF b.status <> 'APPROVED' THEN
    PERFORM pg_temp.refuse('the brand of product ' || p_id || ' is not approved. Approve brand ' || b.id || ' ' || pg_temp.q(b.display_name) || ' first.');
  END IF;
  PERFORM pg_temp.check_not_orphan(p.owner_scope);
  SELECT id INTO v_target FROM products WHERE id = ANY (v_ids) AND owner_scope = pg_temp.shared();
  PERFORM pg_temp.say('approve ' || pg_temp.product_label(p_id));
  IF v_target IS NULL THEN
    PERFORM pg_temp.say('  ' || pg_temp.product_bottles(p_id) || '. Every user will see:');
    PERFORM pg_temp.say_fields('product', p_id, '    ');
    PERFORM pg_temp.reopen_product(p_id);
    UPDATE products SET status = 'APPROVED', owner_scope = pg_temp.shared(), updated_at = NOW() WHERE id = p_id;
    v_target := p_id;
  ELSE
    PERFORM pg_temp.say('  The shared catalog already has this name, so nothing new is published:');
    PERFORM pg_temp.merge_products(p_id, v_target, false, '');
  END IF;
  FOR o IN SELECT id FROM products WHERE id = ANY (v_ids) AND id NOT IN (p_id, v_target) ORDER BY id LOOP
    PERFORM pg_temp.merge_products(o.id, v_target, false, '');
  END LOOP;
  SELECT count(*) INTO v_n FROM barcode_claims WHERE product_id = v_target AND status = 'PENDING';
  IF v_n > 0 THEN PERFORM pg_temp.say('  ' || pg_temp.num(v_n, 'barcode claim') || ' on it can be reviewed next'); END IF;
END $$;

CREATE FUNCTION pg_temp.approve_claim(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c barcode_claims; p products; o record; v_n bigint;
BEGIN
  PERFORM pg_temp.lock_products(ARRAY(SELECT product_id FROM barcode_claims WHERE id = p_id));
  SELECT * INTO c FROM barcode_claims WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN PERFORM pg_temp.refuse('claim ' || p_id || ' is gone.'); END IF;
  SELECT * INTO STRICT p FROM products WHERE id = c.product_id;
  IF p.status <> 'APPROVED' THEN PERFORM pg_temp.refuse('the claimed ' || pg_temp.product_label(p.id) || ' is not approved. Approve it first.'); END IF;
  IF p.barcode = c.barcode THEN PERFORM pg_temp.refuse('the product already has barcode ' || pg_temp.q(c.barcode) || '.'); END IF;
  IF p.barcode IS NOT NULL THEN
    PERFORM pg_temp.refuse('claimed ' || pg_temp.product_label(p.id) || ' already has another barcode, ' || pg_temp.q(p.barcode) || '.');
  END IF;
  SELECT id INTO o FROM products WHERE barcode = c.barcode;
  IF FOUND THEN PERFORM pg_temp.refuse('barcode ' || pg_temp.q(c.barcode) || ' is already on ' || pg_temp.product_label(o.id) || '.'); END IF;

  UPDATE products SET barcode = c.barcode, updated_at = NOW() WHERE id = p.id;
  PERFORM pg_temp.say('approve barcode ' || pg_temp.q(c.barcode) || ' for ' || pg_temp.product_label(p.id));
  PERFORM pg_temp.say('  From now on it answers every user''s scan.');
  DELETE FROM barcode_claims WHERE product_id = p.id AND barcode = c.barcode;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM pg_temp.say('  ' || pg_temp.num(v_n, 'claim') || ' of it on this product: settled, removed');
  FOR o IN SELECT id, product_id, user_id, status FROM barcode_claims WHERE barcode = c.barcode ORDER BY id LOOP
    PERFORM pg_temp.say('  conflict: claim ' || o.id || ' (' || pg_temp.owner(o.user_id) || ', ' || lower(o.status) || ') gives it to ' || pg_temp.product_label(o.product_id) || '; it stays');
  END LOOP;
END $$;

CREATE FUNCTION pg_temp.check_pending(p_what text, p_status text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_status = 'APPROVED' THEN PERFORM pg_temp.refuse(p_what || ' is approved; other users may have bottles on it. Only entries waiting for review can be rejected.'); END IF;
  IF p_status = 'REJECTED' THEN PERFORM pg_temp.refuse(p_what || ' is already rejected.'); END IF;
END $$;

-- The product must be locked.
CREATE FUNCTION pg_temp.reject_locked_product(p_id uuid, p_indent text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_n bigint;
BEGIN
  IF pg_temp.product_uses(p_id) = 0 THEN
    PERFORM pg_temp.say(p_indent || 'reject ' || pg_temp.product_label(p_id) || ': nothing uses it, so it is removed');
    PERFORM pg_temp.delete_product(p_id);
    RETURN;
  END IF;
  PERFORM pg_temp.say(p_indent || 'reject ' || pg_temp.product_label(p_id) || ': stays visible to that user only, ' || pg_temp.product_bottles(p_id));
  UPDATE products SET status = 'REJECTED', updated_at = NOW() WHERE id = p_id;
  -- A claim can only be approved on an approved product, so these would wait for ever.
  UPDATE barcode_claims SET status = 'REJECTED' WHERE product_id = p_id AND status = 'PENDING';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n > 0 THEN PERFORM pg_temp.say(p_indent || '  ' || pg_temp.num(v_n, 'barcode claim') || ' on it: rejected too'); END IF;
END $$;

CREATE FUNCTION pg_temp.reject_product(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.lock_products(ARRAY[p_id]);
  PERFORM pg_temp.check_pending('product ' || p_id, (SELECT status FROM products WHERE id = p_id));
  PERFORM pg_temp.reject_locked_product(p_id, '');
END $$;

CREATE FUNCTION pg_temp.reject_brand(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  PERFORM pg_temp.lock_brands(ARRAY[p_id], true);
  PERFORM pg_temp.check_pending('brand ' || p_id, (SELECT status FROM brands WHERE id = p_id));
  PERFORM pg_temp.say('reject ' || pg_temp.brand_label(p_id) || ': ' || pg_temp.brand_bottles(p_id));
  FOR r IN SELECT id FROM products WHERE brand_id = p_id AND status = 'PENDING' ORDER BY id LOOP
    PERFORM pg_temp.reject_locked_product(r.id, '  ');
  END LOOP;
  IF EXISTS (SELECT 1 FROM products WHERE brand_id = p_id) THEN
    UPDATE brands SET status = 'REJECTED', updated_at = NOW() WHERE id = p_id;
    PERFORM pg_temp.say('  The brand stays visible to that user only.');
  ELSE
    PERFORM pg_temp.delete_brand(p_id);
    PERFORM pg_temp.say('  No product uses the brand, so it is removed.');
  END IF;
END $$;

CREATE FUNCTION pg_temp.reject_claim(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c barcode_claims;
BEGIN
  SELECT * INTO c FROM barcode_claims WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN PERFORM pg_temp.refuse('claim ' || p_id || ' is gone.'); END IF;
  PERFORM pg_temp.check_pending('claim ' || p_id, c.status);
  UPDATE barcode_claims SET status = 'REJECTED' WHERE id = p_id;
  PERFORM pg_temp.say('reject barcode ' || pg_temp.q(c.barcode) || ' for ' || pg_temp.product_label(c.product_id));
  PERFORM pg_temp.say('  It keeps answering the scans of ' || pg_temp.owner(c.user_id) || ' only.');
END $$;

CREATE FUNCTION pg_temp.rename_entry(p_kind text, p_id uuid, p_shown text, p_norm text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_name text; v_norm text; v_scope uuid; v_brand uuid; v_other uuid; v_n bigint;
BEGIN
  IF char_length(p_shown) > 255 OR char_length(p_norm) > 255 THEN PERFORM pg_temp.refuse('a name has at most 255 characters.'); END IF;
  IF COALESCE(p_norm, '') = '' THEN PERFORM pg_temp.refuse('a name needs a letter or a digit.'); END IF;
  IF p_kind = 'brand' THEN
    PERFORM pg_temp.lock_brands(ARRAY[p_id], false);
    SELECT display_name, normalized_name, owner_scope INTO STRICT v_name, v_norm, v_scope FROM brands WHERE id = p_id;
    SELECT id INTO v_other FROM brands WHERE normalized_name = p_norm AND owner_scope = v_scope AND id <> p_id;
  ELSE
    PERFORM pg_temp.lock_products(ARRAY[p_id]);
    SELECT display_name, normalized_name, owner_scope, brand_id INTO STRICT v_name, v_norm, v_scope, v_brand FROM products WHERE id = p_id;
    SELECT id INTO v_other FROM products WHERE brand_id = v_brand AND normalized_name = p_norm AND owner_scope = v_scope AND id <> p_id;
  END IF;
  IF v_name = p_shown AND v_norm = p_norm THEN PERFORM pg_temp.refuse('that is already its name.'); END IF;
  IF v_other IS NOT NULL THEN
    PERFORM pg_temp.refuse(CASE p_kind WHEN 'brand' THEN pg_temp.brand_label(v_other) ELSE pg_temp.product_label(v_other) END ||
      ' already has that name. To make them one entry: merge ' || p_id || ' ' || v_other);
  END IF;

  PERFORM pg_temp.say('rename ' || CASE p_kind WHEN 'brand' THEN pg_temp.brand_label(p_id) ELSE pg_temp.product_label(p_id) END);
  PERFORM pg_temp.say('  to ' || pg_temp.q(p_shown) ||
    CASE WHEN v_norm = p_norm THEN '; it is found by the same searches as before' ELSE '; it is now matched as ' || pg_temp.q(p_norm) END);
  IF p_kind = 'brand' THEN
    UPDATE brands SET display_name = p_shown, normalized_name = p_norm, updated_at = NOW() WHERE id = p_id;
    SELECT id INTO v_other FROM brands WHERE normalized_name = p_norm AND owner_scope = pg_temp.shared() AND id <> p_id;
    SELECT count(*) INTO v_n FROM brands WHERE normalized_name = p_norm AND owner_scope <> pg_temp.shared() AND id <> p_id;
  ELSE
    UPDATE products SET display_name = p_shown, normalized_name = p_norm, updated_at = NOW() WHERE id = p_id;
    SELECT id INTO v_other FROM products WHERE brand_id = v_brand AND normalized_name = p_norm AND owner_scope = pg_temp.shared() AND id <> p_id;
    SELECT count(*) INTO v_n FROM products WHERE brand_id = v_brand AND normalized_name = p_norm AND owner_scope <> pg_temp.shared() AND id <> p_id;
  END IF;
  IF v_other IS NOT NULL THEN
    PERFORM pg_temp.say('  The shared catalog has this name: approving the entry will merge it into ' || v_other);
  END IF;
  IF v_n > 0 THEN
    PERFORM pg_temp.say('  ' || pg_temp.num(v_n, 'private row') || ' of other users with this name: approving merges them');
  END IF;
END $$;

CREATE FUNCTION pg_temp.change_alias(p_op text, p_id uuid, p_shown text, p_norm text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE b brands; v_old text;
BEGIN
  PERFORM pg_temp.lock_brands(ARRAY[p_id], false);
  SELECT * INTO STRICT b FROM brands WHERE id = p_id;
  IF b.status <> 'APPROVED' THEN PERFORM pg_temp.refuse('only an approved brand can have aliases.'); END IF;
  SELECT shown INTO v_old FROM pg_temp.alias_list(p_id) WHERE norm = p_norm ORDER BY n LIMIT 1;
  IF p_op = 'alias-remove' THEN
    IF NOT FOUND THEN PERFORM pg_temp.refuse('brand ' || p_id || ' has no alias ' || pg_temp.q(p_shown) || '.'); END IF;
    PERFORM pg_temp.alias_store(p_id,
      ARRAY(SELECT shown FROM pg_temp.alias_list(p_id) WHERE norm <> p_norm ORDER BY n),
      ARRAY(SELECT norm FROM pg_temp.alias_list(p_id) WHERE norm <> p_norm ORDER BY n));
    PERFORM pg_temp.say('remove alias ' || pg_temp.q(v_old) || ' from ' || pg_temp.brand_label(p_id));
    RETURN;
  END IF;
  IF FOUND THEN PERFORM pg_temp.refuse('brand ' || p_id || ' already has the alias ' || pg_temp.q(v_old) || '.'); END IF;
  IF p_norm = b.normalized_name THEN PERFORM pg_temp.refuse('that is the name of the brand itself.'); END IF;
  IF strpos(p_shown, '|') > 0 THEN PERFORM pg_temp.refuse('an alias cannot hold the character |.'); END IF;
  PERFORM pg_temp.alias_append(p_id, p_shown, p_norm);
  PERFORM pg_temp.say('add alias ' || pg_temp.q(p_shown) || ' to ' || pg_temp.brand_label(p_id));
  PERFORM pg_temp.say('  A search for ' || pg_temp.q(p_norm) || ' will find it.');
END $$;

CREATE FUNCTION pg_temp.purge_orphans() RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record; v_brands uuid[]; v_products uuid[]; v_np int := 0; v_nb int := 0;
BEGIN
  v_products := ARRAY(SELECT id FROM products WHERE owner_scope <> pg_temp.shared() AND NOT EXISTS (SELECT 1 FROM users u WHERE u.id = owner_scope));
  v_brands := ARRAY(SELECT id FROM brands WHERE owner_scope <> pg_temp.shared() AND NOT EXISTS (SELECT 1 FROM users u WHERE u.id = owner_scope));
  PERFORM pg_temp.lock_brands(v_brands || ARRAY(SELECT brand_id FROM products WHERE id = ANY (v_products)), false);
  PERFORM 1 FROM products WHERE id = ANY (v_products) ORDER BY id FOR UPDATE;
  -- Products before the brands they keep in use.
  FOR r IN SELECT id FROM products WHERE id = ANY (v_products) ORDER BY id LOOP
    IF pg_temp.product_uses(r.id) > 0 THEN
      PERFORM pg_temp.say('keep ' || pg_temp.product_label(r.id) || ': still in use');
    ELSE
      PERFORM pg_temp.say('remove ' || pg_temp.product_label(r.id));
      PERFORM pg_temp.delete_product(r.id);
      v_np := v_np + 1;
    END IF;
  END LOOP;
  FOR r IN SELECT id FROM brands WHERE id = ANY (v_brands) ORDER BY id LOOP
    IF EXISTS (SELECT 1 FROM products WHERE brand_id = r.id) THEN
      PERFORM pg_temp.say('keep ' || pg_temp.brand_label(r.id) || ': still has products');
    ELSE
      PERFORM pg_temp.say('remove ' || pg_temp.brand_label(r.id));
      PERFORM pg_temp.delete_brand(r.id);
      v_nb := v_nb + 1;
    END IF;
  END LOOP;
  PERFORM pg_temp.say(CASE WHEN v_np + v_nb = 0 THEN 'Nothing to purge.'
    ELSE 'In total: ' || pg_temp.num(v_np, 'product') || ' and ' || pg_temp.num(v_nb, 'brand') || '.' END);
END $$;

CREATE FUNCTION pg_temp.kind_of(p_id uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN EXISTS (SELECT 1 FROM brands WHERE id = p_id) THEN 'brand'
              WHEN EXISTS (SELECT 1 FROM products WHERE id = p_id) THEN 'product'
              WHEN EXISTS (SELECT 1 FROM barcode_claims WHERE id = p_id) THEN 'claim' END
$$;

-- One command for one id. p_a and p_b are the command's further arguments.
CREATE FUNCTION pg_temp.review(p_op text, p_id uuid, p_a text, p_b text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_kind text := pg_temp.kind_of(p_id); v_into uuid;
BEGIN
  IF p_op = 'purge-orphans' THEN PERFORM pg_temp.purge_orphans(); RETURN; END IF;
  IF v_kind IS NULL THEN
    PERFORM pg_temp.refuse('there is no entry ' || p_id || '. If an id given before it had the same name, it was merged there: leave it out.');
  END IF;
  IF (v_kind = 'claim') <> (p_op IN ('approve-barcode', 'reject-barcode')) THEN
    PERFORM pg_temp.refuse(p_id || ' is a ' || CASE v_kind WHEN 'claim' THEN 'barcode claim: use approve-barcode or reject-barcode.' ELSE v_kind || ', not a barcode claim.' END);
  END IF;
  IF p_op LIKE 'alias-%' AND v_kind <> 'brand' THEN PERFORM pg_temp.refuse('only brands have aliases, and ' || p_id || ' is a product.'); END IF;

  CASE p_op
    WHEN 'approve' THEN
      IF v_kind = 'brand' THEN PERFORM pg_temp.approve_brand(p_id); ELSE PERFORM pg_temp.approve_product(p_id); END IF;
    WHEN 'reject' THEN
      IF v_kind = 'brand' THEN PERFORM pg_temp.reject_brand(p_id); ELSE PERFORM pg_temp.reject_product(p_id); END IF;
    WHEN 'approve-barcode' THEN PERFORM pg_temp.approve_claim(p_id);
    WHEN 'reject-barcode' THEN PERFORM pg_temp.reject_claim(p_id);
    WHEN 'rename' THEN PERFORM pg_temp.rename_entry(v_kind, p_id, p_a, p_b);
    WHEN 'alias-add', 'alias-remove' THEN PERFORM pg_temp.change_alias(p_op, p_id, p_a, p_b);
    WHEN 'merge' THEN
      v_into := p_a::uuid;
      IF v_into = p_id THEN PERFORM pg_temp.refuse('both ids are the same.'); END IF;
      IF pg_temp.kind_of(v_into) IS NULL THEN PERFORM pg_temp.refuse('there is no entry ' || v_into || '.'); END IF;
      IF pg_temp.kind_of(v_into) <> v_kind THEN PERFORM pg_temp.refuse('only two brands or two products can be merged.'); END IF;
      IF v_kind = 'brand' THEN
        PERFORM pg_temp.lock_brands(ARRAY[p_id, v_into], true);
        PERFORM pg_temp.merge_brands(p_id, v_into, p_b = 'discard');
      ELSE
        PERFORM pg_temp.lock_products(ARRAY[p_id, v_into]);
        PERFORM pg_temp.merge_products(p_id, v_into, p_b = 'discard', '');
      END IF;
  END CASE;
END $$;

-- Runs a command for each id. With p_plan, only if it does exactly what that preview showed.
CREATE FUNCTION pg_temp.run(p_op text, p_ids text, p_a text, p_b text, p_plan text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_id text; v_step int := 0; r record;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('bottlevault catalog-review'));
  FOREACH v_id IN ARRAY string_to_array(p_ids, ' ') LOOP
    v_step := v_step + 1;
    PERFORM set_config('review.step', v_step::text, false);
    PERFORM pg_temp.review(p_op, v_id::uuid, p_a, p_b);
  END LOOP;
  IF p_plan <> '' AND p_plan <> (SELECT hash FROM pg_temp.plan_hashes) THEN
    PERFORM pg_temp.refuse('the catalog changed after the preview, so this would no longer do what it showed. Run the command again.');
  END IF;
  -- Whatever the steps above did, nothing commits that breaks these two.
  FOR r IN SELECT bo.id FROM bottles bo JOIN products p ON p.id = bo.product_id JOIN brands b ON b.id = p.brand_id
            WHERE p.owner_scope NOT IN (pg_temp.shared(), bo.user_id) OR b.owner_scope NOT IN (pg_temp.shared(), bo.user_id) LIMIT 1 LOOP
    PERFORM pg_temp.refuse('bottle ' || r.id || ' would be on an entry its owner cannot see.');
  END LOOP;
  FOR r IN SELECT p.id FROM products p JOIN brands b ON b.id = p.brand_id
            WHERE b.owner_scope <> pg_temp.shared() AND b.owner_scope <> p.owner_scope LIMIT 1 LOOP
    PERFORM pg_temp.refuse('product ' || r.id || ' would be under a brand that not everyone who sees it can see.');
  END LOOP;
END $$;
CREATE TEMP VIEW plan_hashes AS
  SELECT step, md5(string_agg(line, E'\n' ORDER BY n)) AS hash FROM pg_temp.review_out GROUP BY step;

-- --- Reading
CREATE FUNCTION pg_temp.say_added(p_at timestamptz, p_scope uuid, p_rest text) RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.say('    added ' || COALESCE(to_char(p_at, 'YYYY-MM-DD'), '(no date)') || ' by ' || pg_temp.owner(p_scope) || '; ' || p_rest)
$$;
CREATE FUNCTION pg_temp.list_queue(p_status text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record; o record; v_b bigint; v_p bigint; v_c bigint; v_oldest timestamptz; v_orphans bigint;
BEGIN
  SELECT count(*) INTO v_b FROM brands WHERE status = p_status;
  SELECT count(*) INTO v_p FROM products WHERE status = p_status;
  SELECT count(*) INTO v_c FROM barcode_claims WHERE status = p_status;
  SELECT min(created_at) INTO v_oldest FROM (
    SELECT created_at FROM brands WHERE status = p_status UNION ALL
    SELECT created_at FROM products WHERE status = p_status UNION ALL
    SELECT created_at FROM barcode_claims WHERE status = p_status) x;
  SELECT (SELECT count(*) FROM brands WHERE owner_scope <> pg_temp.shared() AND NOT EXISTS (SELECT 1 FROM users u WHERE u.id = owner_scope))
       + (SELECT count(*) FROM products WHERE owner_scope <> pg_temp.shared() AND NOT EXISTS (SELECT 1 FROM users u WHERE u.id = owner_scope))
    INTO v_orphans;
  PERFORM pg_temp.say(CASE p_status WHEN 'PENDING' THEN 'Waiting for review: ' ELSE 'Rejected: ' END ||
    pg_temp.num(v_b, 'brand') || ', ' || pg_temp.num(v_p, 'product') || ', ' || pg_temp.num(v_c, 'barcode claim') || '.' ||
    CASE WHEN v_oldest IS NULL THEN '' ELSE ' The oldest is ' || pg_temp.num(GREATEST(0, floor(extract(epoch FROM NOW() - v_oldest) / 86400))::bigint, 'day') || ' old.' END);
  IF v_orphans > 0 THEN
    PERFORM pg_temp.say('Left by deleted accounts, waiting or rejected: ' || v_orphans || '. purge-orphans removes them.');
  END IF;

  IF v_b > 0 THEN PERFORM pg_temp.say(''), pg_temp.say('BRANDS'); END IF;
  FOR r IN SELECT * FROM brands WHERE status = p_status ORDER BY created_at, id LOOP
    PERFORM pg_temp.say(r.id::text);
    PERFORM pg_temp.say_fields('brand', r.id, '    ');
    PERFORM pg_temp.say_added(r.created_at, r.owner_scope,
      (SELECT pg_temp.num(count(*), 'product') FROM products WHERE brand_id = r.id) || ', ' || pg_temp.brand_bottles(r.id));
    FOR o IN SELECT id FROM brands WHERE normalized_name = r.normalized_name AND id <> r.id ORDER BY owner_scope <> pg_temp.shared(), id LOOP
      PERFORM pg_temp.say('    approving merges it with ' || pg_temp.brand_label(o.id) || ', ' || pg_temp.brand_bottles(o.id));
    END LOOP;
  END LOOP;

  IF v_p > 0 THEN PERFORM pg_temp.say(''), pg_temp.say('PRODUCTS'); END IF;
  FOR r IN SELECT p.*, b.status AS brand_status FROM products p JOIN brands b ON b.id = p.brand_id
            WHERE p.status = p_status ORDER BY p.created_at, p.id LOOP
    PERFORM pg_temp.say(r.id::text);
    PERFORM pg_temp.say('    ' || pg_temp.brand_label(r.brand_id) || CASE WHEN r.brand_status = 'APPROVED' THEN '' ELSE ': approve it first' END);
    PERFORM pg_temp.say_fields('product', r.id, '    ');
    PERFORM pg_temp.say_added(r.created_at, r.owner_scope, pg_temp.product_bottles(r.id));
    FOR o IN SELECT id FROM products WHERE brand_id = r.brand_id AND normalized_name = r.normalized_name AND id <> r.id
              ORDER BY owner_scope <> pg_temp.shared(), id LOOP
      PERFORM pg_temp.say('    approving merges it with ' || pg_temp.product_label(o.id) || ', ' || pg_temp.product_bottles(o.id));
    END LOOP;
  END LOOP;

  IF v_c > 0 THEN PERFORM pg_temp.say(''), pg_temp.say('BARCODE CLAIMS'); END IF;
  FOR r IN SELECT c.*, p.status AS product_status, p.barcode AS has FROM barcode_claims c JOIN products p ON p.id = c.product_id
            WHERE c.status = p_status ORDER BY c.created_at, c.id LOOP
    PERFORM pg_temp.say(r.id::text);
    PERFORM pg_temp.say('    barcode: ' || pg_temp.q(r.barcode));
    PERFORM pg_temp.say('    ' || pg_temp.product_label(r.product_id) || CASE WHEN r.product_status = 'APPROVED' THEN '' ELSE ': approve it first' END);
    PERFORM pg_temp.say_added(r.created_at, r.user_id, pg_temp.product_bottles(r.product_id) || ' of the product');
    IF r.has IS NOT NULL THEN PERFORM pg_temp.say('    cannot be approved: the product already has barcode ' || pg_temp.q(r.has)); END IF;
    FOR o IN SELECT id FROM products WHERE barcode = r.barcode AND id <> r.product_id LOOP
      PERFORM pg_temp.say('    cannot be approved: the barcode is already on ' || pg_temp.product_label(o.id));
    END LOOP;
    FOR o IN SELECT * FROM barcode_claims WHERE barcode = r.barcode AND id <> r.id ORDER BY id LOOP
      PERFORM pg_temp.say('    ' || CASE WHEN o.product_id = r.product_id THEN 'same claim: ' ELSE 'conflict: ' END || o.id || ' by ' ||
        pg_temp.owner(o.user_id) || CASE WHEN o.product_id = r.product_id THEN '' ELSE ' for ' || pg_temp.product_label(o.product_id) END);
    END LOOP;
  END LOOP;
END $$;

-- Approved entries only. p_norm is '' for all of them; it holds no LIKE wildcard.
CREATE FUNCTION pg_temp.find_shared(p_norm text, p_raw text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record; v_b bigint := 0; v_p bigint := 0;
BEGIN
  PERFORM pg_temp.say('BRANDS');
  FOR r IN SELECT b.* FROM brands b WHERE b.owner_scope = pg_temp.shared()
             AND (b.normalized_name LIKE '%' || p_norm || '%' OR b.normalized_aliases LIKE '%' || p_norm || '%')
           ORDER BY b.normalized_name, b.id LOOP
    v_b := v_b + 1;
    PERFORM pg_temp.say(r.id || '  ' || pg_temp.q(r.display_name) || pg_temp.opt('country ', r.country) ||
      pg_temp.opt('aliases ', r.aliases) || '  ' ||
      (SELECT pg_temp.num(count(*), 'product') FROM products WHERE brand_id = r.id AND owner_scope = pg_temp.shared()) || '  ' || pg_temp.brand_bottles(r.id));
  END LOOP;
  PERFORM pg_temp.say(''), pg_temp.say('PRODUCTS');
  FOR r IN SELECT p.*, b.display_name AS brand_name FROM products p JOIN brands b ON b.id = p.brand_id
            WHERE p.owner_scope = pg_temp.shared()
              AND (b.normalized_name || ' ' || p.normalized_name LIKE '%' || p_norm || '%' OR p.barcode = p_raw)
           ORDER BY b.normalized_name, p.normalized_name, p.id LOOP
    v_p := v_p + 1;
    PERFORM pg_temp.say(r.id || '  ' || pg_temp.q(r.brand_name) || ' / ' || pg_temp.q(r.display_name) || '  ' || r.type ||
      pg_temp.opt('', r.subtype) || pg_temp.opt('', r.size) || COALESCE('  ' || r.abv || '%', '') ||
      pg_temp.opt('barcode ', r.barcode) || '  ' || pg_temp.product_bottles(r.id));
  END LOOP;
  PERFORM pg_temp.say(''), pg_temp.say(pg_temp.num(v_b, 'brand') || ', ' || pg_temp.num(v_p, 'product') || ' found.');
END $$;
SQL
}

# --- Talking to the database --------------------------------------------------------
# Runs the functions above plus the SQL on standard input. Prints psql's output; on
# failure prints the reason and returns 3 if the database refused, which also means it
# rolled back, or 1 if no answer came, which proves nothing. An error's DETAIL can hold
# raw user text, so only its first line is shown (VERBOSITY terse), without control
# characters.
review_sql() {
  local status=0
  { sql_functions; cat; } | docker exec -i -e PGCLIENTENCODING=UTF8 "$DB_CONTAINER" \
    psql -X -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA -v "invisible=$(invisible_ranges)" "$@" 2>"$ERRORS" || status=$?
  if [ "$status" -ne 0 ]; then
    if grep -q 'lock timeout' "$ERRORS"; then
      echo "Refused: something else is using these entries right now. Try again in a moment." >&2
    else
      LC_ALL=C tr -d '\000-\011\013-\037\177' <"$ERRORS" | sed -E 's/^psql:[^ ]* //; s/^ERROR: +(Refused: )/\1/' >&2
    fi
    # 3 is psql's own code for an error in a script under ON_ERROR_STOP.
    if [ "$status" -eq 3 ]; then return 3; else return 1; fi
  fi
}

# Sets SHOWN and NORMALIZED for a name, from the app's own normalizer. It runs in a
# container of its own, from the image the API container uses, so the version always
# matches; never inside the API, whose memory limit a second JVM could exceed. The
# name goes in on standard input, so it is in no process list.
normalize() {
  local image out status=0
  case "$1" in *$'\n'*) die "Refused: the text holds a line break. Nothing changed." ;; esac
  image=$(docker inspect --type container --format '{{.Image}}' "$API_CONTAINER" 2>/dev/null) \
    || die "There is no API container '$API_CONTAINER'. Set API_CONTAINER if yours has another name. Nothing changed."
  out=$(printf '%s\n' "$1" | docker run --rm -i --pull never --network none --read-only --user 568:568 \
    --cap-drop ALL --security-opt no-new-privileges:true --memory 256m --pids-limit 128 --log-driver none \
    --entrypoint java "$image" -cp app.jar -Dloader.main=com.bottlevault.cli.NormalizeNamesKt \
    org.springframework.boot.loader.launch.PropertiesLauncher 2>"$ERRORS") || status=$?
  if grep -q '^line 1: no letter or digit' "$ERRORS"; then
    die "Refused: the text needs a letter or a digit. Nothing changed."
  elif grep -q '^line 1: ' "$ERRORS"; then
    die "Refused: the text is not valid UTF-8. Nothing changed."
  fi
  # Exactly one line, "display<TAB>normalized".
  if [ "$status" -ne 0 ] || [[ "$out" == *$'\n'* || "$out" != ?*$'\t'?* ]]; then
    die "Could not normalize the name with the image of container '$API_CONTAINER'.
Check that it is the API's container (set API_CONTAINER) and that its image is from the release that added this script, or later. Nothing changed."
  fi
  SHOWN=${out%%$'\t'*}
  NORMALIZED=${out#*$'\t'}
}

# read_only FUNCTION_CALL [psql options]
read_only() {
  local call=$1; shift
  review_sql "$@" <<SQL || exit 1
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT pg_temp.$call \g /dev/null
SELECT line FROM pg_temp.review_out ORDER BY n;
ROLLBACK;
SQL
}

# change COMMAND "ID..." [A] [B] — preview, ask, then one transaction per id
change() {
  local op=$1 ids=$2 a=${3:-} b=${4:-} out line id i=0 plans=() answer failed
  out=$(review_sql -v "op=$op" -v "ids=$ids" -v "a=$a" -v "b=$b" <<'SQL'
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT pg_temp.run(:'op', :'ids', :'a', :'b', '') \g /dev/null
SELECT '#' || hash FROM pg_temp.plan_hashes ORDER BY step;
SELECT '>' || line FROM pg_temp.review_out ORDER BY n;
ROLLBACK;
SQL
  ) || die "Nothing changed."
  # The first character says what a line is; user text can never start one.
  while IFS= read -r line; do
    case "$line" in
      '#'*) plans+=("${line#\#}") ;;
      '>'*) printf '%s\n' "${line#>}" ;;
    esac
  done <<<"$out"
  if [[ "$out" == *$'\n>Nothing to purge.' ]]; then return 0; fi

  if [ "$YES" -ne 1 ]; then
    echo
    read -rp "Do this? [y/N] " answer || answer=""
    case "$answer" in y|Y|yes|Yes|YES) ;; *) die "Nothing changed." ;; esac
  fi

  for id in $ids; do
    failed=0
    review_sql -v "op=$op" -v "id=$id" -v "a=$a" -v "b=$b" -v "plan=${plans[$i]}" <<'SQL' || failed=$?
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT pg_temp.run(:'op', :'id', :'a', :'b', :'plan') \g /dev/null
COMMIT;
SQL
    if [ "$failed" -eq 3 ] && [ "$i" -eq 0 ]; then
      die "Nothing changed."
    elif [ "$failed" -eq 3 ]; then
      die "Stopped at $id: it and what follows it did not change; the $i before it are done."
    elif [ "$failed" -ne 0 ]; then
      die "No answer came from the database, so $id may or may not have been done. Check with list or find before you go on. The $i before it are done, what follows it is not."
    fi
    i=$((i + 1))
  done
  echo "Done."
}

# --- Command line -------------------------------------------------------------------
YES=0 DISCARD="" STATUS=PENDING OPTIONS=1
ARGS=()
while [ $# -gt 0 ]; do
  if [ "$OPTIONS" -eq 1 ]; then
    case "$1" in
      --) OPTIONS=0; shift; continue ;;
      --yes) YES=1; shift; continue ;;
      --discard-barcode) DISCARD=discard; shift; continue ;;
      --rejected) STATUS=REJECTED; shift; continue ;;
      -*) echo "Unknown option: $(shown "$1")" >&2; exit 2 ;;
    esac
  fi
  ARGS+=("$1")
  shift
done
[ "${#ARGS[@]}" -gt 0 ] || usage
COMMAND=${ARGS[0]}
ARGS=("${ARGS[@]:1}")
COUNT=${#ARGS[@]}

case "$COMMAND" in
  list|purge-orphans) IDS=0; [ "$COUNT" -eq 0 ] || usage ;;
  find) IDS=0; [ "$COUNT" -le 1 ] || { echo "Put quotes around text that holds spaces." >&2; exit 2; } ;;
  approve|reject|approve-barcode|reject-barcode) IDS=$COUNT; [ "$COUNT" -ge 1 ] || usage ;;
  merge) IDS=2; [ "$COUNT" -eq 2 ] || usage ;;
  rename|alias-add|alias-remove) IDS=1; [ "$COUNT" -eq 2 ] || { echo "Give one id and one name. Put quotes around a name that holds spaces." >&2; exit 2; } ;;
  *) echo "Unknown command: $(shown "$COMMAND")" >&2; usage ;;
esac
if [ -n "$DISCARD" ] && [ "$COMMAND" != merge ]; then echo "--discard-barcode goes with merge only." >&2; exit 2; fi
if [ "$STATUS" = REJECTED ] && [ "$COMMAND" != list ]; then echo "--rejected goes with list only." >&2; exit 2; fi
for ((k = 0; k < IDS; k++)); do
  [[ "${ARGS[k]}" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] \
    || { echo "Not an id: $(shown "${ARGS[k]}"). Copy the whole id from list or find." >&2; exit 2; }
  ARGS[k]=${ARGS[k],,}
done

if [ "$(docker inspect --type container -f '{{.State.Running}}' "$DB_CONTAINER" 2>/dev/null)" != true ]; then
  die "Database container '$DB_CONTAINER' is not running. Set DB_CONTAINER if yours has another name."
fi

ERRORS=$(mktemp)
trap 'rm -f "$ERRORS"' EXIT

case "$COMMAND" in
  list|find) ;;
  # On standard error: other programs read standard output.
  *) echo "Working on database container '$DB_CONTAINER'." >&2 ;;
esac

case "$COMMAND" in
  list) read_only "list_queue(:'status')" -v "status=$STATUS" ;;
  find)
    SHOWN="" NORMALIZED=""
    if [ -n "${ARGS[0]:-}" ]; then normalize "${ARGS[0]}"; fi
    read_only "find_shared(:'norm', :'raw')" -v "norm=$NORMALIZED" -v "raw=$SHOWN" ;;
  approve|reject|approve-barcode|reject-barcode) change "$COMMAND" "${ARGS[*]}" ;;
  merge) change merge "${ARGS[0]}" "${ARGS[1]}" "$DISCARD" ;;
  rename|alias-add|alias-remove)
    normalize "${ARGS[1]}"
    change "$COMMAND" "${ARGS[0]}" "$SHOWN" "$NORMALIZED" ;;
  # Works on no id; the shared scope's id stands in for one.
  purge-orphans) change purge-orphans 00000000-0000-0000-0000-000000000000 ;;
esac
