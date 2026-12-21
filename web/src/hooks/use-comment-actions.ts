// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useEffect, useRef } from 'react'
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
  /** Send again, under its id, the reader's own comment their server kept
   * from a send the feed's owner never answered (pending). */
  handleRetryComment: (
    feedId: string,
    postId: string,
    comment: FeedComment
  ) => Promise<void>
  /** Byte progress of an in-flight comment or reply upload */
  commentProgress: Upload | null
}

// A comment whose send failed: what it sent, the id it went under and the
// draft it gave back, until it is sent again or a read of the post shows it
// made after all.
type Failed = {
  postId: string
  id: string
  sent: unknown
  draft: string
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
  // sent again goes under the same id for as long as its draft stands, and
  // the server answers with it. A copy the server kept from a send the
  // feed's owner never answered (pending) is settled by that resend.
  const resend = useResend()
  // Whether the post, as read, holds the comment the id names made: not a
  // copy shown while it is sent, nor one still pending.
  const made = useCallback(
    (postId: string, id: string) =>
      cachedPosts(queryClient, postId).some((post) =>
        commentInTree(post.comments, id, true)
      ),
    [queryClient]
  )
  const failed = useRef(new Map<string, Failed>())

  // A read of the post that shows a failed comment made settles it: the
  // send went through though its answer was lost, so its id is let go and
  // the draft it gave back is taken back, where it still stands.
  useEffect(() => {
    const settle = () => {
      for (const [key, send] of failed.current) {
        if (!made(send.postId, send.id)) continue
        failed.current.delete(key)
        resend.done(send.sent)
        setCommentDrafts((current) =>
          current[send.postId]?.trim() === send.draft
            ? { ...current, [send.postId]: '' }
            : current
        )
      }
    }
    return queryClient.getQueryCache().subscribe((event) => {
      if (failed.current.size && event.type === 'updated') settle()
    })
  }, [queryClient, made, resend, setCommentDrafts])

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
      const id = resend.id(sent)
      const key = JSON.stringify(sent)
      // The post now shows the comment made: an earlier send went through
      // though its answer was lost, so nothing is sent again.
      if (made(postId, id)) {
        failed.current.delete(key)
        resend.done(sent)
        setCommentDrafts((current) => ({ ...current, [postId]: '' }))
        return
      }
      // Out again, the send is no longer one that failed.
      failed.current.delete(key)
      const comment: FeedComment = {
        id,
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
        // A read of the post while it was out shows the comment made: it
        // went through though this answer was lost. Only the copy this send
        // showed goes, and the draft is not given back.
        if (made(postId, id)) {
          rollbackComment(feedId, postId, comment.sending!, '')
          resend.done(sent)
          return
        }
        rollbackComment(feedId, postId, comment.sending!, draft)
        failed.current.set(key, { postId, id, sent, draft })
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
      made,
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
      const id = resend.id(sent)
      // Made after all (see handleAddComment): nothing is sent again, and
      // the reply box closes as on a send that went through. The box keeps
      // its own draft, so a failed reply is settled here, when it is sent
      // again, rather than by a read of the post.
      if (made(postId, id)) {
        resend.done(sent)
        return
      }
      const reply: FeedComment = {
        id,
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
        // Made after all, as a read of the post while it was out shows.
        if (made(postId, id)) {
          resend.done(sent)
          return
        }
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
      made,
      t,
    ]
  )

  const handleRetryComment = useCallback(
    async (feedId: string, postId: string, comment: FeedComment) => {
      try {
        // Under its own id, so the server settles the copy it kept rather
        // than making another. The files that send kept are sent on from
        // there, so none go again from here.
        await feedsApi.createComment({
          feed: feedId,
          post: postId,
          body: comment.body,
          parent: comment.parent,
          id: comment.id,
          attachment: comment.attachment,
          mentions: comment.mentions ?? [],
        })
      } catch (error) {
        toast.error(getErrorMessage(error, t`Failed to add comment`))
        return
      }
      // Taken by the owner: no longer pending, here and in the caches,
      // before the post is read again.
      const settle = (comments: FeedComment[]): FeedComment[] =>
        comments.map((item) =>
          item.id === comment.id
            ? { ...item, pending: undefined }
            : item.replies?.length
              ? { ...item, replies: settle(item.replies) }
              : item
        )
      setPostsByFeed?.((current) => {
        const posts = current[feedId]
        if (!posts) return current
        return {
          ...current,
          [feedId]: posts.map((post) =>
            post.id === postId
              ? { ...post, comments: settle(post.comments) }
              : post
          ),
        }
      })
      patchCachedPost(queryClient, postId, (post) => ({
        ...post,
        comments: settle(post.comments),
      }))
      await refresh?.()
    },
    [queryClient, setPostsByFeed, refresh, t]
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
    handleRetryComment,
    handleCommentReaction,
    commentProgress,
  }
}
