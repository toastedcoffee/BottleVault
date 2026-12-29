// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import com.bottlevault.support.AbstractPostgresIntegrationTest
import org.junit.jupiter.api.Assertions.assertAll
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.extension.ExtendWith
import org.mockito.Mockito.doAnswer
import org.slf4j.LoggerFactory
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.test.system.CapturedOutput
import org.springframework.boot.test.system.OutputCaptureExtension
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc
import org.springframework.http.MediaType
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.security.crypto.password.PasswordEncoder
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID
import java.util.concurrent.Callable
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Two sign-ups with one email at the same moment. The loser must get the usual
 * 409 without a constraint error: PostgreSQL and Hibernate both write such an
 * error with its `Key (email)=(…)` detail, which puts the address in the logs.
 */
@SpringBootTest(properties = ["app.registration.mode=invite"])
@AutoConfigureMockMvc
@ExtendWith(OutputCaptureExtension::class)
class ConcurrentRegistrationIntegrationTest : AbstractPostgresIntegrationTest() {

    @Autowired lateinit var mockMvc: MockMvc
    @Autowired lateinit var invites: InviteCodeRepository
    @Autowired lateinit var users: UserRepository
    @Autowired lateinit var jdbc: JdbcTemplate
    @MockitoSpyBean lateinit var passwordEncoder: PasswordEncoder

    private fun singleUseCode(): String {
        val body = (1..InviteCodes.LENGTH).map { InviteCodes.ALPHABET.random() }.joinToString("")
        invites.save(InviteCode(codeHash = InviteCodes.hash(body), expiresAt = Instant.now().plus(1, ChronoUnit.DAYS)))
        return body
    }

    private fun register(email: String, code: String, password: String = PASSWORD) = mockMvc.perform(
        post("/api/auth/register")
            .contentType(MediaType.APPLICATION_JSON)
            .content("""{"email":"$email","password":"$password","inviteCode":"$code"}""")
    ).andReturn().response

    /** PostgreSQL's own log, once a line written after everything under test has reached it. */
    private fun databaseLog(): String {
        val marker = "bv-log-marker-${UUID.randomUUID()}"
        jdbc.execute("DO $$ BEGIN RAISE LOG '$marker'; END $$")
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (true) {
            val logs = postgres.logs
            if (marker in logs) return logs
            check(System.nanoTime() < deadline) { "the database log never showed the marker" }
            Thread.sleep(100)
        }
    }

    @Test
    fun `the loser of a race for one email gets a 409 and neither log names the address`(output: CapturedOutput) {
        val email = "race-${UUID.randomUUID()}@example.com"
        // Hashing the password comes after the "does this email exist" check and
        // before the insert, so holding both requests here makes both pass it.
        val bothChecked = CyclicBarrier(2)
        doAnswer { call ->
            bothChecked.await(10, TimeUnit.SECONDS)
            call.callRealMethod()
        }.`when`(passwordEncoder).encode(PASSWORD)

        val codes = listOf(singleUseCode(), singleUseCode())
        val pool = Executors.newFixedThreadPool(2)
        val responses = try {
            pool.invokeAll(codes.map { code -> Callable { register(email, code) } }, 30, TimeUnit.SECONDS)
                .map { it.get() }
        } finally {
            pool.shutdown()
        }

        assertEquals(listOf(201, 409), responses.map { it.status }.sorted())
        val loser = responses.indexOfFirst { it.status == 409 }
        assertEquals(true, "An account with this email already exists" in responses[loser].contentAsString)
        assertEquals(1, jdbc.queryForObject("SELECT COUNT(*) FROM users WHERE email = ?", Int::class.java, email))

        val apiMarker = "bv-log-marker-${UUID.randomUUID()}"
        LoggerFactory.getLogger(javaClass).warn(apiMarker)
        val apiLog = output.all
        val dbLog = databaseLog()
        assertAll(
            { assertEquals(true, apiMarker in apiLog, "the API's log is not being captured") },
            { assertFalse(apiLog.contains(email, ignoreCase = true), "the address is in the API's log") },
            { assertFalse(dbLog.contains(email, ignoreCase = true), "the address is in the database's log") },
        )

        // The loser's invite was rolled back with the rest of its registration.
        val again = register("after-race-${UUID.randomUUID()}@example.com", codes[loser], password = "password123")
        assertEquals(201, again.status)
    }

    private companion object {
        /** The barrier holds requests with this password only, so the retry is not one of them. */
        const val PASSWORD = "password123-race"
    }
}
