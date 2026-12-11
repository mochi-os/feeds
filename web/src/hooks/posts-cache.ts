// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { InfiniteData, QueryClient } from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import type { FieldsPlace } from '@mochi/web'

type Lists = InfiniteData<{ posts: FeedPost[] }>
type Single = { post?: FeedPost | null }

/** Changes one post wherever it is cached: every ['posts'] list, a single
 * feed's and All feeds' alike, and the post's own page. The pages show what
 * these caches hold, so a change made only on screen is undone by the next
 * page fetched or the next refetch. */
export function patchCachedPost(
  queryClient: QueryClient,
  postId: string,
  patch: (post: FeedPost) => FeedPost
) {
  for (const place of postPlaces) {
    queryClient.setQueriesData(place.filters, (old: unknown) =>
      place.edit(old as never, postId, patch)
    )
  }
}

/** Every copy of a post the caches hold: in the lists, and its own page. */
export function cachedPosts(
  queryClient: QueryClient,
  postId: string
): FeedPost[] {
  const copies: FeedPost[] = []
  for (const [, lists] of queryClient.getQueriesData<Lists>({
    queryKey: ['posts'],
  }))
    for (const page of lists?.pages ?? [])
      for (const post of page?.posts ?? [])
        if (post.id === postId) copies.push(post)
  for (const [, single] of queryClient.getQueriesData<Single>({
    queryKey: ['feeds', 'single-post'],
  }))
    if (single?.post?.id === postId) copies.push(single.post)
  return copies
}

/**
 * Where a post is cached, for a change shown on the click that goes back
 * field by field if the server refuses it: every list that holds it, and the
 * post's own page. Plenty writes these while a request is out - a read mark
 * on scroll, a reaction, a websocket fold - and those writes stay.
 */
export const postPlaces: FieldsPlace<FeedPost>[] = [
  {
    filters: { queryKey: ['posts'] },
    edit: (old: Lists, id, change) => {
      if (!old?.pages) return old
      let changed = false
      const pages = old.pages.map((page) => {
        const posts = page.posts.map((item) =>
          item.id === id ? change(item) : item
        )
        if (posts.every((item, i) => item === page.posts[i])) return page
        changed = true
        return { ...page, posts }
      })
      return changed ? { ...old, pages } : old
    },
  },
  {
    filters: { queryKey: ['feeds', 'single-post'] },
    edit: (old: Single, id, change) => {
      if (old?.post?.id !== id) return old
      const post = change(old.post)
      return post === old.post ? old : { ...old, post }
    },
  },
]
