// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.cli

import java.io.PrintStream

/**
 * A one-off operator command run from the API image (see [runCli]). Implementations are
 * beans of the CLI context only, imported by [CliConfiguration] and listed by name in
 * [CLI_COMMANDS]. They are not `@Component`s, so the API's own context never holds them.
 */
interface CliCommand {
    /**
     * Runs with the arguments that follow the command's name, writing its report to [out].
     * Returns the process exit code: 0 for success.
     */
    fun run(args: List<String>, out: PrintStream): Int
}
