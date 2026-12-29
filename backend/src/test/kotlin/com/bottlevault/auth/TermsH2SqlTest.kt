// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.test.context.ActiveProfiles
import org.springframework.transaction.support.TransactionTemplate
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID

/** Storing an acceptance on the `dev` profile's H2; TermsIntegrationTest covers PostgreSQL. */
@SpringBootTest(properties = ["app.uploads.dir=\${java.io.tmpdir}/bottlevault-test-uploads"])
@ActiveProfiles("dev")
class TermsH2SqlTest {

    @Autowired lateinit var users: UserRepository
    @Autowired lateinit var tx: TransactionTemplate

    private val now: Instant = Instant.now().truncatedTo(ChronoUnit.MILLIS)

    private fun insert(email: String, version: String?, acceptedAt: Instant?) = tx.execute {
        users.insertIfEmailFree(
            id = UUID.randomUUID(), email = email, passwordHash = "unused", displayName = null,
            defaultCurrency = "USD", measurementUnit = "ml", createdAt = now, updatedAt = now, inviteCodeId = null,
            termsVersion = version, termsAcceptedAt = acceptedAt,
        )
    }

    @Test
    fun `an acceptance is stored with a new account, and added to an old one`() {
        val fresh = "h2-terms-${UUID.randomUUID()}@example.com"
        assertEquals(1, insert(fresh, "v1", now))
        assertEquals("v1" to now, users.findByEmail(fresh)!!.let { it.termsVersion to it.termsAcceptedAt })

        val old = "h2-terms-${UUID.randomUUID()}@example.com"
        assertEquals(1, insert(old, null, null))
        val id = users.findByEmail(old)!!.also { assertNull(it.termsVersion) }.id!!
        assertEquals(1, tx.execute { users.acceptTerms(id, "v2", now) })
        assertEquals("v2" to now, users.findByEmail(old)!!.let { it.termsVersion to it.termsAcceptedAt })
    }
}
