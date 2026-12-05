// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.product

import com.bottlevault.brand.Brand
import com.bottlevault.common.model.AlcoholType
import com.bottlevault.common.model.CatalogStatus
import jakarta.persistence.*
import java.math.BigDecimal
import java.time.Instant
import java.util.UUID

@Entity
@Table(name = "products")
class Product(
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    val id: UUID? = null,

    @ManyToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "brand_id", nullable = false)
    var brand: Brand,

    @Column(name = "display_name", nullable = false)
    var displayName: String,

    @Column(name = "normalized_name", nullable = false)
    var normalizedName: String,

    @Column(unique = true)
    var barcode: String? = null,

    @Enumerated(EnumType.STRING)
    @Column(nullable = false)
    var type: AlcoholType,

    var subtype: String? = null,

    var size: String? = null,

    var abv: BigDecimal? = null,

    var description: String? = null,

    @Column(name = "image_url")
    var imageUrl: String? = null,

    @Column(name = "is_user_created")
    var isUserCreated: Boolean = false,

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
