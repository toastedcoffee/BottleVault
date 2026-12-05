// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.barcode

import jakarta.persistence.*
import java.time.Instant
import java.util.UUID

/** A claim is never APPROVED: approval writes the barcode onto the product and deletes the claims. */
enum class BarcodeClaimStatus { PENDING, REJECTED }

/**
 * A barcode one user attached to a product. It answers that user's own scans only. A
 * user-submitted barcode is never written to `products.barcode` by the app; the
 * maintainer's review script moves it there on approval (design §3.3).
 *
 * [productId] and [userId] are plain ids, not associations: nothing reads through them,
 * and a lazy proxy would only add a way to touch another row outside a transaction.
 */
@Entity
@Table(name = "barcode_claims")
class BarcodeClaim(
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    val id: UUID? = null,

    @Column(nullable = false)
    val barcode: String,

    @Column(name = "product_id", nullable = false)
    val productId: UUID,

    @Column(name = "user_id", nullable = false)
    val userId: UUID,

    @Enumerated(EnumType.STRING)
    @Column(nullable = false)
    var status: BarcodeClaimStatus = BarcodeClaimStatus.PENDING,

    @Column(name = "created_at", nullable = false, updatable = false)
    val createdAt: Instant = Instant.now(),
)
