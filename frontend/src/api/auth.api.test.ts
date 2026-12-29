// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
// @vitest-environment happy-dom
// @vitest-environment-options {"happyDOM": {"url": "http://localhost:3000/"}}
//
// happy-dom rather than jsdom: it provides fetch and Request, so the request that
// would leave the browser can be looked at.
import { describe, it, expect, vi, afterEach } from 'vitest';
import { authApi } from './auth.api';

afterEach(() => { vi.unstubAllGlobals(); });

describe('authApi.freshConfig', () => {
  it('skips the browser cache, where /auth/config may be up to 60 seconds old', async () => {
    const fetchStub = vi.fn<typeof fetch>(() =>
      Promise.resolve(new Response('{"registrationMode":"open","termsVersion":"v2"}', {
        status: 200, headers: { 'content-type': 'application/json' },
      })),
    );
    vi.stubGlobal('fetch', fetchStub);
    await expect(authApi.freshConfig()).resolves.toMatchObject({ termsVersion: 'v2' });
    expect(fetchStub).toHaveBeenCalledTimes(1);
    expect(fetchStub.mock.calls[0]![1]?.cache).toBe('reload');
  });
});
