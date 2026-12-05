// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.brand

import com.bottlevault.brand.dto.BrandCreateRequest
import com.bottlevault.brand.dto.BrandResponse
import com.bottlevault.catalog.CatalogBudgets
import com.bottlevault.catalog.CatalogScope
import com.bottlevault.common.exception.ResourceAlreadyExistsException
import com.bottlevault.common.exception.ResourceNotFoundException
import com.bottlevault.common.model.CatalogStatus
import com.bottlevault.common.text.CatalogLimits
import com.bottlevault.common.text.NameMatcher
import com.bottlevault.common.text.NameNormalizer
import org.springframework.dao.DataIntegrityViolationException
import org.springframework.data.domain.PageRequest
import org.springframework.stereotype.Service
import org.springframework.transaction.PlatformTransactionManager
import org.springframework.transaction.annotation.Propagation
import org.springframework.transaction.annotation.Transactional
import org.springframework.transaction.support.TransactionTemplate
import java.util.UUID

/**
 * Every read takes the viewer and sees only the shared catalog plus the viewer's own
 * private rows (design §3.5); a brand outside that is absent, and by id a 404.
 */
@Service
@Transactional(readOnly = true)
class BrandService(
    private val brandRepository: BrandRepository,
    private val budgets: CatalogBudgets,
    transactionManager: PlatformTransactionManager,
) {
    private val tx = TransactionTemplate(transactionManager)

    fun getBrandById(id: UUID, viewer: UUID): BrandResponse =
        BrandResponse.from(findVisible(id, viewer))

    /** The brand if [viewer] may see it, else the same 404 as an id that does not exist. */
    fun findVisible(id: UUID, viewer: UUID): Brand =
        brandRepository.findVisibleById(id, CatalogScope.visibleTo(viewer))
            ?: throw ResourceNotFoundException("Brand not found")

    /**
     * At most [CatalogLimits.LIST_MAX] brands, exact match first. A term is
     * required (spec H5): with none the whole catalog would come back. A term that
     * normalizes to nothing ("&", "...") counts as none, since LIKE '%%' matches
     * every row.
     */
    fun searchBrands(query: String?, viewer: UUID): List<BrandResponse> {
        val normalized = NameNormalizer.normalize(query.orEmpty())
        require(normalized.length >= CatalogLimits.MIN_LIST_TERM) {
            "Search term must be at least ${CatalogLimits.MIN_LIST_TERM} letters or digits"
        }
        return brandRepository.searchRanked(
            normalized, CatalogScope.visibleTo(viewer), PageRequest.of(0, CatalogLimits.LIST_MAX),
        ).map { BrandResponse.from(it) }
    }

    /**
     * "Did you mean": brands [viewer] may see whose name is near [name] but not the
     * same name. Scored in memory over those brands' normalized names. No cache,
     * because the catalog review script changes rows behind the app's back. Every
     * call spends one unit of the viewer's hourly suggest budget (H4), even a term
     * too short to score.
     */
    fun suggestBrands(name: String?, viewer: UUID): List<BrandResponse> {
        budgets.chargeSuggest(viewer)
        val normalized = NameNormalizer.normalize(name.orEmpty())
        if (normalized.length < CatalogLimits.MIN_SUGGEST_TERM) return emptyList()
        val candidates = brandRepository.findAllNames(CatalogScope.visibleTo(viewer))
            .map { NameMatcher.Candidate(it.id, it.normalizedName) }
        val ids = NameMatcher.rank(normalized, candidates, CatalogLimits.SUGGEST_MAX)
        if (ids.isEmpty()) return emptyList()
        // The ids came from the visible set above, so this read needs no second filter.
        val byId = brandRepository.findAllById(ids).associateBy { it.id }
        return ids.mapNotNull { byId[it] }.map { BrandResponse.from(it) }
    }

    /**
     * Find-or-create for [viewer] (design §3.4): a shared brand of that name first, then
     * the viewer's own private one; otherwise a new PENDING brand in the viewer's scope.
     * From the user's point of view they got the brand they asked for either way.
     *
     * Not one transaction: each step runs in its own short one. A concurrent create of
     * the same name by the same user makes this insert hit the per-scope unique
     * constraint, and Postgres aborts the transaction that saw it, so the re-read that
     * resolves the race has to run in a fresh one.
     */
    @Transactional(propagation = Propagation.NOT_SUPPORTED)
    fun createBrand(request: BrandCreateRequest, viewer: UUID): BrandResponse {
        val normalized = NameNormalizer.normalize(request.name)
        // @NotBlank on the request only rejects whitespace <= U+0020; a name made
        // entirely of punctuation (or a single U+00A0) passes validation but
        // normalizes to "". Without this guard that row would permanently squat
        // on normalizedName = "", swallow every later punctuation-only submission,
        // and be unreachable via search (which also refuses an empty needle).
        if (normalized.isEmpty()) {
            throw IllegalArgumentException("Brand name must contain at least one letter or number")
        }
        CatalogLimits.requireNormalizedFits(normalized, "Brand")
        tx.execute { findExisting(normalized, viewer)?.let(BrandResponse::from) }?.let { return it }

        // Only a new row is charged: picking an existing one costs nothing (H4).
        budgets.chargeCreate(viewer)
        val brand = Brand(
            displayName = NameNormalizer.displayName(request.name),
            normalizedName = normalized,
            country = request.country,
            status = CatalogStatus.PENDING,
            ownerScope = viewer,
            createdBy = viewer,
        )
        return try {
            tx.execute { BrandResponse.from(brandRepository.saveAndFlush(brand)) }!!
        } catch (e: DataIntegrityViolationException) {
            tx.execute { findExisting(normalized, viewer)?.let(BrandResponse::from) }
                ?: throw ResourceAlreadyExistsException("This brand was just added. Search for it and pick it.")
        }
    }

    private fun findExisting(normalized: String, viewer: UUID): Brand? =
        brandRepository.findByNormalizedNameAndOwnerScope(normalized, CatalogScope.SHARED)
            ?: brandRepository.findByNormalizedNameAndOwnerScope(normalized, viewer)
}
