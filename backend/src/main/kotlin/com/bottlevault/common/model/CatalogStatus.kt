// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.common.model

/**
 * Review state of a brand or product. Only [APPROVED] rows are shared; the database's
 * `ck_*_scope_status` constraints tie it to `owner_scope` (see [com.bottlevault.catalog.CatalogScope]).
 * A [REJECTED] row stays private to its creator, who is never told it was rejected.
 */
enum class CatalogStatus { APPROVED, PENDING, REJECTED }
