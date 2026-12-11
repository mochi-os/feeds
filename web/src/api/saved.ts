// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { FeedPost, SavedItem, SavedPostSnapshot } from '@/types'
import { createAppClient, createSavedApi } from '@mochi/web'
import endpoints from '@/api/endpoints'
import { toDataResponse } from '@/api/feeds'

// Build the slim snapshot we persist for a post. Deliberately omits comments
// and other heavy/thread data — the saved card is read-only and links back to
// the live post for everything else.
export function toSnapshot(post: FeedPost): SavedPostSnapshot {
  return {
    id: post.id,
    feedId: post.feedId,
    feedFingerprint: post.feedFingerprint,
    feedName: post.feedName,
    author: post.author,
    created: post.created,
    body: post.body,
    bodyHtml: post.bodyHtml,
    data: post.data,
    tags: post.tags,
    attachments: post.attachments,
    reactions: post.reactions,
    warning: post.warning,
    sensitive: post.sensitive,
    visibility: post.visibility,
    language: post.language,
  }
}

export const savedApi = createSavedApi<FeedPost, SavedItem>({
  appName: 'feeds',
  endpoints: endpoints.saved,
  toSnapshot,
  // Feeds checks the envelope rather than trusting it: toDataResponse logs an
  // unexpected shape against the call it came from before falling back.
  unwrap: (payload, context) => toDataResponse(payload, context).data,
})

const client = createAppClient({ appName: 'feeds' })

/** Replaces the stored snapshot of a post already saved, so a copy saved
 * before the snapshot carried a field shows it. Saves nothing: a post removed
 * on another page stays removed, and `saved` says whether it is still saved. */
export async function refreshSnapshot(
  post: FeedPost
): Promise<{ saved: boolean }> {
  const response = await client.post<
    { saved: boolean } | { data: { saved: boolean } },
    { post: string; feed: string; data: string }
  >(endpoints.saved.refresh, {
    post: post.id,
    feed: post.feedId,
    data: JSON.stringify(toSnapshot(post)),
  })
  return toDataResponse(response, 'saved/refresh').data
}

/** Removes a post saved from a feed, by both: another feed's post that shares
 * its id stays saved. */
export async function removeSnapshot(
  feed: string,
  post: string
): Promise<{ saved: boolean }> {
  const response = await client.post<
    { saved: boolean } | { data: { saved: boolean } },
    { post: string; feed: string }
  >(endpoints.saved.remove, { post, feed })
  return toDataResponse(response, 'saved/remove').data
}
