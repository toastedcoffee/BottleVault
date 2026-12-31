// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import com.sun.management.ThreadMXBean
import io.jsonwebtoken.JwtBuilder
import io.jsonwebtoken.JwtParserBuilder
import io.jsonwebtoken.Jwts
import io.jsonwebtoken.UnsupportedJwtException
import io.jsonwebtoken.security.SignatureException
import io.jsonwebtoken.security.WeakKeyException
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.lang.management.ManagementFactory
import javax.crypto.spec.SecretKeySpec

/** What each compressed token below unpacks to. */
private const val UNPACKED_BYTES = 32 * 1024 * 1024

/** Plain unit tests: no Spring context and no Docker. */
class JwtTokenProviderTest {

    @Test
    fun `a secret shorter than 256 bits fails at construction, not at the first login`() {
        // 31 bytes: one short of HS256's floor.
        assertThrows<WeakKeyException> { JwtTokenProvider("x".repeat(31), 60_000) }
    }

    @Test
    fun `a 256-bit secret issues tokens that validate`() {
        val provider = JwtTokenProvider("x".repeat(32), 60_000)
        val token = provider.generateAccessToken("0b7c5a44-6f7e-4c3e-9d1a-2f0e8a1b3c4d")
        assertTrue(provider.validateToken(token))
        assertEquals("0b7c5a44-6f7e-4c3e-9d1a-2f0e8a1b3c4d", provider.getUserIdFromToken(token))
        assertEquals("access", provider.getTokenType(token))
    }

    // GHSA-j78m-9g88-c867: jjwt unpacks a compressed encrypted token without a
    // limit on the size. This app only reads signed tokens and gives the parser no
    // decryption key, so it has to refuse one before there is anything to unpack.

    @Test
    fun `a compressed encrypted token is refused before anything is unpacked`() {
        val secret = "x".repeat(32)
        val provider = JwtTokenProvider(secret, 60_000)
        val rsa = Jwts.SIG.RS256.keyPair().build()
        val ec = Jwts.SIG.ES256.keyPair().build()
        // The worst case: the app's own secret, used directly to encrypt.
        val own = SecretKeySpec(secret.toByteArray(), "AES")
        val encryptions = listOf(
            Encryption(
                "RSA-OAEP",
                { encryptWith(rsa.public, Jwts.KEY.RSA_OAEP, Jwts.ENC.A256GCM) },
                { decryptWith(rsa.private) },
            ),
            Encryption(
                "RSA1_5",
                { encryptWith(rsa.public, Jwts.KEY.RSA1_5, Jwts.ENC.A256GCM) },
                { decryptWith(rsa.private) },
            ),
            Encryption(
                "ECDH-ES",
                { encryptWith(ec.public, Jwts.KEY.ECDH_ES, Jwts.ENC.A256GCM) },
                { decryptWith(ec.private) },
            ),
            Encryption("dir", { encryptWith(own, Jwts.ENC.A256GCM) }, { decryptWith(own) }),
        )

        for (encryption in encryptions) {
            for (zip in listOf(Jwts.ZIP.DEF, Jwts.ZIP.GZIP)) {
                val case = "${encryption.name}, ${zip.id}"
                val builder = Jwts.builder().content(ByteArray(UNPACKED_BYTES)).compressWith(zip)
                val token = encryption.encrypt(builder).compact()

                assertUnpacks(case) {
                    encryption.decryption(Jwts.parser()).build().parseEncryptedContent(token).payload
                }
                assertRefusedWithoutUnpacking<UnsupportedJwtException>(case, provider, token)
            }
        }
    }

    @Test
    fun `a compressed signed token with a wrong signature is refused before it is unpacked`() {
        val provider = JwtTokenProvider("x".repeat(32), 60_000)
        val otherKey = Jwts.SIG.HS256.key().build()

        for (zip in listOf(Jwts.ZIP.DEF, Jwts.ZIP.GZIP)) {
            val token = Jwts.builder().content(ByteArray(UNPACKED_BYTES))
                .compressWith(zip).signWith(otherKey).compact()

            assertUnpacks(zip.id) {
                Jwts.parser().verifyWith(otherKey).build().parseSignedContent(token).payload
            }
            assertRefusedWithoutUnpacking<SignatureException>(zip.id, provider, token)
        }
    }

    private class Encryption(
        val name: String,
        val encrypt: JwtBuilder.() -> JwtBuilder,
        val decryption: JwtParserBuilder.() -> JwtParserBuilder,
    )

    /** Bytes this thread allocates while [block] runs. What is unpacked has to be allocated. */
    private fun allocatedBy(block: () -> Unit): Long {
        val threads = ManagementFactory.getThreadMXBean() as ThreadMXBean
        val before = threads.currentThreadAllocatedBytes
        block()
        return threads.currentThreadAllocatedBytes - before
    }

    /**
     * The control: with the right key the same token does unpack, and [allocatedBy]
     * sees it. Without this a broken token would be "refused" too.
     */
    private fun assertUnpacks(case: String, parse: () -> ByteArray) {
        val allocated = allocatedBy { assertEquals(UNPACKED_BYTES, parse().size, case) }
        assertTrue(allocated >= UNPACKED_BYTES, "$case: unpacking allocated only $allocated bytes")
    }

    // Not validateToken alone: it answers false to any exception, so that can't
    // tell where the parser stopped.
    private inline fun <reified T : Throwable> assertRefusedWithoutUnpacking(
        case: String,
        provider: JwtTokenProvider,
        token: String,
    ) {
        val allocated = allocatedBy {
            assertThrows<T>(case) { provider.getUserIdFromToken(token) }
            assertFalse(provider.validateToken(token), case)
        }
        assertTrue(allocated < UNPACKED_BYTES / 4, "$case: refusing allocated $allocated bytes")
    }
}
