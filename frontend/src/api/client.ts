// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import axios, { type AxiosError, type AxiosResponse, type InternalAxiosRequestConfig } from 'axios';
import { markAvailable, markUnavailable } from '../lib/serviceState';

const apiClient = axios.create({
  baseURL: '/api',
  headers: { 'Content-Type': 'application/json' },
});

// Request interceptor: attach JWT token
apiClient.interceptors.request.use((config) => {
  const token = sessionStorage.getItem('accessToken');
  if (token) {
    config.headers.Authorization = `Bearer ${token}`;
  }
  return config;
});

// Refresh tokens are single-use (the server rotates them), so concurrent 401s
// must share ONE refresh request. Whichever request hits 401 first starts the
// refresh; the rest await the same promise and retry with the new token.
let refreshPromise: Promise<string> | null = null;

async function refreshAccessToken(refreshToken: string): Promise<string> {
  // Plain axios, not apiClient: avoids re-entering these interceptors.
  const { data } = await axios.post<{ accessToken: string; refreshToken: string }>(
    '/api/auth/refresh',
    { refreshToken }
  );
  sessionStorage.setItem('accessToken', data.accessToken);
  sessionStorage.setItem('refreshToken', data.refreshToken);
  return data.accessToken;
}

// 502/503/504 all mean "the API isn't there," and all three genuinely occur:
// nginx emits a raw 502 while the API boots (LAN access has no Worker in front
// of it), and the edge Worker emits a structured 503 during maintenance.
export const UNAVAILABLE_STATUSES: readonly number[] = [502, 503, 504];

// Shared by isUnavailable and looksLikeAccessWall, which both need to tell a
// real HTML error page apart from a JSON API response.
function isHtmlBody(response: AxiosResponse): boolean {
  return String(response.headers?.['content-type'] ?? '').includes('text/html');
}

function isUnavailable(error: AxiosError): boolean {
  // Narrow before calling includes(): with a readonly number[] and a possibly
  // undefined status, `includes(error.response?.status)` is a type error the
  // moment anyone annotates this handler's parameter.
  if (error.response === undefined) return false;
  const { status } = error.response;
  if (UNAVAILABLE_STATUSES.includes(status)) return true;

  // Any other 5xx with an HTML body is a server or edge failure that the
  // maintenance Worker (edge/maintenance-worker) didn't get a chance to
  // normalize to 503 -- e.g. a raw Cloudflare edge error (521-530, including
  // 1033/"tunnel not running" on a cold boot) reaching the browser directly
  // because the Worker isn't deployed in front of the tunnel yet, or simply
  // isn't in the request path. Deliberately excludes JSON 5xx: a JSON error
  // means the app itself answered and is reporting a real bug, which the
  // "back shortly" banner must not paper over. Checking the HTML-ness
  // instead of hardcoding Cloudflare's status list keeps this from silently
  // drifting out of sync with that list again.
  //
  // A 5xx with no readable content-type falls through both this check and
  // looksLikeAccessWall's -- neither banner nor reload fires. That's
  // deliberate: it fails toward silence rather than guessing, which is the
  // safer of the two wrong answers when the response can't be classified.
  if (status >= 500) {
    return isHtmlBody(error.response);
  }
  return false;
}

function retryAfterSeconds(error: AxiosError): number | null {
  const raw = Number(error.response?.headers?.['retry-after']);
  return Number.isFinite(raw) && raw > 0 ? raw : null;
}

// A full navigation is what triggers Cloudflare Access's login flow properly —
// an XHR can't, because the redirect target is cross-origin. The guard exists
// because any bug that makes this condition sticky would otherwise reload
// forever; 15s is long enough to break a loop, short enough to stay invisible.
const ACCESS_RELOAD_KEY = 'bv.accessReloadAt';
const ACCESS_RELOAD_GUARD_MS = 15_000;

function looksLikeAccessWall(error: AxiosError): boolean {
  // No response object at all: the browser followed Access's 302 to a
  // cross-origin host that sends no CORS headers for us, so the XHR failed
  // before any body was readable. This is the common symptom, not the HTML one.
  if (!error.response) return true;
  // A Cloudflare Access session wall is a login redirect; it never carries a
  // 5xx. A 5xx -- HTML or not -- is a server or edge failure instead, and
  // isUnavailable (checked first, above) is what decides whether that
  // specific failure gets the "back shortly" banner. Without this guard, an
  // HTML 5xx that isUnavailable doesn't recognize would land here and
  // reload the user out of the SPA mid-outage -- the opposite of what the
  // banner exists to prevent.
  if (error.response.status >= 500) return false;
  return isHtmlBody(error.response);
}

function recoverFromAccessWall(): void {
  const last = Number(sessionStorage.getItem(ACCESS_RELOAD_KEY) ?? 0);
  if (Date.now() - last < ACCESS_RELOAD_GUARD_MS) return;
  sessionStorage.setItem(ACCESS_RELOAD_KEY, String(Date.now()));
  window.location.reload();
}

// Response interceptor: handle 401 by attempting token refresh
apiClient.interceptors.response.use(
  (response) => {
    markAvailable();
    return response;
  },
  async (error: AxiosError) => {
    // Set on every error that carries a response, which is the only case it is read.
    const originalRequest = error.config as InternalAxiosRequestConfig & { _retry?: boolean };

    if (isUnavailable(error)) {
      markUnavailable(retryAfterSeconds(error));
      return Promise.reject(error);
    }

    if (looksLikeAccessWall(error)) {
      recoverFromAccessWall();
      return Promise.reject(error);
    }

    if (error.response?.status === 401 && !originalRequest._retry) {
      originalRequest._retry = true;
      const refreshToken = sessionStorage.getItem('refreshToken');

      if (refreshToken) {
        try {
          refreshPromise ??= refreshAccessToken(refreshToken);
          const accessToken = await refreshPromise;
          originalRequest.headers.Authorization = `Bearer ${accessToken}`;
          return apiClient(originalRequest);
        } catch {
          // Refresh failed (expired, revoked, or already used) — session is over.
          sessionStorage.clear();
          window.location.href = '/login';
        } finally {
          refreshPromise = null;
        }
      }
    }
    return Promise.reject(error);
  }
);

/** The server wants the minimum age confirmed and the current terms accepted first. */
export function isTermsRequired(err: unknown): boolean {
  return axios.isAxiosError(err) && err.response?.status === 403 &&
    (err.response.data as { code?: unknown } | undefined)?.code === 'terms_required';
}

/**
 * A sentence for the user about a failed API call. Prefers the server's own
 * message; knows the statuses the server and nginx use for limits, where the
 * body may be an HTML page rather than JSON.
 */
export function describeApiError(err: unknown, fallback = 'Something went wrong. Please try again.'): string {
  if (!axios.isAxiosError(err) || !err.response) {
    return err instanceof Error && err.message ? err.message : fallback;
  }
  const { status, headers } = err.response;
  const data: unknown = err.response.data;
  const serverMessage =
    typeof data === 'object' && data !== null && typeof (data as { message?: unknown }).message === 'string'
      ? (data as { message: string }).message
      : '';
  switch (status) {
    case 429: {
      const seconds = Number(headers?.['retry-after']);
      if (Number.isFinite(seconds) && seconds > 0) {
        const minutes = Math.ceil(seconds / 60);
        return `Too many attempts. Try again in ${minutes} minute${minutes === 1 ? '' : 's'}.`;
      }
      return 'Too many attempts. Please wait a bit and try again.';
    }
    case 413:
      return 'That file is too large.';
    case 415:
      return serverMessage || "That file type isn't supported.";
    case 507:
      return 'Storage is full right now. Please try again later.';
    default:
      return serverMessage || fallback;
  }
}

export default apiClient;
