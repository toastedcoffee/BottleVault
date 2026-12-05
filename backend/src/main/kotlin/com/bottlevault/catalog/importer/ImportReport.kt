// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

/**
 * What one import did, as the operator reads it: a line per dropped row and per key
 * collision, then one summary line per table. Every data row lands in exactly one of
 * inserted, already present, same key as an earlier row, or dropped, so the four add up
 * to the number read.
 */
class ImportReport {

    class Tally(private val table: String) {
        var read = 0
        var inserted = 0
        var alreadyPresent = 0
        var sameKeyInFile = 0
        val dropped: MutableMap<String, Int> = sortedMapOf()

        fun summary(): String {
            val droppedTotal = dropped.values.sum()
            val reasons = if (droppedTotal == 0) "" else
                dropped.entries.joinToString(prefix = " (", postfix = ")") { "${it.key} ${it.value}" }
            return "$table: read $read, inserted $inserted, already present $alreadyPresent, " +
                "same key as an earlier row $sameKeyInFile, dropped $droppedTotal$reasons"
        }
    }

    val brands = Tally("brands")
    val products = Tally("products")
    private val details = mutableListOf<String>()

    fun drop(tally: Tally, reason: String, where: String, what: String) {
        tally.dropped.merge(reason, 1, Int::plus)
        details += "dropped: $where $reason \"${shorten(what)}\""
    }

    fun collision(tally: Tally, where: String, what: String, firstLine: Int, firstWhat: String, key: String) {
        tally.sameKeyInFile++
        details += "collision: $where \"${shorten(what)}\" has the key of line $firstLine \"${shorten(firstWhat)}\" ($key)"
    }

    fun lines(): List<String> = details + brands.summary() + products.summary()

    private fun shorten(text: String) = if (text.length <= 80) text else text.take(79) + "…"
}
