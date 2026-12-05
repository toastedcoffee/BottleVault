// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.product

import com.bottlevault.brand.CatalogName
import com.bottlevault.common.model.CatalogStatus
import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.data.jpa.repository.Query
import java.util.UUID

interface ProductRepository : JpaRepository<Product, UUID>, ProductRepositoryCustom {

    /**
     * The product holding [barcode] in `products.barcode`, only when it and its brand are in
     * [scope] with [status]. Callers pass the shared scope and APPROVED: only approval writes
     * `products.barcode`, so the checks are defence in depth (design §3.5).
     */
    @Query(
        """
        SELECT p FROM Product p JOIN FETCH p.brand b
        WHERE p.barcode = :barcode
          AND p.ownerScope = :scope AND p.status = :status
          AND b.ownerScope = :scope AND b.status = :status
        """
    )
    fun findByBarcodeInScope(barcode: String, scope: UUID, status: CatalogStatus): Product?

    /** Whichever product holds [barcode] in `products.barcode`, if any (globally unique). */
    fun findByBarcode(barcode: String): Product?

    /**
     * Duplicate guard, scoped per brand and per owner scope: two distilleries may both ship
     * a "12 Year Old", and two users may each hold a private row of one name.
     */
    fun findByBrandIdAndNormalizedNameAndOwnerScope(brandId: UUID, normalizedName: String, ownerScope: UUID): Product?

    /** The product with its brand, if [scopes] may see both. */
    @Query("SELECT p FROM Product p JOIN FETCH p.brand b WHERE p.id = :id AND p.ownerScope IN :scopes AND b.ownerScope IN :scopes")
    fun findVisibleById(id: UUID, scopes: Collection<UUID>): Product?

    /** One brand's products that [scopes] may see, as id plus normalized name: the "did you mean" candidate set. */
    @Query(
        "SELECT p.id AS id, p.normalizedName AS normalizedName FROM Product p" +
            " WHERE p.brand.id = :brandId AND p.ownerScope IN :scopes"
    )
    fun findNamesByBrandId(brandId: UUID, scopes: Collection<UUID>): List<CatalogName>

    /** Rows by id with their brand in the same query, so mapping them costs no extra reads. */
    @Query("SELECT p FROM Product p JOIN FETCH p.brand WHERE p.id IN :ids")
    fun findAllWithBrandByIdIn(ids: Collection<UUID>): List<Product>
}
