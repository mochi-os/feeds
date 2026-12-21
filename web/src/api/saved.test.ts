// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { FeedPost } from '@/types'
import { describe, expect, it, vi } from 'vitest'

const { post } = vi.hoisted(() => ({ post: vi.fn() }))

vi.mock('@mochi/web', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@mochi/web')>()),
  createAppClient: () => ({ get: vi.fn(), post, delete: vi.fn() }),
}))

import { refreshSnapshot } from './saved'

describe('refreshSnapshot', () => {
  // The refresh action replaces a stored copy and never saves a post, so the
  // stored copy it sends carries the content warning the Saved page reads.
  it('sends the post’s snapshot, warning included, to the refresh action', async () => {
    post.mockResolvedValue({ data: { saved: true } })
    const warned = {
      id: 'post-1',
      feedId: 'feed-1',
      body: 'Hello',
      warning: 'Spoilers',
      sensitive: true,
    } as unknown as FeedPost

    expect(await refreshSnapshot(warned)).toEqual({ saved: true })

    const [endpoint, body] = post.mock.calls[0]
    expect(endpoint).toBe('-/saved/refresh')
    expect(body.post).toBe('post-1')
    expect(JSON.parse(body.data)).toEqual(
      expect.objectContaining({
        id: 'post-1',
        warning: 'Spoilers',
        sensitive: true,
      })
    )
  })
})
