// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useEffect, useState } from 'react'
import type { FeedPost } from '@/types'
import { useLingui } from '@lingui/react/macro'
import { Tooltip, TooltipContent, TooltipTrigger, cn } from '@mochi/web'
import { Bookmark } from 'lucide-react'
import {
  isSaved,
  onSavedChange,
  refreshSaved,
  savedKey,
  toggleSaved,
} from '@/lib/saved'

interface SavedButtonProps {
  post: FeedPost
  className?: string
}

export function SavedButton({ post, className }: SavedButtonProps) {
  const { t } = useLingui()
  const [active, setActive] = useState(false)

  // Saved from this post's own feed: another feed's post sharing its id is
  // another saved post.
  useEffect(() => {
    const key = savedKey(post.feedId, post.id)
    setActive(isSaved(key))
    return onSavedChange(() => setActive(isSaved(key)))
  }, [post.feedId, post.id])

  // A saved post shown here brings its stored copy up to date.
  useEffect(() => {
    if (active) refreshSaved(post)
  }, [active, post])

  return (
    <Tooltip>
      <TooltipTrigger asChild>
        <button
          type='button'
          aria-label={active ? t`Remove from saved` : t`Save for later`}
          aria-pressed={active}
          className={cn(
            'text-muted-foreground hover:text-foreground -m-1 inline-flex items-center gap-1 p-1 transition-colors',
            // A filled bookmark is stored state and stays visible, like the
            // reaction chips; a hollow one is a transient action and reveals
            // on card hover with the rest, always shown on mobile. Collapses
            // its width rather than its display, so the row keeps its height.
            // It sits before the ⋯ menu, so it also stays open while a menu in
            // the action row is open, or the ⋯ would slide out from under it.
            !active &&
              'md:pointer-events-none md:max-w-0 md:overflow-hidden md:opacity-0 md:transition-all md:duration-200 md:group-focus-within/card:pointer-events-auto md:group-focus-within/card:max-w-8 md:group-focus-within/card:opacity-100 md:group-hover/card:pointer-events-auto md:group-hover/card:max-w-8 md:group-hover/card:opacity-100 md:group-has-[[data-state=open]]/actions:pointer-events-auto md:group-has-[[data-state=open]]/actions:max-w-8 md:group-has-[[data-state=open]]/actions:opacity-100',
            className
          )}
          onClick={(e) => {
            e.preventDefault()
            e.stopPropagation()
            toggleSaved(post)
          }}
        >
          <Bookmark
            className={`size-4 ${active ? 'text-foreground fill-current' : ''}`}
          />
        </button>
      </TooltipTrigger>
      <TooltipContent>
        {active ? t`Remove from saved` : t`Save for later`}
      </TooltipContent>
    </Tooltip>
  )
}
