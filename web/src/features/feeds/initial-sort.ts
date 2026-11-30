// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// Apart from utils.ts so the feed route's loader can use it without pulling
// DOMPurify, which utils.ts sets up when it loads, into the app's first load.
import type { SortType } from '@mochi/web'

/**
 * The sort a feed's posts open in: the feed's own, else the reader's default,
 * else by interest. Someone not signed in sees the newest first.
 */
export function initialSort(
  own: string | undefined,
  fallback: string,
  loggedIn: boolean
): SortType {
  return (loggedIn ? own || fallback || 'interests' : 'new') as SortType
}
