// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import org.junit.jupiter.api.io.TempDir
import java.nio.file.Files
import java.nio.file.Path

class SeedTsvTest {

    @TempDir
    lateinit var dir: Path

    private fun write(name: String, text: String): Path =
        dir.resolve(name).also { Files.write(it, text.toByteArray(Charsets.UTF_8)) }

    private fun writeBytes(name: String, bytes: ByteArray): Path =
        dir.resolve(name).also { Files.write(it, bytes) }

    @Test
    fun `reads rows by header name, ignores extra columns and keeps file line numbers`() {
        val file = write(
            "seed-brands.tsv",
            "display_name\tcountry\tnotes\nExample Ridge Cellars\tUnited States\tx\nSample Creek Brewing\t\ty\n",
        )

        val rows = SeedTsv.read(file, listOf("display_name"))

        assertEquals(2, rows.size)
        assertEquals(2, rows[0].line)
        assertEquals(3, rows[1].line)
        assertEquals("Example Ridge Cellars", rows[0].fields["display_name"])
        assertEquals("United States", rows[0].fields["country"])
        assertEquals("", rows[1].fields["country"])
    }

    @Test
    fun `a missing required column aborts naming the file and the column`() {
        val file = write("seed-products.tsv", "brand_display_name\ttype\nA\tBEER\n")

        val e = assertThrows<SeedFormatException> {
            SeedTsv.read(file, listOf("brand_display_name", "product_display_name", "type"))
        }

        assertTrue(e.message!!.startsWith("seed-products.tsv:"), e.message)
        assertTrue(e.message!!.contains("product_display_name"), e.message)
    }

    @Test
    fun `a line with the wrong column count aborts naming its line`() {
        val file = write("seed-products.tsv", "a\tb\tc\n1\t2\t3\n1\t2\n")

        val e = assertThrows<SeedFormatException> { SeedTsv.read(file, listOf("a")) }

        assertTrue(e.message!!.startsWith("seed-products.tsv:3:"), e.message)
    }

    @Test
    fun `broken UTF-8 aborts naming its line`() {
        val head = "display_name\tcountry\nA\tB\nC\tD\n".toByteArray(Charsets.UTF_8)
        // 0xC3 0x28: a two-byte lead followed by a byte that is not a continuation.
        val bad = byteArrayOf(0x45, 0xC3.toByte(), 0x28, 0x09, 0x46, 0x0A)
        val file = writeBytes("seed-brands.tsv", head + bad)

        val e = assertThrows<SeedFormatException> { SeedTsv.read(file, listOf("display_name")) }

        assertTrue(e.message!!.startsWith("seed-brands.tsv:4:"), e.message)
        assertTrue(e.message!!.contains("UTF-8"), e.message)
    }

    @Test
    fun `CRLF line ends and a missing final newline are read normally`() {
        val file = write("seed-brands.tsv", "display_name\tcountry\r\nA\tB\r\nC\tD")

        val rows = SeedTsv.read(file, listOf("display_name", "country"))

        assertEquals(listOf("A", "C"), rows.map { it.fields["display_name"] })
        assertEquals(listOf("B", "D"), rows.map { it.fields["country"] })
        assertFalse(rows.any { r -> r.fields.values.any { it.contains('\r') } })
    }

    @Test
    fun `a UTF-8 byte order mark before the header is ignored`() {
        val file = write("seed-brands.tsv", "﻿display_name\nA\n")

        val rows = SeedTsv.read(file, listOf("display_name"))

        assertEquals("A", rows.single().fields["display_name"])
    }

    @Test
    fun `an empty file aborts`() {
        val file = write("seed-brands.tsv", "")

        val e = assertThrows<SeedFormatException> { SeedTsv.read(file, listOf("display_name")) }

        assertTrue(e.message!!.startsWith("seed-brands.tsv:"), e.message)
    }

    @Test
    fun `a header naming one column twice aborts`() {
        val file = write("seed-brands.tsv", "display_name\tdisplay_name\nA\tB\n")

        val e = assertThrows<SeedFormatException> { SeedTsv.read(file, listOf("display_name")) }

        assertTrue(e.message!!.contains("display_name"), e.message)
    }
}
