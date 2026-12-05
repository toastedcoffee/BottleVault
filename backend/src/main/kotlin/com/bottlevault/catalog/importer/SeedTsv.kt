// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.nio.file.Files
import java.nio.file.Path

/** One data line of a seed file: its 1-based line number in the file, and its fields by header name. */
data class SeedRow(val line: Int, val fields: Map<String, String>)

/**
 * A seed file the import refuses to read. The message always starts with the file's name,
 * and with `name:line:` when one line is at fault, so the operator can go straight to it.
 */
class SeedFormatException(message: String) : RuntimeException(message)

/**
 * Reads a seed file: UTF-8, tab-separated, a header row naming the columns.
 *
 * There is no quoting convention: a field is the raw text between two tabs, so a name
 * with a quote character in it needs no escaping. A leading byte order mark and CRLF line
 * ends are accepted. Anything else unexpected aborts the whole file, because the data is
 * curated and a loud failure is cheaper than a silently skipped row.
 */
object SeedTsv {

    private const val BOM = '﻿'

    fun read(path: Path, required: List<String>): List<SeedRow> {
        val name = path.fileName.toString()
        val bytes = try {
            Files.readAllBytes(path)
        } catch (e: java.io.IOException) {
            throw SeedFormatException("$name: cannot read $path (${e.javaClass.simpleName}: ${e.message})")
        }
        val lines = splitLines(name, bytes)
        if (lines.isEmpty() || lines[0].isBlank()) {
            throw SeedFormatException("$name: empty file, expected a header row")
        }

        val header = lines[0].removePrefix(BOM.toString()).split('\t')
        header.groupingBy { it }.eachCount().filterValues { it > 1 }.keys.firstOrNull()?.let {
            throw SeedFormatException("$name:1: column \"$it\" appears more than once in the header")
        }
        val missing = required.filterNot { it in header }
        if (missing.isNotEmpty()) {
            throw SeedFormatException(
                "$name:1: header lacks required column(s) ${missing.joinToString()}; it has ${header.joinToString()}",
            )
        }

        return lines.drop(1).mapIndexed { index, text ->
            val lineNumber = index + 2
            val values = text.split('\t')
            if (values.size != header.size) {
                throw SeedFormatException(
                    "$name:$lineNumber: ${values.size} column(s), the header has ${header.size}",
                )
            }
            SeedRow(lineNumber, header.zip(values).toMap())
        }
    }

    /**
     * Splits on LF and decodes each line on its own, so a byte sequence that is not UTF-8
     * is reported with its line number. A final line ending is not an extra empty line.
     */
    private fun splitLines(name: String, bytes: ByteArray): List<String> {
        val lines = mutableListOf<String>()
        var start = 0
        var lineNumber = 1
        while (start < bytes.size) {
            var end = start
            while (end < bytes.size && bytes[end] != '\n'.code.toByte()) end++
            var contentEnd = end
            if (contentEnd > start && bytes[contentEnd - 1] == '\r'.code.toByte()) contentEnd--
            lines += decode(name, lineNumber, bytes, start, contentEnd - start)
            start = end + 1
            lineNumber++
        }
        return lines
    }

    private fun decode(name: String, lineNumber: Int, bytes: ByteArray, offset: Int, length: Int): String {
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try {
            decoder.decode(ByteBuffer.wrap(bytes, offset, length)).toString()
        } catch (e: CharacterCodingException) {
            throw SeedFormatException("$name:$lineNumber: not valid UTF-8")
        }
    }
}
