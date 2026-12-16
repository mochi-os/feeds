// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useEffect, useMemo, useState } from 'react'
import type { FeedPost, SavedItem, SavedPostSnapshot } from '@/types'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Button,
  ConfirmDialog,
  EmptyState,
  Main,
  PageHeader,
  useAuthStore,
  usePageTitle,
} from '@mochi/web'
import { Bookmark, Trash2 } from 'lucide-react'
import {
  clearSaved,
  getSaved,
  loadSaved,
  onSavedChange,
  savedOffered,
} from '@/lib/saved'
import { createReactionCounts } from '@/features/feeds/constants'
import { FeedPosts } from '../components/feed-posts'

// Rebuild a FeedPost from the snapshot so the saved list reuses the FeedPosts
// card; uncaptured fields get defaults and the card renders read-only.
function snapshotToPost(s: SavedPostSnapshot): FeedPost {
  return {
    id: s.id,
    feedId: s.feedId,
    feedFingerprint: s.feedFingerprint,
    feedName: s.feedName,
    author: s.author,
    created: s.created,
    body: s.body,
    bodyHtml: s.bodyHtml,
    data: s.data,
    tags: s.tags,
    attachments: s.attachments,
    reactions: s.reactions ?? createReactionCounts(),
    comments: [],
    warning: s.warning,
    sensitive: s.sensitive,
    visibility: s.visibility,
    language: s.language,
  }
}

export function SavedPage() {
  const { t } = useLingui()
  usePageTitle(t`Saved`)
  const [saved, setSaved] = useState<SavedItem[]>(getSaved())
  const [showClearConfirm, setShowClearConfirm] = useState(false)

  // The route leads elsewhere where saved posts are not offered; asked only
  // where they are, so nothing asks for a list that cannot answer.
  const offered = savedOffered(
    useAuthStore((state) => state.isAuthenticated)
  )
  useEffect(() => {
    const unsubscribe = onSavedChange(() => setSaved(getSaved()))
    if (offered) void loadSaved()
    return unsubscribe
  }, [offered])

  const posts = useMemo(
    () => saved.map((item) => snapshotToPost(item.post)),
    [saved]
  )

  const noop = () => {}

  return (
    <>
      <PageHeader
        icon={<Bookmark className='size-4 md:size-5' />}
        title={t`Saved`}
        actions={
          saved.length > 0 ? (
            <Button
              variant='outline'
              size='sm'
              onClick={() => setShowClearConfirm(true)}
            >
              <Trans>Clear all</Trans>
            </Button>
          ) : undefined
        }
      />
      <Main fixed>
        <div className='flex-1 overflow-y-auto px-2 md:px-0'>
          {saved.length === 0 ? (
            <div className='py-24'>
              <EmptyState
                icon={Bookmark}
                title={t`Nothing saved yet`}
                description={t`Tap the bookmark on any post to save it here for later.`}
              />
            </div>
          ) : (
            <div className='pb-20'>
              <FeedPosts
                posts={posts}
                readOnly
                showFeedName
                isLoggedIn
                commentDrafts={{}}
                onDraftChange={noop}
                onAddComment={noop}
                onReplyToComment={noop}
                onPostReaction={noop}
                onCommentReaction={noop}
              />
            </div>
          )}
        </div>
      </Main>

      <ConfirmDialog
        open={showClearConfirm}
        onOpenChange={setShowClearConfirm}
        title={<Trans>Clear all saved posts?</Trans>}
        desc={
          <Trans>
            This removes every post from your saved list. This cannot be undone.
          </Trans>
        }
        destructive
        confirmText={<Trans>Clear all</Trans>}
        icon={<Trash2 className='size-4' />}
        handleConfirm={() => {
          clearSaved()
          setShowClearConfirm(false)
        }}
      />
    </>
  )
}
