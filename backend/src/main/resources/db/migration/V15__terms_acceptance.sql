-- SPDX-License-Identifier: AGPL-3.0-only
-- SPDX-FileCopyrightText: 2025-2026 toastedcoffee
--
-- Which version of the terms of use an account accepted, and when. The minimum age
-- is part of the terms, so this covers both; no age, birth date or country is stored.
-- No backfill: accounts that exist today have accepted nothing, and are asked at
-- their next sign-in once TERMS_URL and TERMS_VERSION are set.
--
-- Parses under both PostgreSQL and H2 in PostgreSQL mode.

ALTER TABLE users ADD COLUMN terms_version VARCHAR(32);
ALTER TABLE users ADD COLUMN terms_accepted_at TIMESTAMP WITH TIME ZONE;
ALTER TABLE users ADD CONSTRAINT chk_users_terms_acceptance
    CHECK ((terms_version IS NULL) = (terms_accepted_at IS NULL));
