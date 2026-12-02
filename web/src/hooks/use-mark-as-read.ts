// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useEffect, useRef } from 'react'
import {
  useQueryClient,
  type InfiniteData,
  type QueryClient,
} from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import { useAuthStore } from '@mochi/web'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'

const FLUSH_INTERVAL = 2000

type Lists = InfiniteData<{ posts: FeedPost[] }>

/**
 * Whether a cached copy of the post says it is read already: every list of
 * posts and the post's own page. A post none holds counts as unread.
 */
function alreadyRead(client: QueryClient, postId: string): boolean {
  for (const [, lists] of client.getQueriesData<Lists>({
    queryKey: ['posts'],
  })) {
    for (const page of lists?.pages ?? []) {
      for (const post of page.posts ?? []) {
        if (post.id === postId && post.read) return true
      }
    }
  }
  for (const [, single] of client.getQueriesData<{ post?: FeedPost | null }>({
    queryKey: ['feeds', 'single-post'],
  })) {
    if (single?.post?.id === postId && single.post.read) return true
  }
  return false
}

/**
 * Marks posts read as the reader opens, reacts to or scrolls past them, in a
 * batch every two seconds. It is the one place that decides whether a post
 * becomes read: one already read, or already marked here, is passed over, so
 * the unread badges only ever drop for a post that was unread.
 */
export function useMarkAsRead(feedId: string | null) {
  // Waiting posts by id, each with the feed it is sent for. A post comes once
  // however many callers name it, and under whichever feed identifier the
  // first one gave.
  const pendingRef = useRef<Map<string, string>>(new Map())
  // Posts this page has marked; the cache says so too once they are sent.
  const markedRef = useRef<Set<string>>(new Set())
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

    const byFeed = new Map<string, string[]>()
    const idSet = new Set<string>()
    for (const [postId, fid] of pending) {
      const ids = byFeed.get(fid) ?? []
      ids.push(postId)
      byFeed.set(fid, ids)
      idSet.add(postId)
      markedRef.current.add(postId)
    }
    pending.clear()

    // Optimistically update cached post data so the Unread filter hides
    // newly-read posts without waiting for a refetch
    const now = Date.now()
    queryClient.setQueriesData<Lists>({ queryKey: ['posts'] }, (oldData) => {
      if (!oldData?.pages) return oldData
      return {
        ...oldData,
        pages: oldData.pages.map((page) => ({
          ...page,
          posts: page.posts.map((post) =>
            idSet.has(post.id) && !post.read ? { ...post, read: now } : post
          ),
        })),
      }
    })

    for (const [fid, postIds] of byFeed) {
      // Persist to server in background
      void feedsApi.postsRead(fid, postIds).catch(() => {})
      // Optimistically decrement sidebar unread count
      useFeedsStore.getState().adjustUnread(fid, -postIds.length)
    }
  }, [queryClient])

  const markRead = useCallback(
    (postId: string, postFeedId?: string) => {
      // A visitor who is not signed in has no read state to keep.
      if (!useAuthStore.getState().isAuthenticated) return
      const resolvedFeedId = postFeedId ?? feedIdRef.current
      if (!resolvedFeedId) return
      if (pendingRef.current.has(postId) || markedRef.current.has(postId)) {
        return
      }
      if (alreadyRead(queryClient, postId)) return
      pendingRef.current.set(postId, resolvedFeedId)
      if (!timerRef.current) {
        timerRef.current = setTimeout(flush, FLUSH_INTERVAL)
      }
    },
    [flush, queryClient]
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
