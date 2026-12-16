// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useEffect, useMemo } from 'react'
import { APP_ROUTES } from '@/config/routes'
import { useLingui } from '@lingui/react/macro'
import {
  AuthenticatedLayout,
  MapTilesProvider,
  type SidebarData,
  type NavItem,
  onShellMessage,
  naturalCompare,
  toast,
  useAuthStore,
  usePreloadWhenIdle,
} from '@mochi/web'
import { Bookmark, Plus, RefreshCw, Rss, Search } from 'lucide-react'
import { useFeedsStore } from '@/stores/feeds-store'
import { loadSaved, savedOffered } from '@/lib/saved'
import { SidebarProvider, useSidebarContext } from '@/context/sidebar-context'
import { useCreatePost } from '@/hooks/use-create-post'
import { setLastFeed } from '@/hooks/use-feeds-storage'
import { CreateFeedDialog } from '@/features/feeds/components/create-feed-dialog'
import { NewPostDialog } from '@/features/feeds/components/new-post-dialog'
import { newPostForm } from '@/features/feeds/components/new-post-part'

function FeedsLayoutInner() {
  const { t } = useLingui()
  const feeds = useFeedsStore((state) => state.feeds)
  const tiles = useFeedsStore((state) => state.tiles)
  const isLoading = useFeedsStore((state) => state.isLoading)
  const error = useFeedsStore((state) => state.error)
  const refresh = useFeedsStore((state) => state.refresh)
  const load = useFeedsStore((state) => state.load)
  const isLoggedIn = useAuthStore((state) => state.isAuthenticated)
  const {
    newPostDialogOpen,
    newPostFeed,
    closeNewPostDialog,
    createFeedDialogOpen,
    openCreateFeedDialog,
    closeCreateFeedDialog,
  } = useSidebarContext()

  useEffect(() => {
    // Load the feeds list for the sidebar, unless the route loader already
    // has; a load already under way is shared rather than repeated.
    if (!useFeedsStore.getState().loaded) void load()

    // Refresh sidebar unread counts when tab regains focus
    const onVisible = () => {
      if (document.visibilityState === 'visible') void refresh()
    }
    document.addEventListener('visibilitychange', onVisible)

    // Refresh sidebar when a notification arrives (broadcast from menu app).
    // A new one can come with a new post, which a list already on its way may
    // have missed, so that asks again after it. Notifications read or cleared
    // change nothing the list holds, so those only load a list not yet held,
    // sharing a load under way. Opening a feed clears its notifications, and
    // the service announces a clear whether or not it cleared anything.
    const unsubscribe = onShellMessage((msg) => {
      if (msg.type !== 'notification-update') return
      if (msg.event === 'new') void refresh()
      else if (!useFeedsStore.getState().loaded) void load()
    })

    return () => {
      document.removeEventListener('visibilitychange', onVisible)
      unsubscribe()
    }
  }, [refresh, load])

  // Hydrate the saved-posts mirror so bookmarks reflect server state, where
  // saved posts are offered (savedOffered).
  const saved = savedOffered(isLoggedIn)
  useEffect(() => {
    if (saved) void loadSaved()
  }, [saved])

  // The feed whose New post was pressed, for NewPostDialog: the sidebar's
  // record where it holds one, else the page's own. The sidebar may not have
  // the feed yet (still loading, or a feed just made), and the dialog must
  // open on the press, not later when the list catches up.
  const dialogFeeds = useMemo(() => {
    if (!newPostFeed) return []
    // The sidebar's list and a feed page may write an id with or without its
    // feeds/ prefix, so the bare ids and the fingerprints are compared too.
    const bare = (id: string) => id.replace(/^feeds\//, '')
    const held = feeds.find(
      (feed) =>
        bare(feed.id) === bare(newPostFeed.id) ||
        (!!feed.fingerprint && feed.fingerprint === newPostFeed.fingerprint)
    )
    return [held ?? newPostFeed]
  }, [feeds, newPostFeed])

  // Handle new post submission
  const { submit: handleNewPost, progress: createProgress } = useCreatePost()

  // The dialog mounts only once a feed's New post names it, so its form is
  // asked for here, once the page has settled, to be there for the first press.
  usePreloadWhenIdle(newPostForm)

  const sidebarData: SidebarData = useMemo(() => {
    // Show full feed navigation regardless of context
    // Sort feeds alphabetically by name
    const sortedFeeds = [...feeds].sort((a, b) =>
      naturalCompare(a.name, b.name)
    )

    // Build feed items - use fingerprint for shorter URLs when available
    const feedItems = sortedFeeds.map((feed) => {
      const id = feed.fingerprint ?? feed.id.replace(/^feeds\//, '')

      return {
        id: feed.id,
        title: feed.name,
        url: APP_ROUTES.FEEDS.VIEW(id),
        // Picking a feed here makes it the one the app opens on; opening it
        // from a notification or a link does not.
        onSelect: () => setLastFeed(id),
        icon: Rss,
        badge: feed.unreadPosts > 0 ? String(feed.unreadPosts) : undefined,
      }
    })

    const totalUnread = feeds.reduce((sum, f) => sum + f.unreadPosts, 0)
    const allFeedsLabel = t`All feeds`
    const allFeedsItem: NavItem = {
      id: 'all-feeds',
      title: allFeedsLabel,
      url: '/',
      onSelect: () => setLastFeed(null),
      icon: Rss,
      aggregate: true,
      badge: totalUnread > 0 ? String(totalUnread) : undefined,
    }

    // Build action items (moved to bottom)
    const actionItems: NavItem[] = [
      ...(saved ? [{ title: t`Saved`, icon: Bookmark, url: '/saved' }] : []),
      { title: t`Find feeds`, icon: Search, url: '/find' },
      { title: t`Create feed`, icon: Plus, onClick: openCreateFeedDialog },
    ]

    // A roster that failed to load says so, with the server's reason and a
    // way to ask again, rather than leaving an empty sidebar. A retry that
    // fails again says why, since a refusal a retry cannot lift (a block, a
    // session that ended) would otherwise look like nothing happened.
    const retryItems: NavItem[] = error
      ? [
          {
            title: t`Retry feeds load`,
            meta: error,
            // Whole in the tooltip, which the row's width would cut short.
            tooltipAlways: true,
            icon: RefreshCw,
            onClick: () => {
              void refresh().then(() => {
                const reason = useFeedsStore.getState().error
                if (reason) toast.error(reason)
              })
            },
            className: 'text-destructive',
          },
        ]
      : []

    const groups: SidebarData['navGroups'] = [
      {
        title: t`Feeds`,
        animateList: true,
        items: [allFeedsItem, ...feedItems, ...retryItems],
      },
      {
        title: '',
        items: actionItems,
        separator: true,
      },
    ]

    return { navGroups: groups }
  }, [feeds, error, refresh, openCreateFeedDialog, saved, t])

  return (
    <MapTilesProvider tiles={tiles}>
      <AuthenticatedLayout
        sidebarData={sidebarData}
        isLoadingSidebar={isLoading && feeds.length === 0}
      />
      {/* NewPostDialog at layout level so it's always available. Its form
          loads when it first opens, while the dialog shows at once. */}
      {dialogFeeds.length > 0 && (
        <NewPostDialog
          feeds={dialogFeeds}
          onSubmit={handleNewPost}
          progress={createProgress}
          open={newPostDialogOpen}
          onOpenChange={(open) => {
            if (!open) closeNewPostDialog()
          }}
          hideTrigger
        />
      )}
      {/* CreateFeedDialog at layout level so it's always available */}
      <CreateFeedDialog
        open={createFeedDialogOpen}
        onOpenChange={(open) => {
          if (!open) closeCreateFeedDialog()
        }}
        hideTrigger
      />
    </MapTilesProvider>
  )
}

export function FeedsLayout() {
  return (
    <SidebarProvider>
      <FeedsLayoutInner />
    </SidebarProvider>
  )
}
