// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import com.bottlevault.cli.runCli
import org.flywaydb.core.Flyway
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.ByteArrayOutputStream
import java.io.PrintStream
import java.nio.file.Files
import java.nio.file.Path
import java.sql.Connection
import java.sql.DriverManager

/**
 * The import's behaviour, written once and run against both databases the app supports:
 * H2 in PostgreSQL mode (the dev profile) and real PostgreSQL 16 (Testcontainers).
 *
 * Every test gets a database of its own, so no test sees another's rows, and goes through
 * [runCli], the same function the jar's `main` calls: the Spring context, the Flyway
 * guard and the command all run as they do in the container.
 */
interface CatalogImportContract {

    /** A database for one test, plus the properties that point the CLI's context at it. */
    data class Db(val url: String, val user: String, val password: String, val overrides: Map<String, Any>)

    fun freshDatabase(): Db

    fun migrate(db: Db, target: String? = null) {
        Flyway.configure()
            .dataSource(db.url, db.user, db.password)
            .locations("classpath:db/migration")
            .apply { if (target != null) target(target) }
            .load()
            .migrate()
    }

    fun connect(db: Db): Connection = DriverManager.getConnection(db.url, db.user, db.password)

    fun run(db: Db, vararg args: String): Pair<Int, String> {
        val buffer = ByteArrayOutputStream()
        val stream = PrintStream(buffer, true, Charsets.UTF_8)
        val code = runCli(args.toList(), db.overrides, stream, stream)
        return code to buffer.toString(Charsets.UTF_8)
    }

    /** An empty seed directory: enough for tests that must stop before any file is read. */
    fun emptySeedDir(): Path = Files.createTempDirectory("catalog-import-empty")

    @Test
    fun `an unknown command is a usage error that lists the commands`() {
        val (code, output) = runCliCapturing(listOf("no-such-command"))

        assertEquals(2, code, output)
        assertTrue(output.contains("catalog-import"), output)
    }

    @Test
    fun `no command at all is a usage error`() {
        val (code, output) = runCliCapturing(emptyList())

        assertEquals(2, code, output)
        assertTrue(output.contains("catalog-import"), output)
    }

    @Test
    fun `the schema guard refuses a database behind the image's migrations`() {
        val db = freshDatabase()
        migrate(db, target = "12")

        val (code, output) = run(db, "catalog-import", emptySeedDir().toString())

        assertEquals(3, code, output)
        assertTrue(output.contains("schema"), output)
        // Nothing was migrated on the way: V13 is still pending.
        assertEquals(12, maxAppliedVersion(db))
    }

    @Test
    fun `the schema guard refuses a database ahead of the image's migrations`() {
        val db = freshDatabase()
        migrate(db)
        connect(db).use { c ->
            c.createStatement().use {
                it.executeUpdate(
                    """
                    INSERT INTO "flyway_schema_history"
                        ("installed_rank", "version", "description", "type", "script", "checksum",
                         "installed_by", "execution_time", "success")
                    VALUES (999, '999', 'from a newer image', 'SQL', 'V999__from_a_newer_image.sql', 0,
                            'test', 0, TRUE)
                    """.trimIndent(),
                )
            }
        }

        val (code, output) = run(db, "catalog-import", emptySeedDir().toString())

        assertEquals(3, code, output)
    }

    fun maxAppliedVersion(db: Db): Int = connect(db).use { c ->
        c.createStatement().use { s ->
            s.executeQuery("""SELECT "version" FROM "flyway_schema_history" WHERE "success" = TRUE""").use { rs ->
                // The first row (schema creation) has no version.
                val versions = mutableListOf<String?>()
                while (rs.next()) versions += rs.getString(1)
                versions.mapNotNull { it?.toIntOrNull() }.max()
            }
        }
    }

    private fun runCliCapturing(args: List<String>): Pair<Int, String> {
        val buffer = ByteArrayOutputStream()
        val stream = PrintStream(buffer, true, Charsets.UTF_8)
        val code = runCli(args, emptyMap(), stream, stream)
        return code to buffer.toString(Charsets.UTF_8)
    }
}
