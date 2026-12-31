// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { useQueryClient, type InfiniteData } from '@tanstack/react-query'
import {
  useCommentActions,
  useFeeds,
  useFeedsWebsocket,
  useInfinitePosts,
  useMarkAsRead,
  usePostActions,
  useReadOnScroll,
} from '@/hooks'
import type { FeedPermissions, FeedPost, ReactionId } from '@/types'
import { plural } from '@lingui/core/macro'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Main,
  Button,
  usePageTitle,
  EmptyState,
  ListSkeleton,
  LoadMoreTrigger,
  EntityOnboardingEmptyState,
  PageHeader,
  type SortType,
  SortSelector,
  NewItemsAction,
  usePendingItems,
  useMergeOnScrollTop,
  GeneralError,
  toast,
  getErrorMessage,
  useAuthStore,
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
  type MentionUser,
} from '@mochi/web'
import {
  ArrowRight,
  Check,
  CheckCheck,
  ChevronDown,
  Eye,
  EyeOff,
  Plus,
  Rss,
} from 'lucide-react'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'
import { useSidebarContext } from '@/context/sidebar-context'
import { patchCachedPost } from '@/hooks/posts-cache'
import type { FeedsAnswer } from '@/hooks/use-feeds'
import { useReadFilter } from '@/hooks/use-read-filter'
import { OptionsMenu } from '@/components/options-menu'
import { FeedPosts } from '../components/feed-posts'
import { InlineFeedSearch } from '../components/inline-feed-search'
import { RecommendedFeeds } from '../components/recommended-feeds'
import { TagFilter } from '../components/tag-filter'
import { usePostHandlers } from '../hooks'
import { inListedOrder, sectionErrorFrom } from '../utils'

interface FeedsListPageProps {
  loaderError?: string | null
  onRetryLoader?: () => void
  /** The feed list the route loader fetched, so the page need not ask again. */
  initial?: FeedsAnswer
}

export function FeedsListPage({
  loaderError,
  onRetryLoader,
  initial,
}: FeedsListPageProps) {
  const { t } = useLingui()
  const [postsByFeed, setPostsByFeed] = useState<Record<string, FeedPost[]>>({})
  const [commentDrafts, setCommentDrafts] = useState<Record<string, string>>({})
  // The people picked in each draft, held with the draft (FeedPosts).
  const [commentPicks, setCommentPicks] = useState<
    Record<string, MentionUser[]>
  >({})
  const [activeTag, setActiveTag] = useState<string | undefined>(undefined)
  const isLoggedIn = useAuthStore((state) => state.isAuthenticated)
  const currentUserId = useAuthStore((state) => state.identity)
  const currentUserName = useAuthStore((state) => state.name)
  const [readFilter, setReadFilter] = useReadFilter()
  const storeFeeds = useFeedsStore((state) => state.feeds)
  const storeRefresh = useFeedsStore((state) => state.refresh)
  const setUnread = useFeedsStore((state) => state.setUnread)
  const adjustUnread = useFeedsStore((state) => state.adjustUnread)
  const defaultSort = useFeedsStore((state) => state.defaultSort)
  const setDefaultSort = useFeedsStore((state) => state.setDefaultSort)
  const sort: SortType = (
    isLoggedIn ? defaultSort || 'interests' : 'new'
  ) as SortType
  const setSort = useCallback(
    (value: SortType) => {
      void setDefaultSort(value)
    },
    [setDefaultSort]
  )

  const { feeds, isLoadingFeeds, refreshFeedsFromApi, userId, error, hasAi } =
    useFeeds({
      onPostsLoaded: setPostsByFeed,
      initial,
    })

  // Refresh both local state and Zustand store (sidebar) together
  const refreshFeedsAndStore = useCallback(async () => {
    await refreshFeedsFromApi()
    void storeRefresh()
  }, [refreshFeedsFromApi, storeRefresh])

  // When store feeds change (e.g., subscribe from layout's search dialog),
  // refresh local feeds so posts load for newly subscribed feeds
  const prevStoreFeedCount = useRef(0)
  useEffect(() => {
    if (
      prevStoreFeedCount.current > 0 &&
      storeFeeds.length !== prevStoreFeedCount.current
    ) {
      void refreshFeedsFromApi()
    }
    prevStoreFeedCount.current = storeFeeds.length
  }, [storeFeeds.length, refreshFeedsFromApi])

  // The "All feeds" aggregate is served by a single server-paginated endpoint
  // (posts merged across every subscribed feed in one indexed query). Its output
  // is bucketed by feed into postsByFeed below, so the existing per-feed action
  // handlers keep working unchanged — mirroring the single-feed page's model.
  const {
    posts: aggregatePosts,
    isLoading: isLoadingPosts,
    error: postsError,
    hasNextPage,
    fetchNextPage,
    isFetchingNextPage,
    asked,
    refetch: refetchAggregate,
    reload: reloadAggregate,
    seen,
  } = useInfinitePosts({
    feedId: null,
    aggregate: true,
    tag: activeTag,
    sort,
    unread: readFilter === 'unread',
    enabled: isLoggedIn,
  })

  // Any single-feed "refresh" (post created/deleted, websocket reveal) just
  // refetches the whole aggregate; the feedId/options arguments are ignored.
  const loadPostsForFeed = useCallback(
    async (_feedId?: string, _options?: unknown) => {
      await refetchAggregate()
    },
    [refetchAggregate]
  )

  const { openCreateFeedDialog } = useSidebarContext()

  usePageTitle(t`Feeds`)

  // Opening All feeds clears every feed's notifications, as opening one feed
  // clears its own.
  useEffect(() => {
    if (isLoggedIn) {
      // Best-effort: a failure here (network, 401 during shell init) must not
      // surface as an unhandled rejection.
      void feedsApi.clearAllNotifications().catch(() => {})
    }
  }, [isLoggedIn])

  const subscribedFeeds = useMemo(
    () => feeds.filter((feed) => feed.isSubscribed || feed.isOwner),
    [feeds]
  )

  // Fallback per-feed permissions for the aggregate, used only when the server
  // did not stamp a post with its own feed's access. The aggregate endpoint now
  // returns per-post `permissions` computed from each feed's access rules
  // (#152), so this fallback should rarely apply; it grants react/comment only
  // conservatively (manage tracks ownership).
  const permissionsByFeed = useMemo(() => {
    const map: Record<string, FeedPermissions> = {}
    for (const feed of subscribedFeeds) {
      map[feed.id] = {
        view: true,
        react: !!feed.isOwner,
        comment: !!feed.isOwner,
        manage: !!feed.isOwner,
      }
    }
    return map
  }, [subscribedFeeds])

  // Bucket the flat aggregate list by feed into postsByFeed so the existing
  // per-feed handlers and the allPosts merge below work unchanged. Reactions,
  // read marks and Mark all read are written into the ['posts'] query cache by
  // their handlers, so they survive this re-sync when a later page is fetched.
  useEffect(() => {
    const grouped: Record<string, FeedPost[]> = {}
    for (const post of aggregatePosts) {
      ;(grouped[post.feedId] ??= []).push(post)
    }
    setPostsByFeed(grouped)
  }, [aggregatePosts])

  const sectionError = useMemo(
    () => sectionErrorFrom(postsError, t`Unable to load posts right now.`),
    [postsError, t]
  )
  const retrySectionPostsLoad = useCallback(() => {
    void refetchAggregate()
  }, [refetchAggregate])

  // Set of subscribed feed IDs for inline search
  const subscribedFeedSearchIds = useMemo(
    () =>
      new Set(
        subscribedFeeds.flatMap((f) =>
          [f.id, f.fingerprint].filter((x): x is string => !!x)
        )
      ),
    [subscribedFeeds]
  )

  // Count real-time new posts in the page header instead of injecting them
  // while the user is reading the aggregate timeline. A list asked for since,
  // in another order say, has them in it; one filtered by tag may not.
  const newPosts = usePendingItems(activeTag ? undefined : asked)
  const scrollRef = useRef<HTMLDivElement>(null)
  const handleShowNewPosts = useCallback(() => {
    newPosts.clear()
    scrollRef.current?.scrollTo({ top: 0, behavior: 'smooth' })
    // Reload the aggregate from the top so the queued posts merge in order.
    void reloadAggregate()
    void refreshFeedsAndStore()
  }, [newPosts, reloadAggregate, refreshFeedsAndStore])

  // Auto-reveal pending posts when the user is (or returns) to the top of the
  // scroll container. Items that arrive while already at the top merge
  // immediately; otherwise the count stays until clicked or the user scrolls
  // up.
  useMergeOnScrollTop({
    scrollRef,
    active: newPosts.count > 0,
    onMerge: handleShowNewPosts,
  })

  // Connect to WebSockets for all subscribed feeds for real-time updates. When
  // a feed as a whole changes the timeline reloads, queued posts included, so
  // they are no longer counted.
  useFeedsWebsocket(
    subscribedFeeds,
    userId,
    undefined,
    (postId, feedId) => {
      // A post/create can arrive for a post the timeline already shows — RSS
      // ingestion inserts the row immediately but defers the event until AI
      // tagging completes, so a load in between sees the post before its
      // event. Counting it would show a phantom "1 new post" in the header.
      if (postId && aggregatePosts.some((post) => post.id === postId)) return
      newPosts.add(postId, feedId)
    },
    () => void newPosts.clear()
  )

  // Read tracking (multi-feed: null feedId, resolved per-post via data-feed-id attribute)
  const { markRead: rawMarkRead } = useMarkAsRead(null)
  const markRead = useCallback(
    (postId: string, feedId?: string) => {
      rawMarkRead(postId, feedId)
      if (feedId) {
        setPostsByFeed((current) => {
          // postsByFeed is keyed by feed.id (entity id); feedId here may be a
          // fingerprint (data-feed-id prefers fingerprint). Try direct lookup,
          // then walk current to find the bucket containing this post.
          let key = feedId
          let posts = current[key]
          if (!posts) {
            for (const k of Object.keys(current)) {
              if (current[k].some((p) => p.id === postId)) {
                key = k
                posts = current[k]
                break
              }
            }
          }
          if (!posts) return current
          const idx = posts.findIndex((p) => p.id === postId)
          if (idx === -1 || posts[idx].read) return current
          const updated = [...posts]
          updated[idx] = { ...updated[idx], read: Date.now() }
          return { ...current, [key]: updated }
        })
      }
    },
    [rawMarkRead, setPostsByFeed]
  )
  const { observePost } = useReadOnScroll(markRead, seen)

  const allPosts = useMemo(() => {
    const posts: FeedPost[] = []
    for (const feed of subscribedFeeds) {
      const feedPosts = postsByFeed[feed.id] ?? []
      const feedPermissions = permissionsByFeed[feed.id]
      posts.push(
        ...feedPosts.map((post) => ({
          ...post,
          isOwner: feed.isOwner,
          // Prefer the server's per-post permissions; the local map is only a
          // conservative fallback when the server did not stamp one (#152).
          permissions: post.permissions ?? feedPermissions,
        }))
      )
    }

    // The buckets lose the order the server gave; take it back from the list.
    return inListedOrder(posts, aggregatePosts)
  }, [subscribedFeeds, postsByFeed, permissionsByFeed, aggregatePosts])
  const sortOptions: SortType[] = useMemo(() => {
    const opts: SortType[] = []
    if (hasAi) opts.push('ai')
    opts.push('interests', 'new', 'hot', 'top')
    return opts
  }, [hasAi])

  // Render the server's unread set as returned; no client-side re-filter on
  // `read`, which would drop posts the moment the read-on-scroll sweep marks
  // them.
  const isLoadingSubscribedPosts =
    subscribedFeeds.length > 0 && allPosts.length === 0 && isLoadingPosts

  const { handlePostReaction } = usePostActions()

  const {
    handleAddComment,
    handleReplyToComment,
    handleRetryComment,
    handleCommentReaction,
    commentProgress,
  } = useCommentActions({
    setPostsByFeed,
    currentUserId,
    currentUserName,
    commentDrafts,
    setCommentDrafts,
    loadPostsForFeed,
  })

  // Use the shared post handlers hook
  const {
    handleEditPost,
    editProgress,
    handleDeletePost,
    handleEditComment,
    handleDeleteComment,
  } = usePostHandlers({
    onRefresh: loadPostsForFeed,
  })

  // Wrap interaction handlers to also mark the post as read
  const handlePostReactionAndRead = useCallback(
    (feedId: string, postId: string, reaction: ReactionId | '') => {
      markRead(postId, feedId)
      handlePostReaction(feedId, postId, reaction)
    },
    [handlePostReaction, markRead]
  )

  // Each passes its arguments on whole, the account to answer from among
  // them, so none is lost on the way to the request.
  const handleAddCommentAndRead = useCallback(
    (...args: Parameters<typeof handleAddComment>) => {
      const [feedId, postId] = args
      markRead(postId, feedId)
      return handleAddComment(...args)
    },
    [handleAddComment, markRead]
  )

  const handleReplyAndRead = useCallback(
    (...args: Parameters<typeof handleReplyToComment>) => {
      const [feedId, postId] = args
      markRead(postId, feedId)
      return handleReplyToComment(...args)
    },
    [handleReplyToComment, markRead]
  )

  const handleCommentReactionAndRead = useCallback(
    (
      feedId: string,
      postId: string,
      commentId: string,
      reaction: ReactionId | ''
    ) => {
      markRead(postId, feedId)
      handleCommentReaction(feedId, postId, commentId, reaction)
    },
    [handleCommentReaction, markRead]
  )

  // Interest adjustment — use first subscribed feed as context (interest is user-global)
  const defaultFeedFp =
    subscribedFeeds[0]?.fingerprint ?? subscribedFeeds[0]?.id ?? ''
  const handleInterestUp = useCallback(
    async (qidOrLabel: string, isLabel?: boolean) => {
      if (!defaultFeedFp) return
      try {
        await feedsApi.adjustTagInterest(
          defaultFeedFp,
          qidOrLabel,
          'up',
          isLabel
        )
        toast.success(t`Interest boosted`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to adjust interest`))
      }
    },
    [defaultFeedFp, t]
  )
  const handleInterestDown = useCallback(
    async (qidOrLabel: string, isLabel?: boolean) => {
      if (!defaultFeedFp) return
      try {
        await feedsApi.adjustTagInterest(
          defaultFeedFp,
          qidOrLabel,
          'down',
          isLabel
        )
        toast.success(t`Interest reduced`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to adjust interest`))
      }
    },
    [defaultFeedFp, t]
  )

  const handleInterestRemove = useCallback(
    async (qid: string) => {
      if (!defaultFeedFp) return
      try {
        await feedsApi.adjustTagInterest(defaultFeedFp, qid, 'remove')
        toast.success(t`Interest removed`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to remove interest`))
      }
    },
    [defaultFeedFp, t]
  )

  const queryClient = useQueryClient()
  const handleTagAdded = useCallback(
    async (feedId: string, postId: string, label: string) => {
      try {
        const tag = await feedsApi.addPostTag(feedId, postId, label)
        const add = (p: FeedPost) => ({ ...p, tags: [...(p.tags || []), tag] })
        setPostsByFeed((current) => {
          const updated: typeof current = {}
          for (const key of Object.keys(current)) {
            updated[key] = current[key].map((p) =>
              p.id === postId ? add(p) : p
            )
          }
          return updated
        })
        // The buckets are rebuilt from the query cache on the next page or
        // refetch, so the tag goes there too.
        patchCachedPost(queryClient, postId, add)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to add tag`))
        throw error
      }
    },
    [queryClient, t]
  )

  const handleTagFilter = useCallback((label: string) => {
    setActiveTag((current) => (current === label ? undefined : label))
  }, [])

  const handleMarkAllRead = useCallback(async () => {
    // Badges and posts show read on the click. The marks go into the ['posts']
    // caches, which the page rebuilds its lists from, so a later page, a
    // websocket frame or a reaction does not undo them and the scroll observer
    // does not mark them again. A refusal puts back only what this marked, so
    // posts loaded meanwhile are left as they are, and adds the counts back
    // rather than setting them, so new posts still count.
    const now = Date.now()
    const counts = subscribedFeeds.map(
      (feed) => [feed.id, feed.unreadPosts] as const
    )
    const marked = new Set<string>()
    for (const feed of subscribedFeeds) setUnread(feed.id, 0)
    const mark = (change: (post: FeedPost) => FeedPost) =>
      queryClient.setQueriesData<InfiniteData<{ posts: FeedPost[] }>>(
        { queryKey: ['posts'] },
        (lists) =>
          lists?.pages
            ? {
                ...lists,
                pages: lists.pages.map((page) => ({
                  ...page,
                  posts: page.posts.map(change),
                })),
              }
            : lists
      )
    mark((post) => {
      if (post.read) return post
      marked.add(post.id)
      return { ...post, read: now }
    })
    try {
      // One class-level request marks every subscribed/owned feed read, instead
      // of a per-feed fan-out (#176).
      await feedsApi.readAllAggregate()
      // The unread lists held for later no longer say what is unread, and the
      // one on screen is asked for as it now is: all caught up.
      queryClient.removeQueries({
        queryKey: ['posts'],
        predicate: (query) =>
          (query.queryKey[2] as { unread?: boolean } | undefined)?.unread ===
            true && query.getObserversCount() === 0,
      })
      if (readFilter === 'unread') void reloadAggregate()
      toast.success(t`All marked as read`)
    } catch (error) {
      for (const [id, count] of counts) adjustUnread(id, count)
      mark((post) =>
        marked.has(post.id) && post.read === now ? { ...post, read: 0 } : post
      )
      toast.error(getErrorMessage(error, t`Failed to mark all as read`))
    }
  }, [
    subscribedFeeds,
    setUnread,
    adjustUnread,
    queryClient,
    readFilter,
    reloadAggregate,
    t,
  ])

  useEffect(() => {
    void refreshFeedsFromApi()
  }, [refreshFeedsFromApi])

  // Posts are loaded by the aggregate infinite query (useInfinitePosts above) —
  // one server-paginated request across all subscribed feeds, not a per-feed
  // fan-out — so there's no per-feed load effect here.

  return (
    <>
      <PageHeader
        title={t`Feeds`}
        icon={<Rss className='size-4 md:size-5' />}
        actions={
          <>
            <NewItemsAction
              count={newPosts.count}
              onClick={handleShowNewPosts}
              label={plural(newPosts.count, {
                one: '# new post',
                other: '# new posts',
              })}
            />
            {isLoggedIn && (
              <DropdownMenu>
                <DropdownMenuTrigger asChild>
                  <Button variant='ghost' size='sm'>
                    {readFilter === 'unread' ? (
                      <EyeOff className='me-1 size-3.5' />
                    ) : (
                      <Eye className='me-1 size-3.5' />
                    )}
                    {readFilter === 'unread' ? (
                      <Trans>Unread</Trans>
                    ) : (
                      <Trans>All</Trans>
                    )}
                    <ChevronDown className='ms-1 size-3' />
                  </Button>
                </DropdownMenuTrigger>
                <DropdownMenuContent align='end'>
                  <DropdownMenuItem onSelect={() => setReadFilter('all')}>
                    <Eye className='size-4' />
                    <Trans>All</Trans>
                    {readFilter === 'all' && (
                      <Check className='ms-auto size-3.5' />
                    )}
                  </DropdownMenuItem>
                  <DropdownMenuItem onSelect={() => setReadFilter('unread')}>
                    <EyeOff className='size-4' />
                    <Trans>Unread</Trans>
                    {readFilter === 'unread' && (
                      <Check className='ms-auto size-3.5' />
                    )}
                  </DropdownMenuItem>
                  <DropdownMenuSeparator />
                  <DropdownMenuItem onSelect={handleMarkAllRead}>
                    <CheckCheck className='size-4' />
                    <Trans>Mark all read</Trans>
                  </DropdownMenuItem>
                </DropdownMenuContent>
              </DropdownMenu>
            )}
            {isLoggedIn && (
              <SortSelector
                value={sort}
                onValueChange={setSort}
                options={sortOptions}
              />
            )}
          </>
        }
        menuAction={<OptionsMenu showRss />}
      />
      <Main fixed>
        <div
          ref={scrollRef}
          className='flex flex-1 flex-col gap-4 overflow-y-auto'
        >
          {loaderError ? (
            <div className='mb-4'>
              <GeneralError
                error={new Error(loaderError)}
                reset={onRetryLoader}
                minimal
                mode='inline'
              />
            </div>
          ) : null}
          {error ? (
            <div className='mb-4'>
              <GeneralError
                error={error}
                reset={refreshFeedsFromApi}
                minimal
                mode='inline'
              />
            </div>
          ) : null}
          {sectionError ? (
            <div className='mb-4'>
              <GeneralError
                error={sectionError}
                reset={retrySectionPostsLoad}
                minimal
                mode='inline'
              />
            </div>
          ) : null}

          {isLoadingFeeds ? (
            <ListSkeleton count={3} />
          ) : (
            <div className='space-y-6'>
              {subscribedFeeds.length === 0 ? (
                <EntityOnboardingEmptyState
                  icon={Rss}
                  title={t`Feeds`}
                  description={t`You have no feeds yet.`}
                  searchSlot={
                    <InlineFeedSearch
                      subscribedIds={subscribedFeedSearchIds}
                      onRefresh={() => void refreshFeedsAndStore()}
                    />
                  }
                  primaryActionSlot={
                    <Button variant='outline' onClick={openCreateFeedDialog}>
                      <Plus className='me-2 h-4 w-4' />
                      <Trans>Create a new feed</Trans>
                    </Button>
                  }
                  secondarySlot={
                    <RecommendedFeeds
                      subscribedIds={subscribedFeedSearchIds}
                      onSubscribe={() => void refreshFeedsAndStore()}
                    />
                  }
                />
              ) : isLoadingSubscribedPosts ? (
                <ListSkeleton count={3} />
              ) : allPosts.length === 0 ? (
                <div className='py-12'>
                  <EmptyState
                    icon={readFilter === 'unread' ? CheckCheck : Rss}
                    title={
                      readFilter === 'unread'
                        ? t`All caught up`
                        : t`No posts yet`
                    }
                  >
                    {readFilter === 'unread' && (
                      <Button
                        variant='outline'
                        onClick={() => setReadFilter('all')}
                      >
                        <ArrowRight className='size-4' />
                        <Trans>View all posts</Trans>
                      </Button>
                    )}
                  </EmptyState>
                </div>
              ) : (
                <>
                  {activeTag && (
                    <TagFilter
                      tag={activeTag}
                      onClear={() => setActiveTag(undefined)}
                    />
                  )}
                  <FeedPosts
                    posts={allPosts}
                    isFetchingNextPage={isFetchingNextPage}
                    commentDrafts={commentDrafts}
                    onDraftChange={(postId: string, value: string) =>
                      setCommentDrafts((prev) => ({ ...prev, [postId]: value }))
                    }
                    commentPicks={commentPicks}
                    onPicksChange={(postId, picked) =>
                      setCommentPicks((prev) => ({ ...prev, [postId]: picked }))
                    }
                    onAddComment={handleAddCommentAndRead}
                    onReplyToComment={handleReplyAndRead}
                    onPostReaction={handlePostReactionAndRead}
                    onCommentReaction={handleCommentReactionAndRead}
                    onEditPost={handleEditPost}
                    editProgress={editProgress}
                    commentProgress={commentProgress}
                    onDeletePost={handleDeletePost}
                    onEditComment={handleEditComment}
                    onDeleteComment={handleDeleteComment}
                    onRetryComment={handleRetryComment}
                    onTagAdded={handleTagAdded}
                    onTagFilter={handleTagFilter}
                    onInterestUp={handleInterestUp}
                    onInterestDown={handleInterestDown}
                    onInterestRemove={handleInterestRemove}
                    onPostClick={markRead}
                    observePost={observePost}
                    showFeedName
                    currentUserId={currentUserId}
                  />
                  {hasNextPage && (
                    <LoadMoreTrigger
                      onLoadMore={() => void fetchNextPage()}
                      hasMore={hasNextPage}
                      isLoading={isFetchingNextPage}
                      root={scrollRef}
                    />
                  )}
                </>
              )}
            </div>
          )}
        </div>
      </Main>
    </>
  )
}
