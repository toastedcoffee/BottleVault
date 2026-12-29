// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.cli

import com.bottlevault.common.text.NameNormalizer
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import kotlin.system.exitProcess

/**
 * Reads names on standard input, one per line, and prints for each its display form and
 * its normalized form, separated by a tab. `scripts/catalog-review.sh` uses it, so that
 * [NameNormalizer] stays the only place a normalized name is computed.
 *
 * Not a [CliCommand]: those start Spring and connect to the database, and this must do
 * neither. The script runs it from the API image with no network at all:
 *
 * ```
 * java -cp app.jar -Dloader.main=com.bottlevault.cli.NormalizeNamesKt \
 *      org.springframework.boot.loader.launch.PropertiesLauncher
 * ```
 */
fun main() {
    exitProcess(normalizeNames(System.`in`, System.out, System.err))
}

/**
 * Returns 0, or 1 if any line had no usable name. Such a line prints `line N: reason` on
 * [err] and nothing on [out]; the other lines are still answered.
 *
 * Bytes in and bytes out, because Java takes the encoding of the standard streams from the
 * locale. In a container without one that can be ASCII, and "Patrón" would leave as
 * "Patr?n" and be written to the catalog.
 */
internal fun normalizeNames(input: InputStream, out: OutputStream, err: OutputStream): Int {
    var exit = EXIT_OK
    fun fail(line: Int, reason: String) {
        err.write("line $line: $reason\n".toByteArray(Charsets.UTF_8))
        exit = EXIT_FAILURE
    }

    for ((index, bytes) in splitLines(input.readBytes()).withIndex()) {
        val raw = try {
            // A new decoder reports malformed input; String(bytes) would replace it.
            Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString()
        } catch (e: CharacterCodingException) {
            fail(index + 1, "not valid UTF-8")
            continue
        }
        val normalized = NameNormalizer.normalize(raw)
        if (normalized.isEmpty()) {
            fail(index + 1, "no letter or digit")
            continue
        }
        // Neither form can hold a tab or a line end: both collapse to a space.
        out.write("${NameNormalizer.displayName(raw)}\t$normalized\n".toByteArray(Charsets.UTF_8))
    }
    out.flush()
    err.flush()
    return exit
}

/** Splits on LF only. The last line needs no line end, and empty input has no lines. */
private fun splitLines(bytes: ByteArray): List<ByteArray> {
    val lines = mutableListOf<ByteArray>()
    var start = 0
    for (i in bytes.indices) {
        if (bytes[i] == '\n'.code.toByte()) {
            lines += bytes.copyOfRange(start, i)
            start = i + 1
        }
    }
    if (start < bytes.size) lines += bytes.copyOfRange(start, bytes.size)
    return lines
}
