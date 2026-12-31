// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import { useNavigate, useRouter } from '@tanstack/react-router'
import {
  useFeedWebsocket,
  useInfinitePosts,
  useMarkAsRead,
  usePostActions,
  useCommentActions,
  useReadOnScroll,
} from '@/hooks'
import type {
  Feed,
  FeedPermissions,
  FeedSummary,
  FeedPost,
  ReactionId,
} from '@/types'
import { plural } from '@lingui/core/macro'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Main,
  Button,
  useAuthStore,
  usePageTitle,
  LoadMoreTrigger,
  toast,
  toastAction,
  getErrorMessage,
  EmptyState,
  PageHeader,
  ListSkeleton,
  LoadingContent,
  SortSelector,
  type SortType,
  NewItemsAction,
  usePendingItems,
  usePoll,
  useMergeOnScrollTop,
  GeneralError,
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
  ConfirmDialog,
  preloadWhenIdle,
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
  SquarePen,
  UserMinus,
} from 'lucide-react'
import { mapFeedsToSummaries } from '@/api/adapters'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'
import { useSidebarContext } from '@/context/sidebar-context'
import { patchCachedPost } from '@/hooks/posts-cache'
import type { PostsPrefetch } from '@/hooks/use-infinite-posts'
import { useReadFilter } from '@/hooks/use-read-filter'
import type { FeedGoneReason } from '@/hooks/useFeedWebsocket'
import { OptionsMenu } from '@/components/options-menu'
import { FeedGone } from '@/features/feeds/components/feed-gone'
import { newPostForm } from '@/features/feeds/components/new-post-part'
import { FeedBanner } from '../components/feed-banner'
import { FeedPosts } from '../components/feed-posts'
import { FollowButton } from '../components/follow-button'
import { TagFilter } from '../components/tag-filter'
import { usePostHandlers } from '../hooks'
import { initialSort } from '../utils'

interface EntityFeedPageProps {
  feed: Feed
  permissions?: FeedPermissions
  /** The first page of posts the route loader started for this navigation. */
  prefetched?: PostsPrefetch
}

export function EntityFeedPage({
  feed,
  permissions: _initialPermissions,
  prefetched,
}: EntityFeedPageProps) {
  const { t } = useLingui()
  const [commentDrafts, setCommentDrafts] = useState<Record<string, string>>({})
  // The people picked in each draft, held with the draft (FeedPosts).
  const [commentPicks, setCommentPicks] = useState<
    Record<string, MentionUser[]>
  >({})
  const [isUnsubscribing, setIsUnsubscribing] = useState(false)
  const [showUnsubscribeConfirm, setShowUnsubscribeConfirm] = useState(false)
  const [isSubscribing, setIsSubscribing] = useState(false)
  const [activeTag, setActiveTag] = useState<string | undefined>(undefined)
  const isLoggedIn = useAuthStore((state) => state.isAuthenticated)
  const currentUserId = useAuthStore((state) => state.identity)
  const currentUserName = useAuthStore((state) => state.name)
  const [readFilter, setReadFilter] = useReadFilter()
  const navigate = useNavigate()
  const router = useRouter()
  const queryClient = useQueryClient()
  const refreshSidebar = useFeedsStore((state) => state.refresh)
  const setUnread = useFeedsStore((state) => state.setUnread)
  const adjustUnread = useFeedsStore((state) => state.adjustUnread)
  const defaultSort = useFeedsStore((state) => state.defaultSort)
  const setFeedSortInStore = useFeedsStore((state) => state.setFeedSort)
  const [feedSortOverride, setFeedSortOverride] = useState<string>(
    feed.sort ?? ''
  )
  useEffect(() => {
    setFeedSortOverride(feed.sort ?? '')
  }, [feed.id, feed.sort])
  const sort = initialSort(feedSortOverride, defaultSort, isLoggedIn)
  const setSort = useCallback(
    (value: SortType) => {
      setFeedSortOverride(value)
      void setFeedSortInStore(feed.id, value).then(() => {
        // Bust the route loader so a subsequent navigation back to this feed
        // sees the freshly-saved feed.sort instead of the cached row.
        void router.invalidate()
      })
    },
    [feed.id, setFeedSortInStore, router]
  )

  // Local state needed for hooks
  const [postsByFeed, setPostsByFeed] = useState<Record<string, FeedPost[]>>({})

  // Fetch posts and permissions using the infinite query
  const {
    posts: infinitePosts,
    permissions,
    hasAi,
    isLoading: isLoadingPosts,
    error,
    hasNextPage,
    fetchNextPage,
    isFetchingNextPage,
    asked,
    refetch: refreshPosts,
    reload: reloadPosts,
    seen,
  } = useInfinitePosts({
    feedId: feed.id,
    entityContext: true,
    tag: activeTag,
    sort,
    unread: readFilter === 'unread',
    prefetched,
  })
  const sortOptions: SortType[] = useMemo(() => {
    const opts: SortType[] = []
    if (hasAi) opts.push('ai')
    opts.push('interests', 'new', 'hot', 'top')
    return opts
  }, [hasAi])

  // Read tracking
  const { markRead } = useMarkAsRead(feed.fingerprint ?? feed.id)
  const { observePost } = useReadOnScroll(markRead, seen)

  // Map feed to summary format
  const feedSummary: FeedSummary = useMemo(
    () => mapFeedsToSummaries([feed], new Set())[0],
    [feed]
  )

  // Sync infinite posts to local state for hooks
  useEffect(() => {
    setPostsByFeed((current) => ({
      ...current,
      [feed.id]: infinitePosts,
    }))
  }, [infinitePosts, feed.id])

  // Set page title to feed name
  usePageTitle(feedSummary.name)

  // Register with sidebar context
  const { setFeedId, openNewPostDialog } = useSidebarContext()
  useEffect(() => {
    setFeedId(feed.id)
    return () => setFeedId(null)
  }, [feed.id, setFeedId])

  // Clear notifications for this feed
  useEffect(() => {
    if (isLoggedIn) {
      // Best-effort: a failure here (network, 401 during shell init) must not
      // surface as an unhandled rejection.
      void feedsApi
        .clearNotifications(feed.fingerprint ?? feed.id)
        .catch(() => {})
    }
  }, [feed.id, feed.fingerprint, isLoggedIn])

  // Count real-time new posts in the page header instead of injecting them
  // while the user is reading. A list asked for since, in another order say,
  // has them in it; one filtered by tag may not.
  const newPosts = usePendingItems(activeTag ? undefined : asked)
  const scrollRef = useRef<HTMLDivElement>(null)
  const handleShowNewPosts = useCallback(() => {
    newPosts.clear()
    scrollRef.current?.scrollTo({ top: 0, behavior: 'smooth' })
    void reloadPosts()
  }, [newPosts, reloadPosts])

  useMergeOnScrollTop({
    scrollRef,
    active: newPosts.count > 0,
    onMerge: handleShowNewPosts,
  })

  // Set when the owner removes this user from the feed, or deletes it, while
  // the page is open.
  const [gone, setGone] = useState<FeedGoneReason | null>(null)

  // Connect to WebSocket for real-time updates. onSync re-runs the route loader
  // when the owner finishes pushing a fresh subscriber's initial posts (server
  // flips `populated`), so the feed leaves its loading state, and after a
  // resync. The list reloads with it, queued posts included, so they are no
  // longer counted.
  useFeedWebsocket(
    feed.fingerprint ?? feed.id,
    currentUserId,
    (postId) => {
      // A post/create can arrive for a post the list already shows — RSS
      // ingestion inserts the row immediately but defers the event until AI
      // tagging completes, so a load in between sees the post before its
      // event. Counting it would show a phantom "1 new post" in the header.
      if (postId && infinitePosts.some((post) => post.id === postId)) return
      newPosts.add(postId)
    },
    () => {
      newPosts.clear()
      void router.invalidate()
    },
    setGone
  )

  // Fallback for the websocket race: if sync/complete's feed/update is missed,
  // poll the loader while the feed is still filling so it never stays stuck.
  // The polls slow down and stop after ten minutes, since a subscription held
  // here can stay filling for good when its owner is gone; feed/update still
  // reloads the page when a pull lands later.
  usePoll(feed.populated === 0, () => void router.invalidate(), feed.id)

  // Standardized actions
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
    loadPostsForFeed: async (_feedId: string) => {
      await refreshPosts()
    },
  })

  // Use the shared post handlers hook for edit/delete
  const {
    handleEditPost,
    editProgress,
    handleDeletePost,
    handleEditComment,
    handleDeleteComment,
  } = usePostHandlers({
    onRefresh: async (_feedId: string) => {
      await refreshPosts()
    },
  })

  // Wrap interaction handlers to also mark the post as read
  const handlePostReactionAndRead = useCallback(
    (feedId: string, postId: string, reaction: ReactionId | '') => {
      markRead(postId, feed.fingerprint ?? feed.id)
      handlePostReaction(feedId, postId, reaction)
    },
    [handlePostReaction, markRead, feed.fingerprint, feed.id]
  )

  // Each passes its arguments on whole, the account to answer from among
  // them, so none is lost on the way to the request.
  const handleAddCommentAndRead = useCallback(
    (...args: Parameters<typeof handleAddComment>) => {
      const postId = args[1]
      markRead(postId, feed.fingerprint ?? feed.id)
      return handleAddComment(...args)
    },
    [handleAddComment, markRead, feed.fingerprint, feed.id]
  )

  const handleReplyAndRead = useCallback(
    (...args: Parameters<typeof handleReplyToComment>) => {
      const postId = args[1]
      markRead(postId, feed.fingerprint ?? feed.id)
      return handleReplyToComment(...args)
    },
    [handleReplyToComment, markRead, feed.fingerprint, feed.id]
  )

  const handleCommentReactionAndRead = useCallback(
    (
      feedId: string,
      postId: string,
      commentId: string,
      reaction: ReactionId | ''
    ) => {
      markRead(postId, feed.fingerprint ?? feed.id)
      handleCommentReaction(feedId, postId, commentId, reaction)
    },
    [handleCommentReaction, markRead, feed.fingerprint, feed.id]
  )

  // Tag management callbacks
  const handleTagAdded = useCallback(
    async (_feedId: string, postId: string, label: string) => {
      try {
        const tag = await feedsApi.addPostTag(
          feed.fingerprint ?? feed.id,
          postId,
          label
        )
        patchCachedPost(queryClient, postId, (post) => ({
          ...post,
          tags: [...(post.tags || []), tag],
        }))
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to add tag`))
        throw error
      }
    },
    [feed.id, feed.fingerprint, queryClient, t]
  )

  const handleTagFilter = useCallback((label: string) => {
    setActiveTag((current) => (current === label ? undefined : label))
  }, [])

  const handleInterestUp = useCallback(
    async (qidOrLabel: string, isLabel?: boolean) => {
      try {
        await feedsApi.adjustTagInterest(
          feed.fingerprint ?? feed.id,
          qidOrLabel,
          'up',
          isLabel
        )
        toast.success(t`Interest boosted`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to adjust interest`))
      }
    },
    [feed.id, feed.fingerprint, t]
  )

  const handleInterestDown = useCallback(
    async (qidOrLabel: string, isLabel?: boolean) => {
      try {
        await feedsApi.adjustTagInterest(
          feed.fingerprint ?? feed.id,
          qidOrLabel,
          'down',
          isLabel
        )
        toast.success(t`Interest reduced`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to adjust interest`))
      }
    },
    [feed.id, feed.fingerprint, t]
  )

  const handleInterestRemove = useCallback(
    async (qid: string) => {
      try {
        await feedsApi.adjustTagInterest(
          feed.fingerprint ?? feed.id,
          qid,
          'remove'
        )
        toast.success(t`Interest removed`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to remove interest`))
      }
    },
    [feed.id, feed.fingerprint, t]
  )

  // Filter posts by search term (if search is implemented)
  const currentPosts = postsByFeed[feed.id] || infinitePosts

  // Determine permissions and subscription status
  const canPost = permissions?.manage || _initialPermissions?.manage || false
  const canManage = permissions?.manage || _initialPermissions?.manage || false

  // The New post dialog mounts only once New post names it, so its form is
  // asked for once the page has settled, to be there for the first press:
  // only where that press can come, a signed-in reader who can post here.
  useEffect(
    () => (isLoggedIn && canPost ? preloadWhenIdle(newPostForm) : undefined),
    [isLoggedIn, canPost]
  )
  const isSubscribed = feedSummary.isSubscribed
  const canUnsubscribe = isSubscribed && !canManage
  const canSubscribe =
    isLoggedIn && !isSubscribed && !canManage && !feedSummary.isOwner

  const handleMarkAllRead = useCallback(async () => {
    // The badge clears on the click and comes back if the server refuses. It
    // is added back rather than set, so a post that arrived meanwhile counts.
    const before = useFeedsStore
      .getState()
      .feeds.find((f) => f.id === feed.id)?.unreadPosts
    setUnread(feed.id, 0)
    try {
      await feedsApi.readAll(feed.fingerprint ?? feed.id)
      // Remove stale unread query cache so switching to "Unread" filter
      // does a fresh fetch instead of briefly showing old data
      queryClient.removeQueries({
        queryKey: ['posts', feed.id],
        predicate: (query) => {
          const key = query.queryKey as [string, string, { unread?: boolean }]
          return key[2]?.unread === true
        },
      })
      void refreshPosts()
      toast.success(t`All marked as read`)
    } catch (error) {
      if (before) adjustUnread(feed.id, before)
      toast.error(getErrorMessage(error, t`Failed to mark all as read`))
    }
  }, [
    feed.id,
    feed.fingerprint,
    refreshPosts,
    queryClient,
    setUnread,
    adjustUnread,
    t,
  ])

  const handleUnsubscribe = useCallback(() => {
    setShowUnsubscribeConfirm(true)
  }, [])

  const handleUnsubscribeConfirm = useCallback(async () => {
    if (isUnsubscribing) return
    setIsUnsubscribing(true)
    try {
      await toastAction(feedsApi.unsubscribe(feed.id), {
        loading: t`Unsubscribing...`,
        success: t`Unsubscribed`,
        error: (e) => getErrorMessage(e, t`Failed to unsubscribe`),
      })
      void refreshSidebar()
      void navigate({ to: '/' })
    } catch {
      // toast already shown
    } finally {
      setIsUnsubscribing(false)
      setShowUnsubscribeConfirm(false)
    }
  }, [feed.id, isUnsubscribing, refreshSidebar, navigate, t])

  const handleSubscribe = useCallback(async () => {
    if (isSubscribing) return
    setIsSubscribing(true)
    try {
      await toastAction(feedsApi.subscribe(feed.id, feed.server || undefined), {
        loading: t`Subscribing...`,
        success: t`Subscribed`,
        error: (e) => getErrorMessage(e, t`Failed to subscribe`),
      })
      void refreshSidebar()
      // isSubscribed comes from the route loader, so reload it to swap the button out.
      await router.invalidate()
    } catch {
      // toast already shown
    } finally {
      setIsSubscribing(false)
    }
  }, [feed.id, feed.server, isSubscribing, refreshSidebar, router, t])

  if (gone) return <FeedGone reason={gone} />

  return (
    <>
      <PageHeader
        title={feedSummary.name}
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
            {canPost && (
              <Button
                variant='ghost'
                size='sm'
                onClick={() => openNewPostDialog(feedSummary)}
              >
                <SquarePen className='size-4 md:me-2' />
                <span className='hidden md:inline'>
                  <Trans>New post</Trans>
                </span>
              </Button>
            )}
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
            {canSubscribe && (
              <Button
                size='sm'
                onClick={() => void handleSubscribe()}
                loading={isSubscribing}
              >
                {/* button-icon-ok: Subscribe has no conventional glyph; every sibling app ships it text-only */}
                <Trans>Subscribe</Trans>
              </Button>
            )}
            {!canManage && !feedSummary.isOwner && feed.accounts && (
              <FollowButton feedId={feed.id} accounts={feed.accounts} />
            )}
          </>
        }
        menuAction={
          <OptionsMenu
            entityId={feed.fingerprint}
            name={feed.name}
            onSources={
              isLoggedIn && canManage
                ? () =>
                    void navigate({
                      to: '/$feedId/sources',
                      params: { feedId: feed.fingerprint ?? feed.id },
                    })
                : undefined
            }
            onSettings={
              isLoggedIn && (canManage || isSubscribed)
                ? () =>
                    void navigate({
                      to: '/$feedId/settings',
                      params: { feedId: feed.fingerprint ?? feed.id },
                    })
                : undefined
            }
            canShare={isLoggedIn && canManage}
            onUnsubscribe={
              isLoggedIn && canUnsubscribe ? handleUnsubscribe : undefined
            }
            unsubscribePending={isUnsubscribing}
            notificationsFeed={
              isLoggedIn && (isSubscribed || feedSummary.isOwner)
                ? feed.id
                : undefined
            }
          />
        }
      />
      <Main fixed>
        <div ref={scrollRef} className='flex-1 overflow-y-auto px-2 md:px-0'>
          {feed.banner_html && (
            <FeedBanner bannerHtml={feed.banner_html} feedId={feed.id} />
          )}
          {feed.populated === 0 && currentPosts.length === 0 ? (
            // Freshly subscribed with nothing synced yet: show the loading
            // message, not skeletons. Gating on currentPosts too means the
            // first arrived post renders even if the owner never sends the
            // sync/complete that flips `populated`.
            <LoadingContent />
          ) : isLoadingPosts ? (
            <ListSkeleton count={3} className='py-2' />
          ) : error ? (
            <div className='mx-auto mt-8 max-w-md'>
              <GeneralError
                error={error}
                minimal
                mode='inline'
                reset={refreshPosts}
              />
            </div>
          ) : (
            <div className='pb-20'>
              {currentPosts.length === 0 ? (
                <div className='py-24'>
                  <EmptyState
                    icon={readFilter === 'unread' ? CheckCheck : Rss}
                    title={
                      readFilter === 'unread'
                        ? t`All caught up`
                        : t`No posts yet`
                    }
                  >
                    {readFilter === 'unread' ? (
                      <Button
                        variant='outline'
                        onClick={() => setReadFilter('all')}
                      >
                        <ArrowRight className='size-4' />
                        <Trans>View all posts</Trans>
                      </Button>
                    ) : isLoggedIn && canPost ? (
                      <Button onClick={() => openNewPostDialog(feedSummary)}>
                        <Plus className='me-2 size-4' />
                        <Trans>Create the first post</Trans>
                      </Button>
                    ) : null}
                  </EmptyState>
                </div>
              ) : (
                <div className='space-y-6'>
                  {activeTag && (
                    <TagFilter
                      tag={activeTag}
                      onClear={() => setActiveTag(undefined)}
                    />
                  )}
                  <FeedPosts
                    posts={currentPosts}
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
                    currentUserId={currentUserId}
                    isFeedOwner={feedSummary.isOwner ?? false}
                    isLoggedIn={isLoggedIn}
                    onPostClick={markRead}
                    observePost={observePost}
                    permissions={
                      permissions ||
                      _initialPermissions || {
                        view: true,
                        react: true,
                        comment: true,
                        manage: false,
                      }
                    }
                  />

                  {hasNextPage && (
                    <LoadMoreTrigger
                      onLoadMore={() => void fetchNextPage()}
                      hasMore={hasNextPage}
                      isLoading={isFetchingNextPage}
                      root={scrollRef}
                    />
                  )}
                </div>
              )}
            </div>
          )}
        </div>
      </Main>

      <ConfirmDialog
        open={showUnsubscribeConfirm}
        onOpenChange={setShowUnsubscribeConfirm}
        title={<Trans>Unsubscribe from feed?</Trans>}
        desc={
          <Trans>
            You will stop receiving updates from this feed. You can re-subscribe
            at any time.
          </Trans>
        }
        destructive
        confirmText={<Trans>Unsubscribe</Trans>}
        icon={<UserMinus className='size-4' />}
        handleConfirm={() => void handleUnsubscribeConfirm()}
        isLoading={isUnsubscribing}
      />
    </>
  )
}
