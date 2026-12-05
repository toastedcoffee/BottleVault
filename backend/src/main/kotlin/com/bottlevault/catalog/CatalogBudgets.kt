// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog

import com.bottlevault.common.exception.RateLimitedException
import com.bottlevault.common.security.RateLimiter
import com.bottlevault.common.security.SecurityEvents
import org.springframework.beans.factory.annotation.Value
import org.springframework.stereotype.Component
import java.time.Duration
import java.util.UUID

/**
 * Per-user budgets for the catalog (design §3.7, H4), so one account cannot flood the
 * review queue or hammer the "did you mean" scorer. Each charge counts one unit and,
 * past the limit, throws a 429 with a retry time.
 *
 * Creates and claims are charged only right before an insert: picking a row that
 * already exists, or repeating a claim already held, costs nothing. Every suggest
 * call is charged.
 */
@Component
class CatalogBudgets(
    private val rateLimiter: RateLimiter,
    private val securityEvents: SecurityEvents,
    @Value("\${app.rate-limit.user.catalog-creates-per-day:30}") private val createsPerDay: Int,
    @Value("\${app.rate-limit.user.barcode-claims-per-day:60}") private val claimsPerDay: Int,
    @Value("\${app.rate-limit.user.catalog-suggests-per-hour:120}") private val suggestsPerHour: Int,
) {
    /** One new brand or product (one budget for both). */
    fun chargeCreate(userId: UUID) =
        charge(CREATES, userId, createsPerDay, DAY, "You've added a lot of new catalog entries today. Try again tomorrow.")

    /** One new barcode claim. */
    fun chargeClaim(userId: UUID) =
        charge(CLAIMS, userId, claimsPerDay, DAY, CLAIMS_MESSAGE)

    /**
     * Refuses, counting nothing, when the claim budget is already used up. Checked
     * before a new product is written, so a product whose claim would be refused is
     * not left behind.
     */
    fun requireClaimHeadroom(userId: UUID) {
        val decision = rateLimiter.check(CLAIMS, userId.toString(), claimsPerDay, DAY)
        if (!decision.allowed) refuse(CLAIMS, userId, CLAIMS_MESSAGE, decision.retryAfterSeconds)
    }

    /** One "did you mean" call, on either suggest endpoint (one budget for both). */
    fun chargeSuggest(userId: UUID) =
        charge(SUGGESTS, userId, suggestsPerHour, HOUR, "Too many name checks in the last hour. Try again later.")

    private fun charge(bucket: String, userId: UUID, limit: Int, window: Duration, message: String) {
        val decision = rateLimiter.tryAcquire(bucket, userId.toString(), limit, window)
        if (!decision.allowed) refuse(bucket, userId, message, decision.retryAfterSeconds)
    }

    private fun refuse(bucket: String, userId: UUID, message: String, retryAfterSeconds: Long): Nothing {
        securityEvents.emit("ratelimit.tripped", userId = userId, attrs = mapOf("bucket" to bucket))
        throw RateLimitedException(message, retryAfterSeconds)
    }

    private companion object {
        const val CREATES = "catalog-creates"
        const val CLAIMS = "barcode-claims"
        const val SUGGESTS = "catalog-suggests"
        const val CLAIMS_MESSAGE = "You've added a lot of barcodes today. Try again tomorrow."
        val DAY: Duration = Duration.ofDays(1)
        val HOUR: Duration = Duration.ofHours(1)
    }
}
