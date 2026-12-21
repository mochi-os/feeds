// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// A saved post's stored copy is brought up to date when the post is shown, so
// a copy saved before snapshots kept a content warning shows it on the Saved
// page.
import type { FeedPost, SavedItem } from '@/types'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const { list, refreshSnapshot } = vi.hoisted(() => ({
  list: vi.fn(),
  refreshSnapshot: vi.fn(),
}))

vi.mock('@/api/saved', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/api/saved')>()
  return {
    ...actual,
    savedApi: { ...actual.savedApi, list },
    refreshSnapshot,
  }
})

const { isSaved, loadSaved, refreshSaved, savedKey, savedOffered } =
  await import('./saved')
const { toSnapshot } = await import('@/api/saved')

const post = (id: string, extra: Partial<FeedPost> = {}) =>
  ({
    id,
    feedId: 'feed-1',
    author: 'Feed',
    created: 1,
    body: 'Hello',
    reactions: {},
    ...extra,
  }) as unknown as FeedPost

// The server writes a stored snapshot's keys in its own order.
const stored = (snapshot: object): SavedItem => ({
  post: Object.fromEntries(
    Object.entries(JSON.parse(JSON.stringify(snapshot))).reverse()
  ) as unknown as SavedItem['post'],
  created: 2,
})

async function saved(...items: SavedItem[]) {
  list.mockResolvedValue({ saved: items, total: items.length })
  await loadSaved()
}

describe('refreshSaved', () => {
  beforeEach(() => {
    list.mockReset()
    refreshSnapshot.mockReset()
    refreshSnapshot.mockResolvedValue({ saved: true })
  })

  it('sends the post when its stored copy lacks what the post now carries', async () => {
    await saved(stored(toSnapshot(post('a'))))
    const warned = post('a', { warning: 'Spoilers', sensitive: true })

    refreshSaved(warned)

    expect(refreshSnapshot).toHaveBeenCalledTimes(1)
    expect(refreshSnapshot).toHaveBeenCalledWith(warned)
  })

  it('sends nothing when the stored copy is the post as shown, in any key order', async () => {
    const shown = post('b', { warning: 'Spoilers' })
    await saved(stored(toSnapshot(shown)))

    refreshSaved(shown)

    expect(refreshSnapshot).not.toHaveBeenCalled()
  })

  it('sends nothing for a post that is not saved', async () => {
    await saved(stored(toSnapshot(post('c'))))

    refreshSaved(post('other', { warning: 'Spoilers' }))

    expect(refreshSnapshot).not.toHaveBeenCalled()
  })

  // A post another feed relays under a saved post's id is not that post: its
  // copy must not overwrite the one saved from the first feed.
  it("sends nothing for another feed's post that shares a saved post's id", async () => {
    await saved(stored(toSnapshot(post('e'))))

    refreshSaved(post('e', { feedId: 'feed-2', body: 'A hostile copy' }))

    expect(refreshSnapshot).not.toHaveBeenCalled()
  })

  it('sends each version of a post once, and again after a failure', async () => {
    await saved(stored(toSnapshot(post('d'))))
    const warned = post('d', { warning: 'Spoilers' })

    refreshSnapshot.mockRejectedValueOnce(new Error('offline'))
    refreshSaved(warned)
    await vi.waitFor(() => expect(refreshSnapshot).toHaveBeenCalledTimes(1))
    // The failure is settled before the post is shown again.
    await new Promise((resolve) => setTimeout(resolve, 0))

    refreshSaved(warned)
    refreshSaved(warned)
    expect(refreshSnapshot).toHaveBeenCalledTimes(2)
  })
})

// Saved posts are a signed-in reader's own list, kept by the app's actions,
// which a domain routed to one feed does not answer.
describe('savedOffered', () => {
  it('offers saved posts to a signed-in reader on the server', () => {
    expect(savedOffered(true)).toBe(true)
  })

  it('offers nothing to a visitor', () => {
    expect(savedOffered(false)).toBe(false)
  })

  it('offers nothing on a domain routed to one feed', () => {
    const meta = document.createElement('meta')
    meta.name = 'mochi:domain'
    meta.content = 'feed.example'
    document.head.appendChild(meta)
    try {
      expect(savedOffered(true)).toBe(false)
    } finally {
      meta.remove()
    }
  })
})

// A saved post is known by its feed and its id: two feeds' posts sharing an
// id are two saved posts.
describe('isSaved', () => {
  it('keys a saved post on its feed and its id', async () => {
    await saved(stored(toSnapshot(post('f'))))

    expect(isSaved(savedKey('feed-1', 'f'))).toBe(true)
    expect(isSaved(savedKey('feed-2', 'f'))).toBe(false)
  })
})
