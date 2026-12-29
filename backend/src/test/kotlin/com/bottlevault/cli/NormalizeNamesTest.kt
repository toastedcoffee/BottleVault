// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.cli

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import java.io.ByteArrayOutputStream

/** Works in bytes throughout: the encoding is the part a String-based test would hide. */
class NormalizeNamesTest {

    private class Result(val exit: Int, val out: String, val err: String)

    private fun run(input: ByteArray): Result {
        val out = ByteArrayOutputStream()
        val err = ByteArrayOutputStream()
        val exit = normalizeNames(input.inputStream(), out, err)
        return Result(exit, out.toString(Charsets.UTF_8), err.toString(Charsets.UTF_8))
    }

    private fun run(input: String) = run(input.toByteArray(Charsets.UTF_8))

    @Test
    fun `prints the display form and the normalized form of each line`() {
        val r = run("  Jack   Daniel's \nBenRiach\n")
        assertEquals("Jack Daniel's\tjack daniels\nBenRiach\tbenriach\n", r.out)
        assertEquals("", r.err)
        assertEquals(0, r.exit)
    }

    @Test
    fun `accents and non-Latin scripts survive as UTF-8`() {
        assertEquals("Patr\u00f3n\tpatron\n", run("Patr\u00f3n\n").out)
        assertEquals("\u5c71\u5d0e 12\u5e74\t\u5c71\u5d0e 12\u5e74\n", run("\u5c71\u5d0e 12\u5e74\n").out)
    }

    @Test
    fun `a line that normalizes to nothing is an error, and the other lines still print`() {
        val r = run("Hibiki\n...\n\nSuntory\n")
        assertEquals("Hibiki\thibiki\nSuntory\tsuntory\n", r.out)
        assertEquals("line 2: no letter or digit\nline 3: no letter or digit\n", r.err)
        assertEquals(1, r.exit)
    }

    @Test
    fun `bytes that are not UTF-8 are an error, never a replacement character`() {
        val r = run(byteArrayOf('P'.code.toByte(), 0xF3.toByte(), '\n'.code.toByte()) + "Hibiki\n".toByteArray())
        assertEquals("Hibiki\thibiki\n", r.out)
        assertEquals("line 1: not valid UTF-8\n", r.err)
        assertEquals(1, r.exit)
    }

    @Test
    fun `a tab or a carriage return inside a name cannot forge a field or a line`() {
        assertEquals("a b c\ta b c\n", run("a\tb\rc\r\n").out)
    }

    @Test
    fun `quotes and shell metacharacters are only text`() {
        assertEquals("'; DROP TABLE x; \$(id) `id`\tdrop table x id id\n", run("'; DROP TABLE x; \$(id) `id`\n").out)
    }

    @Test
    fun `the last line needs no line end, and no input is no output`() {
        assertEquals("Hibiki\thibiki\n", run("Hibiki").out)
        val none = run("")
        assertEquals("", none.out)
        assertEquals(0, none.exit)
    }
}
