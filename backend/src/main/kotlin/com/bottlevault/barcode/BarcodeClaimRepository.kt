// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.barcode

import org.springframework.data.jpa.repository.JpaRepository
import java.util.UUID

interface BarcodeClaimRepository : JpaRepository<BarcodeClaim, UUID> {
    /** [userId]'s own claim of [barcode], if any. At most one: UNIQUE (barcode, user_id). */
    fun findByBarcodeAndUserId(barcode: String, userId: UUID): BarcodeClaim?
}
