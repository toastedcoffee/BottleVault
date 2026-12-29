// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.bottle

import com.bottlevault.common.exception.RateLimitedException
import org.slf4j.LoggerFactory
import org.springframework.beans.factory.annotation.Value
import org.springframework.boot.context.event.ApplicationReadyEvent
import org.springframework.context.event.EventListener
import org.springframework.stereotype.Component
import org.springframework.transaction.support.TransactionTemplate
import java.io.IOException
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.Paths
import java.nio.file.attribute.BasicFileAttributes
import java.util.UUID

/**
 * Photos uploaded before re-encoding existed still carry their EXIF (GPS
 * included). Once, at startup, re-encode them: every bottle with a photo but no
 * recorded `image_bytes`.
 *
 * Idempotent, and it never loses a photo: the new JPEG is written and the row
 * updated before the original is deleted. A photo that is read but cannot be
 * decoded or processed keeps its original file and gets its current size
 * recorded, so it counts toward the owner's quota and is never retried. A photo
 * skipped only because the processor was busy is left as it was and tried again
 * on the next start.
 *
 * So is a photo whose file is missing or cannot be read, which usually means the
 * uploads folder is mounted wrongly or has the wrong ownership or permissions,
 * and one whose new copy cannot be written: `image_bytes` stays null, so it
 * takes no quota until a later start succeeds. A path that leads outside the
 * uploads folder is never read; it is recorded as 0 bytes and not retried.
 *
 * Warnings carry the exception type, never its text: a file system exception's
 * message is the full path, which holds the owner's user id.
 */
@Component
class LegacyImageReprocessor(
    private val bottles: BottleRepository,
    private val imageProcessor: ImageProcessor,
    private val transactions: TransactionTemplate,
    @Value("\${app.uploads.dir}") uploadsDirRaw: String,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val uploadsDir = Paths.get(uploadsDirRaw).toAbsolutePath().normalize()

    /**
     * In the background: listeners for ApplicationReadyEvent run before Spring
     * reports readiness, so doing this inline would hold the API "not ready"
     * (and fail its healthcheck) for as long as the backlog takes.
     */
    @EventListener(ApplicationReadyEvent::class)
    fun startInBackground() {
        Thread({
            runCatching { reprocessLegacyImages() }
                .onFailure { log.warn("Reprocessing photos uploaded before photo processing stopped: {}", it.javaClass.simpleName) }
        }, "legacy-photo-reprocessor").apply { isDaemon = true }.start()
    }

    fun reprocessLegacyImages() {
        val ids = bottles.findByImagePathIsNotNullAndImageBytesIsNull().mapNotNull { it.id }
        if (ids.isEmpty()) return
        var done = 0
        var missing = 0
        var unreadable = 0
        for (id in ids) {
            val outcome = runCatching { reprocess(id) }
                .onFailure { log.warn("Could not reprocess the photo of bottle {}: {}", id, it.javaClass.simpleName) }
                .getOrDefault(Outcome.NOT_REENCODED)
            when (outcome) {
                Outcome.REENCODED -> done++
                Outcome.FILE_MISSING -> missing++
                Outcome.FILE_UNREADABLE -> unreadable++
                Outcome.NOT_REENCODED -> {}
            }
        }
        log.info("Re-encoded {} of {} photos uploaded before photo processing", done, ids.size)
        if (missing > 0) {
            log.warn(
                "{} photos uploaded before photo processing have no file and will be tried again on the " +
                    "next start. Check that the uploads folder is mounted correctly.",
                missing,
            )
        }
        if (unreadable > 0) {
            log.warn(
                "{} photos uploaded before photo processing could not be read and will be tried again on the " +
                    "next start. Check the ownership and permissions of the uploads folder.",
                unreadable,
            )
        }
    }

    private fun reprocess(id: UUID): Outcome {
        // The row is read, and later updated, in short transactions; the decode
        // in between holds no database connection.
        val relative = transactions.execute {
            bottles.findById(id).orElse(null)?.takeIf { it.imageBytes == null }?.imagePath
        } ?: return Outcome.NOT_REENCODED
        val original = uploadsDir.resolve(relative).normalize()
        if (!original.startsWith(uploadsDir)) {
            log.warn("Photo of bottle {} points outside the uploads folder and is not read", id)
            record(id, relative, newPath = null, bytes = 0)
            return Outcome.NOT_REENCODED
        }

        // Not Files.isRegularFile: it also answers false when permission is denied.
        val source = try {
            if (!Files.readAttributes(original, BasicFileAttributes::class.java).isRegularFile) return Outcome.FILE_MISSING
            Files.readAllBytes(original)
        } catch (e: NoSuchFileException) {
            return Outcome.FILE_MISSING
        } catch (e: IOException) {
            log.warn("Photo of bottle {} could not be read and will be tried again: {}", id, e.javaClass.simpleName)
            return Outcome.FILE_UNREADABLE
        }

        val processed = try {
            imageProcessor.process(source)
        } catch (busy: RateLimitedException) {
            throw busy // not the photo's fault: leave it for the next start
        } catch (e: Exception) {
            log.warn("Photo of bottle {} could not be re-encoded and is kept as it is: {}", id, e.javaClass.simpleName)
            record(id, relative, newPath = null, bytes = source.size.toLong())
            return Outcome.NOT_REENCODED
        }

        val target = original.resolveSibling("${UUID.randomUUID()}.jpg")
        Files.write(target, processed.jpeg)
        val newRelative = uploadsDir.relativize(target).toString().replace('\\', '/')
        if (!record(id, relative, newRelative, processed.jpeg.size.toLong())) {
            Files.deleteIfExists(target) // the row changed meanwhile (a new upload or a deletion)
            return Outcome.NOT_REENCODED
        }
        Files.deleteIfExists(original)
        return Outcome.REENCODED
    }

    /** Records the outcome, but only if the row still points at [expectedPath] unprocessed. */
    private fun record(id: UUID, expectedPath: String, newPath: String?, bytes: Long): Boolean =
        transactions.execute {
            val bottle = bottles.findById(id).orElse(null)
            if (bottle == null || bottle.imagePath != expectedPath || bottle.imageBytes != null) {
                false
            } else {
                if (newPath != null) bottle.imagePath = newPath
                bottle.imageBytes = bytes
                bottles.save(bottle)
                true
            }
        } ?: false

    private enum class Outcome { REENCODED, NOT_REENCODED, FILE_MISSING, FILE_UNREADABLE }
}
