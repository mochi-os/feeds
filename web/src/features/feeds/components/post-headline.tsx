// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
//
// What a post says of itself above its text (phase 17): who boosted it here,
// that it is a memory from this day in an earlier year, that it is pinned,
// and that it is not public. To its owner, too, that its copies on other
// networks are still being made, or what they were made without. A feed's
// posts are the feed's, so the card names no author, whichever network a
// post came from.
import type { FeedPost } from '@/types'
import { Plural, Trans } from '@lingui/react/macro'
import { History, Loader2, Pin, Repeat2, TriangleAlert } from 'lucide-react'
import { safeHref } from '../utils'
import { visibilityIcon } from './post-features'

export function PostHeadline({ post }: { post: FeedPost }) {
  const boost = post.data?.boost
  const memory = post.data?.memory
  const Visibility = visibilityIcon(post.visibility)
  const badges =
    !!memory ||
    !!post.pinned ||
    (post.visibility && post.visibility !== 'public')
  const publishing = post.publishing?.state === 'pending'
  const unsent =
    post.publishing?.state === 'failed' ? (post.publishing.unsent ?? []) : []
  if (!boost && !badges && !publishing && unsent.length === 0) return null
  return (
    <div className='space-y-1'>
      {publishing && (
        <div className='text-muted-foreground flex items-center gap-1.5 text-xs'>
          <Loader2 className='size-3.5 animate-spin' />
          <Trans>Publishing to other networks</Trans>
        </div>
      )}
      {unsent.map((line, index) => (
        <div
          key={index}
          className='text-destructive flex items-start gap-1.5 text-xs'
        >
          <TriangleAlert className='mt-px size-3.5 shrink-0' />
          <span>{line}</span>
        </div>
      ))}
      {boost && (
        <div className='text-muted-foreground flex items-center gap-1.5 text-xs'>
          <Repeat2 className='size-3.5' />
          {boost.page ? (
            <a
              href={safeHref(boost.page)}
              target='_blank'
              rel='noopener noreferrer'
              className='hover:underline'
            >
              <Trans>Boosted by {boost.name || boost.address}</Trans>
            </a>
          ) : (
            <Trans>Boosted by {boost.name || boost.address}</Trans>
          )}
        </div>
      )}
      {badges && (
        <div className='text-muted-foreground flex flex-wrap items-center gap-3 text-xs'>
          {memory && (
            <span className='flex items-center gap-1'>
              <History className='size-3.5' />
              <Plural
                value={memory.years_ago}
                one='# year ago today'
                other='# years ago today'
              />
            </span>
          )}
          {!!post.pinned && (
            <span className='flex items-center gap-1'>
              <Pin className='size-3.5' />
              <Trans>Pinned</Trans>
            </span>
          )}
          {post.visibility === 'followers' && (
            <span className='flex items-center gap-1'>
              <Visibility className='size-3.5' />
              <Trans>Followers only</Trans>
            </span>
          )}
          {post.visibility === 'unlisted' && (
            <span className='flex items-center gap-1'>
              <Visibility className='size-3.5' />
              <Trans context='post visibility'>Unlisted</Trans>
            </span>
          )}
        </div>
      )}
    </div>
  )
}
