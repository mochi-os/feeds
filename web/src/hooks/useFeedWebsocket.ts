// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
/**
 * Feed WebSocket hook. Sockets come from the shared entityWebsocketManager -
 * one per feed key, shared by every subscriber; never open one directly.
 */
import { useEffect, useRef } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import {
  useAuthStore,
  entityWebsocketManager,
  type EntityWebsocketEvent,
} from '@mochi/web'
import { useFeedsStore } from '@/stores/feeds-store'
import { applyFrame } from '@/lib/patch'

interface FeedWebsocketEvent {
  type:
    | 'post/create'
    | 'post/edit'
    | 'post/delete'
    | 'comment/create'
    | 'comment/add'
    | 'comment/edit'
    | 'comment/delete'
    | 'react/post'
    | 'react/comment'
    | 'feed/update'
    | 'feed/resynced'
    | 'feed/removed'
    | 'feed/deleted'
    | 'tag/add'
    | 'tag/remove'
  feed: string
  post?: string
  comment?: string
  sender?: string
}

// Why a feed the page was showing is gone: its owner removed this user from
// it, or deleted it.
export type FeedGoneReason = 'removed' | 'deleted'

/**
 * Subscribe to one feed's WebSocket events. `feedKey` is the fingerprint, not
 * the entity id. With `onNewPost`, `post/create` events go to the caller (for
 * the count in the page header) instead of invalidating the posts list. `onGone` fires when
 * the owner removes this user from the feed or deletes it.
 */
export function useFeedWebsocket(
  feedKey?: string,
  userId?: string,
  onNewPost?: (postId?: string) => void,
  onSync?: () => void,
  onGone?: (reason: FeedGoneReason) => void
) {
  const queryClient = useQueryClient()
  const authReady = useAuthStore((state) => state.isInitialized)
  const signedIn = useAuthStore((state) => state.isAuthenticated)
  // The account, not the token: the shell sends a fresh token every ten
  // minutes, and the manager reads it from the store whenever it connects.
  // Closing the socket on each refresh lost the events sent in the gap.
  const identity = useAuthStore((state) => state.identity)

  // Use ref for userId so it doesn't cause reconnections
  const userIdRef = useRef(userId)
  userIdRef.current = userId

  // Refs so a changing callback doesn't tear down the WebSocket subscription
  const onNewPostRef = useRef(onNewPost)
  onNewPostRef.current = onNewPost
  const onSyncRef = useRef(onSync)
  onSyncRef.current = onSync
  const onGoneRef = useRef(onGone)
  onGoneRef.current = onGone

  useEffect(() => {
    if (!authReady) return
    // Core refuses a socket with no signed-in user, and the manager retries a
    // refused one for as long as the page is open, so an anonymous reader of
    // a public feed gets none. Signing in on the page opens it.
    if (!signedIn) return
    if (!feedKey) return

    // Create message handler that uses current userIdRef value
    const handleMessage = (event: EntityWebsocketEvent) => {
      const data = event as unknown as FeedWebsocketEvent

      // Skip if the event originated from the current user (optimistic UI handling)
      if (userIdRef.current && data.sender === userIdRef.current) {
        return
      }

      const eventType = data.type as string

      // The socket opened again after a drop, and what was sent meanwhile is
      // lost. The event names no feed, and a list may be keyed by the feed's
      // entity id, which this hook is not given, so every list is marked
      // stale: only the ones on the page are fetched again.
      if (eventType === 'socket/reopen') {
        onSyncRef.current?.()
        void queryClient.invalidateQueries({ queryKey: ['posts'] })
        void queryClient.invalidateQueries({
          queryKey: ['feeds', 'single-post'],
        })
        return
      }

      // The owner removed this user from the feed, or deleted it. The local
      // copy is already purged, so refresh the sidebar and let the page say
      // why instead of failing on its next fetch.
      if (eventType === 'feed/removed' || eventType === 'feed/deleted') {
        void useFeedsStore.getState().refresh()
        onGoneRef.current?.(
          eventType === 'feed/removed' ? 'removed' : 'deleted'
        )
        return
      }

      // A feed/update after subscribe means the owner finished pushing the
      // initial posts (server flipped `populated`); re-run the route loader so
      // the feed leaves its loading state. It also falls through to the query
      // invalidation below.
      // A feed/resynced means this server pulled the feed from its owner
      // again, so anything in it may have changed: it reloads the same way.
      if (eventType === 'feed/update' || eventType === 'feed/resynced') {
        onSyncRef.current?.()
      }

      // Increment sidebar unread count for new posts
      if (eventType === 'post/create') {
        useFeedsStore.getState().adjustUnread(data.feed, 1)

        // If the page counts new posts in its header, hand the event off
        // and skip the list invalidation so the visible list doesn't shift
        // under the reader. Edits/deletes/reactions/comments still flow through
        // (they mutate already-visible items, so live updates are expected).
        if (onNewPostRef.current) {
          onNewPostRef.current(data.post)
          return
        }
      }

      // Invalidate relevant queries based on event type
      switch (eventType) {
        case 'post/create':
        case 'post/edit':
        case 'post/delete':
        case 'comment/create':
        case 'comment/add':
        case 'comment/edit':
        case 'comment/delete':
        case 'react/post':
        case 'react/comment':
        case 'feed/update':
        case 'feed/resynced':
        case 'tag/add':
        case 'tag/remove':
          // A frame about one post changes that post where it stands. Only
          // one about the feed as a whole reloads the lists that match it.
          if (!applyFrame(queryClient, data)) {
            void queryClient.invalidateQueries({
              queryKey: ['posts'],
              predicate: (query) => {
                const key = query.queryKey
                if (key[0] !== 'posts') return false

                const queryFeedId = key[1] as string | undefined
                if (!queryFeedId) return false

                // Match if query feed ID matches WebSocket key (fingerprint) or message feed (entity ID)
                return queryFeedId === feedKey || queryFeedId === data.feed
              },
            })
          }

          void queryClient.invalidateQueries({
            queryKey: ['feeds', 'single-post'],
            predicate: (query) => {
              const key = query.queryKey
              if (key[0] !== 'feeds' || key[1] !== 'single-post') return false
              const queryFeedId = key[2] as string | undefined
              if (!queryFeedId) return false
              return queryFeedId === feedKey || queryFeedId === data.feed
            },
          })
          break
      }
    }

    // Subscribe to WebSocket events
    const unsubscribe = entityWebsocketManager.subscribe(feedKey, handleMessage)

    return unsubscribe
  }, [authReady, signedIn, identity, feedKey, queryClient]) // Note: userId NOT in deps - uses ref instead
}
