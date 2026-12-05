// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.cli

import com.bottlevault.catalog.importer.CatalogImportCommand
import org.flywaydb.core.api.exception.FlywayValidateException
import org.springframework.boot.Banner
import org.springframework.boot.SpringApplication
import org.springframework.boot.WebApplicationType
import org.springframework.core.env.MapPropertySource
import org.springframework.core.env.StandardEnvironment
import java.io.PrintStream
import kotlin.reflect.KClass
import kotlin.system.exitProcess

/**
 * Every command this launcher knows, by the name an operator types. A new command is one
 * more entry here, a [CliCommand] bean, and its package in [CliConfiguration]'s scan.
 */
val CLI_COMMANDS: Map<String, KClass<out CliCommand>> = mapOf(
    "catalog-import" to CatalogImportCommand::class,
)

const val EXIT_OK = 0
const val EXIT_FAILURE = 1
const val EXIT_USAGE = 2
const val EXIT_SCHEMA = 3

/** Below application.yml, so an operator can still override any of them. */
private val CLI_DEFAULTS: Map<String, Any> = mapOf(
    "logging.level.root" to "WARN",
    "spring.jpa.properties.hibernate.jdbc.batch_size" to "200",
    "spring.jpa.properties.hibernate.order_inserts" to "true",
)

/**
 * Entry point for one-off operator commands, run from the API image without the web server:
 *
 * ```
 * java -cp app.jar -Dloader.main=com.bottlevault.cli.BottleVaultCliKt \
 *      org.springframework.boot.loader.launch.PropertiesLauncher <command> <args>
 * ```
 *
 * The database comes from the same `DATABASE_URL`, `DATABASE_USERNAME` and
 * `DATABASE_PASSWORD` the API uses. See DEPLOY.md for the full `docker run` line.
 */
fun main(args: Array<String>) {
    exitProcess(runCli(args.toList()))
}

/**
 * Runs one command and returns its exit code: 0 success, 1 failure, 2 usage, 3 the database
 * is not at this image's migrations. [overrides] take precedence over every other property
 * source; tests use them to point the context at their own database.
 *
 * The command's arguments are never handed to Spring, so an argument that looks like
 * `--spring.x=y` is the command's business and changes no setting.
 */
fun runCli(
    args: List<String>,
    overrides: Map<String, Any> = emptyMap(),
    out: PrintStream = System.out,
    err: PrintStream = System.err,
): Int {
    val name = args.firstOrNull()
    val commandClass = CLI_COMMANDS[name]
    if (commandClass == null) {
        err.println(if (name == null) "No command given." else "Unknown command: $name")
        err.println("Usage: <command> [arguments]. Commands: ${CLI_COMMANDS.keys.joinToString()}")
        return EXIT_USAGE
    }

    val environment = StandardEnvironment()
    if (overrides.isNotEmpty()) {
        environment.propertySources.addFirst(MapPropertySource("cliOverrides", overrides))
    }
    val application = SpringApplication(CliConfiguration::class.java).apply {
        setWebApplicationType(WebApplicationType.NONE)
        setBannerMode(Banner.Mode.OFF)
        setDefaultProperties(CLI_DEFAULTS)
        setEnvironment(environment)
        setLogStartupInfo(false)
    }

    val context = try {
        application.run()
    } catch (e: Exception) {
        val invalid = generateSequence<Throwable>(e) { it.cause }.filterIsInstance<FlywayValidateException>().firstOrNull()
        if (invalid != null) {
            err.println("Refused: the database schema is not at this image's migrations.")
            err.println("Start the API from this same image first (it migrates), or use the image that matches the database.")
            err.println(invalid.message)
            return EXIT_SCHEMA
        }
        err.println("Could not start: ${e.message}")
        return EXIT_FAILURE
    }

    return context.use { it.getBean(commandClass.java).run(args.drop(1), out) }
}
