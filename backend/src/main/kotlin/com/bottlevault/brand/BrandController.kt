// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.brand

import com.bottlevault.brand.dto.BrandCreateRequest
import com.bottlevault.brand.dto.BrandResponse
import com.bottlevault.catalog.viewer
import jakarta.validation.Valid
import org.springframework.http.HttpStatus
import org.springframework.security.core.Authentication
import org.springframework.web.bind.annotation.*
import java.util.UUID

@RestController
@RequestMapping("/api/brands")
class BrandController(private val brandService: BrandService) {

    /** A bounded, ranked search. There is no unfiltered list: a missing or one-letter term is a 400. */
    @GetMapping
    fun searchBrands(@RequestParam search: String?, auth: Authentication): List<BrandResponse> =
        brandService.searchBrands(search, viewer(auth))

    /** "Did you mean": up to five brands near [name], never the same name. Under 3 characters: none. */
    @GetMapping("/suggest")
    fun suggestBrands(@RequestParam name: String?, auth: Authentication): List<BrandResponse> =
        brandService.suggestBrands(name, viewer(auth))

    @GetMapping("/{id}")
    fun getBrandById(@PathVariable id: UUID, auth: Authentication): BrandResponse =
        brandService.getBrandById(id, viewer(auth))

    @PostMapping
    @ResponseStatus(HttpStatus.CREATED)
    fun createBrand(@Valid @RequestBody request: BrandCreateRequest, auth: Authentication): BrandResponse =
        brandService.createBrand(request, viewer(auth))
}

