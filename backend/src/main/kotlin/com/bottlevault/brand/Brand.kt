// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.brand

import com.bottlevault.common.model.CatalogStatus
import jakarta.persistence.*
import java.time.Instant
import java.util.UUID

@Entity
@Table(name = "brands")
class Brand(
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    val id: UUID? = null,

    /** What a human sees. Trimmed and whitespace-collapsed; case and punctuation preserved. */
    @Column(name = "display_name", nullable = false)
    var displayName: String,

    /** Matching key, unique within an [ownerScope]. Always derived via NameNormalizer, never set by hand. */
    @Column(name = "normalized_name", nullable = false)
    var normalizedName: String,

    /** Extra search terms, e.g. "Suntory" against Hibiki. A search affordance, not a claim of ownership. */
    var aliases: String? = null,

    @Column(name = "normalized_aliases")
    var normalizedAliases: String? = null,

    var country: String? = null,

    var website: String? = null,

    /** Review state; APPROVED exactly when [ownerScope] is shared (a database CHECK holds it). */
    @Enumerated(EnumType.STRING)
    @Column(nullable = false)
    var status: CatalogStatus,

    /** [CatalogScope.SHARED], or the creating user's id while the row is private. */
    @Column(name = "owner_scope", nullable = false)
    var ownerScope: UUID,

    /** The submitting user; null for seeded and grandfathered rows, and after that account is deleted. */
    @Column(name = "created_by")
    var createdBy: UUID? = null,

    @Column(name = "created_at", updatable = false)
    val createdAt: Instant = Instant.now(),

    @Column(name = "updated_at")
    var updatedAt: Instant = Instant.now()
)
