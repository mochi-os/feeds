// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useState } from 'react'
import type { ReactionCounts, ReactionId } from '@/types'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Popover,
  PopoverContent,
  PopoverTrigger,
  Tooltip,
  TooltipContent,
  TooltipTrigger,
  cn,
  useFormat,
} from '@mochi/web'
import { SmilePlus } from 'lucide-react'
import { createPortal } from 'react-dom'
import { useReactionOptions } from '../constants'

type ReactionBarProps = {
  counts: ReactionCounts
  activeReaction?: ReactionId | null
  onSelect: (reaction: ReactionId | '') => void
  showCounts?: boolean
  showButton?: boolean
  variant?: 'ghost' | 'secondary'
  buttonClassName?: string
}

export function ReactionBar({
  counts,
  activeReaction,
  onSelect,
  showCounts = true,
  showButton = true,
  variant = 'ghost',
  buttonClassName,
}: ReactionBarProps) {
  const { t } = useLingui()
  const { formatNumber } = useFormat()
  const [open, setOpen] = useState(false)
  const reactionOptions = useReactionOptions()

  // Reactions with counts > 0, or the user's reaction even if count is 0
  const visibleReactions = reactionOptions.filter(
    (r) => (counts[r.id] ?? 0) > 0 || r.id === activeReaction
  )

  const handlePickerSelect = (id: ReactionId) => {
    // From picker: if already selected, remove it; otherwise select it
    const newReaction = activeReaction === id ? '' : id
    onSelect(newReaction)
    setOpen(false)
  }

  const buttonClass = cn(
    variant === 'secondary'
      ? 'react-btn text-muted-foreground hover:text-foreground inline-flex items-center gap-1 text-xs transition-colors'
      : 'react-btn inline-flex items-center gap-1.5 rounded-full px-2 py-1 text-xs text-muted-foreground transition-colors hover:bg-hover hover:text-foreground active:bg-interactive-active',
    buttonClassName
  )

  return (
    <div className='flex items-center gap-1'>
      {/* Reaction summary — chat-style: no chip bg; hide count when === 1 */}
      {showCounts &&
        visibleReactions
          .filter((r) => (counts[r.id] ?? 0) > 0 || r.id === activeReaction)
          .map((r) => {
            const baseCount = counts[r.id] ?? 0
            const isYours = r.id === activeReaction
            // If it's user's reaction and count is 0, treat as 1 (their reaction)
            const count = isYours && baseCount === 0 ? 1 : baseCount
            return (
              <Tooltip key={r.id} delayDuration={300}>
                <TooltipTrigger asChild>
                  <span
                    className={cn(
                      'inline-flex items-center gap-1 px-1 text-[11px] leading-none',
                      isYours
                        ? 'text-foreground font-semibold'
                        : 'text-muted-foreground'
                    )}
                  >
                    <span className='text-[13px]'>{r.emoji}</span>
                    {count > 1 ? <span>{formatNumber(count)}</span> : null}
                  </span>
                </TooltipTrigger>
                <TooltipContent side='bottom' className='text-xs'>
                  {r.label}
                  {isYours ? <Trans> (includes you)</Trans> : ''}
                </TooltipContent>
              </Tooltip>
            )
          })}

      {/* Add/change reaction button - shows user's reaction if they have one */}
      {showButton && (
        <Popover open={open} onOpenChange={setOpen}>
          {open &&
            createPortal(
              <div
                aria-hidden='true'
                // Just under the popover, over any open modal (lib/web's
                // --z-modal sits below --z-popover), so a picker opened over a
                // dialog can be dismissed by a tap outside it, as post-tags
                // does.
                className='fixed inset-0 z-[calc(var(--z-popover)-1)] md:hidden'
                onPointerDown={(e) => {
                  e.preventDefault()
                  e.stopPropagation()
                  setOpen(false)
                }}
                onClick={(e) => {
                  e.preventDefault()
                  e.stopPropagation()
                  setOpen(false)
                }}
              />,
              document.body
            )}
          <Tooltip>
            <TooltipTrigger asChild>
              <PopoverTrigger asChild>
                <button
                  type='button'
                  className={buttonClass}
                  aria-label={t`Add reaction`}
                >
                  <SmilePlus className='size-4' />
                </button>
              </PopoverTrigger>
            </TooltipTrigger>
            <TooltipContent>{t`Add reaction`}</TooltipContent>
          </Tooltip>
          <PopoverContent
            className='w-auto p-2'
            align='start'
            onPointerDown={(e) => e.stopPropagation()}
            onClick={(e) => e.stopPropagation()}
          >
            <div className='flex gap-1'>
              {reactionOptions.map((reaction) => (
                <Tooltip key={reaction.id} delayDuration={300}>
                  <TooltipTrigger asChild>
                    <button
                      type='button'
                      className={`hover:bg-hover active:bg-interactive-active rounded p-1.5 text-lg transition-colors ${
                        activeReaction === reaction.id
                          ? 'bg-foreground/10 ring-foreground/20 ring-1'
                          : ''
                      }`}
                      onPointerDown={(e) => e.preventDefault()}
                      onClick={() => handlePickerSelect(reaction.id)}
                    >
                      {reaction.emoji}
                    </button>
                  </TooltipTrigger>
                  <TooltipContent side='bottom' className='text-xs'>
                    {activeReaction === reaction.id ? (
                      <Trans>Remove {reaction.label}</Trans>
                    ) : (
                      reaction.label
                    )}
                  </TooltipContent>
                </Tooltip>
              ))}
            </div>
          </PopoverContent>
        </Popover>
      )}
    </div>
  )
}
