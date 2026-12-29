// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.params.ParameterizedTest
import org.junit.jupiter.params.provider.ValueSource

class TermsTest {
    private val url = "https://example.com/terms"

    @Test
    fun `both settings empty means no terms check`() {
        assertNull(Terms.resolve("", ""))
        assertNull(Terms.resolve("  ", " "))
    }

    @Test
    fun `both settings valid are used, without surrounding spaces`() {
        assertEquals(Terms(url, "2027-01-15"), Terms.resolve(" $url ", " 2027-01-15 "))
        assertEquals(Terms("http://localhost:8080/t", "v1.2_b"), Terms.resolve("http://localhost:8080/t", "v1.2_b"))
        assertEquals("x".repeat(32), Terms.resolve(url, "x".repeat(32))!!.version)
    }

    @Test
    fun `one setting alone stops the app and names the missing one`() {
        val noVersion = assertThrows(IllegalStateException::class.java) { Terms.resolve(url, "") }
        assertTrue(noVersion.message!!.contains("TERMS_VERSION is empty"), noVersion.message)
        val noUrl = assertThrows(IllegalStateException::class.java) { Terms.resolve(" ", "2027-01-15") }
        assertTrue(noUrl.message!!.contains("TERMS_URL is empty"), noUrl.message)
    }

    @ParameterizedTest
    @ValueSource(strings = [
        "javascript:alert(1)", "ftp://example.com/terms", "/terms", "example.com/terms", "https:///terms",
        "https://exa mple.com/terms", "mailto:user@example.com",
    ])
    fun `a link that is not a web address stops the app`(bad: String) {
        assertThrows(IllegalStateException::class.java) { Terms.resolve(bad, "2027-01-15") }
    }

    @ParameterizedTest
    @ValueSource(strings = ["123456789012345678901234567890123", "15 January", "2027/01/15", "v1\nv2", "vé"])
    fun `a version outside the allowed characters or length stops the app`(bad: String) {
        assertThrows(IllegalStateException::class.java) { Terms.resolve(url, bad) }
    }
}
