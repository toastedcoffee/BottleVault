// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import com.bottlevault.auth.dto.AuthResponse
import com.bottlevault.support.AbstractPostgresIntegrationTest
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.extension.ExtendWith
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.test.system.CapturedOutput
import org.springframework.boot.test.system.OutputCaptureExtension
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc
import org.springframework.http.MediaType
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.ResultActions
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.status
import org.springframework.transaction.support.TransactionTemplate
import tools.jackson.databind.ObjectMapper
import java.sql.Timestamp
import java.time.Instant
import java.time.temporal.ChronoUnit

private const val CURRENT = "2027-01-15"
private const val OLD = "2026-06-01"

@SpringBootTest(properties = [
    "app.terms.url=https://example.com/terms",
    "app.terms.version=$CURRENT",
    "app.registration.mode=invite",
    "app.rate-limit.auth.account-failures=3",
])
@AutoConfigureMockMvc
@ExtendWith(OutputCaptureExtension::class)
class TermsIntegrationTest : AbstractPostgresIntegrationTest() {

    @Autowired lateinit var mockMvc: MockMvc
    @Autowired lateinit var objectMapper: ObjectMapper
    @Autowired lateinit var users: UserRepository
    @Autowired lateinit var invites: InviteCodeRepository
    @Autowired lateinit var jdbc: JdbcTemplate
    @Autowired lateinit var tx: TransactionTemplate

    private val password = "password123"

    private fun uniqueEmail(tag: String) = "terms-$tag-${System.nanoTime()}@example.com"

    private fun invite(): String {
        val code = (1..InviteCodes.LENGTH).map { InviteCodes.ALPHABET.random() }.joinToString("")
        invites.save(InviteCode(codeHash = InviteCodes.hash(code), expiresAt = Instant.now().plus(1, ChronoUnit.DAYS)))
        return code
    }

    private fun postJson(path: String, vararg fields: Pair<String, String?>): ResultActions = mockMvc.perform(
        post(path).contentType(MediaType.APPLICATION_JSON)
            .content(objectMapper.writeValueAsString(fields.toMap().filterValues { it != null }))
    )

    private fun register(email: String, accepts: String?, code: String = invite()) = postJson(
        "/api/auth/register",
        "email" to email, "password" to password, "inviteCode" to code, "acceptedTermsVersion" to accepts,
    )

    private fun login(email: String, accepts: String? = null, password: String = this.password) = postJson(
        "/api/auth/login", "email" to email, "password" to password, "acceptedTermsVersion" to accepts,
    )

    private fun refresh(token: String) = postJson("/api/auth/refresh", "refreshToken" to token)

    private fun ResultActions.tokens(): AuthResponse =
        objectMapper.readValue(andReturn().response.contentAsString, AuthResponse::class.java)

    private fun ResultActions.refusedForTerms(): ResultActions = this
        .andExpect(status().isForbidden)
        .andExpect(jsonPath("$.code").value("terms_required"))
        .andExpect(jsonPath("$.accessToken").doesNotExist())
        .andExpect(jsonPath("$.refreshToken").doesNotExist())

    /** What the database holds, read past the persistence layer. */
    private fun stored(email: String): Pair<String?, Instant?> = jdbc.queryForObject(
        "SELECT terms_version, terms_accepted_at FROM users WHERE email = ?",
        { rs, _ -> rs.getString(1) to rs.getTimestamp(2)?.toInstant() },
        email,
    )

    /** An account that accepted [version] some time ago, or never when null. */
    private fun account(tag: String, version: String?): String {
        val email = uniqueEmail(tag)
        register(email, CURRENT).andExpect(status().isCreated)
        val acceptedAt = version?.let { Timestamp.from(Instant.parse("2026-06-02T10:00:00Z")) }
        jdbc.update("UPDATE users SET terms_version = ?, terms_accepted_at = ? WHERE email = ?", version, acceptedAt, email)
        return email
    }

    private fun sessions(email: String): Int = jdbc.queryForObject(
        "SELECT count(*) FROM refresh_tokens t JOIN users u ON u.id = t.user_id WHERE u.email = ?", Int::class.java, email,
    )!!

    @Test
    fun `registering with the current version stores it with the time`() {
        val email = uniqueEmail("accepts")
        val before = Instant.now().minusSeconds(5)
        register(email, CURRENT).andExpect(status().isCreated)
        val (version, acceptedAt) = stored(email)
        assertEquals(CURRENT, version)
        assertTrue(acceptedAt!!.isAfter(before) && acceptedAt.isBefore(Instant.now().plusSeconds(5)), "$acceptedAt")
    }

    @Test
    fun `registering without acceptance, or for another version, creates nothing and keeps the invite`() {
        val email = uniqueEmail("refused")
        val code = invite()
        register(email, null, code).refusedForTerms()
        register(email, OLD, code).refusedForTerms()
        register(email, "", code).refusedForTerms()
        assertNull(users.findByEmail(email))
        register(email, CURRENT, code).andExpect(status().isCreated)
    }

    @Test
    fun `a refusal at registration never says whether the address has an account`() {
        val taken = account("taken", CURRENT)
        val forTaken = register(taken, null).refusedForTerms().andReturn().response.contentAsString
        val forFree = register(uniqueEmail("free"), null).refusedForTerms().andReturn().response.contentAsString
        fun withoutTime(json: String) = json.replace(Regex("\"timestamp\":\"[^\"]*\""), "")
        assertEquals(withoutTime(forFree), withoutTime(forTaken))
    }

    @Test
    fun `an account with no acceptance on record is asked, then let in once it accepts`() {
        val email = account("no-record", null)
        val before = sessions(email)
        login(email).refusedForTerms()
        assertEquals(before, sessions(email))
        assertNull(stored(email).first)

        val auth = login(email, CURRENT).andExpect(status().isOk).tokens()
        mockMvc.perform(get("/api/bottles").header("Authorization", "Bearer ${auth.accessToken}")).andExpect(status().isOk)
        assertEquals(CURRENT, stored(email).first)
        assertNotNull(stored(email).second)
        login(email).andExpect(status().isOk)
    }

    @Test
    fun `an older version counts as not accepted, and accepting an older version changes nothing`() {
        val email = account("old", OLD)
        val before = stored(email)
        login(email).refusedForTerms()
        login(email, OLD).refusedForTerms()
        assertEquals(before, stored(email))
        login(email, CURRENT).andExpect(status().isOk)
        assertEquals(CURRENT, stored(email).first)
        assertTrue(stored(email).second!!.isAfter(before.second))
    }

    @Test
    fun `signing in again keeps the time of the first acceptance`() {
        val email = account("again", CURRENT)
        val before = stored(email)
        login(email, CURRENT).andExpect(status().isOk)
        assertEquals(before, stored(email))
    }

    @Test
    fun `a wrong password gets the usual answer and records nothing`() {
        val email = account("wrong-password", null)
        for (accepts in listOf(null, CURRENT)) {
            login(email, accepts, password = "wrong-password")
                .andExpect(status().isBadRequest)
                .andExpect(jsonPath("$.message").value("Invalid email or password"))
                .andExpect(jsonPath("$.code").doesNotExist())
        }
        assertNull(stored(email).first)
    }

    @Test
    fun `a suspension wins over the terms`() {
        val email = account("suspended", null)
        jdbc.update("UPDATE users SET disabled_at = now() WHERE email = ?", email)
        for (accepts in listOf(null, CURRENT)) {
            login(email, accepts)
                .andExpect(status().isForbidden)
                .andExpect(jsonPath("$.message").value("This account is suspended"))
                .andExpect(jsonPath("$.code").doesNotExist())
        }
        assertNull(stored(email).first)
    }

    @Test
    fun `an account suspended at the same moment stays suspended and accepts nothing`() {
        val email = account("suspended-meanwhile", null)
        val id = users.findByEmail(email)!!.id!!
        jdbc.update("UPDATE users SET disabled_at = now() WHERE email = ?", email)
        assertEquals(0, tx.execute { users.acceptTerms(id, CURRENT, Instant.now()) })
        assertNull(stored(email).first)
        assertNotNull(users.findByEmail(email)!!.disabledAt)
    }

    @Test
    fun `a session from before the current terms cannot be renewed until they are accepted`() {
        for (version in listOf(null, OLD)) {
            val email = uniqueEmail("refresh")
            val token = register(email, CURRENT).andExpect(status().isCreated).tokens().refreshToken
            val acceptedAt = version?.let { Timestamp.from(Instant.now()) }
            jdbc.update("UPDATE users SET terms_version = ?, terms_accepted_at = ? WHERE email = ?", version, acceptedAt, email)

            refresh(token)
                .andExpect(status().isBadRequest)
                .andExpect(jsonPath("$.message").value("Invalid or expired refresh token"))
                .andExpect(jsonPath("$.accessToken").doesNotExist())

            val renewed = login(email, CURRENT).andExpect(status().isOk).tokens().refreshToken
            refresh(renewed).andExpect(status().isOk)
        }
    }

    @Test
    fun `refusals do not count as wrong passwords`() {
        val email = account("not-throttled", null)
        repeat(5) { login(email).refusedForTerms() } // the limit here is 3 failures
        login(email, CURRENT).andExpect(status().isOk)
    }

    @Test
    fun `refusals reach the security log with their reason`(output: CapturedOutput) {
        val email = account("logged", null)
        val token = register(uniqueEmail("logged-refresh"), CURRENT).tokens()
        jdbc.update("UPDATE users SET terms_version = NULL, terms_accepted_at = NULL WHERE id = ?::uuid", token.user.id)
        register(uniqueEmail("logged-register"), null).refusedForTerms()
        login(email).refusedForTerms()
        refresh(token.refreshToken).andExpect(status().isBadRequest)

        val refused = output.all.lines().filter { "\"reason\":\"terms_required\"" in it }
        for (type in listOf("auth.register.failure", "auth.login.failure", "auth.refresh.failure")) {
            assertTrue(refused.any { "\"type\":\"$type\"" in it }, "$type missing from: $refused")
        }
        assertFalse(refused.any { email in it })
    }

    @Test
    fun `the public config names the current terms`() {
        mockMvc.perform(get("/api/auth/config"))
            .andExpect(status().isOk)
            .andExpect(jsonPath("$.termsUrl").value("https://example.com/terms"))
            .andExpect(jsonPath("$.termsVersion").value(CURRENT))
    }
}
