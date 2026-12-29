// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
export interface LoginRequest {
  email: string;
  password: string;
  turnstileToken?: string;
  /** The terms version on screen when the person ticked the box. */
  acceptedTermsVersion?: string;
}

export interface RegisterRequest {
  email: string;
  password: string;
  displayName?: string;
  inviteCode?: string;
  turnstileToken?: string;
  /** The terms version on screen when the person ticked the box. */
  acceptedTermsVersion?: string;
}

export type RegistrationMode = 'open' | 'invite' | 'closed';

/** Public settings from GET /api/auth/config, read before anyone signs in. */
export interface AuthConfig {
  registrationMode: RegistrationMode;
  turnstileSiteKey?: string | null;
  privacyUrl?: string | null;
  /** Both present or both absent; absent means this instance asks nobody to accept terms. */
  termsUrl?: string | null;
  termsVersion?: string | null;
}

export interface AuthResponse {
  accessToken: string;
  refreshToken: string;
  user: UserProfile;
}

export interface UserProfile {
  id: string;
  email: string;
  displayName: string | null;
  defaultCurrency: string;
  measurementUnit: string;
}
