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
import type { FeedPost, FeedSummary } from '@/types'
import { useAuthStore } from '@mochi/web'
import { act, renderHook } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'
import { useMarkAsRead } from './use-mark-as-read'

vi.mock('@/api/feeds', () => ({ feedsApi: { postsRead: vi.fn() } }))

type Lists = InfiniteData<{ posts: FeedPost[] }>

function post(id: string, read = 0): FeedPost {
  return {
    id,
    feedId: 'feed',
    author: 'Feed',
    created: 0,
    body: id,
    reactions: {} as FeedPost['reactions'],
    comments: [],
    read,
  }
}

/** The hook, with a client whose one list holds `posts`. */
function render(...posts: FeedPost[]) {
  const client = new QueryClient()
  client.setQueryData<Lists>(['posts', 'feed', {}], {
    pages: [{ posts }],
    pageParams: [undefined],
  })
  const view = renderHook(() => useMarkAsRead('feed'), {
    wrapper: ({ children }: { children: ReactNode }) => (
      <QueryClientProvider client={client}>{children}</QueryClientProvider>
    ),
  })
  return { ...view, client }
}

const unread = () =>
  useFeedsStore.getState().feeds.find((feed) => feed.id === 'feed')?.unreadPosts

describe('useMarkAsRead', () => {
  beforeEach(() => {
    vi.mocked(feedsApi.postsRead).mockReset()
    vi.mocked(feedsApi.postsRead).mockResolvedValue(undefined)
    useFeedsStore.setState({
      feeds: [
        { id: 'feed', fingerprint: 'fp', name: 'Feed', unreadPosts: 5 },
      ] as FeedSummary[],
    })
  })

  afterEach(() => {
    useAuthStore.setState({ isAuthenticated: false })
  })

  it('sends the posts a signed-in reader saw', () => {
    useAuthStore.setState({ isAuthenticated: true })
    const view = render(post('post'))

    act(() => {
      view.result.current.markRead('post')
      view.result.current.flush()
    })

    expect(feedsApi.postsRead).toHaveBeenCalledWith('feed', ['post'])
    expect(unread()).toBe(4)
  })

  it('sends nothing for a visitor who is not signed in', () => {
    useAuthStore.setState({ isAuthenticated: false })
    const view = render(post('post'))

    act(() => {
      view.result.current.markRead('post')
      view.result.current.flush()
    })

    // THE POINT: the action refuses an anonymous caller, so asking it was a
    // request answered 401 for every batch of posts the visitor scrolled past.
    expect(feedsApi.postsRead).not.toHaveBeenCalled()
  })

  it('leaves the unread badge alone for a post that is read already', () => {
    useAuthStore.setState({ isAuthenticated: true })
    const view = render(post('old', 1700000000))

    act(() => {
      // Opening, or reacting to, a post read on an earlier visit.
      view.result.current.markRead('old', 'feed')
      view.result.current.flush()
    })

    expect(feedsApi.postsRead).not.toHaveBeenCalled()
    expect(unread()).toBe(5)
  })

  it('counts a post once however many callers name it, by fingerprint or id', () => {
    useAuthStore.setState({ isAuthenticated: true })
    const view = render(post('new'))

    act(() => {
      // Scrolled past (fingerprint) and reacted to (entity id) in one batch.
      view.result.current.markRead('new', 'fp')
      view.result.current.markRead('new', 'feed')
      view.result.current.flush()
    })

    expect(feedsApi.postsRead).toHaveBeenCalledTimes(1)
    expect(feedsApi.postsRead).toHaveBeenCalledWith('fp', ['new'])
    expect(unread()).toBe(4)
  })

  it('does not mark a post again once it has been sent', () => {
    useAuthStore.setState({ isAuthenticated: true })
    const view = render(post('new'))

    act(() => {
      view.result.current.markRead('new')
      view.result.current.flush()
    })
    act(() => {
      view.result.current.markRead('new')
      view.result.current.flush()
    })

    expect(feedsApi.postsRead).toHaveBeenCalledTimes(1)
    expect(unread()).toBe(4)
    const lists = view.client.getQueryData<Lists>(['posts', 'feed', {}])
    expect(lists?.pages[0].posts[0].read).toBeGreaterThan(0)
  })
})
