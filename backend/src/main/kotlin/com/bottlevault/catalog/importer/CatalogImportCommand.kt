// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import com.bottlevault.cli.CliCommand
import com.bottlevault.cli.EXIT_FAILURE
import org.springframework.stereotype.Component
import java.io.PrintStream

@Component
class CatalogImportCommand : CliCommand {
    override fun run(args: List<String>, out: PrintStream): Int = EXIT_FAILURE
}
