// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import type { Feed, FeedSummary } from '@/types'
import { extractStatus } from '@mochi/web'
import { mapFeedsToSummaries } from '@/api/adapters'
import { feedsApi } from '@/api/feeds'
import { toError } from '@/features/feeds/utils'
import { useFeeds } from './use-feeds'

export interface RoutedFeed {
  /** The routed feed: from the reader's own list, else fetched by itself. */
  feed: FeedSummary | null
  /** Still looking for it, with nothing to show yet. */
  isLoading: boolean
  /** Why it could not be fetched, other than not being there. */
  error: Error | null
  /** It is not there, or the reader may not see it. */
  notFound: boolean
  /** Look for it again after an error. */
  retry: () => void
  /** The reader's list of feeds, for a page that changes one in it. */
  setFeeds: ReturnType<typeof useFeeds>['setFeeds']
  /** Fetch the reader's list of feeds again. */
  refreshFeedsFromApi: () => Promise<void>
}

/**
 * The feed a page's address names, for the pages about one feed (settings,
 * sources): the reader's own list is looked in first, and a feed not in it is
 * fetched by itself. `fallback` words an error that carries no message.
 */
export function useRoutedFeed(feedId: string, fallback: string): RoutedFeed {
  const { feeds, setFeeds, isLoadingFeeds, refreshFeedsFromApi, mountedRef } =
    useFeeds({})
  const [remote, setRemote] = useState<FeedSummary | null>(null)
  const [isLoadingRemote, setIsLoadingRemote] = useState(false)
  const [error, setError] = useState<Error | null>(null)
  const [notFound, setNotFound] = useState(false)
  const fetched = useRef<string | null>(null)
  const [attempt, setAttempt] = useState(0)

  const local = useMemo(
    () =>
      feeds.find((feed) => feed.id === feedId || feed.fingerprint === feedId) ??
      null,
    [feeds, feedId]
  )

  // The fallback is read when a fetch fails, not when it starts: a change of
  // language is no reason to ask again.
  const fallbackRef = useRef(fallback)
  fallbackRef.current = fallback

  useEffect(() => {
    if (local) {
      setError(null)
      setNotFound(false)
      return
    }
    if (isLoadingFeeds || fetched.current === feedId) return

    fetched.current = feedId
    setIsLoadingRemote(true)
    setError(null)
    setNotFound(false)

    feedsApi
      .get(feedId)
      .then((response) => {
        if (!mountedRef.current) return
        const feed = response.data?.feed
        if (feed && 'id' in feed && feed.id) {
          const mapped = mapFeedsToSummaries([feed as Feed], new Set())
          if (mapped[0]) {
            setRemote(mapped[0])
            return
          }
        }
        setRemote(null)
        setNotFound(true)
      })
      .catch((caught: unknown) => {
        if (!mountedRef.current) return
        const status = extractStatus(caught)
        if (status === 403 || status === 404) {
          setRemote(null)
          setNotFound(true)
          return
        }
        setError(toError(caught, fallbackRef.current))
      })
      .finally(() => {
        if (mountedRef.current) setIsLoadingRemote(false)
      })
  }, [feedId, local, isLoadingFeeds, mountedRef, attempt])

  const retry = useCallback(() => {
    fetched.current = null
    setRemote(null)
    setError(null)
    setNotFound(false)
    setAttempt((count) => count + 1)
  }, [])

  useEffect(() => {
    void refreshFeedsFromApi()
  }, [refreshFeedsFromApi])

  const feed = local ?? remote
  return {
    feed,
    isLoading: (isLoadingFeeds || isLoadingRemote) && !feed,
    error,
    notFound,
    retry,
    setFeeds,
    refreshFeedsFromApi,
  }
}
