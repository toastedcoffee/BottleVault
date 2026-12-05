// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.product

import com.bottlevault.catalog.viewer
import com.bottlevault.common.model.AlcoholType
import com.bottlevault.product.dto.ProductCreateRequest
import com.bottlevault.product.dto.ProductResponse
import jakarta.validation.Valid
import org.springframework.http.HttpStatus
import org.springframework.security.core.Authentication
import org.springframework.web.bind.annotation.*
import java.util.UUID

@RestController
@RequestMapping("/api/products")
class ProductController(private val productService: ProductService) {

    /** Bounded and ranked; needs a brandId or a term of at least 2 characters (else 400). Filters combine. */
    @GetMapping
    fun getProducts(
        @RequestParam brandId: UUID?,
        @RequestParam type: AlcoholType?,
        @RequestParam search: String?,
        auth: Authentication,
    ): List<ProductResponse> =
        productService.getProducts(brandId, type, search, viewer(auth))

    /** "Did you mean": up to five products of one brand near [name], never the same name. */
    @GetMapping("/suggest")
    fun suggestProducts(@RequestParam brandId: UUID?, @RequestParam name: String?, auth: Authentication): List<ProductResponse> {
        requireNotNull(brandId) { "brandId is required" }
        return productService.suggestProducts(brandId, name, viewer(auth))
    }

    @GetMapping("/{id}")
    fun getProductById(@PathVariable id: UUID, auth: Authentication): ProductResponse =
        productService.getProductById(id, viewer(auth))

    @PostMapping
    @ResponseStatus(HttpStatus.CREATED)
    fun createProduct(@Valid @RequestBody request: ProductCreateRequest, auth: Authentication): ProductResponse =
        productService.createProduct(request, viewer(auth))
}
