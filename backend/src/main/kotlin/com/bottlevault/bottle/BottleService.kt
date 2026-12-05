// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.bottle

import com.bottlevault.auth.UserRepository
import com.bottlevault.bottle.dto.*
import com.bottlevault.catalog.CatalogScope
import com.bottlevault.common.exception.AccessDeniedException
import com.bottlevault.common.exception.ApiException
import com.bottlevault.common.exception.ResourceNotFoundException
import com.bottlevault.common.model.AlcoholType
import com.bottlevault.common.model.BottleStatus
import com.bottlevault.common.security.SecurityEvents
import com.bottlevault.product.ProductRepository
import org.springframework.beans.factory.annotation.Value
import org.springframework.data.domain.PageRequest
import org.springframework.data.domain.Sort
import org.springframework.http.HttpStatus
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import java.time.Instant
import java.util.UUID

@Service
@Transactional(readOnly = true)
class BottleService(
    private val bottleRepository: BottleRepository,
    private val productRepository: ProductRepository,
    private val userRepository: UserRepository,
    private val bottleImageService: BottleImageService,
    private val securityEvents: SecurityEvents,
    @Value("\${app.limits.max-bottles-per-user:2500}") private val maxBottlesPerUser: Long,
) {
    fun getBottles(
        userId: UUID,
        status: BottleStatus?,
        type: AlcoholType?,
        search: String?,
        page: Int,
        size: Int
    ): PageResponse<BottleResponse> {
        // One user's own collection, but still bounded: an unbounded page is an
        // easy way to make the API load everything at once.
        val pageSize = size.coerceIn(1, MAX_PAGE_SIZE)
        // The upper clamp keeps page * pageSize inside Spring Data's Int offset:
        // past it the offset overflows and the query throws (a 500).
        val pageable = PageRequest.of(page.coerceIn(0, Int.MAX_VALUE / pageSize), pageSize, DEFAULT_SORT)

        val bottlePage = bottleRepository.findFiltered(
            userId = userId,
            status = status,
            type = type,
            // A blank search box is no filter: the empty needle matches every row.
            search = search?.trim().orEmpty(),
            pageable = pageable
        )

        return PageResponse(
            content = bottlePage.content.map { BottleResponse.from(it) },
            page = bottlePage.number,
            size = bottlePage.size,
            totalElements = bottlePage.totalElements,
            totalPages = bottlePage.totalPages
        )
    }

    fun getBottleById(id: UUID, userId: UUID): BottleResponse {
        val bottle = findUserBottle(id, userId)
        return BottleResponse.from(bottle)
    }

    @Transactional
    fun createBottle(request: BottleCreateRequest, userId: UUID): BottleResponse {
        // Two concurrent creates can both pass this check; the overshoot is a
        // bottle or two, which is fine for a cap meant to stop runaway growth.
        if (bottleRepository.countByUserId(userId) >= maxBottlesPerUser) {
            securityEvents.emit("quota.exceeded", userId = userId, attrs = mapOf("kind" to "bottles"))
            throw ApiException(HttpStatus.valueOf(422), "Quota Exceeded", "You've reached the limit of $maxBottlesPerUser bottles.")
        }
        // Only a product the caller can see: a private product of another user is the
        // same 404 as one that does not exist (design §3.4).
        val product = productRepository.findVisibleById(UUID.fromString(request.productId), CatalogScope.visibleTo(userId))
            ?: throw ResourceNotFoundException("Product not found")
        val user = userRepository.findById(userId)
            .orElseThrow { ResourceNotFoundException("User not found") }

        val bottle = Bottle(
            product = product,
            user = user,
            status = request.status,
            percentageLeft = request.percentageLeft,
            purchaseDate = request.purchaseDate,
            purchaseLocation = request.purchaseLocation,
            purchaseCost = request.purchaseCost,
            notes = request.notes,
            rating = request.rating,
            storageLocation = request.storageLocation
        )
        return BottleResponse.from(bottleRepository.save(bottle))
    }

    @Transactional
    fun updateBottle(id: UUID, request: BottleUpdateRequest, userId: UUID): BottleResponse {
        val bottle = findUserBottle(id, userId)

        request.status?.let { bottle.status = it }
        request.percentageLeft?.let { bottle.percentageLeft = it }
        request.purchaseDate?.let { bottle.purchaseDate = it }
        request.purchaseLocation?.let { bottle.purchaseLocation = it }
        request.purchaseCost?.let { bottle.purchaseCost = it }
        request.notes?.let { bottle.notes = it }
        request.rating?.let { bottle.rating = it }
        request.storageLocation?.let { bottle.storageLocation = it }
        bottle.updatedAt = Instant.now()

        return BottleResponse.from(bottleRepository.save(bottle))
    }

    @Transactional
    fun updateBottleStatus(id: UUID, status: BottleStatus, userId: UUID): BottleResponse {
        val bottle = findUserBottle(id, userId)
        bottle.status = status
        bottle.updatedAt = Instant.now()
        return BottleResponse.from(bottleRepository.save(bottle))
    }

    @Transactional
    fun deleteBottle(id: UUID, userId: UUID) {
        val bottle = findUserBottle(id, userId)
        bottleImageService.deleteFileForBottle(bottle)
        bottleRepository.delete(bottle)
    }

    private fun findUserBottle(bottleId: UUID, userId: UUID): Bottle =
        bottleRepository.findByIdAndUserId(bottleId, userId)
            ?: throw ResourceNotFoundException("Bottle not found")

    private companion object {
        const val MAX_PAGE_SIZE = 100

        // The only order the app has ever used. There is deliberately no
        // client-chosen sort: the parameter never had a caller, and the free-form
        // value it took went straight into the JPQL ORDER BY. id breaks
        // updatedAt ties, so the order (and paging) is deterministic.
        val DEFAULT_SORT: Sort = Sort.by(Sort.Direction.DESC, "updatedAt", "id")
    }
}
