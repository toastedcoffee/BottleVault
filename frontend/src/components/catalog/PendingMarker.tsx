// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee

/**
 * Shown beside a catalog row the caller added that is not yet approved (pending or
 * rejected): nobody else can see it until it is reviewed.
 */
export default function PendingMarker() {
  return <span className="block text-xs text-text-mid">Only visible to you until reviewed</span>;
}
