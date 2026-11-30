// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useEffect, useRef } from 'react'
import { useQueryClient, type InfiniteData } from '@tanstack/react-query'
import { useAuthStore } from '@mochi/web'
import type { FeedPost } from '@/types'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'

const FLUSH_INTERVAL = 2000

export function useMarkAsRead(feedId: string | null) {
  const pendingRef = useRef<Map<string, Set<string>>>(new Map())
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null)
  const queryClient = useQueryClient()
  const feedIdRef = useRef(feedId)
  feedIdRef.current = feedId

  const flush = useCallback(() => {
    if (timerRef.current) {
      clearTimeout(timerRef.current)
      timerRef.current = null
    }
    const pending = pendingRef.current
    if (pending.size === 0) return

    const now = Date.now()
    for (const [fid, postIdSet] of pending.entries()) {
      if (postIdSet.size === 0) continue
      const postIds = Array.from(postIdSet)
      const idSet = new Set(postIds)

      // Optimistically update cached post data so the Unread filter hides
      // newly-read posts without waiting for a refetch
      queryClient.setQueriesData<InfiniteData<{ posts: FeedPost[] }>>(
        { queryKey: ['posts'] },
        (oldData) => {
          if (!oldData?.pages) return oldData
          return {
            ...oldData,
            pages: oldData.pages.map((page) => ({
              ...page,
              posts: page.posts.map((post) =>
                idSet.has(post.id) ? { ...post, read: now } : post
              ),
            })),
          }
        }
      )

      // Persist to server in background
      void feedsApi.postsRead(fid, postIds).catch(() => {})

      // Optimistically decrement sidebar unread count
      useFeedsStore.getState().adjustUnread(fid, -postIds.length)
    }
    pending.clear()
  }, [queryClient])

  const markRead = useCallback(
    (postId: string, postFeedId?: string) => {
      // A visitor who is not signed in has no read state to keep.
      if (!useAuthStore.getState().isAuthenticated) return
      const resolvedFeedId = postFeedId ?? feedIdRef.current
      if (!resolvedFeedId) return
      let set = pendingRef.current.get(resolvedFeedId)
      if (!set) {
        set = new Set()
        pendingRef.current.set(resolvedFeedId, set)
      }
      if (set.has(postId)) return
      set.add(postId)
      if (!timerRef.current) {
        timerRef.current = setTimeout(flush, FLUSH_INTERVAL)
      }
    },
    [flush]
  )

  // Flush on visibility change (page hide) and unmount
  useEffect(() => {
    const onVisibilityChange = () => {
      if (document.visibilityState === 'hidden') {
        flush()
      }
    }
    document.addEventListener('visibilitychange', onVisibilityChange)
    return () => {
      document.removeEventListener('visibilitychange', onVisibilityChange)
      flush()
    }
  }, [flush])

  return { markRead, flush }
}
