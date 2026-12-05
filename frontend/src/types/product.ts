// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import type { BrandResponse } from './brand';

export type AlcoholType =
  | 'WHISKEY' | 'BOURBON' | 'SCOTCH' | 'RYE' | 'VODKA' | 'GIN' | 'RUM'
  | 'TEQUILA' | 'BRANDY' | 'COGNAC'
  | 'WINE' | 'WINE_RED' | 'WINE_WHITE' | 'WINE_ROSE' | 'WINE_SPARKLING' | 'WINE_DESSERT'
  | 'BEER' | 'IPA' | 'STOUT' | 'LAGER' | 'PILSNER' | 'WHEAT_BEER'
  | 'CIDER' | 'MEAD'
  | 'LIQUEUR' | 'AMARO' | 'VERMOUTH' | 'ABSINTHE' | 'MEZCAL' | 'SAKE' | 'OTHER';

export interface ProductResponse {
  id: string;
  displayName: string;
  barcode: string | null;
  type: AlcoholType;
  subtype: string | null;
  size: string | null;
  abv: number | null;
  description: string | null;
  imageUrl: string | null;
  isUserCreated: boolean;
  brand: BrandResponse;
  /** As BrandResponse.pending: not yet approved, so only its creator can see it. */
  pending: boolean;
}

export interface ProductCreateRequest {
  name: string;
  brandId: string;
  type: AlcoholType;
  barcode?: string;
  subtype?: string;
  size?: string;
  abv?: number;
}
