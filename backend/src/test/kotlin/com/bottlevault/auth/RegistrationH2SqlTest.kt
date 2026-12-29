// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.test.context.ActiveProfiles
import org.springframework.transaction.support.TransactionTemplate
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID

/**
 * The registration insert is native SQL, and it must run on the `dev` profile's
 * H2 as well as on PostgreSQL (which the other registration tests cover).
 */
@SpringBootTest(properties = ["app.uploads.dir=\${java.io.tmpdir}/bottlevault-test-uploads"])
@ActiveProfiles("dev")
class RegistrationH2SqlTest {

    @Autowired lateinit var users: UserRepository
    @Autowired lateinit var invites: InviteCodeRepository
    @Autowired lateinit var tx: TransactionTemplate

    private fun insert(email: String, displayName: String? = null, inviteCodeId: UUID? = null): Int =
        tx.execute {
            users.insertIfEmailFree(
                id = UUID.randomUUID(),
                email = email,
                passwordHash = "unused",
                displayName = displayName,
                defaultCurrency = "USD",
                measurementUnit = "ml",
                createdAt = Instant.now(),
                updatedAt = Instant.now(),
                inviteCodeId = inviteCodeId,
            )
        }!!

    @Test
    fun `a second insert of one email adds nothing and raises nothing`() {
        val email = "h2-${UUID.randomUUID()}@example.com"
        assertEquals(1, insert(email))
        assertEquals(0, insert(email, displayName = "Second"))
        assertEquals(null, users.findByEmail(email)!!.displayName)
    }

    @Test
    fun `the optional columns are stored`() {
        val email = "h2-${UUID.randomUUID()}@example.com"
        val invite = invites.save(
            InviteCode(codeHash = InviteCodes.hash(email), expiresAt = Instant.now().plus(1, ChronoUnit.DAYS))
        )
        assertEquals(1, insert(email, displayName = "Named", inviteCodeId = invite.id))
        val saved = users.findByEmail(email)!!
        assertEquals("Named", saved.displayName)
        assertEquals(invite.id, saved.inviteCodeId)
    }
}
