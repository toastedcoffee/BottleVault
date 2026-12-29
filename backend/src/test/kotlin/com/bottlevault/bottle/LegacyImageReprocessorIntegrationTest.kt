// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.bottle

import ch.qos.logback.classic.Level
import ch.qos.logback.classic.Logger
import ch.qos.logback.classic.spi.ILoggingEvent
import ch.qos.logback.core.read.ListAppender
import com.bottlevault.auth.User
import com.bottlevault.auth.UserRepository
import com.bottlevault.product.ProductRepository
import com.bottlevault.support.AbstractPostgresIntegrationTest
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.slf4j.LoggerFactory
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.beans.factory.annotation.Value
import org.springframework.boot.test.context.SpringBootTest
import java.awt.image.BufferedImage
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.Paths
import java.util.UUID
import javax.imageio.ImageIO

@SpringBootTest
class LegacyImageReprocessorIntegrationTest : AbstractPostgresIntegrationTest() {

    @Autowired lateinit var reprocessor: LegacyImageReprocessor
    @Autowired lateinit var bottles: BottleRepository
    @Autowired lateinit var users: UserRepository
    @Autowired lateinit var products: ProductRepository
    @Value("\${app.uploads.dir}") lateinit var uploadsDir: String

    private val created = mutableListOf<UUID>()

    /** A photo left unhandled here would be counted again by the next test. */
    @AfterEach
    fun removeBottles() {
        created.forEach { bottles.deleteById(it) }
        created.clear()
    }

    @Test
    fun `an old photo is re-encoded once, an unreadable one is left alone but not retried`() {
        val user = users.save(User(email = "legacy-${System.nanoTime()}@example.com", passwordHash = "x"))
        val product = products.findAll().first()
        val dir = Paths.get(uploadsDir, "bottles", user.id.toString()).also { Files.createDirectories(it) }

        val good = dir.resolve("old.png").also { ImageIO.write(BufferedImage(3000, 1000, BufferedImage.TYPE_INT_RGB), "png", it.toFile()) }
        val bad = dir.resolve("broken.png").also { Files.write(it, byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 1, 2, 3)) }
        val b1 = bottles.save(Bottle(product = product, user = user, imagePath = "bottles/${user.id}/old.png"))
        val b2 = bottles.save(Bottle(product = product, user = user, imagePath = "bottles/${user.id}/broken.png"))

        reprocessor.reprocessLegacyImages()

        val r1 = bottles.findById(b1.id!!).get()
        assertTrue(r1.imagePath!!.endsWith(".jpg"))
        assertNotNull(r1.imageBytes)
        assertFalse(Files.exists(good), "the original is replaced")

        val r2 = bottles.findById(b2.id!!).get()
        assertEquals("bottles/${user.id}/broken.png", r2.imagePath)
        assertEquals(Files.size(bad), r2.imageBytes, "counted, and never retried")
        created += listOf(b1.id!!, b2.id!!)
    }

    @Test
    fun `missing files leave the photos unhandled, and one warning gives their count`() {
        val user = newUser()
        val first = bottleWithPhoto(user, "bottles/${user.id}/gone-1.png")
        val second = bottleWithPhoto(user, "bottles/${user.id}/gone-2.png")

        val warnings = warningsWhile { reprocessor.reprocessLegacyImages() }

        for (bottle in listOf(first, second)) {
            val row = bottles.findById(bottle.id!!).get()
            assertNull(row.imageBytes, "still to be re-encoded")
            assertEquals(bottle.imagePath, row.imagePath)
        }
        val warning = warnings.single()
        assertTrue(warning.startsWith("2 photos"), warning)
        assertTrue(warning.contains("uploads folder"), warning)
        assertFalse(warning.contains("gone-"), "no file names: $warning")
        assertFalse(warning.contains(user.id.toString()), "no user data: $warning")
    }

    @Test
    fun `a photo whose file turns up later is re-encoded on a later run`() {
        val user = newUser()
        val bottle = bottleWithPhoto(user, "bottles/${user.id}/late.png")
        reprocessor.reprocessLegacyImages()

        val file = Paths.get(uploadsDir, "bottles", user.id.toString(), "late.png")
        writePng(file)
        val warnings = warningsWhile { reprocessor.reprocessLegacyImages() }

        val row = bottles.findById(bottle.id!!).get()
        assertTrue(row.imagePath!!.endsWith(".jpg"), row.imagePath)
        assertNotNull(row.imageBytes)
        assertFalse(Files.exists(file), "the original is replaced")
        assertEquals(emptyList<String>(), warnings)
    }

    @Test
    fun `a path outside the uploads folder is recorded, never read, and warned about by bottle id`() {
        val user = newUser()
        val name = "outside-${System.nanoTime()}.png"
        val outside = Paths.get(uploadsDir).toAbsolutePath().resolveSibling(name)
        writePng(outside)
        val before = Files.readAllBytes(outside)
        try {
            val bottle = bottleWithPhoto(user, "../$name")

            val warnings = warningsWhile { reprocessor.reprocessLegacyImages() }

            val row = bottles.findById(bottle.id!!).get()
            assertEquals(0L, row.imageBytes)
            assertEquals("../$name", row.imagePath)
            assertArrayEquals(before, Files.readAllBytes(outside))
            val warning = warnings.single()
            assertTrue(warning.contains(bottle.id.toString()), warning)
            assertFalse(warning.contains(name), "no file names: $warning")
            assertFalse(warning.contains(user.id.toString()), "no user data: $warning")
        } finally {
            Files.deleteIfExists(outside)
        }
    }

    private fun newUser() = users.save(User(email = "legacy-${System.nanoTime()}@example.com", passwordHash = "x"))

    private fun bottleWithPhoto(user: User, imagePath: String) =
        bottles.save(Bottle(product = products.findAll().first(), user = user, imagePath = imagePath))
            .also { created += it.id!! }

    private fun writePng(file: Path) {
        Files.createDirectories(file.parent)
        ImageIO.write(BufferedImage(40, 20, BufferedImage.TYPE_INT_RGB), "png", file.toFile())
    }

    private fun warningsWhile(action: () -> Unit): List<String> {
        val captured = ListAppender<ILoggingEvent>().also { it.start() }
        val logger = LoggerFactory.getLogger(LegacyImageReprocessor::class.java) as Logger
        logger.addAppender(captured)
        try {
            action()
        } finally {
            logger.detachAppender(captured)
        }
        return captured.list.filter { it.level == Level.WARN }.map { it.formattedMessage }
    }
}
