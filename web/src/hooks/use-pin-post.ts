// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useMutation, useQueryClient } from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import { optimisticFields } from '@mochi/web'
import { feedsApi } from '@/api/feeds'
import { changePost } from '@/lib/patch'
import { postPlaces as places } from './posts-cache'

export interface PinVariables {
  post: FeedPost
  pinned: boolean
}

// Pin and unpin show on the post at once, in every list that holds it and on
// the post's own page, and go back if the server refuses. Where the post sits
// in the list is the server's to say, so the order waits for the refetch on
// success. The caller toasts from the promise.
export function usePinPost() {
  const queryClient = useQueryClient()
  const patch = optimisticFields(queryClient, {
    places,
    id: ({ post }: PinVariables) => post.id,
    fields: ['pinned'],
    // `pinned` is when it was pinned, in seconds; 0 for not pinned.
    apply: (item: FeedPost, { pinned }) =>
      !!item.pinned === pinned
        ? item
        : { ...item, pinned: pinned ? Math.floor(Date.now() / 1000) : 0 },
  })
  return useMutation({
    mutationFn: ({ post, pinned }: PinVariables) =>
      feedsApi.pinPost(post.feedId, post.id, pinned),
    onMutate: patch.onMutate,
    onError: (_error, _variables, context) => patch.rollback(context),
    // The pin the server set goes on the post wherever it is shown, its own
    // page included, and the list re-reads the feed's posts for the order.
    onSuccess: (data, variables) => {
      changePost(queryClient, variables.post.id, { pinned: data.pinned })
      return queryClient.invalidateQueries({
        queryKey: ['posts', variables.post.feedId],
      })
    },
  })
}
