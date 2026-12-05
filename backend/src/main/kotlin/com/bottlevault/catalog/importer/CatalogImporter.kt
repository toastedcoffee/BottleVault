// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import com.bottlevault.brand.Brand
import com.bottlevault.catalog.CatalogScope
import com.bottlevault.common.model.AlcoholType
import com.bottlevault.common.model.CatalogStatus
import com.bottlevault.common.text.CatalogLimits
import com.bottlevault.common.text.NameNormalizer
import com.bottlevault.product.Product
import jakarta.persistence.EntityManager
import org.springframework.transaction.annotation.Transactional

/**
 * Adds seed rows to the shared catalog, approved and with no creator, in one transaction,
 * inserting a row only where its key is absent from the shared catalog. Existing rows always win: a seed brand whose key is already in the catalog
 * is left as it is, and the seed's products attach to it.
 *
 * Every key comes from [NameNormalizer], the same as a brand or product created in the app,
 * whatever key the file's producer computed. Rows outside the catalog's bounds are dropped
 * and counted, not refused: see [CatalogImportCommand] for the file format.
 *
 * `@Transactional` sits on the class, not the method: the kotlin-spring plugin opens a class
 * for proxying only when the class carries it (or `@Component`, which this one must not:
 * see [com.bottlevault.cli.CliConfiguration]).
 */
@Transactional
class CatalogImporter(private val entityManager: EntityManager) {

    fun import(brandRows: List<SeedRow>, productRows: List<SeedRow>): ImportReport {
        val report = ImportReport()
        // The shared catalog only: a user's private row of the same name neither blocks a
        // seed row nor takes its products (design §3.2, 13-B).
        val brandsByKey = entityManager.createQuery("SELECT b FROM Brand b WHERE b.ownerScope = :shared", Brand::class.java)
            .setParameter("shared", CatalogScope.SHARED)
            .resultList.associateByTo(mutableMapOf()) { it.normalizedName }
        val brandKeyByDisplay = importBrands(brandRows, brandsByKey, report)
        importProducts(productRows, brandKeyByDisplay, brandsByKey, report)
        // Surface a constraint failure here, inside the transaction, so it rolls back all of it.
        entityManager.flush()
        return report
    }

    /** Returns every seed brand's display name with its key, dropped rows included. */
    private fun importBrands(
        rows: List<SeedRow>,
        brandsByKey: MutableMap<String, Brand>,
        report: ImportReport,
    ): Map<String, String> {
        val tally = report.brands
        val keyByDisplay = mutableMapOf<String, String>()
        val firstInFile = mutableMapOf<String, Pair<Int, String>>()
        for (row in rows) {
            tally.read++
            val where = "$BRANDS_FILE:${row.line}"
            val display = NameNormalizer.displayName(row.fields.getValue("display_name"))
            val key = NameNormalizer.normalize(display)
            val country = row.fields["country"]?.let(NameNormalizer::displayName)?.ifEmpty { null }
            keyByDisplay.putIfAbsent(display, key)

            val reason = when {
                key.isEmpty() -> "name_empty"
                display.length > CatalogLimits.NAME_MAX || key.length > CatalogLimits.NAME_MAX -> "name_too_long"
                country != null && country.length > COUNTRY_MAX -> "country_too_long"
                else -> null
            }
            if (reason != null) {
                report.drop(tally, reason, where, display)
                continue
            }
            val first = firstInFile[key]
            if (first != null) {
                report.collision(tally, where, display, first.first, first.second, key)
                continue
            }
            firstInFile[key] = row.line to display
            if (key in brandsByKey) {
                tally.alreadyPresent++
                continue
            }
            val brand = Brand(
                displayName = display,
                normalizedName = key,
                country = country,
                status = CatalogStatus.APPROVED,
                ownerScope = CatalogScope.SHARED,
            )
            entityManager.persist(brand)
            brandsByKey[key] = brand
            tally.inserted++
        }
        return keyByDisplay
    }

    private fun importProducts(
        rows: List<SeedRow>,
        brandKeyByDisplay: Map<String, String>,
        brandsByKey: Map<String, Brand>,
        report: ImportReport,
    ) {
        val tally = report.products
        val existing = entityManager.createQuery(
            "SELECT b.normalizedName, p.normalizedName FROM Product p JOIN p.brand b" +
                " WHERE p.ownerScope = :shared AND b.ownerScope = :shared",
            Array<Any>::class.java,
        ).setParameter("shared", CatalogScope.SHARED).resultList.mapTo(mutableSetOf()) { (it[0] as String) to (it[1] as String) }
        val firstInFile = mutableMapOf<Pair<String, String>, Pair<Int, String>>()

        for (row in rows) {
            tally.read++
            val where = "$PRODUCTS_FILE:${row.line}"
            val brandDisplay = NameNormalizer.displayName(row.fields.getValue("brand_display_name"))
            val display = NameNormalizer.displayName(row.fields.getValue("product_display_name"))
            val label = "$brandDisplay / $display"
            val brandKey = brandKeyByDisplay[brandDisplay]
            if (brandKey == null) {
                report.drop(tally, "brand_not_in_file", where, label)
                continue
            }
            // A brand whose own row was dropped still takes products when its key is in the
            // catalog by another route (an existing row, or a kept seed row with the same key).
            // Never an empty key: it names no brand, though a legacy row may carry it.
            val brand = brandKey.takeIf { it.isNotEmpty() }?.let { brandsByKey[it] }
            if (brand == null) {
                report.drop(tally, "brand_dropped", where, label)
                continue
            }
            val key = NameNormalizer.normalize(display)
            val rawType = row.fields.getValue("type").trim()
            val type = AlcoholType.entries.firstOrNull { it.name == rawType }
            val subtype = row.fields["subtype"]?.let(NameNormalizer::displayName)?.ifEmpty { null }
            val reason = when {
                key.isEmpty() -> "name_empty"
                display.length > CatalogLimits.NAME_MAX || key.length > CatalogLimits.NAME_MAX -> "name_too_long"
                type == null -> "unknown_type"
                subtype != null && subtype.length > SUBTYPE_MAX -> "subtype_too_long"
                else -> null
            }
            if (reason != null) {
                report.drop(tally, reason, where, label)
                continue
            }
            val productKey = brandKey to key
            val first = firstInFile[productKey]
            if (first != null) {
                report.collision(tally, where, label, first.first, first.second, key)
                continue
            }
            firstInFile[productKey] = row.line to label
            if (productKey in existing) {
                tally.alreadyPresent++
                continue
            }
            entityManager.persist(
                Product(
                    brand = brand,
                    displayName = display,
                    normalizedName = key,
                    type = type!!,
                    subtype = subtype,
                    isUserCreated = false,
                    status = CatalogStatus.APPROVED,
                    ownerScope = CatalogScope.SHARED,
                ),
            )
            tally.inserted++
        }
    }

    companion object {
        const val BRANDS_FILE = "seed-brands.tsv"
        const val PRODUCTS_FILE = "seed-products.tsv"

        /** Width of `brands.country`, as `BrandCreateRequest` caps it. */
        const val COUNTRY_MAX = 100

        /** Width of `products.subtype`, as `ProductCreateRequest` caps it. */
        const val SUBTYPE_MAX = 100
    }
}
