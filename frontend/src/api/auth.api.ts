// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import apiClient from './client';
import type { AuthConfig, AuthResponse, LoginRequest, RegisterRequest } from '../types/auth';

export const authApi = {
  config: () => apiClient.get<AuthConfig>('/auth/config').then((r) => r.data),

  /**
   * The same, but never from the browser's cache: the response may be cached for 60
   * seconds. Only fetch can ask for that; XMLHttpRequest, axios's default, cannot.
   */
  freshConfig: () =>
    apiClient
      .get<AuthConfig>('/auth/config', { adapter: 'fetch', fetchOptions: { cache: 'reload' } })
      .then((r) => r.data),

  login: (data: LoginRequest) =>
    apiClient.post<AuthResponse>('/auth/login', data).then((r) => r.data),

  register: (data: RegisterRequest) =>
    apiClient.post<AuthResponse>('/auth/register', data).then((r) => r.data),

  refresh: (refreshToken: string) =>
    apiClient.post<AuthResponse>('/auth/refresh', { refreshToken }).then((r) => r.data),

  logout: (refreshToken: string) =>
    apiClient.post<void>('/auth/logout', { refreshToken }).then(() => undefined),
};
