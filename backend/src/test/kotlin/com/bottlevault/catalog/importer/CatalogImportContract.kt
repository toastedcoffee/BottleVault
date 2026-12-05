// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import ch.qos.logback.classic.LoggerContext
import com.bottlevault.cli.runCli
import com.bottlevault.common.text.NameNormalizer
import org.flywaydb.core.Flyway
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.slf4j.LoggerFactory
import java.io.ByteArrayOutputStream
import java.io.PrintStream
import java.nio.file.Files
import java.nio.file.Path
import java.sql.Connection
import java.sql.DriverManager
import java.util.UUID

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

    // ---- The import itself, on the invented-name fixture under test resources ----
    //
    // Fixture (seed-brands.tsv, 8 rows): 4 kept, "Cote Imaginaire" (line 5) shares a key with
    // "Côte Imaginaire" (line 4), and 3 dropped: "!!!" (line 7), a 269-character name
    // (line 8), and "Testbed Meadery" with a 109-character country (line 9).
    // seed-products.tsv, 13 rows: 6 kept, line 4 shares a key with line 2, and 6 dropped.

    @Test
    fun `a fresh import inserts the absent rows with the real normalizer's keys`() {
        val db = freshDatabase()
        migrate(db)
        val brandsBefore = count(db, "brands")
        val productsBefore = count(db, "products")

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        assertLine(output, BRANDS_FRESH)
        assertLine(output, PRODUCTS_FRESH)
        assertTrue(output.lines().any { it.matches(Regex("""elapsed: \d+ ms""")) }, output)
        assertEquals(brandsBefore + 4, count(db, "brands"))
        assertEquals(productsBefore + 6, count(db, "products"))

        val brands = rows(db, "SELECT display_name, normalized_name, country FROM brands WHERE normalized_name IN ($FIXTURE_BRAND_KEYS)")
        assertEquals(4, brands.size)
        brands.forEach { assertEquals(NameNormalizer.normalize(it[0] as String), it[1]) }
        assertEquals(null, brands.single { it[0] == "Placeholder Hollow Distillery" }[2])
        assertEquals("United States", brands.single { it[0] == "Example Ridge Cellars" }[2])

        val products = rows(
            db,
            """SELECT p.display_name, p.normalized_name, p.type, p.subtype, p.is_user_created
               FROM products p JOIN brands b ON p.brand_id = b.id
               WHERE b.normalized_name IN ($FIXTURE_BRAND_KEYS)""",
        )
        assertEquals(6, products.size)
        products.forEach {
            assertEquals(NameNormalizer.normalize(it[0] as String), it[1])
            assertEquals(false, it[4])
        }
        val gin = products.single { it[0] == "Practice Gin" }
        assertEquals("GIN", gin[2])
        assertEquals("London Dry", gin[3])
        assertEquals(null, products.single { it[0] == "Hilltop Reserve White" }[3])
    }

    @Test
    fun `existing rows win and seeded products attach to the existing brand`() {
        val db = freshDatabase()
        migrate(db)
        val brandId = UUID.randomUUID()
        connect(db).use { c ->
            c.prepareStatement(
                "INSERT INTO brands (id, display_name, normalized_name, country, $SHARED_COLUMNS) VALUES (?, ?, ?, ?, $SHARED_VALUES)",
            ).use {
                it.setObject(1, brandId)
                it.setString(2, "EXAMPLE RIDGE CELLARS")
                it.setString(3, "example ridge cellars")
                it.setString(4, "Elsewhere")
                it.executeUpdate()
            }
            c.prepareStatement(
                """INSERT INTO products (id, brand_id, display_name, normalized_name, type, is_user_created, $SHARED_COLUMNS)
                   VALUES (?, ?, ?, ?, ?, TRUE, $SHARED_VALUES)""",
            ).use {
                it.setObject(1, UUID.randomUUID())
                it.setObject(2, brandId)
                it.setString(3, "HILLTOP RESERVE RED")
                it.setString(4, "hilltop reserve red")
                it.setString(5, "WINE")
                it.executeUpdate()
            }
        }

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        assertLine(
            output,
            "brands: read 8, inserted 3, already present 1, same key as an earlier row 1, " +
                "dropped 3 (country_too_long 1, name_empty 1, name_too_long 1)",
        )
        assertLine(
            output,
            "products: read 13, inserted 5, already present 1, same key as an earlier row 1, " +
                "dropped 6 (brand_dropped 1, brand_not_in_file 1, name_empty 1, name_too_long 1, " +
                "subtype_too_long 1, unknown_type 1)",
        )
        val brand = rows(db, "SELECT id, display_name, country FROM brands WHERE normalized_name = 'example ridge cellars'").single()
        assertEquals(brandId, brand[0])
        assertEquals("EXAMPLE RIDGE CELLARS", brand[1])
        assertEquals("Elsewhere", brand[2])
        val products = rows(db, "SELECT display_name, type, is_user_created, brand_id FROM products WHERE brand_id = '$brandId' ORDER BY display_name")
        assertEquals(listOf("HILLTOP RESERVE RED", "Hilltop Reserve White"), products.map { it[0] })
        assertEquals("WINE", products[0][1])
        assertEquals(true, products[0][2])
        assertEquals(false, products[1][2])
    }

    @Test
    fun `imported rows are approved, shared and have no creator`() {
        val db = freshDatabase()
        migrate(db)

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        val brands = rows(db, "SELECT status, owner_scope, created_by FROM brands WHERE normalized_name IN ($FIXTURE_BRAND_KEYS)")
        val products = rows(
            db,
            """SELECT p.status, p.owner_scope, p.created_by FROM products p JOIN brands b ON p.brand_id = b.id
               WHERE b.normalized_name IN ($FIXTURE_BRAND_KEYS)""",
        )
        assertEquals(4, brands.size)
        assertEquals(6, products.size)
        (brands + products).forEach { assertEquals(listOf<Any?>("APPROVED", SHARED, null), it) }
    }

    @Test
    fun `a user's private rows with the seed's names do not block the seed`() {
        val db = freshDatabase()
        migrate(db)
        val user = UUID.randomUUID()
        val pendingBrand = UUID.randomUUID()
        val sharedBrand = UUID.randomUUID()
        val pendingProduct = UUID.randomUUID()
        connect(db).use { c ->
            exec(c, "INSERT INTO users (id, email, password_hash) VALUES (?, 'user@example.com', 'x')", user)
            // The user's own "Example Ridge Cellars", pending, with a product of a seed name.
            exec(
                c,
                """INSERT INTO brands (id, display_name, normalized_name, status, owner_scope, created_by)
                   VALUES (?, 'EXAMPLE RIDGE CELLARS', 'example ridge cellars', 'PENDING', ?, ?)""",
                pendingBrand, user, user,
            )
            exec(
                c,
                """INSERT INTO products (id, brand_id, display_name, normalized_name, type, status, owner_scope, created_by)
                   VALUES (?, ?, 'Hilltop Reserve White', 'hilltop reserve white', 'WINE', 'PENDING', ?, ?)""",
                UUID.randomUUID(), pendingBrand, user, user,
            )
            // A shared "Sample Creek Brewing", under which the user has a pending seed-named product.
            exec(
                c,
                "INSERT INTO brands (id, display_name, normalized_name, $SHARED_COLUMNS) VALUES (?, 'Sample Creek Brewing', 'sample creek brewing', $SHARED_VALUES)",
                sharedBrand,
            )
            exec(
                c,
                """INSERT INTO products (id, brand_id, display_name, normalized_name, type, status, owner_scope, created_by)
                   VALUES (?, ?, 'Fictional Pale Ale', 'fictional pale ale', 'IPA', 'PENDING', ?, ?)""",
                pendingProduct, sharedBrand, user, user,
            )
        }

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        assertTrue(output.lines().any { it.startsWith("brands: read 8, inserted 3, already present 1,") }, output)
        assertTrue(output.lines().any { it.startsWith("products: read 13, inserted 6, already present 0,") }, output)
        // The seed's Example Ridge Cellars is a new shared row, and its products attach to it.
        val ridge = rows(db, "SELECT id FROM brands WHERE normalized_name = 'example ridge cellars' AND status = 'APPROVED'").single()[0]
        assertEquals(
            listOf("Hilltop Reserve Red", "Hilltop Reserve White"),
            rows(db, "SELECT display_name FROM products WHERE brand_id = '$ridge' ORDER BY display_name").map { it[0] },
        )
        assertEquals(1, rows(db, "SELECT 1 FROM products WHERE normalized_name = 'fictional pale ale' AND status = 'APPROVED' AND brand_id = '$sharedBrand'").size)
        // The user's rows are untouched and still private.
        assertEquals(listOf<Any?>("PENDING", user), rows(db, "SELECT status, owner_scope FROM brands WHERE id = '$pendingBrand'").single())
        assertEquals(listOf<Any?>("PENDING", user), rows(db, "SELECT status, owner_scope FROM products WHERE id = '$pendingProduct'").single())
        assertEquals(1, rows(db, "SELECT 1 FROM products WHERE brand_id = '$pendingBrand'").size)
    }

    @Test
    fun `a second run inserts nothing`() {
        val db = freshDatabase()
        migrate(db)
        assertEquals(0, run(db, "catalog-import", fixtureDir().toString()).first)
        val brands = count(db, "brands")
        val products = count(db, "products")

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        assertLine(output, "brands: read 8, inserted 0, already present 4, same key as an earlier row 1, dropped 3 (country_too_long 1, name_empty 1, name_too_long 1)")
        assertLine(
            output,
            "products: read 13, inserted 0, already present 6, same key as an earlier row 1, " +
                "dropped 6 (brand_dropped 1, brand_not_in_file 1, name_empty 1, name_too_long 1, " +
                "subtype_too_long 1, unknown_type 1)",
        )
        assertEquals(brands, count(db, "brands"))
        assertEquals(products, count(db, "products"))
    }

    @Test
    fun `rows out of bounds or of an unknown type are dropped and listed by reason`() {
        val db = freshDatabase()
        migrate(db)

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        listOf(
            "dropped: seed-brands.tsv:7 name_empty",
            "dropped: seed-brands.tsv:8 name_too_long",
            "dropped: seed-brands.tsv:9 country_too_long",
            "dropped: seed-products.tsv:6 unknown_type",
            "dropped: seed-products.tsv:7 subtype_too_long",
            "dropped: seed-products.tsv:10 name_empty",
            "dropped: seed-products.tsv:11 brand_dropped",
            "dropped: seed-products.tsv:12 brand_not_in_file",
            "dropped: seed-products.tsv:14 name_too_long",
        ).forEach { prefix -> assertTrue(output.lines().any { it.startsWith("$prefix ") }, "$prefix\n$output") }
        assertEquals(0, rows(db, "SELECT 1 FROM brands WHERE normalized_name = 'testbed meadery'").size)
        assertEquals(0, rows(db, "SELECT 1 FROM products WHERE normalized_name IN ('mock lager', 'imaginary stout', 'honey draft')").size)
    }

    @Test
    fun `two seed names that collide under the real normalizer resolve to one row`() {
        val db = freshDatabase()
        migrate(db)

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        val brand = rows(db, "SELECT id, display_name FROM brands WHERE normalized_name = 'cote imaginaire'").single()
        assertEquals("Côte Imaginaire", brand[1])
        val products = rows(db, "SELECT display_name FROM products WHERE brand_id = '${brand[0]}' ORDER BY display_name")
        assertEquals(listOf("Cuvée Inventée", "Cuvée Inventée Rosé"), products.map { it[0] })
        assertEquals(
            1,
            rows(db, "SELECT 1 FROM products WHERE normalized_name = 'hilltop reserve red'").size,
        )
        assertTrue(output.lines().any { it.startsWith("collision: seed-brands.tsv:5 ") && it.contains("line 4") }, output)
        assertTrue(output.lines().any { it.startsWith("collision: seed-products.tsv:4 ") && it.contains("line 2") }, output)
    }

    @Test
    fun `a product whose brand is only in the database, not in the file, is dropped`() {
        val db = freshDatabase()
        migrate(db)
        connect(db).use { c ->
            c.prepareStatement("INSERT INTO brands (id, display_name, normalized_name, $SHARED_COLUMNS) VALUES (?, ?, ?, $SHARED_VALUES)").use {
                it.setObject(1, UUID.randomUUID())
                it.setString(2, "Nonexistent Brand Example")
                it.setString(3, "nonexistent brand example")
                it.executeUpdate()
            }
        }

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(0, code, output)
        assertEquals(0, rows(db, "SELECT 1 FROM products WHERE normalized_name = 'ghost cider'").size)
        assertTrue(output.lines().any { it.startsWith("dropped: seed-products.tsv:12 brand_not_in_file ") }, output)
    }

    @Test
    fun `a product of a brand with an empty key never attaches to an empty-key catalog row`() {
        val db = freshDatabase()
        migrate(db)
        // An empty key carries no identity. A legacy row can hold one (the app's empty-key
        // guard came later and nothing in the schema forbids it); a punctuation-only seed
        // brand also normalizes to it. Its products must not land on that legacy row.
        val legacyId = UUID.randomUUID()
        connect(db).use { c ->
            c.prepareStatement("INSERT INTO brands (id, display_name, normalized_name, $SHARED_COLUMNS) VALUES (?, ?, ?, $SHARED_VALUES)").use {
                it.setObject(1, legacyId)
                it.setString(2, "---")
                it.setString(3, "")
                it.executeUpdate()
            }
        }
        val dir = Files.createTempDirectory("catalog-import-empty-key")
        Files.writeString(dir.resolve("seed-brands.tsv"), "display_name\n!!!\n")
        Files.writeString(dir.resolve("seed-products.tsv"), "brand_display_name\tproduct_display_name\ttype\n!!!\tPractice Porter\tBEER\n")

        val (code, output) = run(db, "catalog-import", dir.toString())

        assertEquals(0, code, output)
        assertEquals(0, rows(db, "SELECT 1 FROM products WHERE brand_id = '$legacyId'").size)
        assertTrue(output.lines().any { it.startsWith("dropped: seed-products.tsv:2 brand_dropped ") }, output)
    }

    @Test
    fun `a seed directory that does not exist fails with its path`() {
        val db = freshDatabase()
        migrate(db)
        val missing = emptySeedDir().resolve("no-such-dir")

        val (code, output) = run(db, "catalog-import", missing.toString())

        assertEquals(1, code, output)
        assertTrue(output.contains(missing.resolve("seed-brands.tsv").toString()), output)
    }

    @Test
    fun `a malformed line aborts the import with nothing inserted`() {
        val db = freshDatabase()
        migrate(db)
        val dir = copyOfFixture()
        val products = dir.resolve("seed-products.tsv")
        val lines = Files.readAllLines(products, Charsets.UTF_8).toMutableList()
        lines[4] = lines[4] + "\tan extra column"
        Files.write(products, lines, Charsets.UTF_8)
        val brands = count(db, "brands")

        val (code, output) = run(db, "catalog-import", dir.toString())

        assertEquals(1, code, output)
        assertTrue(output.contains("seed-products.tsv:5:"), output)
        assertEquals(brands, count(db, "brands"))
        assertEquals(0, rows(db, "SELECT 1 FROM brands WHERE normalized_name = 'example ridge cellars'").size)
    }

    @Test
    fun `a missing seed file fails before touching the catalog`() {
        val db = freshDatabase()
        migrate(db)

        val (code, output) = run(db, "catalog-import", emptySeedDir().toString())

        assertEquals(1, code, output)
        assertTrue(output.contains("seed-brands.tsv"), output)
    }

    @Test
    fun `a database error part-way rolls the whole import back`() {
        val db = freshDatabase()
        migrate(db)
        // A test-only constraint that refuses one fixture product, so its insert fails at
        // flush after the brands and the other products were queued. (This used to be V1's
        // UNIQUE on brands.display_name, which V14 removed.) A single comparison, not IN:
        // see V14 for why H2 needs that.
        connect(db).use { c ->
            c.createStatement().use {
                it.execute("ALTER TABLE products ADD CONSTRAINT test_refuse_one CHECK (normalized_name <> 'practice gin')")
            }
        }
        val brands = count(db, "brands")
        val products = count(db, "products")

        val (code, output) = run(db, "catalog-import", fixtureDir().toString())

        assertEquals(1, code, output)
        assertTrue(output.contains("rolled back"), output)
        assertEquals(brands, count(db, "brands"))
        assertEquals(products, count(db, "products"))
    }

    @Test
    fun `catalog-import without exactly one directory is a usage error`() {
        val db = freshDatabase()
        migrate(db)

        assertEquals(2, run(db, "catalog-import").first)
        assertEquals(2, run(db, "catalog-import", "a", "b").first)
    }

    fun fixtureDir(): Path = Path.of(CatalogImportContract::class.java.getResource("/catalog-import/fixture")!!.toURI())

    fun copyOfFixture(): Path {
        val dir = Files.createTempDirectory("catalog-import-fixture")
        listOf("seed-brands.tsv", "seed-products.tsv").forEach { Files.copy(fixtureDir().resolve(it), dir.resolve(it)) }
        return dir
    }

    fun exec(c: Connection, sql: String, vararg args: Any?) {
        c.prepareStatement(sql).use { ps ->
            args.forEachIndexed { i, v -> ps.setObject(i + 1, v) }
            ps.executeUpdate()
        }
    }

    fun count(db: Db, table: String): Int = rows(db, "SELECT COUNT(*) FROM $table").single()[0].let { (it as Number).toInt() }

    fun rows(db: Db, sql: String): List<List<Any?>> = connect(db).use { c ->
        c.createStatement().use { s ->
            s.executeQuery(sql).use { rs ->
                val width = rs.metaData.columnCount
                val result = mutableListOf<List<Any?>>()
                while (rs.next()) result += (1..width).map { rs.getObject(it) }
                result
            }
        }
    }

    fun assertLine(output: String, expected: String) {
        assertTrue(output.lines().any { it == expected }, "expected the line\n  $expected\nin\n$output")
        assertFalse(expected.isBlank())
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
        // The CLI sets the root log level to WARN for its own one-off JVM. Here it shares the
        // test JVM, so put every level back: a later test that captures INFO events
        // (SecurityEventsTest) would otherwise see nothing, depending on class order.
        val logging = LoggerFactory.getILoggerFactory() as LoggerContext
        val levels = logging.loggerList.associate { it.name to it.level }
        try {
            val code = runCli(args, emptyMap(), stream, stream)
            return code to buffer.toString(Charsets.UTF_8)
        } finally {
            logging.loggerList.forEach { it.level = levels[it.name] }
        }
    }

    companion object {
        /** The shared catalog's scope (V14), and the columns a shared row is written with. */
        val SHARED: UUID = UUID(0L, 0L)
        const val SHARED_COLUMNS = "status, owner_scope"
        const val SHARED_VALUES = "'APPROVED', '00000000-0000-0000-0000-000000000000'"

        const val BRANDS_FRESH =
            "brands: read 8, inserted 4, already present 0, same key as an earlier row 1, " +
                "dropped 3 (country_too_long 1, name_empty 1, name_too_long 1)"
        const val PRODUCTS_FRESH =
            "products: read 13, inserted 6, already present 0, same key as an earlier row 1, " +
                "dropped 6 (brand_dropped 1, brand_not_in_file 1, name_empty 1, name_too_long 1, " +
                "subtype_too_long 1, unknown_type 1)"
        const val FIXTURE_BRAND_KEYS =
            "'example ridge cellars', 'sample creek brewing', 'cote imaginaire', 'placeholder hollow distillery'"
    }
}
