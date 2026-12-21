// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useMemo } from 'react'
import {
  QueryClient,
  QueryClientProvider,
  useQuery,
  type InfiniteData,
} from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { toast } from '@mochi/web'
import { act, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'
import { FeedsListPage } from './feeds-list-page'

type Lists = InfiniteData<{ posts: FeedPost[] }>

// Held at module level: the page buckets these on every change of identity.
const { feeds, KEY, held } = vi.hoisted(() => ({
  feeds: [{ id: 'f1', name: 'News', unreadPosts: 3, isSubscribed: true }],
  // The All feeds list, as the page's infinite query holds it in the cache.
  KEY: ['posts', '__all__', { unread: false }],
  held: {
    reload: (() => Promise.resolve()) as () => Promise<void>,
    filter: 'all',
  },
}))

vi.mock('@/api/feeds', () => ({
  feedsApi: {
    readAllAggregate: vi.fn(),
    clearAllNotifications: vi.fn().mockResolvedValue(undefined),
  },
}))
vi.mock('@mochi/web', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@mochi/web')>()
  const user = { isAuthenticated: true, identity: 'u1', name: 'User' }
  return {
    ...actual,
    useAuthStore: (select: (state: typeof user) => unknown) => select(user),
    useShellStorage: () => [held.filter, vi.fn()],
  }
})
vi.mock('@/hooks', () => ({
  useFeeds: () => ({
    feeds,
    isLoadingFeeds: false,
    refreshFeedsFromApi: async () => {},
    userId: 'u1',
    error: null,
    hasAi: false,
  }),
  // The list as the cache holds it, as the real hook reads it.
  useInfinitePosts: () => {
    const { data } = useQuery<Lists>({
      queryKey: KEY,
      queryFn: () => new Promise<Lists>(() => {}),
      staleTime: Infinity,
    })
    // One array per answer, as the real hook memoises it: the page re-buckets
    // on every new one.
    const posts = useMemo(
      () => data?.pages.flatMap((page) => page.posts) ?? [],
      [data]
    )
    return {
      posts,
      isLoading: false,
      error: null,
      hasNextPage: false,
      fetchNextPage: vi.fn(),
      isFetchingNextPage: false,
      refetch: async () => {},
      reload: () => held.reload(),
      seen: undefined,
    }
  },
  useFeedsWebsocket: () => {},
  useMarkAsRead: () => ({ markRead: vi.fn() }),
  useReadOnScroll: () => ({ observePost: vi.fn() }),
  usePostActions: () => ({ handlePostReaction: vi.fn() }),
  useCommentActions: () => ({}),
}))
vi.mock('../hooks', () => ({ usePostHandlers: () => ({}) }))
vi.mock('@/context/sidebar-context', () => ({
  useSidebarContext: () => ({
    openCreateFeedDialog: vi.fn(),
  }),
}))
vi.mock('@/hooks/use-feeds-storage', () => ({ setLastFeed: vi.fn() }))
vi.mock('@/components/options-menu', () => ({ OptionsMenu: () => null }))
vi.mock('../components/inline-feed-search', () => ({
  InlineFeedSearch: () => null,
}))
vi.mock('../components/recommended-feeds', () => ({
  RecommendedFeeds: () => null,
}))
// Each post as its id and whether it reads as read.
vi.mock('../components/feed-posts', () => ({
  FeedPosts: ({ posts }: { posts: FeedPost[] }) => (
    <ul>
      {posts.map((post) => (
        <li key={post.id}>
          {post.id} {post.read ? 'read' : 'unread'}
        </li>
      ))}
    </ul>
  ),
}))

const badge = () =>
  useFeedsStore.getState().feeds.find((feed) => feed.id === 'f1')?.unreadPosts

async function markAllRead() {
  const user = userEvent.setup()
  // The header draws its actions once per layout.
  await user.click(screen.getAllByRole('button', { name: /^(All|Unread)$/ })[0])
  await user.click(
    await screen.findByRole('menuitem', { name: 'Mark all read' })
  )
}

/** A client whose All feeds list holds one unread post. */
function client(): QueryClient {
  const queryClient = new QueryClient()
  queryClient.setQueryData<Lists>(KEY, {
    pages: [
      {
        posts: [{ id: 'p1', feedId: 'f1', read: 0 } as FeedPost],
      },
    ],
    pageParams: [undefined],
  })
  return queryClient
}

function show(queryClient: QueryClient) {
  render(
    <QueryClientProvider client={queryClient}>
      <I18nProvider i18n={i18n}>
        <FeedsListPage />
      </I18nProvider>
    </QueryClientProvider>
  )
}

const cached = (queryClient: QueryClient) =>
  queryClient.getQueryData<Lists>(KEY)!.pages[0].posts[0]

// Mark all read clears the badges and posts on the click. A refusal puts
// back what it cleared, adding the counts back so a post that arrived
// meanwhile still counts.
describe('FeedsListPage Mark all read', () => {
  let refuse: (error: unknown) => void
  let accept: () => void
  beforeEach(() => {
    vi.restoreAllMocks()
    held.reload = () => Promise.resolve()
    held.filter = 'all'
    useFeedsStore.setState({
      feeds: [{ id: 'f1', unreadPosts: 3 }] as never,
    })
    vi.mocked(feedsApi.readAllAggregate).mockReturnValue(
      new Promise((resolve, reject) => {
        refuse = reject
        accept = () => resolve({ read: 0 })
      })
    )
  })

  it('marks the posts read in the cache the list is rebuilt from', async () => {
    const queryClient = client()
    show(queryClient)
    expect(await screen.findByText('p1 unread')).toBeInTheDocument()

    await markAllRead()
    // THE POINT: the cache says read, so a later page, a websocket frame or
    // a reaction, each of which rebuilds the list from it, keeps the mark,
    // and the scroll observer does not mark the post a second time.
    await waitFor(() => expect(cached(queryClient).read).toBeGreaterThan(0))
    expect(await screen.findByText('p1 read')).toBeInTheDocument()

    accept()
    await waitFor(() => expect(cached(queryClient).read).toBeGreaterThan(0))
  })

  it('asks for the unread list again once the server has marked everything', async () => {
    const reload = vi.fn(() => Promise.resolve())
    held.reload = reload
    held.filter = 'unread'
    const queryClient = client()
    // An unread list of another view, held for later.
    queryClient.setQueryData<Lists>(['posts', 'f1', { unread: true }], {
      pages: [{ posts: [{ id: 'p1', feedId: 'f1', read: 0 } as FeedPost] }],
      pageParams: [undefined],
    })
    show(queryClient)
    expect(await screen.findByText('p1 unread')).toBeInTheDocument()

    await markAllRead()
    expect(reload).not.toHaveBeenCalled()
    await act(async () => accept())

    // THE POINT: the list on screen is asked for as it now is, all caught
    // up, and the unread lists held for later are dropped.
    await waitFor(() => expect(reload).toHaveBeenCalledTimes(1))
    expect(
      queryClient.getQueryData(['posts', 'f1', { unread: true }])
    ).toBeUndefined()
  })

  it('clears at once and puts back the count and posts when refused', async () => {
    const error = vi.spyOn(toast, 'error')
    const queryClient = client()
    show(queryClient)
    expect(await screen.findByText('p1 unread')).toBeInTheDocument()

    await markAllRead()
    expect(await screen.findByText('p1 read')).toBeInTheDocument()
    expect(badge()).toBe(0)

    // A new post arrives over the socket while the request is out.
    useFeedsStore.getState().adjustUnread('f1', 1)

    refuse({ response: { status: 500 } })
    expect(await screen.findByText('p1 unread')).toBeInTheDocument()
    expect(cached(queryClient).read).toBe(0)
    expect(badge()).toBe(4)
    await waitFor(() =>
      expect(error).toHaveBeenCalledWith('Failed to mark all as read')
    )
  })
})
