// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.product

import com.bottlevault.barcode.BarcodeClaim
import com.bottlevault.barcode.BarcodeClaimRepository
import com.bottlevault.brand.BrandService
import com.bottlevault.catalog.CatalogBudgets
import com.bottlevault.catalog.CatalogScope
import com.bottlevault.common.exception.ResourceAlreadyExistsException
import com.bottlevault.common.exception.ResourceNotFoundException
import com.bottlevault.common.model.AlcoholType
import com.bottlevault.common.model.CatalogStatus
import com.bottlevault.common.text.CatalogLimits
import com.bottlevault.common.text.NameMatcher
import com.bottlevault.common.text.NameNormalizer
import com.bottlevault.product.dto.ProductCreateRequest
import com.bottlevault.product.dto.ProductResponse
import org.springframework.dao.DataIntegrityViolationException
import org.springframework.stereotype.Service
import org.springframework.transaction.PlatformTransactionManager
import org.springframework.transaction.annotation.Propagation
import org.springframework.transaction.annotation.Transactional
import org.springframework.transaction.support.TransactionTemplate
import java.util.UUID

/**
 * Every read takes the viewer and sees only the shared catalog plus the viewer's own
 * private rows (design §3.5); a product outside that is absent, and by id a 404. A
 * product list or suggestion for a brand the viewer cannot see is the same 404.
 */
@Service
@Transactional(readOnly = true)
class ProductService(
    private val productRepository: ProductRepository,
    private val brandService: BrandService,
    private val claimRepository: BarcodeClaimRepository,
    private val budgets: CatalogBudgets,
    transactionManager: PlatformTransactionManager,
) {
    private val tx = TransactionTemplate(transactionManager)

    /**
     * At most [CatalogLimits.LIST_MAX] products matching every filter given. Spec H5:
     * a list needs either a [brandId] (one brand's products, optionally narrowed by
     * a term) or a term of at least [CatalogLimits.MIN_LIST_TERM] normalized
     * characters. [type] narrows either but is not enough alone.
     */
    fun getProducts(brandId: UUID?, type: AlcoholType?, search: String?, viewer: UUID): List<ProductResponse> {
        // A term that normalizes to nothing ("&", "...") counts as no term: LIKE '%%'
        // would match every row.
        val normalized = search?.let { NameNormalizer.normalize(it) }?.takeIf { it.isNotEmpty() }
        if (brandId == null) {
            require(normalized != null && normalized.length >= CatalogLimits.MIN_LIST_TERM) {
                "Give a brandId or a search term of at least ${CatalogLimits.MIN_LIST_TERM} letters or digits"
            }
        } else {
            brandService.findVisible(brandId, viewer)
        }
        return productRepository.findFiltered(brandId, type, normalized, CatalogScope.visibleTo(viewer), CatalogLimits.LIST_MAX)
            .map { ProductResponse.from(it) }
    }

    /**
     * "Did you mean": products of [brandId] that [viewer] may see whose name is near
     * [name] but not the same name. Scored in memory over those names; no cache,
     * because the catalog review script changes rows behind the app's back.
     */
    fun suggestProducts(brandId: UUID, name: String?, viewer: UUID): List<ProductResponse> {
        // The same hourly budget as brand suggestions, charged on every call (H4).
        budgets.chargeSuggest(viewer)
        brandService.findVisible(brandId, viewer)
        val normalized = NameNormalizer.normalize(name.orEmpty())
        if (normalized.length < CatalogLimits.MIN_SUGGEST_TERM) return emptyList()
        val candidates = productRepository.findNamesByBrandId(brandId, CatalogScope.visibleTo(viewer))
            .map { NameMatcher.Candidate(it.id, it.normalizedName) }
        val ids = NameMatcher.rank(normalized, candidates, CatalogLimits.SUGGEST_MAX)
        if (ids.isEmpty()) return emptyList()
        // The ids came from the visible set above, so this read needs no second filter.
        val byId = productRepository.findAllWithBrandByIdIn(ids).associateBy { it.id }
        return ids.mapNotNull { byId[it] }.map { ProductResponse.from(it) }
    }

    fun getProductById(id: UUID, viewer: UUID): ProductResponse =
        ProductResponse.from(
            productRepository.findVisibleById(id, CatalogScope.visibleTo(viewer))
                ?: throw ResourceNotFoundException("Product not found")
        )

    /** A product resolved by find-or-create, mapped while its transaction was open. */
    private class Resolved(val id: UUID, val barcode: String?, val response: ProductResponse)

    /**
     * Find-or-create for [viewer] within one brand they can see (design §3.4): a shared
     * product of that name first, then the viewer's own private one; otherwise a new
     * PENDING product in the viewer's scope (always pending, so a product under a pending
     * brand is pending too). A submitted barcode becomes the viewer's claim on the result
     * and is never written to `products.barcode`.
     *
     * Not one transaction: each step runs in its own short one, so that losing a race on
     * a unique constraint (which aborts the transaction on Postgres) can be resolved by a
     * re-read in a fresh one. The barcode conflicts are checked before anything is
     * inserted, so a refused barcode leaves no product behind.
     */
    @Transactional(propagation = Propagation.NOT_SUPPORTED)
    fun createProduct(request: ProductCreateRequest, viewer: UUID): ProductResponse {
        val brandId = UUID.fromString(request.brandId)
        // Blank means "no barcode", as on every path.
        val submittedBarcode = request.barcode?.takeIf { it.isNotBlank() }

        val normalized = NameNormalizer.normalize(request.name)
        // @NotBlank on the request only rejects whitespace <= U+0020; a name made
        // entirely of punctuation (or a single U+00A0) passes validation but
        // normalizes to "". Without this guard that row would permanently squat
        // on normalizedName = "" for this brand, swallow every later
        // punctuation-only submission, and be unreachable via search (which also
        // refuses an empty needle).
        if (normalized.isEmpty()) {
            throw IllegalArgumentException("Product name must contain at least one letter or number")
        }
        CatalogLimits.requireNormalizedFits(normalized, "Product")

        val existing = tx.execute {
            brandService.findVisible(brandId, viewer)
            findExisting(brandId, normalized, viewer)?.let(::resolved)
        }
        val target = submittedBarcode?.let { checkBarcode(it, existing, brandId, normalized, viewer) } ?: existing

        val product = target ?: run {
            // Only a new row is charged (H4). A new product with a barcode also files a new
            // claim, so a spent claim budget refuses it here, before the product is written.
            if (submittedBarcode != null) budgets.requireClaimHeadroom(viewer)
            budgets.chargeCreate(viewer)
            insert(request, brandId, normalized, viewer)
        }
        if (submittedBarcode != null && submittedBarcode != product.barcode) {
            claim(submittedBarcode, product.id, viewer)
        }
        return product.response
    }

    private fun insert(request: ProductCreateRequest, brandId: UUID, normalized: String, viewer: UUID): Resolved =
        try {
            tx.execute {
                val product = Product(
                    brand = brandService.findVisible(brandId, viewer),
                    displayName = NameNormalizer.displayName(request.name),
                    normalizedName = normalized,
                    type = request.type,
                    subtype = request.subtype,
                    size = request.size,
                    abv = request.abv,
                    isUserCreated = true,
                    status = CatalogStatus.PENDING,
                    ownerScope = viewer,
                    createdBy = viewer,
                )
                resolved(productRepository.saveAndFlush(product))
            }!!
        } catch (e: DataIntegrityViolationException) {
            // A concurrent create of the same name by the same user won; return its row.
            tx.execute { findExisting(brandId, normalized, viewer)?.let(::resolved) }
                ?: throw ResourceAlreadyExistsException("This product was just added. Search for it and pick it.")
        }

    /**
     * Refuses, before anything is written, a barcode that `products.barcode` already
     * gives to a different product (shared, approved data), or that [viewer] already
     * claims for a different product. Another user's claim is never consulted.
     *
     * Returns the product the create resolves to. Usually that is [target], but when
     * [target] is null and the viewer's claim names a product of this very key, an
     * identical create by the same user committed both after [target] was read: the
     * re-read finds that product, and it is the answer, not a conflict.
     */
    private fun checkBarcode(barcode: String, target: Resolved?, brandId: UUID, normalized: String, viewer: UUID): Resolved? =
        tx.execute {
            var current = target
            claimRepository.findByBarcodeAndUserId(barcode, viewer)?.let { claim ->
                if (current == null) current = findExisting(brandId, normalized, viewer)?.let(::resolved)
                if (claim.productId != current?.id) throw ResourceAlreadyExistsException(alreadyClaimed(barcode))
            }
            productRepository.findByBarcode(barcode)?.let {
                if (it.id != current?.id) throw ResourceAlreadyExistsException(barcodeTaken(barcode))
            }
            current
        }

    /** Files [barcode] as [viewer]'s claim on [productId]; repeating the same claim is a no-op. */
    private fun claim(barcode: String, productId: UUID, viewer: UUID) {
        val existing = tx.execute { claimRepository.findByBarcodeAndUserId(barcode, viewer) }
        if (existing != null) {
            if (existing.productId != productId) throw ResourceAlreadyExistsException(alreadyClaimed(barcode))
            return
        }
        // Only a new claim is charged; repeating one already held returned above (H4).
        budgets.chargeClaim(viewer)
        try {
            tx.executeWithoutResult {
                claimRepository.saveAndFlush(BarcodeClaim(barcode = barcode, productId = productId, userId = viewer))
            }
        } catch (e: DataIntegrityViolationException) {
            // A concurrent claim of the same barcode by the same user won.
            val winner = tx.execute { claimRepository.findByBarcodeAndUserId(barcode, viewer) }
            if (winner?.productId != productId) throw ResourceAlreadyExistsException(alreadyClaimed(barcode))
        }
    }

    private fun findExisting(brandId: UUID, normalized: String, viewer: UUID): Product? =
        productRepository.findByBrandIdAndNormalizedNameAndOwnerScope(brandId, normalized, CatalogScope.SHARED)
            ?: productRepository.findByBrandIdAndNormalizedNameAndOwnerScope(brandId, normalized, viewer)

    private fun resolved(product: Product) = Resolved(product.id!!, product.barcode, ProductResponse.from(product))

    private fun barcodeTaken(barcode: String) = "Barcode $barcode is already registered to a different product"

    private fun alreadyClaimed(barcode: String) = "You have already given barcode $barcode to a different product"
}
