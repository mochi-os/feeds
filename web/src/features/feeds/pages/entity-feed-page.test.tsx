// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { useFeedWebsocket } from '@/hooks'
import type { Feed, FeedPermissions, FeedPost } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { useAuthStore } from '@mochi/web'
import { act, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { useFeedsStore } from '@/stores/feeds-store'
import { prefetchPosts } from '@/hooks/use-infinite-posts'
import { newPostForm } from '@/features/feeds/components/new-post-part'
import { EntityFeedPage } from './entity-feed-page'

const state = vi.hoisted(() => ({
  get: vi.fn(),
  last: vi.fn(),
  /** The parts asked for once the page has settled. */
  preloaded: [] as unknown[],
}))

vi.mock('@/api/feeds', () => ({
  feedsApi: {
    get: state.get,
    clearNotifications: vi.fn().mockResolvedValue(undefined),
  },
}))
// The posts arrive in the page's shape already.
vi.mock('@/api/adapters', () => ({
  mapPosts: (posts?: unknown[]) => posts ?? [],
  mapFeedsToSummaries: (feeds: Feed[]) =>
    feeds.map((feed) => ({
      id: feed.id,
      name: feed.name,
      fingerprint: feed.fingerprint,
      unreadPosts: 0,
      isSubscribed: true,
    })),
}))
vi.mock('@/hooks/use-feeds-storage', () => ({ setLastFeed: state.last }))

vi.mock('@tanstack/react-router', () => ({
  useNavigate: () => vi.fn(),
  useRouter: () => ({ invalidate: vi.fn() }),
}))

vi.mock('@/hooks', async (original) => ({
  ...(await original<typeof import('@/hooks')>()),
  useFeedWebsocket: vi.fn(),
  useMarkAsRead: () => ({ markRead: vi.fn() }),
  usePostActions: () => ({ handlePostReaction: vi.fn() }),
  useCommentActions: () => ({}),
  useReadOnScroll: () => ({ observePost: vi.fn() }),
}))
vi.mock('../hooks', () => ({ usePostHandlers: () => ({}) }))
vi.mock('@/context/sidebar-context', () => ({
  useSidebarContext: () => ({ setFeedId: vi.fn(), openNewPostDialog: vi.fn() }),
}))
vi.mock('@/components/options-menu', () => ({ OptionsMenu: () => null }))
vi.mock('@/features/feeds/components/feed-gone', () => ({
  FeedGone: () => null,
}))
vi.mock('../components/feed-banner', () => ({ FeedBanner: () => null }))
vi.mock('../components/follow-button', () => ({ FollowButton: () => null }))
vi.mock('../components/feed-posts', () => ({
  FeedPosts: ({
    posts,
    onTagFilter,
  }: {
    posts: FeedPost[]
    onTagFilter?: (label: string) => void
  }) => (
    <ul>
      <li>
        <button type='button' onClick={() => onTagFilter?.('harbour')}>
          filter by harbour
        </button>
      </li>
      {posts.map((post) => (
        <li key={post.id}>{post.id}</li>
      ))}
    </ul>
  ),
}))

vi.mock('@mochi/web', async (original) => ({
  ...(await original<typeof import('@mochi/web')>()),
  PageHeader: ({ actions }: { actions?: ReactNode }) => (
    <header>{actions}</header>
  ),
  SortSelector: ({
    onValueChange,
  }: {
    onValueChange: (value: string) => void
  }) => (
    <button type='button' onClick={() => onValueChange('top')}>
      sort by top
    </button>
  ),
  LoadMoreTrigger: () => null,
  Main: ({ children }: { children: ReactNode }) => <main>{children}</main>,
  preloadWhenIdle: (part: unknown) => {
    state.preloaded.push(part)
    return () => {}
  },
}))

const feed = { id: 'f1', fingerprint: 'fp', name: 'Feed' } as Feed

beforeEach(() => {
  state.get.mockReset()
  state.get.mockResolvedValue({
    data: { posts: [{ id: 'p1' }], hasMore: false },
  })
  useAuthStore.setState({ isAuthenticated: true })
  useFeedsStore.setState({ defaultSort: '' })
  i18n.loadAndActivate({ locale: 'en', messages: {} })
})

describe('feed page', () => {
  it('shows the first page its loader started, without asking again', async () => {
    const queries = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    // As the loader asks: the page's own list, in the sort it opens in.
    const prefetched = prefetchPosts(queries, {
      feedId: 'f1',
      entityContext: true,
      sort: 'interests',
      unread: false,
    })
    await waitFor(() => expect(prefetched?.data).toBeDefined())

    render(
      <QueryClientProvider client={queries}>
        <I18nProvider i18n={i18n}>
          <EntityFeedPage feed={feed} prefetched={prefetched} />
        </I18nProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByText('p1')).toBeTruthy()
    await new Promise((resolve) => setTimeout(resolve, 20))
    expect(state.get).toHaveBeenCalledTimes(1)
  })
})

function open(permissions?: FeedPermissions) {
  const queries = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  })
  render(
    <QueryClientProvider client={queries}>
      <I18nProvider i18n={i18n}>
        <EntityFeedPage feed={feed} permissions={permissions} />
      </I18nProvider>
    </QueryClientProvider>
  )
}

// The New post dialog's form is asked for once the page settles only where
// New post can be pressed: a signed-in reader who can post to the feed.
describe('the new post form before any press', () => {
  const owner = { view: true, react: true, comment: true, manage: true }
  const reader = { view: true, react: true, comment: true, manage: false }

  beforeEach(() => {
    state.preloaded = []
  })

  it('is asked for on a feed its signed-in reader can post to', async () => {
    open(owner)
    expect(await screen.findByText('p1')).toBeTruthy()
    expect(state.preloaded).toEqual([newPostForm])
  })

  it('is not asked for by a reader who cannot post here', async () => {
    open(reader)
    expect(await screen.findByText('p1')).toBeTruthy()
    expect(state.preloaded).toEqual([])
  })

  it('is not asked for by a reader who is not signed in', async () => {
    useAuthStore.setState({ isAuthenticated: false })
    open(owner)
    expect(await screen.findByText('p1')).toBeTruthy()
    expect(state.preloaded).toEqual([])
  })
})

describe('the feed a reader opens', () => {
  beforeEach(() => {
    state.last.mockReset()
  })

  it('is not remembered: the app opens on the feed picked in its sidebar', async () => {
    open()
    expect(await screen.findByText('p1')).toBeTruthy()
    // THE POINT: a notification or a link opens this page, and must not
    // replace the reader's own pick.
    expect(state.last).not.toHaveBeenCalled()
  })
})

// A list read afresh holds the posts that waited behind the count, so they are
// no longer counted. One filtered by tag may lack them.
describe('the count of new posts', () => {
  const count = () => screen.queryByRole('button', { name: '1 new post' })

  it('stands under a tag filter, and ends once it is lifted or a new sort lists them', async () => {
    useFeedsStore.setState({
      setFeedSort: vi.fn().mockResolvedValue(undefined),
    })
    const pause = () => new Promise((resolve) => setTimeout(resolve, 20))
    const press = (name: string) =>
      userEvent.click(screen.getByRole('button', { name }))
    const arrive = async (post: string) => {
      await pause()
      act(() => vi.mocked(useFeedWebsocket).mock.lastCall?.[2]?.(post))
      expect(count()).toBeTruthy()
      await pause()
    }
    open()
    expect(await screen.findByText('p1')).toBeTruthy()
    // At the top, arrivals join the list rather than wait.
    const scroller = document.querySelector('.overflow-y-auto') as HTMLElement
    scroller.scrollTop = 500

    await arrive('w1')
    await press('filter by harbour')
    await waitFor(() =>
      expect(state.get).toHaveBeenLastCalledWith(
        'f1',
        expect.objectContaining({ tag: 'harbour' })
      )
    )
    expect(await screen.findByText('p1')).toBeTruthy()
    await pause()
    expect(count()).toBeTruthy()
    await press('harbour')
    await waitFor(() => expect(count()).toBeNull())

    await arrive('w2')
    await press('sort by top')
    await waitFor(() => expect(count()).toBeNull())
  })
})
