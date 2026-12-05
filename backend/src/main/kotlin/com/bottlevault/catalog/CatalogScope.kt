// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog

import org.springframework.security.core.Authentication
import java.util.UUID

/**
 * Who can see a catalog row. `owner_scope` is [SHARED] for the approved catalog and the
 * creating user's id for a private (pending or rejected) row. A row is visible to a user
 * when its scope is one of [visibleTo]; every catalog read filters on that in SQL.
 */
object CatalogScope {
    /** The shared catalog. Matches the literal in V14's CHECK constraints. */
    val SHARED: UUID = UUID(0L, 0L)

    /** The scopes [viewer] may read: the shared catalog and their own private rows. */
    fun visibleTo(viewer: UUID): List<UUID> = listOf(SHARED, viewer)
}

/**
 * The signed-in user, who is also the catalog viewer. Every /api/ route needs a login
 * (SecurityConfig), so [auth] is always present in a controller. The principal is the
 * user id as a String (JwtAuthenticationFilter).
 */
fun viewer(auth: Authentication): UUID = UUID.fromString(auth.principal as String)
