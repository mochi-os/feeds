// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import {
  QueryClient,
  QueryClientProvider,
  type InfiniteData,
} from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { toast } from '@mochi/web'
import { act, renderHook, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { createReactionCounts } from '@/features/feeds/constants'
import { usePostActions } from './use-post-actions'

vi.mock('@/api/feeds', () => ({ feedsApi: { reactToPost: vi.fn() } }))

type Lists = InfiniteData<{ posts: FeedPost[] }>

const LIST = ['posts', 'f1', {}]
const ALL = ['posts', '__all__', {}]
const PAGE = ['feeds', 'single-post', 'f1', 'p1']

function post(id: string): FeedPost {
  return {
    id,
    feedId: 'f1',
    author: 'Feed',
    created: 0,
    body: id,
    reactions: createReactionCounts(),
    userReaction: null,
    comments: [],
    read: 0,
  }
}

function setup() {
  const client = new QueryClient()
  for (const key of [LIST, ALL]) {
    client.setQueryData<Lists>(key, {
      pages: [{ posts: [post('p1'), post('p2')] }],
      pageParams: [undefined],
    })
  }
  client.setQueryData(PAGE, { post: post('p1') })
  const { result } = renderHook(() => usePostActions(), {
    wrapper: ({ children }: { children: ReactNode }) => (
      <QueryClientProvider client={client}>
        <I18nProvider i18n={i18n}>{children}</I18nProvider>
      </QueryClientProvider>
    ),
  })
  const listed = (key: unknown[]) =>
    client.getQueryData<Lists>(key)!.pages.flatMap((page) => page.posts)
  return { client, result, listed }
}

describe('a reaction to a post', () => {
  let refuse: (error: unknown) => void
  beforeEach(() => {
    i18n.loadAndActivate({ locale: 'en', messages: {} })
    vi.mocked(feedsApi.reactToPost).mockReset()
    vi.mocked(feedsApi.reactToPost).mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          refuse = reject
        })
    )
  })

  it('shows on the click in every list and on the post page', async () => {
    const { client, result, listed } = setup()
    act(() => result.current.handlePostReaction('f1', 'p1', 'like'))

    await waitFor(() => expect(listed(LIST)[0].reactions.like).toBe(1))
    expect(listed(ALL)[0].userReaction).toBe('like')
    expect(
      client.getQueryData<{ post: FeedPost }>(PAGE)!.post.reactions.like
    ).toBe(1)
  })

  it('puts back only the reaction when refused, keeping what changed meanwhile', async () => {
    const error = vi.spyOn(toast, 'error')
    const { client, result, listed } = setup()
    act(() => result.current.handlePostReaction('f1', 'p1', 'like'))
    await waitFor(() => expect(listed(LIST)[0].reactions.like).toBe(1))

    // While the reaction is out: a read mark on scroll, and the next page.
    act(() => {
      client.setQueryData<Lists>(LIST, (lists) => ({
        pages: [
          {
            posts: lists!.pages[0].posts.map((item) =>
              item.id === 'p2' ? { ...item, read: 7 } : item
            ),
          },
          { posts: [post('p3')] },
        ],
        pageParams: [undefined, 'next'],
      }))
    })

    await act(async () => refuse({ response: { status: 403 } }))

    // THE POINT: the reaction goes back on its post alone; the page fetched
    // and the read mark made while it was out stay.
    await waitFor(() => expect(listed(LIST)[0].reactions.like).toBe(0))
    expect(listed(LIST)[0].userReaction).toBeNull()
    expect(listed(LIST).map((item) => item.id)).toEqual(['p1', 'p2', 'p3'])
    expect(listed(LIST)[1].read).toBe(7)
    expect(listed(ALL)[0].reactions.like).toBe(0)
    expect(
      client.getQueryData<{ post: FeedPost }>(PAGE)!.post.reactions.like
    ).toBe(0)
    expect(error).toHaveBeenCalledWith('Failed to update reaction')
  })
})
