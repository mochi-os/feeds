// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import type { FeedComment, FeedPost, ReactionId } from '@/types'
import { useLingui } from '@lingui/react/macro'
import {
  fileKey,
  getErrorMessage,
  mintId,
  toast,
  type Upload,
  useAttachmentError,
  useResend,
  useUploadProgress,
} from '@mochi/web'
import { feedsApi } from '@/api/feeds'
import { startCommentReaction } from '@/features/feeds/comment-reaction'
import { createReactionCounts } from '@/features/feeds/constants'
import { commentInTree, removeCommentFromTree } from '@/features/feeds/utils'
import { cachedPosts, patchCachedPost } from './posts-cache'

export type UseCommentActionsOptions = {
  /** A list page's own copy of its posts. The post's own page has none: it
   * shows the single-post cache, which patchCachedPost writes. */
  setPostsByFeed?: React.Dispatch<
    React.SetStateAction<Record<string, FeedPost[]>>
  >
  currentUserId?: string
  currentUserName?: string
  commentDrafts: Record<string, string>
  setCommentDrafts: React.Dispatch<React.SetStateAction<Record<string, string>>>
  loadPostsForFeed?: (
    feedId: string,
    options?: boolean | { forceRefresh?: boolean }
  ) => Promise<void>
  /** Read the post again once the server has taken a comment, a reply or a
   * reaction, so the post's own page shows the server's copy. The lists leave
   * it out: they read the whole list again only for attachments. */
  refresh?: () => Promise<unknown>
}

export type UseCommentActionsResult = {
  /** Add a top-level comment to a post. Rejects if the comment could not be
   * stored, after taking the optimistic comment back off the post. */
  handleAddComment: (
    feedId: string,
    postId: string,
    body?: string,
    files?: File[],
    attachment?: string,
    mentions?: string[]
  ) => Promise<void>
  /** Reply to an existing comment */
  handleReplyToComment: (
    feedId: string,
    postId: string,
    parentCommentId: string,
    body: string,
    files?: File[],
    mentions?: string[]
  ) => Promise<void>
  /** React to a comment */
  handleCommentReaction: (
    feedId: string,
    postId: string,
    commentId: string,
    reaction: ReactionId | ''
  ) => void
  /** Byte progress of an in-flight comment or reply upload */
  commentProgress: Upload | null
}

export function useCommentActions({
  setPostsByFeed,
  currentUserId,
  currentUserName,
  commentDrafts,
  setCommentDrafts,
  loadPostsForFeed,
  refresh,
}: UseCommentActionsOptions): UseCommentActionsResult {
  const { t } = useLingui()
  const queryClient = useQueryClient()
  const { progress: commentProgress, upload } = useUploadProgress()
  // The server's reason for a refusal - a block, a file over the limit, a
  // feed that is gone - as the post's own page shows it.
  const attachmentError = useAttachmentError()
  // A comment whose answer was lost was most likely made: the same comment
  // sent again goes under the same id, and the server answers with it.
  const resend = useResend()
  // Shown as the server has it, the comment the id names was made: the same
  // comment sent again is a new one.
  const shown = useCallback(
    (postId: string) => (id: string) =>
      cachedPosts(queryClient, postId).some((post) =>
        commentInTree(post.comments, id, true)
      ),
    [queryClient]
  )

  const rollbackComment = useCallback(
    (
      feedId: string,
      postId: string,
      sent: string,
      draft: string,
      parentId?: string
    ) => {
      setPostsByFeed?.((current) => {
        const posts = current[feedId] ?? []
        const updated = posts.map((post) =>
          post.id === postId
            ? {
                ...post,
                comments: removeCommentFromTree(post.comments, sent),
              }
            : post
        )
        return { ...current, [feedId]: updated }
      })
      patchCachedPost(queryClient, postId, (post) => ({
        ...post,
        comments: removeCommentFromTree(post.comments, sent),
      }))
      // Replies carry their own draft inside the thread, so only a top-level
      // comment restores here — and only when the user has not already typed
      // something new in its place.
      if (!parentId) {
        setCommentDrafts((current) =>
          current[postId]?.trim() ? current : { ...current, [postId]: draft }
        )
      }
    },
    [queryClient, setPostsByFeed, setCommentDrafts]
  )

  const handleAddComment = useCallback(
    async (
      feedId: string,
      postId: string,
      body?: string,
      files?: File[],
      attachment?: string,
      mentions?: string[]
    ) => {
      const draft = (body ?? commentDrafts[postId])?.trim()
      if (!draft) return

      const sent = {
        feed: feedId,
        post: postId,
        body: draft,
        files: files?.map(fileKey) ?? [],
        attachment,
        mentions,
      }
      const comment: FeedComment = {
        id: resend.id(sent, shown(postId)),
        subscriberId: currentUserId ?? '',
        author: currentUserName || t`You`,
        created: Math.floor(Date.now() / 1000),
        body: draft,
        reactions: createReactionCounts(),
        userReaction: null,
        replies: [],
        attachment,
        sending: mintId(),
      }

      setPostsByFeed?.((current) => {
        const posts = current[feedId] ?? []
        const updated = posts.map((post) =>
          post.id === postId && !commentInTree(post.comments, comment.id)
            ? { ...post, comments: [comment, ...post.comments] }
            : post
        )
        return { ...current, [feedId]: updated }
      })

      // The pages show what the ['posts'] caches hold, so the comment goes
      // there too, or a refetch before the server has it takes it off screen.
      patchCachedPost(queryClient, postId, (post) =>
        post.comments.some((c) => c.id === comment.id)
          ? post
          : { ...post, comments: [comment, ...post.comments] }
      )

      setCommentDrafts((current) => ({ ...current, [postId]: '' }))

      try {
        // Unified endpoint handles both local and remote feeds
        const payload = {
          feed: feedId,
          post: postId,
          body: draft,
          id: comment.id,
          files,
          attachment,
          mentions,
        }
        if (files?.length) {
          await upload(
            (onProgress) => feedsApi.createComment(payload, onProgress),
            { sizes: files.map((file) => file.size) }
          )
        } else {
          await feedsApi.createComment(payload)
        }
      } catch (error) {
        rollbackComment(feedId, postId, comment.sending!, draft)
        toast.error(
          attachmentError(error, t`Failed to add comment`, files?.length ?? 0)
        )
        // Rethrow so the composer keeps the attachments staged for a retry.
        throw error
      }
      resend.done(sent)
      // Refetch to show server-saved attachments, and the resolved anchor
      // name for a comment written about an image.
      if (refresh) {
        await refresh()
      } else if ((files?.length || attachment) && loadPostsForFeed) {
        await loadPostsForFeed(feedId, { forceRefresh: true })
      }
    },
    [
      commentDrafts,
      currentUserId,
      currentUserName,
      setPostsByFeed,
      setCommentDrafts,
      loadPostsForFeed,
      refresh,
      queryClient,
      rollbackComment,
      upload,
      attachmentError,
      resend,
      shown,
      t,
    ]
  )

  const handleReplyToComment = useCallback(
    async (
      feedId: string,
      postId: string,
      parentCommentId: string,
      body: string,
      files?: File[],
      mentions?: string[]
    ) => {
      const sent = {
        feed: feedId,
        post: postId,
        parent: parentCommentId,
        body,
        files: files?.map(fileKey) ?? [],
        mentions,
      }
      const reply: FeedComment = {
        id: resend.id(sent, shown(postId)),
        subscriberId: currentUserId ?? '',
        author: currentUserName || t`You`,
        created: Math.floor(Date.now() / 1000),
        body,
        reactions: createReactionCounts(),
        userReaction: null,
        replies: [],
        sending: mintId(),
      }

      // Helper to recursively add reply to the correct comment
      const addReplyToComment = (comments: FeedComment[]): FeedComment[] => {
        return comments.map((comment) => {
          if (comment.id === parentCommentId) {
            if ((comment.replies ?? []).some((r) => r.id === reply.id))
              return comment
            return { ...comment, replies: [...(comment.replies ?? []), reply] }
          }
          if (comment.replies?.length) {
            return { ...comment, replies: addReplyToComment(comment.replies) }
          }
          return comment
        })
      }

      setPostsByFeed?.((current) => {
        const posts = current[feedId] ?? []
        const updated = posts.map((post) =>
          post.id === postId
            ? { ...post, comments: addReplyToComment(post.comments) }
            : post
        )
        return { ...current, [feedId]: updated }
      })

      patchCachedPost(queryClient, postId, (post) => ({
        ...post,
        comments: addReplyToComment(post.comments),
      }))

      try {
        // Unified endpoint handles both local and remote feeds
        const payload = {
          feed: feedId,
          post: postId,
          body,
          parent: parentCommentId,
          id: reply.id,
          files,
          mentions,
        }
        if (files?.length) {
          await upload(
            (onProgress) => feedsApi.createComment(payload, onProgress),
            { sizes: files.map((file) => file.size) }
          )
        } else {
          await feedsApi.createComment(payload)
        }
      } catch (error) {
        rollbackComment(feedId, postId, reply.sending!, body, parentCommentId)
        toast.error(
          attachmentError(error, t`Failed to add reply`, files?.length ?? 0)
        )
        throw error
      }
      resend.done(sent)
      // Refetch to show server-saved attachments
      if (refresh) {
        await refresh()
      } else if (files?.length && loadPostsForFeed) {
        await loadPostsForFeed(feedId, { forceRefresh: true })
      }
    },
    [
      currentUserId,
      currentUserName,
      setPostsByFeed,
      loadPostsForFeed,
      refresh,
      queryClient,
      rollbackComment,
      upload,
      attachmentError,
      resend,
      shown,
      t,
    ]
  )

  const handleCommentReaction = useCallback(
    (
      feedId: string,
      postId: string,
      commentId: string,
      reaction: ReactionId | ''
    ) => {
      // The list re-syncs its posts from the ['posts'] caches, so the
      // reaction goes there too, as post reactions do, or a later page fetch
      // would take it off the screen.
      const change = startCommentReaction(commentId, reaction)
      const onPost =
        (patch: <T extends Pick<FeedPost, 'comments'>>(post: T) => T) =>
        (post: FeedPost) => (post.id === postId ? patch(post) : post)
      const write = (
        patch: <T extends Pick<FeedPost, 'comments'>>(post: T) => T
      ) => {
        setPostsByFeed?.((current) => {
          const posts = current[feedId]
          if (!posts) return current
          return { ...current, [feedId]: posts.map(onPost(patch)) }
        })
        patchCachedPost(queryClient, postId, patch)
      }
      write(change.apply)

      // Call API to set or remove reaction (empty string removes)
      void feedsApi
        .reactToComment(feedId, postId, commentId, reaction)
        .then(
          () => {
            change.accepted()
            // The server's counts replace the guess.
            return refresh?.()
          },
          (error: unknown) => {
            const undo = change.refused()
            if (undo) write(undo)
            toast.error(getErrorMessage(error, t`Failed to update reaction`))
          }
        )
    },
    [queryClient, setPostsByFeed, refresh, t]
  )

  return {
    handleAddComment,
    handleReplyToComment,
    handleCommentReaction,
    commentProgress,
  }
}
