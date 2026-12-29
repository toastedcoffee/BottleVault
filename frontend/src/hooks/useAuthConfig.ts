// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { useCallback } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { authApi } from '../api/auth.api';

const QUERY_KEY = ['auth-config'];

/** Registration mode, Turnstile site key, terms and privacy links, read at runtime. */
export function useAuthConfig() {
  const queryClient = useQueryClient();
  const { data } = useQuery({ queryKey: QUERY_KEY, queryFn: authApi.config, staleTime: 60_000, retry: 1 });

  /**
   * Replaces the settings with what the server says now. An ordinary refetch could
   * return the browser's cached copy, so an outdated terms version would come back.
   */
  const reload = useCallback(async () => {
    // A slower ordinary request must not land afterwards and undo this one.
    await queryClient.cancelQueries({ queryKey: QUERY_KEY });
    const fresh = await authApi.freshConfig();
    queryClient.setQueryData(QUERY_KEY, fresh);
    return fresh;
  }, [queryClient]);

  return { data, reload };
}
