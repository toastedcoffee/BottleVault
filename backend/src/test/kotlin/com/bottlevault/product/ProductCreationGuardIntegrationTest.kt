// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.product

import com.bottlevault.auth.UserRepository
import com.bottlevault.barcode.BarcodeClaimRepository
import com.bottlevault.brand.Brand
import com.bottlevault.catalog.CatalogScope
import com.bottlevault.common.model.CatalogStatus
import com.bottlevault.brand.BrandRepository
import com.bottlevault.common.exception.ResourceAlreadyExistsException
import com.bottlevault.common.model.AlcoholType
import com.bottlevault.common.text.NameNormalizer
import com.bottlevault.product.dto.ProductCreateRequest
import com.bottlevault.support.AbstractPostgresIntegrationTest
import com.bottlevault.support.newCatalogViewer
import org.mockito.Mockito.doReturn
import org.mockito.Mockito.reset
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.transaction.PlatformTransactionManager
import org.springframework.transaction.support.TransactionTemplate
import java.util.UUID

/**
 * Covers the write-path guard on Product creation: a submission that
 * normalizes to "" must be rejected rather than permanently squatting on
 * normalizedName = "" for its brand. See BrandCreationIntegrationTest for the
 * equivalent Brand-side guard.
 */
@SpringBootTest
class ProductCreationGuardIntegrationTest : AbstractPostgresIntegrationTest() {

    @Autowired
    private lateinit var productService: ProductService

    @MockitoSpyBean
    private lateinit var productRepository: ProductRepository

    @MockitoSpyBean
    private lateinit var claimRepository: BarcodeClaimRepository

    @Autowired
    private lateinit var userRepository: UserRepository

    @Autowired
    private lateinit var transactionManager: PlatformTransactionManager

    private lateinit var viewer: UUID

    @Autowired
    private lateinit var brandRepository: BrandRepository

    private lateinit var brandId: UUID

    @BeforeEach
    fun setUp() {
        // One UUID, with normalizedName derived from displayName. Two separate
        // randomUUID() calls would persist a brand whose normalized name is not the
        // normalization of its display name -- a row no code path can produce. That
        // is not merely untidy: the Testcontainers database is a JVM-wide singleton
        // shared by every test class, and NameNormalizationIntegrationTest asserts
        // that invariant across ALL brands, so a bad fixture here fails a different
        // class depending on execution order.
        val brandName = "Suntory-${UUID.randomUUID()}"
        val brand = brandRepository.save(
            Brand(
                status = CatalogStatus.APPROVED, ownerScope = CatalogScope.SHARED,
                displayName = brandName,
                normalizedName = NameNormalizer.normalize(brandName),
            )
        )
        brandId = brand.id!!
        viewer = userRepository.newCatalogViewer()
    }

    @Test
    fun `a punctuation-only product name is rejected rather than silently squatting on normalizedName empty`() {
        val before = productRepository.count()

        val ex = assertThrows(IllegalArgumentException::class.java) {
            productService.createProduct(
                ProductCreateRequest(name = "???", brandId = brandId.toString(), type = AlcoholType.WHISKEY), viewer
            )
        }

        assertTrue(ex.message!!.contains("letter or number"))
        assertEquals(before, productRepository.count(), "no row should have been created")
    }

    @Test
    fun `a product name that is a single non-breaking space is rejected`() {
        // U+00A0 as a Kotlin escape, not a literal character, so it survives editing.
        val before = productRepository.count()

        val ex = assertThrows(IllegalArgumentException::class.java) {
            productService.createProduct(
                ProductCreateRequest(name = "\u00A0", brandId = brandId.toString(), type = AlcoholType.WHISKEY), viewer
            )
        }

        assertTrue(ex.message!!.contains("letter or number"))
        assertEquals(before, productRepository.count(), "no row should have been created")
    }

    @Test
    fun `a barcode submitted on a collision becomes the submitter's claim, not the product's barcode`() {
        val existing = sharedProduct("Original", barcode = null)

        val response = productService.createProduct(request("Original", barcode = "5011007003005"), viewer)

        assertEquals(existing.id.toString(), response.id, "should return the existing product, not create a new one")
        assertNull(response.barcode, "a claim is not the product's barcode")
        assertNull(productRepository.findById(existing.id!!).get().barcode, "products.barcode is written only by approval")
        assertEquals(existing.id, claimRepository.findByBarcodeAndUserId("5011007003005", viewer)!!.productId)
    }

    @Test
    fun `an existing barcode on a collision is left untouched and the submitted one is only a claim`() {
        val existing = sharedProduct("Original", barcode = "1111111111111")

        val response = productService.createProduct(request("Original", barcode = "2222222222222"), viewer)

        assertEquals(existing.id.toString(), response.id)
        assertEquals("1111111111111", response.barcode, "the pre-existing barcode must win, not the newly submitted one")
        assertEquals("1111111111111", productRepository.findById(existing.id!!).get().barcode)
        assertEquals(existing.id, claimRepository.findByBarcodeAndUserId("2222222222222", viewer)!!.productId)
    }

    @Test
    fun `resubmitting a product's own approved barcode files no claim`() {
        val existing = sharedProduct("Original", barcode = "1212121212121")

        productService.createProduct(request("Original", barcode = "1212121212121"), viewer)

        assertNull(claimRepository.findByBarcodeAndUserId("1212121212121", viewer))
        assertEquals("1212121212121", productRepository.findById(existing.id!!).get().barcode)
    }

    @Test
    fun `a barcode already registered to a different product is rejected with 409, not silently dropped or 500`() {
        val otherBrandName = "OtherBrand-${UUID.randomUUID()}"
        val otherBrand = brandRepository.save(
            Brand(
                // One UUID, normalized from the display name, so the fixture models a
                // row the application could actually produce. Two separate
                // randomUUID() calls would leave normalizedName unrelated to
                // displayName, which no code path can create.
                displayName = otherBrandName,
                normalizedName = NameNormalizer.normalize(otherBrandName),
                status = CatalogStatus.APPROVED,
                ownerScope = CatalogScope.SHARED,
            )
        )
        val elsewhere = productRepository.save(
            Product(
                status = CatalogStatus.APPROVED, ownerScope = CatalogScope.SHARED,
                brand = otherBrand,
                displayName = "Elsewhere",
                normalizedName = "elsewhere",
                barcode = "3333333333333",
                type = AlcoholType.WHISKEY
            )
        )
        val existing = sharedProduct("Original", barcode = null)
        val before = productRepository.count()

        assertThrows(ResourceAlreadyExistsException::class.java) {
            productService.createProduct(request("Original", barcode = "3333333333333"), viewer)
        }
        // On the new-product path too, and nothing is created there either.
        assertThrows(ResourceAlreadyExistsException::class.java) {
            productService.createProduct(request("Newcomer", barcode = "3333333333333"), viewer)
        }

        assertEquals(before, productRepository.count())
        assertNull(productRepository.findById(existing.id!!).get().barcode)
        assertNull(claimRepository.findByBarcodeAndUserId("3333333333333", viewer), "no claim on a barcode held elsewhere")
        assertEquals("3333333333333", productRepository.findById(elsewhere.id!!).get().barcode)
    }

    /**
     * Covers the race the pre-check cannot close: a concurrent request by the same user
     * claims the barcode for a different product between this request's read and its
     * insert. The (barcode, user_id) unique constraint is what stops the second claim,
     * and the re-read after the violation finds the other product, so this is a 409.
     *
     * Simulated deterministically: the spy reports "no claim" for the two reads before
     * the insert, while the conflicting claim genuinely exists; the re-read returns it.
     */
    @Test
    fun `losing a claim race to another of your own products yields 409, not an unmapped 500`() {
        val contended = "4444444444444"
        val winner = sharedProduct("Winner", barcode = null)
        productService.createProduct(request("Winner", barcode = contended), viewer)
        val loser = sharedProduct("Original", barcode = null)

        // The repository is a Spring Data proxy, so there is no real method for the spy
        // to call: read the genuine claim first and hand it back on the re-read.
        val realClaim = claimRepository.findByBarcodeAndUserId(contended, viewer)!!
        doReturn(null).doReturn(null).doReturn(realClaim)
            .`when`(claimRepository).findByBarcodeAndUserId(contended, viewer)

        assertThrows(ResourceAlreadyExistsException::class.java) {
            productService.createProduct(request("Original", barcode = contended), viewer)
        }

        reset(claimRepository)
        assertEquals(winner.id, claimRepository.findByBarcodeAndUserId(contended, viewer)!!.productId)
        assertNull(productRepository.findById(loser.id!!).get().barcode)
    }

    /**
     * Two identical creates by one user, the second's lookup running before the first
     * committed its product and claim: by the time the second checks the barcode, the
     * claim it meets is on the very product it was about to create. That is the same
     * request answered twice, not a conflict (seen on CI as a 409 in the concurrent
     * create test of CatalogVisibilityIntegrationTest).
     *
     * Simulated deterministically: the spy hides the user's product from the first
     * lookup only, as the stale read would.
     */
    @Test
    fun `an identical create that overlaps your own answers with that product, not a 409`() {
        val contended = "5555555555555"
        val first = productService.createProduct(request("Twin", barcode = contended), viewer)
        val normalized = NameNormalizer.normalize("Twin")
        // Read with its brand loaded: the stub hands it back outside this read's session.
        val real = TransactionTemplate(transactionManager).execute {
            productRepository.findByBrandIdAndNormalizedNameAndOwnerScope(brandId, normalized, viewer)!!
                .also { it.brand.displayName }
        }!!
        doReturn(null).doReturn(real)
            .`when`(productRepository).findByBrandIdAndNormalizedNameAndOwnerScope(brandId, normalized, viewer)

        val second = productService.createProduct(request("Twin", barcode = contended), viewer)

        assertEquals(first.id, second.id)
        assertEquals(first.id, claimRepository.findByBarcodeAndUserId(contended, viewer)!!.productId.toString())
    }

    private fun request(name: String, barcode: String?) =
        ProductCreateRequest(name = name, brandId = brandId.toString(), type = AlcoholType.WHISKEY, barcode = barcode)

    private fun sharedProduct(name: String, barcode: String?): Product =
        productRepository.save(
            Product(
                status = CatalogStatus.APPROVED, ownerScope = CatalogScope.SHARED,
                brand = brandRepository.findById(brandId).get(),
                displayName = name,
                normalizedName = NameNormalizer.normalize(name),
                barcode = barcode,
                type = AlcoholType.WHISKEY
            )
        )
}
