// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useEffect, useRef, useState } from 'react'
import type { FeedSummary } from '@/types'
import { Trans } from '@lingui/react/macro'
import {
  Button,
  ResponsiveDialog,
  ResponsiveDialogContent,
  ResponsiveDialogHeader,
  ResponsiveDialogTitle,
  ResponsiveDialogTrigger,
  reportPartFailure,
  useDiscardGuard,
  useFocusOnArrival,
  useLazyPart,
  type Upload,
} from '@mochi/web'
import { FilePlus2, Loader2 } from 'lucide-react'
import {
  clearedDraft,
  type NewPostDraft,
  type NewPostFormState,
  type NewPostInput,
  type PlacePickerMode,
} from './new-post-draft'
import { newPostForm } from './new-post-part'

const DRAWER = '[data-slot=drawer-content]'

export type { NewPostInput } from './new-post-draft'

type NewPostDialogProps = {
  feeds: FeedSummary[]
  onSubmit: (input: NewPostInput) => void | Promise<void>
  /** Controlled open state */
  open?: boolean
  /** Callback when open state changes */
  onOpenChange?: (open: boolean) => void
  /** Hide the trigger button (use when controlled externally) */
  hideTrigger?: boolean
  /** Always show the feed selector, even with a single feed */
  showFeedSelector?: boolean
  /** Byte progress of the submit upload, when the caller tracks it */
  progress?: Upload | null
  /** What the post says to begin with, as an app's Share hands it over. */
  body?: string
}

export function NewPostDialog({
  feeds,
  onSubmit,
  open,
  onOpenChange,
  hideTrigger,
  showFeedSelector,
  progress,
  body = '',
}: NewPostDialogProps) {
  const [internalOpen, setInternalOpen] = useState(false)
  // Use controlled state if provided, otherwise use internal state
  const isOpen = open !== undefined ? open : internalOpen
  const setIsOpen = onOpenChange ?? setInternalOpen

  // The draft lives here, above the dialog: ResponsiveDialog swaps its root
  // between a dialog and a drawer as the width crosses its breakpoint (a phone
  // turned on its side), which remounts the form, and the draft must survive
  // that, as must a send under way.
  const [form, setForm] = useState<NewPostFormState>(() => ({
    feedId: feeds[0]?.id ?? '',
    body,
    data: {},
    files: [],
    captions: {},
    accounts: null,
    features: {},
    poll: null,
    picked: [],
  }))
  const [placePickerMode, setPlacePickerMode] = useState<PlacePickerMode>(null)
  const [travellingPickerOpen, setTravellingPickerOpen] = useState(false)
  const [isSubmitting, setIsSubmitting] = useState(false)
  const [failed, setFailed] = useState(false)
  const draft: NewPostDraft = {
    form,
    setForm,
    placePickerMode,
    setPlacePickerMode,
    travellingPickerOpen,
    setTravellingPickerOpen,
    isSubmitting,
    setIsSubmitting,
    failed,
    setFailed,
  }

  useEffect(() => {
    if (feeds.length === 0) {
      setForm((prev) => ({ ...prev, feedId: '' }))
      return
    }

    const hasValidFeed = feeds.some((feed) => feed.id === form.feedId)
    if (!hasValidFeed) {
      setForm((prev) => ({ ...prev, feedId: feeds[0].id }))
    }
  }, [feeds, form.feedId])

  // The dialog cannot work without its form. It closes and says why, and the
  // next press asks for it again.
  const loadFailed = useCallback(
    (error: unknown) => {
      setIsOpen(false)
      void reportPartFailure(error)
    },
    [setIsOpen]
  )
  const loaded = useLazyPart(newPostForm, isOpen, loadFailed)
  const content = useRef<HTMLDivElement>(null)
  useFocusOnArrival(content, loaded)

  // Closing the dialog throws the draft away, so every way out of it - Escape,
  // the close button, Cancel, a drag down on the mobile drawer - asks first
  // when there is something to lose, and nothing closes it mid-send.
  const { requestClose, discardDialog } = useDiscardGuard({
    hasText: Boolean(
      form.body.trim() ||
      form.poll ||
      form.data.checkin ||
      form.data.travelling ||
      form.features.warning?.trim()
    ),
    hasFiles: form.files.length > 0,
    onDiscard: () => {
      // A failed send's retry goes with its draft: the dialog stays mounted
      // between openings, and the next starts afresh.
      setForm(clearedDraft)
      setFailed(false)
      setIsOpen(false)
    },
    locked: isSubmitting,
  })
  const handleOpenChange = (next: boolean) => {
    if (next) {
      setIsOpen(true)
      return
    }
    requestClose()
  }

  // One dialog from the first press: its title shows at once, and the form
  // takes the spinner's place when its code arrives, so the dialog does not
  // open a second time.
  return (
    <>
      <ResponsiveDialog
        open={isOpen}
        onOpenChange={handleOpenChange}
        shouldCloseOnInteractOutside={false}
      >
        {!hideTrigger && (
          <ResponsiveDialogTrigger asChild>
            <Button
              variant='outline'
              size='sm'
              className='shadow-sm transition-all duration-300 hover:scale-105 hover:shadow-md'
            >
              <FilePlus2 className='size-4' />
              <Trans>New post</Trans>
            </Button>
          </ResponsiveDialogTrigger>
        )}
        <ResponsiveDialogContent
          ref={content}
          // The post's body takes the focus as the dialog opens, ahead of the
          // feed picker the share page shows first: a picker with the focus
          // takes typed letters as a search, choosing another feed instead
          // of writing the post. The drawer focuses nothing, as before, so a
          // phone's keyboard does not come up over it.
          onOpenAutoFocus={(focus) => {
            const body =
              content.current?.querySelector<HTMLElement>('#new-post-body')
            if (!body || content.current?.matches(DRAWER)) return
            focus.preventDefault()
            body.focus()
          }}
          className='flex max-h-[90vh] flex-col sm:max-w-[720px]'
        >
          <ResponsiveDialogHeader>
            <ResponsiveDialogTitle>
              <Trans>New post</Trans>
            </ResponsiveDialogTitle>
          </ResponsiveDialogHeader>
          {loaded ? (
            <loaded.NewPostForm
              feeds={feeds}
              onSubmit={onSubmit}
              showFeedSelector={showFeedSelector}
              progress={progress}
              isOpen={isOpen}
              setIsOpen={setIsOpen}
              draft={draft}
            />
          ) : (
            <div className='flex justify-center py-8' aria-busy>
              <Loader2 className='text-muted-foreground size-6 animate-spin' />
            </div>
          )}
        </ResponsiveDialogContent>
      </ResponsiveDialog>
      {loaded && <loaded.NewPostPickers draft={draft} />}
      {discardDialog}
    </>
  )
}
