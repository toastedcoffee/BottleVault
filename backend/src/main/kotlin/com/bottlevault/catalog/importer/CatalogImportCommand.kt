// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import com.bottlevault.catalog.importer.CatalogImporter.Companion.BRANDS_FILE
import com.bottlevault.catalog.importer.CatalogImporter.Companion.PRODUCTS_FILE
import com.bottlevault.cli.CliCommand
import com.bottlevault.cli.EXIT_FAILURE
import com.bottlevault.cli.EXIT_OK
import com.bottlevault.cli.EXIT_USAGE
import org.springframework.stereotype.Component
import java.io.PrintStream
import java.nio.file.Path

/**
 * `catalog-import <dir>`: loads `seed-brands.tsv` and `seed-products.tsv` from a directory
 * into the shared catalog. The format is in docs/catalog-import.md; running it on a live
 * stack is in DEPLOY.md.
 *
 * Both files are read and checked in full before the database is touched, so a malformed
 * line aborts with nothing written. The insert is one transaction, and inserts only absent
 * keys, so a second run inserts nothing.
 */
@Component
class CatalogImportCommand(private val importer: CatalogImporter) : CliCommand {

    override fun run(args: List<String>, out: PrintStream): Int {
        if (args.size != 1) {
            out.println("Usage: catalog-import <directory holding $BRANDS_FILE and $PRODUCTS_FILE>")
            return EXIT_USAGE
        }
        val dir = Path.of(args[0])
        val started = System.nanoTime()
        out.println("catalog-import: reading $dir")

        val report = try {
            val brands = SeedTsv.read(dir.resolve(BRANDS_FILE), listOf("display_name"))
            val products = SeedTsv.read(
                dir.resolve(PRODUCTS_FILE),
                listOf("brand_display_name", "product_display_name", "type"),
            )
            importer.import(brands, products)
        } catch (e: SeedFormatException) {
            out.println("Failed, nothing imported: ${e.message}")
            return EXIT_FAILURE
        } catch (e: Exception) {
            out.println("Failed, the transaction was rolled back and nothing was imported: ${e.javaClass.simpleName}: ${e.message}")
            return EXIT_FAILURE
        }

        report.lines().forEach(out::println)
        out.println("elapsed: ${(System.nanoTime() - started) / 1_000_000} ms")
        return EXIT_OK
    }
}
