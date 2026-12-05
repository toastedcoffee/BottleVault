// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog

import com.bottlevault.support.AbstractPostgresIntegrationTest
import com.bottlevault.support.registerForToken
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc
import org.springframework.http.MediaType
import org.springframework.mock.web.MockHttpServletResponse
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post
import tools.jackson.databind.JsonNode
import tools.jackson.databind.ObjectMapper
import java.util.UUID

private const val CREATES = 3
private const val CLAIMS = 2
private const val SUGGESTS = 4

/**
 * H4 budgets (design §3.7): new catalog rows and new barcode claims per user per day,
 * and "did you mean" calls per user per hour. The limits are tightened here to small
 * numbers; the defaults are 30, 60 and 120. Each test signs up its own users, so the
 * in-memory counters of one test never reach another.
 */
@SpringBootTest(
    properties = [
        "app.rate-limit.user.catalog-creates-per-day=$CREATES",
        "app.rate-limit.user.barcode-claims-per-day=$CLAIMS",
        "app.rate-limit.user.catalog-suggests-per-hour=$SUGGESTS",
    ]
)
@AutoConfigureMockMvc
class CatalogBudgetIntegrationTest : AbstractPostgresIntegrationTest() {

    @Autowired lateinit var mockMvc: MockMvc
    @Autowired lateinit var objectMapper: ObjectMapper

    private lateinit var token: String
    private lateinit var tag: String

    /** The seeded shared brand and one of its shared products (V2). */
    private lateinit var sharedBrandId: String
    private lateinit var sharedProductName: String

    @BeforeEach
    fun setUp() {
        token = mockMvc.registerForToken(objectMapper, "budget")
        tag = UUID.randomUUID().toString().take(8)
        val product = json(call(get("/api/products").param("search", "Old No. 7"), token))[0]
        sharedBrandId = product["brand"]["id"].asString()
        sharedProductName = product["displayName"].asString()
    }

    // --- creates ------------------------------------------------------------

    @Test
    fun `new brands and products share one daily budget, and the next is a 429 with a retry time`() {
        assertEquals(201, createBrand("Budget Brand A $tag").status)
        assertEquals(201, createBrand("Budget Brand B $tag").status)
        assertEquals(201, createProduct(sharedBrandId, "Budget Product $tag").status)

        val refused = createBrand("Budget Brand C $tag")
        assertEquals(429, refused.status)
        assertNotNull(refused.getHeader("Retry-After"))
        assertEquals(429, createProduct(sharedBrandId, "Budget Product Two $tag").status)
    }

    @Test
    fun `a refused create writes nothing`() {
        repeat(CREATES) { assertEquals(201, createBrand("Spent $it $tag").status) }
        assertEquals(429, createBrand("Never Written $tag").status)
        assertEquals(0, json(call(get("/api/brands").param("search", "Never Written $tag"), token)).size())
    }

    @Test
    fun `picking a name that already exists costs nothing, before or after the limit`() {
        val own = createBrand("Kept Brand $tag")
        assertEquals(201, own.status)
        val ownId = json(own)["id"].asString()
        repeat(5) { assertEquals(ownId, json(createBrand("Kept Brand $tag"))["id"].asString()) }
        repeat(5) { assertEquals(201, createBrand("Jack Daniel's").status) }
        repeat(5) { assertEquals(201, createProduct(sharedBrandId, sharedProductName).status) }

        // Only the first create was charged.
        assertEquals(201, createBrand("Second $tag").status)
        assertEquals(201, createBrand("Third $tag").status)
        assertEquals(429, createBrand("Fourth $tag").status)

        assertEquals(ownId, json(createBrand("Kept Brand $tag"))["id"].asString())
        assertEquals(201, createBrand("Jack Daniel's").status)
        assertEquals(201, createProduct(sharedBrandId, sharedProductName).status)
    }

    @Test
    fun `the create budget is per user`() {
        repeat(CREATES) { assertEquals(201, createBrand("Mine $it $tag").status) }
        assertEquals(429, createBrand("Mine again $tag").status)

        val other = mockMvc.registerForToken(objectMapper, "budget-other")
        assertEquals(201, createBrand("Theirs $tag", other).status)
    }

    // --- claims -------------------------------------------------------------

    @Test
    fun `new barcode claims have their own daily budget`() {
        repeat(CLAIMS) {
            assertEquals(201, createProduct(sharedBrandId, sharedProductName, barcode()).status)
        }
        val refused = createProduct(sharedBrandId, sharedProductName, barcode())
        assertEquals(429, refused.status)
        assertNotNull(refused.getHeader("Retry-After"))
    }

    @Test
    fun `repeating a claim you already hold costs nothing`() {
        val held = barcode()
        assertEquals(201, createProduct(sharedBrandId, sharedProductName, held).status)
        assertEquals(201, createProduct(sharedBrandId, sharedProductName, barcode()).status)
        assertEquals(429, createProduct(sharedBrandId, sharedProductName, barcode()).status)
        repeat(3) { assertEquals(201, createProduct(sharedBrandId, sharedProductName, held).status) }
    }

    @Test
    fun `a new product whose claim is over budget is refused before the product is written`() {
        repeat(CLAIMS) {
            assertEquals(201, createProduct(sharedBrandId, sharedProductName, barcode()).status)
        }
        assertEquals(429, createProduct(sharedBrandId, "Unwritten $tag", barcode()).status)
        assertEquals(0, json(call(get("/api/products").param("search", "Unwritten $tag"), token)).size())

        // The create budget was not spent on the refusal: a product without a barcode still goes in.
        assertEquals(201, createProduct(sharedBrandId, "No Barcode $tag").status)
    }

    // --- suggest --------------------------------------------------------------

    @Test
    fun `both suggest endpoints share one hourly budget, and the next is a 429 with a retry time`() {
        assertEquals(200, suggestBrands("Jack Danels").status)
        assertEquals(200, suggestBrands("ab").status) // too short to search, still counted
        assertEquals(200, suggestProducts("Old No 8").status)
        assertEquals(200, suggestProducts("Old No 9").status)

        val brands = suggestBrands("Jack Danels")
        assertEquals(429, brands.status)
        assertNotNull(brands.getHeader("Retry-After"))
        assertEquals(429, suggestProducts("Old No 8").status)
    }

    @Test
    fun `the suggest budget is per user`() {
        repeat(SUGGESTS) { assertEquals(200, suggestBrands("Jack Danels").status) }
        assertEquals(429, suggestBrands("Jack Danels").status)

        val other = mockMvc.registerForToken(objectMapper, "budget-other")
        assertEquals(200, suggestBrands("Jack Danels", other).status)
    }

    // --- helpers --------------------------------------------------------------

    /** Twelve random digits: never a seeded code, never another test's. */
    private fun barcode(): String = (1..12).map { ('0'..'9').random() }.joinToString("")

    private fun createBrand(name: String, as_: String = token) =
        call(
            post("/api/brands").contentType(MediaType.APPLICATION_JSON)
                .content(objectMapper.writeValueAsString(mapOf("name" to name))),
            as_,
        )

    private fun createProduct(brandId: String, name: String, barcode: String? = null) =
        call(
            post("/api/products").contentType(MediaType.APPLICATION_JSON)
                .content(
                    objectMapper.writeValueAsString(
                        mapOf("name" to name, "brandId" to brandId, "type" to "WHISKEY", "barcode" to barcode)
                    )
                ),
            token,
        )

    private fun suggestBrands(name: String, as_: String = token) =
        call(get("/api/brands/suggest").param("name", name), as_)

    private fun suggestProducts(name: String) =
        call(get("/api/products/suggest").param("brandId", sharedBrandId).param("name", name), token)

    private fun call(
        request: org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder,
        as_: String,
    ): MockHttpServletResponse =
        mockMvc.perform(request.header("Authorization", "Bearer $as_")).andReturn().response

    private fun json(response: MockHttpServletResponse): JsonNode {
        assertTrue(response.status in 200..299, "${response.status}: ${response.contentAsString}")
        return objectMapper.readTree(response.contentAsString)
    }
}
