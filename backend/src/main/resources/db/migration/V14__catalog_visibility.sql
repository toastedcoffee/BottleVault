-- SPDX-License-Identifier: AGPL-3.0-only
-- SPDX-FileCopyrightText: 2025-2026 toastedcoffee
--
-- Catalog visibility (Cellar Log #13, 13-B). A brand or product a user creates is
-- private to that user until the maintainer approves it; a barcode a user submits
-- becomes that user's claim instead of being written to products.barcode.
--
--   status       APPROVED | PENDING | REJECTED
--   owner_scope  the shared catalog (all-zero UUID) or the creating user's id
--   created_by   the creating user; NULL for seeded and grandfathered rows
--
-- Every row present when this runs becomes APPROVED and shared. The defaults used
-- for that backfill are dropped again at the end, so a later insert that names no
-- status or scope fails instead of silently landing in the shared catalog.
--
-- BACKUP-REQUIRED: drops and replaces constraints and rebuilds brands.display_name.
-- Parses under both PostgreSQL and H2 in PostgreSQL mode (no DO blocks).
--
-- No CHECK here uses IN (...) or "col = a OR col = b": H2 folds those into a
-- constant set bound to the session that created the constraint, and once that
-- session (Flyway's connection) closes, every insert fails with "Check constraint
-- invalid". The CASE form and single comparisons are evaluated afresh each time.

-- V1 declared brands.name (now display_name) with an unnamed inline UNIQUE, whose
-- system-generated name differs per engine. Dropping the column takes that
-- constraint with it, so rebuild the column instead of naming the constraint.
ALTER TABLE brands ADD COLUMN display_name_rebuilt VARCHAR(255);
UPDATE brands SET display_name_rebuilt = display_name;
ALTER TABLE brands DROP COLUMN display_name;
ALTER TABLE brands RENAME COLUMN display_name_rebuilt TO display_name;
ALTER TABLE brands ALTER COLUMN display_name SET NOT NULL;

ALTER TABLE brands ADD COLUMN status VARCHAR(20) DEFAULT 'APPROVED' NOT NULL;
ALTER TABLE brands ADD COLUMN owner_scope UUID DEFAULT '00000000-0000-0000-0000-000000000000' NOT NULL;
ALTER TABLE brands ADD COLUMN created_by UUID;
ALTER TABLE brands ALTER COLUMN status DROP DEFAULT;
ALTER TABLE brands ALTER COLUMN owner_scope DROP DEFAULT;
ALTER TABLE brands ADD CONSTRAINT fk_brands_created_by
    FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE SET NULL;
ALTER TABLE brands ADD CONSTRAINT ck_brands_status_value CHECK (
    CASE WHEN status = 'APPROVED' THEN 1 WHEN status = 'PENDING' THEN 1 WHEN status = 'REJECTED' THEN 1 ELSE 0 END = 1
);
ALTER TABLE brands ADD CONSTRAINT ck_brands_scope_status CHECK (
    (status = 'APPROVED' AND owner_scope = '00000000-0000-0000-0000-000000000000')
    OR (status <> 'APPROVED' AND owner_scope <> '00000000-0000-0000-0000-000000000000')
);

ALTER TABLE products ADD COLUMN status VARCHAR(20) DEFAULT 'APPROVED' NOT NULL;
ALTER TABLE products ADD COLUMN owner_scope UUID DEFAULT '00000000-0000-0000-0000-000000000000' NOT NULL;
ALTER TABLE products ADD COLUMN created_by UUID;
ALTER TABLE products ALTER COLUMN status DROP DEFAULT;
ALTER TABLE products ALTER COLUMN owner_scope DROP DEFAULT;
ALTER TABLE products ADD CONSTRAINT fk_products_created_by
    FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE SET NULL;
ALTER TABLE products ADD CONSTRAINT ck_products_status_value CHECK (
    CASE WHEN status = 'APPROVED' THEN 1 WHEN status = 'PENDING' THEN 1 WHEN status = 'REJECTED' THEN 1 ELSE 0 END = 1
);
ALTER TABLE products ADD CONSTRAINT ck_products_scope_status CHECK (
    (status = 'APPROVED' AND owner_scope = '00000000-0000-0000-0000-000000000000')
    OR (status <> 'APPROVED' AND owner_scope <> '00000000-0000-0000-0000-000000000000')
);

-- Uniqueness becomes per scope: two users may each hold a private row of one name.
-- products.barcode keeps its global UNIQUE: from now on only approval writes it.
ALTER TABLE brands DROP CONSTRAINT uq_brands_normalized_name;
ALTER TABLE brands ADD CONSTRAINT uq_brands_normalized_name_scope UNIQUE (normalized_name, owner_scope);
ALTER TABLE products DROP CONSTRAINT uq_products_brand_normalized_name;
ALTER TABLE products ADD CONSTRAINT uq_products_brand_normalized_name_scope
    UNIQUE (brand_id, normalized_name, owner_scope);

CREATE INDEX idx_brands_owner_scope ON brands(owner_scope);
CREATE INDEX idx_products_owner_scope ON products(owner_scope);

-- A user-submitted barcode, private to its submitter until approved onto the product.
CREATE TABLE barcode_claims (
    id          UUID DEFAULT gen_random_uuid() NOT NULL PRIMARY KEY,
    barcode     VARCHAR(50) NOT NULL,
    product_id  UUID NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    user_id     UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    status      VARCHAR(20) NOT NULL,
    created_at  TIMESTAMP WITH TIME ZONE DEFAULT NOW() NOT NULL,
    CONSTRAINT uq_barcode_claims_barcode_user UNIQUE (barcode, user_id),
    CONSTRAINT ck_barcode_claims_status CHECK (CASE WHEN status = 'PENDING' THEN 1 WHEN status = 'REJECTED' THEN 1 ELSE 0 END = 1)
);
CREATE INDEX idx_barcode_claims_product_id ON barcode_claims(product_id);
