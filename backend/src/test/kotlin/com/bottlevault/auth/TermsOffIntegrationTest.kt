// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import com.bottlevault.BottleVaultApplication
import com.bottlevault.auth.dto.AuthResponse
import com.bottlevault.support.AbstractPostgresIntegrationTest
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.builder.SpringApplicationBuilder
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc
import org.springframework.http.MediaType
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.status
import tools.jackson.databind.ObjectMapper

/** An instance that sets neither TERMS_URL nor TERMS_VERSION works as it did before they existed. */
@SpringBootTest
@AutoConfigureMockMvc
class TermsOffIntegrationTest : AbstractPostgresIntegrationTest() {

    @Autowired lateinit var mockMvc: MockMvc
    @Autowired lateinit var objectMapper: ObjectMapper
    @Autowired lateinit var jdbc: JdbcTemplate

    private fun postJson(path: String, body: String) =
        mockMvc.perform(post(path).contentType(MediaType.APPLICATION_JSON).content(body))

    @Test
    fun `nobody is asked, and an acceptance sent anyway is not stored`() {
        val email = "terms-off-${System.nanoTime()}@example.com"
        val auth = postJson(
            "/api/auth/register",
            """{"email":"$email","password":"password123","acceptedTermsVersion":"2027-01-15"}""",
        ).andExpect(status().isCreated).andReturn().response.contentAsString
            .let { objectMapper.readValue(it, AuthResponse::class.java) }
        postJson("/api/auth/login", """{"email":"$email","password":"password123","acceptedTermsVersion":"2027-01-15"}""")
            .andExpect(status().isOk)
        postJson("/api/auth/refresh", """{"refreshToken":"${auth.refreshToken}"}""").andExpect(status().isOk)
        assertEquals(
            0,
            jdbc.queryForObject(
                "SELECT count(*) FROM users WHERE email = ? AND (terms_version IS NOT NULL OR terms_accepted_at IS NOT NULL)",
                Int::class.java, email,
            ),
        )
    }

    @Test
    fun `the public config mentions no terms, and errors carry no code`() {
        mockMvc.perform(get("/api/auth/config"))
            .andExpect(jsonPath("$.termsUrl").doesNotExist())
            .andExpect(jsonPath("$.termsVersion").doesNotExist())
        val error = postJson("/api/auth/login", """{"email":"nobody@example.com","password":"password123"}""")
            .andExpect(status().isBadRequest).andReturn().response.contentAsString
        assertTrue("\"code\"" !in error, error)
    }

    @Test
    fun `one setting alone stops startup with a message that names the other`() {
        val failure = assertThrows(Exception::class.java) {
            SpringApplicationBuilder(BottleVaultApplication::class.java)
                .profiles("dev")
                .run(
                    "--server.port=0",
                    "--spring.datasource.url=jdbc:h2:mem:terms_startup;MODE=PostgreSQL",
                    "--app.uploads.dir=${System.getProperty("java.io.tmpdir")}/bottlevault-test-uploads",
                    "--app.terms.url=https://example.com/terms",
                )
                .close()
        }
        val messages = generateSequence<Throwable>(failure) { it.cause }.mapNotNull { it.message }.toList()
        assertTrue(messages.any { "TERMS_VERSION is empty" in it }, messages.toString())
    }
}
