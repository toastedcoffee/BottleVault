// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { bottlesApi, type BottleQueryParams } from '../api/bottles.api';
import type { BottleCreateRequest, BottleUpdateRequest, BottleStatus } from '../types/bottle';

export function useBottles(params: BottleQueryParams = {}) {
  return useQuery({
    queryKey: ['bottles', params],
    queryFn: () => bottlesApi.list(params),
  });
}

export function useBottle(id: string) {
  return useQuery({
    queryKey: ['bottles', id],
    queryFn: () => bottlesApi.getById(id),
    enabled: !!id,
  });
}

export function useCreateBottle() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: (data: BottleCreateRequest) => bottlesApi.create(data),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['bottles'] });
    },
  });
}

export function useUpdateBottle() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: ({ id, data }: { id: string; data: BottleUpdateRequest }) =>
      bottlesApi.update(id, data),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['bottles'] });
    },
  });
}

export function useUpdateBottleStatus() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: ({ id, status }: { id: string; status: BottleStatus }) =>
      bottlesApi.updateStatus(id, status),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['bottles'] });
    },
  });
}

export function useDeleteBottle() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: (id: string) => bottlesApi.delete(id),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['bottles'] });
    },
  });
}

export function useUploadBottleImage() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: ({ id, file }: { id: string; file: File }) => bottlesApi.uploadImage(id, file),
    onSuccess: (_data, vars) => {
      void queryClient.invalidateQueries({ queryKey: ['bottles'] });
      void queryClient.invalidateQueries({ queryKey: ['bottle-image', vars.id] });
    },
  });
}

export function useDeleteBottleImage() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: (id: string) => bottlesApi.deleteImage(id),
    onSuccess: (_data, id) => {
      void queryClient.invalidateQueries({ queryKey: ['bottles'] });
      void queryClient.invalidateQueries({ queryKey: ['bottle-image', id] });
    },
  });
}
