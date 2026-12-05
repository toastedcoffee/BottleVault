// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
export interface BrandResponse {
  id: string;
  displayName: string;
  country: string | null;
  website: string | null;
  /** Not yet approved, so only its creator (the caller) can see it. A rejected row is flagged the same way. */
  pending: boolean;
}

export interface BrandCreateRequest {
  name: string;
  country?: string;
}
