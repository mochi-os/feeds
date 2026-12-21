// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the Mochi
// Application Interface Exception - see license.txt and license-exception.md.
// Feeds-specific shape over the shared createSavedStore: a post snapshot with
// its saved time, and the toast wording. Call `loadSaved()` once after login
// (the layout does) to hydrate the mirror.
import type { FeedPost, SavedItem } from '@/types'
import { msg } from '@lingui/core/macro'
import { createSavedStore, isDomainEntityRouting } from '@mochi/web'
import {
  refreshSnapshot,
  removeSnapshot,
  savedApi,
  toSnapshot,
} from '@/api/saved'

/** Whether saved posts are offered here. They are a signed-in reader's own
 * list, kept by actions of the app's, which a domain routed to one feed does
 * not answer: there the list, the bookmark, the sidebar's entry and the
 * Saved page are all left out. */
export function savedOffered(isLoggedIn: boolean): boolean {
  return isLoggedIn && !isDomainEntityRouting()
}

/** A saved post's key: its feed and its id, so two feeds' posts sharing an id
 * are two saved posts, saved and removed apart. */
export function savedKey(feed: string | undefined, post: string): string {
  return JSON.stringify([feed ?? '', post])
}

const store = createSavedStore<SavedItem, FeedPost>({
  eventName: 'feeds:saved:changed',
  api: {
    list: async () => (await savedApi.list()).saved,
    add: (post) => savedApi.add(post),
    remove: (key) => {
      const [feed, post] = JSON.parse(key) as [string, string]
      return removeSnapshot(feed, post)
    },
    clear: () => savedApi.clear(),
  },
  itemId: (item) => savedKey(item.post.feedId, item.post.id),
  inputId: (post) => savedKey(post.feedId, post.id),
  toItem: (post) => ({
    post: toSnapshot(post),
    created: Math.floor(Date.now() / 1000),
  }),
  messages: {
    saving: msg`Saving...`,
    saved: msg({ message: 'Saved', context: 'saved status' }),
    addFailed: msg`Failed to save post`,
    removing: msg`Removing...`,
    removed: msg`Removed from saved`,
    removeFailed: msg`Failed to remove saved post`,
    clearing: msg`Clearing saved posts...`,
    cleared: msg`Saved posts cleared`,
    clearFailed: msg`Failed to clear saved posts`,
  },
})

export const {
  getSaved,
  isSaved,
  loadSaved,
  toggleSaved,
  clearSaved,
  onSavedChange,
} = store

// A snapshot as JSON with every object's keys in order, so two copies of one
// post compare equal whatever order the server wrote their keys in.
function canonical(value: unknown): string {
  return JSON.stringify(value, (_key, item: unknown) =>
    item && typeof item === 'object' && !Array.isArray(item)
      ? Object.fromEntries(
          Object.keys(item)
            .sort()
            .map((key) => [key, (item as Record<string, unknown>)[key]])
        )
      : item
  )
}

// The snapshot last sent for each post, so a post shown on several pages is
// sent once for each version of it.
const sent = new Map<string, string>()

/** Brings the stored snapshot of a saved post up to date with the post as
 * shown, so the Saved page shows what the post carries now: a copy saved before
 * snapshots kept a content warning shows the post open. Does nothing for a
 * post that is not saved, or whose snapshot is already current. */
export function refreshSaved(post: FeedPost): void {
  // The copy saved from the post's own feed: a post another feed relays under
  // a saved post's id is not that post.
  const key = savedKey(post.feedId, post.id)
  const item = getSaved().find(
    (saved) => savedKey(saved.post.feedId, saved.post.id) === key
  )
  if (!item) return
  const snapshot = canonical(toSnapshot(post))
  if (snapshot === canonical(item.post) || sent.get(key) === snapshot) {
    return
  }
  sent.set(key, snapshot)
  // The reader asked for nothing here, so a failure is not shown: the old
  // snapshot stays, and the post is sent again the next time it is shown.
  refreshSnapshot(post).catch(() => {
    if (sent.get(key) === snapshot) sent.delete(key)
  })
}
