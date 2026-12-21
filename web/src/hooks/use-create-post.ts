// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import { useLingui } from '@lingui/react/macro'
import {
  fileKey,
  toast,
  useAttachmentError,
  useResend,
  useUploadProgress,
} from '@mochi/web'
import { feedsApi } from '@/api/feeds'
import type { NewPostInput } from '@/features/feeds/components/new-post-dialog'
import { cachedPosts } from './posts-cache'

/**
 * Posts what the new post dialog holds, with its upload's progress, and
 * refreshes what shows the feed's posts. A refusal is reported and thrown,
 * so the dialog keeps the draft.
 */
export function useCreatePost() {
  const { t } = useLingui()
  const queryClient = useQueryClient()
  const { progress, upload } = useUploadProgress()
  const attachmentError = useAttachmentError()
  const resend = useResend()

  const submit = useCallback(
    async (input: NewPostInput) => {
      let sent: unknown
      try {
        const payload = {
          feed: input.feedId,
          body: input.body,
          data: input.data,
          files: input.files,
          captions: input.captions,
          accounts: input.accounts,
          features: input.features,
          poll: input.poll,
          mentions: input.mentions,
        }
        // A post whose answer was lost was most likely made: the same post
        // sent again goes under the same id for as long as the draft stands,
        // and the server answers with it.
        sent = { ...payload, files: input.files.map(fileKey) }
        const id = resend.id(sent)
        // Shown already, the post the id names was made though its answer
        // was lost: the send is settled, and its files are not sent again.
        if (cachedPosts(queryClient, id).length > 0) {
          resend.done(sent)
          toast.success(t`Post created`)
          return
        }
        if (input.files.length) {
          await upload(
            (onProgress) => feedsApi.createPost({ ...payload, id }, onProgress),
            {
              sizes: input.files.map((file) => file.size),
            }
          )
        } else {
          await feedsApi.createPost({ ...payload, id })
        }
        resend.done(sent)
        // Invalidate TanStack Query cache (for individual feed pages)
        await queryClient.invalidateQueries({
          queryKey: ['posts', input.feedId],
        })
        toast.success(t`Post created`)
      } catch (error) {
        toast.error(
          attachmentError(error, t`Failed to create post`, input.files.length)
        )
        throw error
      }
    },
    [queryClient, upload, t, attachmentError, resend]
  )

  return { submit, progress }
}
