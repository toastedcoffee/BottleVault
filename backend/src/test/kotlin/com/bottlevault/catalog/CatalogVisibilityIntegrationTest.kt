// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog

import com.bottlevault.auth.dto.AuthResponse
import com.bottlevault.auth.dto.RegisterRequest
import com.bottlevault.barcode.BarcodeClaimRepository
import com.bottlevault.barcode.BarcodeProvider
import com.bottlevault.barcode.providers.BarcodeLookupProvider
import com.bottlevault.barcode.providers.OpenFoodFactsProvider
import com.bottlevault.barcode.providers.UpcItemDbProvider
import com.bottlevault.brand.Brand
import com.bottlevault.brand.BrandRepository
import com.bottlevault.common.model.AlcoholType
import com.bottlevault.common.text.NameNormalizer
import com.bottlevault.product.Product
import com.bottlevault.common.model.CatalogStatus
import com.bottlevault.product.ProductRepository
import com.bottlevault.support.AbstractPostgresIntegrationTest
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.mockito.ArgumentMatchers.anyString
import org.mockito.Mockito
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc
import org.springframework.http.MediaType
import org.springframework.test.context.bean.override.mockito.MockitoBean
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post
import tools.jackson.databind.JsonNode
import tools.jackson.databind.ObjectMapper
import java.util.UUID
import java.util.concurrent.Callable
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * The write side of catalog visibility (design §3.3, §3.4): what a user creates is private
 * to them, a submitted barcode becomes their claim, and the same name or barcode in two
 * users' hands never collides. Cross-user reads are pinned in CrossUserAccessTest.
 */
@SpringBootTest
@AutoConfigureMockMvc
class CatalogVisibilityIntegrationTest : AbstractPostgresIntegrationTest() {

    @Autowired lateinit var mockMvc: MockMvc
    @Autowired lateinit var objectMapper: ObjectMapper
    @Autowired lateinit var brandRepository: BrandRepository
    @Autowired lateinit var productRepository: ProductRepository
    @Autowired lateinit var claimRepository: BarcodeClaimRepository
    @Autowired lateinit var jdbc: JdbcTemplate

    @MockitoBean lateinit var upcItemDb: UpcItemDbProvider
    @MockitoBean lateinit var barcodeLookup: BarcodeLookupProvider
    @MockitoBean lateinit var openFoodFacts: OpenFoodFactsProvider

    private class User(val id: UUID, val token: String)

    private lateinit var alice: User
    private lateinit var bob: User
    private lateinit var sharedBrandId: String

    @BeforeEach
    fun setUp() {
        // Providers present but disabled: a lookup that falls through never leaves the test.
        for ((mock, source) in listOf(upcItemDb to "upcitemdb", barcodeLookup to "barcodelookup", openFoodFacts to "openfoodfacts")) {
            stubDisabled(mock, source)
        }
        alice = register("alice")
        bob = register("bob")
        // Jack Daniel's, seeded by V2: a shared, approved brand.
        sharedBrandId = json(get("/api/brands").param("search", "Jack Daniel"), alice)[0]["id"].asText()
    }

    @Test
    fun `a new brand is pending in its creator's own scope`() {
        val name = "Larkspur Fold ${nonce()}"
        val created = createBrand(alice, name)
        val row = brandRepository.findById(UUID.fromString(created["id"].asText())).orElseThrow()
        assertEquals(CatalogStatus.PENDING, row.status)
        assertEquals(alice.id, row.ownerScope)
        assertEquals(alice.id, row.createdBy)
        assertEquals(name, created["displayName"].asText())
    }

    @Test
    fun `pending marks the caller's own rows, a rejected one included, and never a shared row`() {
        val brand = createBrand(alice, "Marked ${nonce()}")
        assertEquals(true, brand["pending"]?.asBoolean())
        val product = createProduct(alice, sharedBrandId, "Marked Product ${nonce()}")
        assertEquals(true, product["pending"]?.asBoolean())
        assertEquals(false, product["brand"]["pending"]?.asBoolean())
        assertEquals(false, json(get("/api/brands/$sharedBrandId"), alice)["pending"]?.asBoolean())

        // A rejected row stays private to its creator and keeps the same marker (design §3.6).
        val brandId = brand["id"].asText()
        jdbc.update("UPDATE brands SET status = 'REJECTED' WHERE id = ?", UUID.fromString(brandId))
        assertEquals(true, json(get("/api/brands/$brandId"), alice)["pending"]?.asBoolean())
    }

    @Test
    fun `a shared name returns the shared row and creates nothing`() {
        val before = brandRepository.count()
        val created = createBrand(alice, "JACK DANIELS")
        assertEquals(sharedBrandId, created["id"].asText())
        assertEquals(before, brandRepository.count())
    }

    @Test
    fun `creating your own pending name again returns your row`() {
        val name = "Larkspur Fold ${nonce()}"
        val first = createBrand(alice, name)["id"].asText()
        val again = createBrand(alice, name.uppercase())["id"].asText()
        assertEquals(first, again)
    }

    @Test
    fun `two users creating the same name each get a private row of their own`() {
        val name = "Larkspur Fold ${nonce()}"
        val a = createBrand(alice, name)["id"].asText()
        val b = createBrand(bob, name)["id"].asText()
        assertNotEquals(a, b)
        assertEquals(bob.id, brandRepository.findById(UUID.fromString(b)).orElseThrow().ownerScope)
        // Same for products under one shared brand.
        val pa = createProduct(alice, sharedBrandId, "Cinder Cask ${nonce()}")
        val pb = createProduct(bob, sharedBrandId, pa["displayName"].asText())
        assertNotEquals(pa["id"].asText(), pb["id"].asText())
    }

    @Test
    fun `a product is pending, and under a pending brand too`() {
        val pendingBrand = createBrand(alice, "Larkspur Fold ${nonce()}")["id"].asText()
        for (brandId in listOf(sharedBrandId, pendingBrand)) {
            val product = createProduct(alice, brandId, "Cinder Cask ${nonce()}")
            val row = productRepository.findById(UUID.fromString(product["id"].asText())).orElseThrow()
            assertEquals(CatalogStatus.PENDING, row.status, "under $brandId")
            assertEquals(alice.id, row.ownerScope)
            assertEquals(alice.id, row.createdBy)
        }
    }

    @Test
    fun `a product cannot be created under another user's brand`() {
        val alicesBrand = createBrand(alice, "Larkspur Fold ${nonce()}")["id"].asText()
        val response = mockMvc.perform(productRequest(bob, alicesBrand, "Intruder Cask", null)).andReturn().response
        assertEquals(404, response.status)
    }

    @Test
    fun `a submitted barcode becomes the submitter's claim and never the product's barcode`() {
        val barcode = barcode()
        val product = createProduct(alice, sharedBrandId, "Cinder Cask ${nonce()}", barcode)
        val productId = UUID.fromString(product["id"].asText())
        assertNull(productRepository.findById(productId).orElseThrow().barcode)
        assertTrue(absent(product["barcode"]), "the claim is not echoed as the product's barcode")
        val claim = claimRepository.findByBarcodeAndUserId(barcode, alice.id)!!
        assertEquals(productId, claim.productId)
        // The claim answers the claimer's own scan.
        val lookup = json(get("/api/barcode/$barcode"), alice)
        assertEquals("local", lookup["source"].asText())
        assertEquals(productId.toString(), lookup["product"]["id"].asText())
    }

    @Test
    fun `gap-fill on an approved product is a claim, and another user's scan does not resolve to it`() {
        // Old No. 7 is shared and approved; Alice tries to attach a barcode of her choosing.
        val shared = json(get("/api/products").param("brandId", sharedBrandId).param("search", "Old No. 7"), alice)[0]
        val sharedId = UUID.fromString(shared["id"].asText())
        val barcodeBefore = productRepository.findById(sharedId).orElseThrow().barcode
        val barcode = barcode()

        val resolved = createProduct(alice, sharedBrandId, shared["displayName"].asText(), barcode)

        assertEquals(sharedId.toString(), resolved["id"].asText())
        assertEquals(barcodeBefore, productRepository.findById(sharedId).orElseThrow().barcode)
        assertEquals(sharedId, claimRepository.findByBarcodeAndUserId(barcode, alice.id)!!.productId)
        val bobs = json(get("/api/barcode/$barcode"), bob)
        assertEquals(false, bobs["found"].asBoolean())
        assertTrue(absent(bobs["product"]))
        assertEquals(sharedId.toString(), json(get("/api/barcode/$barcode"), alice)["product"]["id"].asText())
    }

    @Test
    fun `two users claiming the same barcode both succeed and each scan resolves to their own`() {
        val barcode = barcode()
        val a = createProduct(alice, sharedBrandId, "Cinder Cask ${nonce()}", barcode)["id"].asText()
        val b = createProduct(bob, sharedBrandId, "Ember Cask ${nonce()}", barcode)["id"].asText()
        assertEquals(a, json(get("/api/barcode/$barcode"), alice)["product"]["id"].asText())
        assertEquals(b, json(get("/api/barcode/$barcode"), bob)["product"]["id"].asText())
    }

    @Test
    fun `the same user claiming one barcode for two products is a 409, and repeating a claim is fine`() {
        val barcode = barcode()
        val name = "Cinder Cask ${nonce()}"
        val first = createProduct(alice, sharedBrandId, name, barcode)["id"].asText()
        assertEquals(first, createProduct(alice, sharedBrandId, name, barcode)["id"].asText())

        val response = mockMvc.perform(productRequest(alice, sharedBrandId, "Ember Cask ${nonce()}", barcode)).andReturn().response
        assertEquals(409, response.status)
    }

    @Test
    fun `a barcode already on a different shared product is still a 409`() {
        val holder = productRepository.findAll().first { it.barcode != null && it.ownerScope == com.bottlevault.catalog.CatalogScope.SHARED }
        val response = mockMvc.perform(productRequest(alice, sharedBrandId, "Ember Cask ${nonce()}", holder.barcode)).andReturn().response
        assertEquals(409, response.status)
    }

    @Test
    fun `a bottle needs a product the caller can see`() {
        val alicesProduct = createProduct(alice, sharedBrandId, "Cinder Cask ${nonce()}")["id"].asText()
        assertEquals(201, bottle(alice, alicesProduct))
        assertEquals(404, bottle(bob, alicesProduct))
        assertEquals(404, bottle(bob, UUID.randomUUID().toString()))
    }

    @Test
    fun `two concurrent creates of one brand by one user give one row and no error`() {
        val name = "Larkspur Fold ${nonce()}"
        val results = concurrently(8) { mockMvc.perform(brandRequest(alice, name)).andReturn().response }
        results.forEach { assertEquals(201, it.status, it.contentAsString) }
        val ids = results.map { objectMapper.readTree(it.contentAsString)["id"].asText() }.toSet()
        assertEquals(1, ids.size)
    }

    @Test
    fun `two concurrent creates of one product with one barcode by one user give one row and one claim`() {
        val name = "Cinder Cask ${nonce()}"
        val barcode = barcode()
        val results = concurrently(8) { mockMvc.perform(productRequest(alice, sharedBrandId, name, barcode)).andReturn().response }
        results.forEach { assertEquals(201, it.status, it.contentAsString) }
        val ids = results.map { objectMapper.readTree(it.contentAsString)["id"].asText() }.toSet()
        assertEquals(1, ids.size)
        assertEquals(ids.single(), claimRepository.findByBarcodeAndUserId(barcode, alice.id)!!.productId.toString())
    }

    /**
     * The state the seed import (or an approval) creates in production: one name held as a
     * shared row, as the caller's private row and as another user's private row, for a brand
     * and for a product. No endpoint may 500 on it (a single-row lookup matching two scopes),
     * and the other user's rows never show.
     */
    @Test
    fun `one name in the shared scope, your scope and another user's scope never 500s and never leaks`() {
        val name = "Larkspur Fold ${nonce()}"
        val productName = "Cinder Cask ${nonce()}"
        val alicesBrand = createBrand(alice, name)["id"].asText()
        val bobsBrand = createBrand(bob, name)["id"].asText()
        val alicesProduct = createProduct(alice, sharedBrandId, productName)["id"].asText()
        val bobsProduct = createProduct(bob, sharedBrandId, productName)["id"].asText()
        val sharedBrand = brandRepository.save(
            Brand(status = CatalogStatus.APPROVED, ownerScope = CatalogScope.SHARED, displayName = name, normalizedName = NameNormalizer.normalize(name))
        ).id.toString()
        val sharedProduct = productRepository.save(
            Product(
                status = CatalogStatus.APPROVED, ownerScope = CatalogScope.SHARED,
                brand = brandRepository.findById(UUID.fromString(sharedBrandId)).orElseThrow(),
                displayName = productName, normalizedName = NameNormalizer.normalize(productName), type = AlcoholType.WHISKEY,
            )
        ).id.toString()
        val bobs = setOf(bobsBrand, bobsProduct)
        fun ids(node: JsonNode) = (0 until node.size()).map { node[it]["id"].asText() }

        val search = ids(json(get("/api/brands").param("search", name), alice))
        assertTrue(search.containsAll(listOf(sharedBrand, alicesBrand)), "search: $search")
        assertTrue(ids(json(get("/api/brands/suggest").param("name", "${name}x"), alice)).none { it in bobs })
        for (id in listOf(sharedBrand, alicesBrand)) json(get("/api/brands/$id"), alice)
        assertEquals(404, status(get("/api/brands/$bobsBrand"), alice))

        // Creating the name again answers with the shared row, the one everybody can see.
        assertEquals(sharedBrand, createBrand(alice, name)["id"].asText())
        assertEquals(sharedProduct, createProduct(alice, sharedBrandId, productName)["id"].asText())

        val listed = ids(json(get("/api/products").param("brandId", sharedBrandId).param("search", productName), alice))
        assertTrue(listed.containsAll(listOf(sharedProduct, alicesProduct)) && listed.none { it in bobs }, "list: $listed")
        assertTrue(ids(json(get("/api/products/suggest").param("brandId", sharedBrandId).param("name", "${productName}x"), alice)).none { it in bobs })
        for (brandId in listOf(sharedBrand, alicesBrand)) json(get("/api/products").param("brandId", brandId), alice)
        for (id in listOf(sharedProduct, alicesProduct)) json(get("/api/products/$id"), alice)
        assertEquals(404, status(get("/api/products/$bobsProduct"), alice))

        assertEquals(201, bottle(alice, sharedProduct))
        assertEquals(201, bottle(alice, alicesProduct))
        assertEquals(404, bottle(alice, bobsProduct))
    }

    // ---- helpers ----

    private fun <T> concurrently(n: Int, task: () -> T): List<T> {
        val pool = Executors.newFixedThreadPool(n)
        try {
            val barrier = CyclicBarrier(n)
            val futures = (1..n).map { pool.submit(Callable { barrier.await(10, TimeUnit.SECONDS); task() }) }
            return futures.map { it.get(30, TimeUnit.SECONDS) }
        } finally {
            pool.shutdownNow()
        }
    }

    private fun stubDisabled(mock: BarcodeProvider, source: String) {
        Mockito.`when`(mock.source).thenReturn(source)
        Mockito.`when`(mock.priority).thenReturn(10)
        Mockito.`when`(mock.isEnabled).thenReturn(false)
        Mockito.`when`(mock.lookup(anyString())).thenReturn(null)
    }

    /** Null fields are left out of responses (JacksonConfig). */
    private fun absent(node: JsonNode?) = node == null || node.isNull

    private fun nonce() = UUID.randomUUID().toString().take(8)

    private fun barcode() = "9" + (System.nanoTime() % 10_000_000_000_000L).toString().padStart(13, '0')

    private fun register(label: String): User {
        val result = mockMvc.perform(
            post("/api/auth/register").contentType(MediaType.APPLICATION_JSON).content(
                objectMapper.writeValueAsString(RegisterRequest("$label-${UUID.randomUUID()}@example.com", "password123", label))
            )
        ).andReturn().response
        assertEquals(201, result.status, result.contentAsString)
        val auth = objectMapper.readValue(result.contentAsString, AuthResponse::class.java)
        return User(UUID.fromString(auth.user.id), auth.accessToken)
    }

    private fun json(request: org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder, user: User): JsonNode {
        val response = mockMvc.perform(request.header("Authorization", "Bearer ${user.token}")).andReturn().response
        assertEquals(200, response.status, response.contentAsString)
        return objectMapper.readTree(response.contentAsString)
    }

    private fun status(request: org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder, user: User): Int =
        mockMvc.perform(request.header("Authorization", "Bearer ${user.token}")).andReturn().response.status

    private fun brandRequest(user: User, name: String) =
        post("/api/brands").header("Authorization", "Bearer ${user.token}")
            .contentType(MediaType.APPLICATION_JSON)
            .content(objectMapper.writeValueAsString(mapOf("name" to name)))

    private fun productRequest(user: User, brandId: String, name: String, barcode: String?) =
        post("/api/products").header("Authorization", "Bearer ${user.token}")
            .contentType(MediaType.APPLICATION_JSON)
            .content(objectMapper.writeValueAsString(mapOf("name" to name, "brandId" to brandId, "type" to "WHISKEY", "barcode" to barcode)))

    private fun createBrand(user: User, name: String): JsonNode {
        val response = mockMvc.perform(brandRequest(user, name)).andReturn().response
        assertEquals(201, response.status, response.contentAsString)
        return objectMapper.readTree(response.contentAsString)
    }

    private fun createProduct(user: User, brandId: String, name: String, barcode: String? = null): JsonNode {
        val response = mockMvc.perform(productRequest(user, brandId, name, barcode)).andReturn().response
        assertEquals(201, response.status, response.contentAsString)
        return objectMapper.readTree(response.contentAsString)
    }

    private fun bottle(user: User, productId: String): Int =
        mockMvc.perform(
            post("/api/bottles").header("Authorization", "Bearer ${user.token}")
                .contentType(MediaType.APPLICATION_JSON)
                .content(objectMapper.writeValueAsString(mapOf("productId" to productId)))
        ).andReturn().response.status
}
