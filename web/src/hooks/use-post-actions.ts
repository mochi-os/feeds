// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useMemo } from 'react'
import { useMutation, useQueryClient } from '@tanstack/react-query'
import type { FeedPost, ReactionId } from '@/types'
import { useLingui } from '@lingui/react/macro'
import { toast, getErrorMessage, optimisticFields } from '@mochi/web'
import { feedsApi } from '@/api/feeds'
import { patchPostReaction } from '@/features/feeds/utils'
import { postPlaces } from './posts-cache'

export type UsePostActionsResult = {
  /** React to a post */
  handlePostReaction: (
    feedId: string,
    postId: string,
    reaction: ReactionId | ''
  ) => void
}

interface ReactionVariables {
  feedId: string
  postId: string
  reaction: ReactionId | ''
}

/**
 * Reactions to a post, the same on the feed's list, All feeds and the post's
 * own page. The reaction shows on the click wherever the post is cached, and a
 * refusal puts back the reaction fields alone, on that post: pages fetched,
 * read marks and other reactions made while it was out all stay.
 */
export function usePostActions(): UsePostActionsResult {
  const { t } = useLingui()
  const queryClient = useQueryClient()
  const patch = useMemo(
    () =>
      optimisticFields(queryClient, {
        places: postPlaces,
        id: ({ postId }: ReactionVariables) => postId,
        fields: ['reactions', 'userReaction'],
        apply: (item: FeedPost, { reaction }) =>
          patchPostReaction(item, reaction),
      }),
    [queryClient]
  )
  const { mutate } = useMutation({
    mutationFn: ({ feedId, postId, reaction }: ReactionVariables) =>
      feedsApi.reactToPost(feedId, postId, reaction),
    onMutate: patch.onMutate,
    onError: (error, _variables, context) => {
      patch.rollback(context)
      toast.error(getErrorMessage(error, t`Failed to update reaction`))
    },
  })
  const handlePostReaction = useCallback(
    (feedId: string, postId: string, reaction: ReactionId | '') =>
      mutate({ feedId, postId, reaction }),
    [mutate]
  )

  return {
    handlePostReaction,
  }
}
