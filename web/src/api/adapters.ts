// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type {
  Comment as ApiComment,
  Feed,
  FeedComment,
  FeedPost,
  FeedSummary,
  Post,
  Reaction,
  ReactionId,
} from '@/types'
import { t } from '@lingui/core/macro'
import { useAuthStore } from '@mochi/web'
import {
  createReactionCounts,
  reactionOptions,
} from '@/features/feeds/constants'

const reactionIdSet = new Set<ReactionId>(
  reactionOptions.map((option) => option.id)
)

const isReactionId = (value: unknown): value is ReactionId => {
  return typeof value === 'string' && reactionIdSet.has(value as ReactionId)
}

const toReactionCounts = (
  reactions?: Reaction[],
  myReaction?: string,
  currentUserId?: string
): ReturnType<typeof createReactionCounts> => {
  const counts = createReactionCounts()
  reactions?.forEach((reaction) => {
    if (isReactionId(reaction.reaction)) {
      counts[reaction.reaction] = (counts[reaction.reaction] ?? 0) + 1
    }
  })
  // Include the caller's own reaction in the count if the server's list did not
  // already carry the caller's own row. Test the caller specifically: a match on
  // any other subscriber who happens to share the reaction would wrongly drop
  // the caller's reaction from the count (undercount by one).
  if (myReaction && isReactionId(myReaction)) {
    const alreadyCounted = reactions?.some(
      (r) =>
        !!currentUserId &&
        r.subscriber === currentUserId &&
        r.reaction === myReaction
    )
    if (!alreadyCounted) {
      counts[myReaction] = (counts[myReaction] ?? 0) + 1
    }
  }
  return counts
}

// storedMentions(value) -> the ids a comment keeps as mentioned, from the JSON
// the server stores ('' or anything unreadable: none).
export const storedMentions = (value: string | undefined): string[] => {
  try {
    const ids: unknown = JSON.parse(value || '[]')
    return Array.isArray(ids)
      ? ids.filter((id): id is string => typeof id === 'string')
      : []
  } catch {
    return []
  }
}

const mapComment = (
  comment: ApiComment,
  currentUserId?: string
): FeedComment => {
  return {
    id: comment.id,
    subscriberId: comment.subscriber ?? '',
    author: comment.name ?? t`Subscriber`,
    created: comment.created ?? 0,
    body: comment.body ?? '',
    reactions: toReactionCounts(
      comment.reactions,
      comment.my_reaction,
      currentUserId
    ),
    userReaction: isReactionId(comment.my_reaction)
      ? comment.my_reaction
      : null,
    attachments: comment.attachments,
    replies:
      comment.children?.map((child) => mapComment(child, currentUserId)) ?? [],
    attachment: comment.attachment || undefined,
    attachmentName: comment.attachment_name || undefined,
    attachmentCaption: comment.attachment_caption || undefined,
    format: comment.format || undefined,
    page: comment.page || undefined,
    mentions: storedMentions(comment.mentions),
    parent: comment.parent || undefined,
    pending: comment.pending ? true : undefined,
  }
}

export const mapFeedsToSummaries = (
  feeds?: Feed[],
  subscribedFeedIds?: Set<string>
): FeedSummary[] => {
  if (!feeds?.length) {
    return []
  }

  return feeds.map((feed) => {
    const isOwner = !!feed.owner
    // Strip 'feeds/' prefix from feed id if present
    const feedId = feed.id.replace(/^feeds\//, '')
    // Check isSubscribed from API response first, then fall back to subscribedFeedIds
    // This ensures the API's isSubscribed value is respected
    const isSubscribed =
      feed.isSubscribed !== undefined
        ? feed.isSubscribed
        : subscribedFeedIds !== undefined
          ? subscribedFeedIds.has(feed.id) ||
            subscribedFeedIds.has(feedId) ||
            isOwner
          : true

    return {
      id: feedId,
      name: feed.name || feed.fingerprint,
      unreadPosts: feed.unread ?? 0,
      isSubscribed,
      isOwner,
      fingerprint: feed.fingerprint,
      server: feed.server,
      privacy: feed.privacy,
      ai_mode: feed.ai_mode,
      ai_account: feed.ai_account,
      sort: feed.sort,
    }
  })
}

export const mapPosts = (
  posts?: Post[],
  currentUserId: string = useAuthStore.getState().identity
): FeedPost[] => {
  if (!posts?.length) {
    return []
  }

  return posts.map((post) => ({
    id: post.id,
    // Strip 'feeds/' prefix from feed id if present
    feedId: post.feed.replace(/^feeds\//, ''),
    feedName: post.feed_name,
    author: post.feed_name ?? t`Feed owner`,
    created: post.created ?? 0,
    // As the server sent it: a memory says so on the card, not in the text,
    // which the editor and a saved copy take as the post's own.
    body: post.body ?? '',
    bodyHtml: post.body_markdown,
    data:
      post.data && Object.keys(post.data).length > 0 ? post.data : undefined,
    tags: post.tags ?? [],
    attachments:
      post.attachments && post.attachments.length > 0
        ? post.attachments
        : undefined,
    reactions: toReactionCounts(
      post.reactions,
      post.my_reaction,
      currentUserId
    ),
    userReaction: isReactionId(post.my_reaction) ? post.my_reaction : null,
    comments: (post.comments ?? []).map((comment) =>
      mapComment(comment, currentUserId)
    ),
    feedFingerprint: post.feed_fingerprint,
    permissions: post.permissions,
    up: post.up,
    down: post.down,
    read: post.read ?? 0,
    source: post.source,
    copies: post.copies,
    publishing: post.publishing,
    boosts: post.boosts,
    score: post.score,
    following: post.following,
    visibility: post.visibility,
    warning: post.warning || undefined,
    sensitive: !!post.sensitive,
    pinned: post.pinned,
    language: post.language || undefined,
    authorId: post.author || undefined,
    remote: post.remote || undefined,
    voted: post.voted,
  }))
}
