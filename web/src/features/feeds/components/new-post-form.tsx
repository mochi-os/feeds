// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// The new post dialog's form and the pickers it opens, which load when the
// dialog first opens, or once the page has settled. The dialog itself, and
// the draft, belong to NewPostDialog.
import { useRef, useCallback, useMemo } from 'react'
import { useQuery } from '@tanstack/react-query'
import type { FeedSummary } from '@/types'
import { useLingui as useLinguiCore } from '@lingui/react'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Button,
  Label,
  MapView,
  MentionTextarea,
  mentionIds,
  PlacePicker,
  ResponsiveDialogClose,
  ResponsiveDialogFooter,
  PublishChoice,
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
  Tooltip,
  TooltipContent,
  TooltipTrigger,
  TravellingPicker,
  type PlaceData,
  type PostData,
  naturalCompare,
  cn,
  useImageObjectUrls,
  AttachmentComposer,
  AttachmentAddTile,
  dropActiveClass,
  useComposerDrop,
  mergePendingFiles,
  isMedia,
  isVideo,
  pendingFileKey,
  UploadProgress,
  moveItem,
  type ComposerItem,
  type Upload,
} from '@mochi/web'
import { X, MapPin, Plane, Send, Vote } from 'lucide-react'
import { feedsApi } from '@/api/feeds'
import {
  clearedDraft,
  type NewPostDraft,
  type NewPostInput,
} from './new-post-draft'
import { PollEditor, PostFeaturesFields, pollValid } from './post-features'

const MAX_ATTACHMENT_SIZE = 10 * 1024 * 1024 * 1024 // 10GB

type NewPostFormProps = {
  feeds: FeedSummary[]
  onSubmit: (input: NewPostInput) => void | Promise<void>
  /** Always show the feed selector, even with a single feed */
  showFeedSelector?: boolean
  /** Byte progress of the submit upload, when the caller tracks it */
  progress?: Upload | null
  isOpen: boolean
  setIsOpen: (open: boolean) => void
  /** The draft and the form's state, held by the dialog across a remount */
  draft: NewPostDraft
}

export function NewPostForm({
  feeds,
  onSubmit,
  showFeedSelector,
  progress,
  isOpen,
  setIsOpen,
  draft,
}: NewPostFormProps) {
  const { t } = useLingui()
  // The post's language is the writer's own, as the composer runs in it.
  const { i18n } = useLinguiCore()
  const {
    form,
    setForm,
    setPlacePickerMode,
    setTravellingPickerOpen,
    isSubmitting,
    setIsSubmitting,
    failed,
    setFailed,
  } = draft
  const fileInputRef = useRef<HTMLInputElement>(null)

  const attachmentPreviewUrls = useImageObjectUrls(form.files)
  // Where the chosen feed publishes: offered as switches on a public feed the
  // writer owns, preset from the feed's list (decision 27).
  const selectedFeed = feeds.find((f) => f.id === form.feedId)
  const publishQuery = useQuery({
    queryKey: ['feeds', 'publish', form.feedId],
    queryFn: () => feedsApi.getPublish(form.feedId),
    enabled: isOpen && !!selectedFeed && selectedFeed.privacy === 'public',
    retry: false,
  })
  const publishAccounts = publishQuery.data?.accounts ?? []
  const publishDefault = publishQuery.data?.publish ?? []
  const publishChosen = form.accounts ?? publishDefault

  const attachmentItems = useMemo<ComposerItem[]>(
    () =>
      form.files.map((file, index) => {
        const tooLarge = file.size > MAX_ATTACHMENT_SIZE
        return {
          key: pendingFileKey(file),
          name: file.name,
          size: file.size,
          type: file.type,
          previewUrl: isMedia(file.type) ? attachmentPreviewUrls[index] : null,
          previewKind: isVideo(file.type)
            ? ('video' as const)
            : ('image' as const),
          caption: form.captions[pendingFileKey(file)],
          meta: tooLarge ? <Trans>Too large</Trans> : undefined,
          state: tooLarge ? ('error' as const) : undefined,
          progress: progress?.slices?.[index],
        }
      }),
    [form.files, form.captions, attachmentPreviewUrls, progress]
  )

  const removeCheckin = () => {
    setForm((prev) => {
      const { checkin, ...rest } = prev.data
      return { ...prev, data: rest }
    })
  }

  const removeTravelling = () => {
    setForm((prev) => {
      const { travelling, ...rest } = prev.data
      return { ...prev, data: rest }
    })
  }

  // One staging path for the picker and for a drop, so the two cannot come to
  // disagree about what counts as a file already staged.
  const addFiles = useCallback(
    (picked: File[]) => {
      if (picked.length === 0) return
      setForm((prev) => ({
        ...prev,
        files: mergePendingFiles(prev.files, picked),
      }))
    },
    [setForm]
  )

  const handleFileChange = (event: React.ChangeEvent<HTMLInputElement>) => {
    // Copy the FileList before resetting the input: it is live, so clearing
    // the value empties it, and a state updater React defers would then read
    // no files and drop the pick silently.
    const picked = Array.from(event.target.files ?? [])
    // Reset input to allow selecting the same file again
    event.target.value = ''
    addFiles(picked)
  }

  // Check if travelling data is complete (both origin and destination have names)
  const hasTravelling =
    form.data.travelling?.origin?.name &&
    form.data.travelling?.destination?.name

  // Check if post has content (text, checkin, travelling, or files)
  const hasContent =
    form.body.trim() ||
    form.data.checkin ||
    hasTravelling ||
    form.files.length > 0

  const hasOversizedFile = form.files.some(
    (file) => file.size > MAX_ATTACHMENT_SIZE
  )
  const pollOk = pollValid(form.poll)

  // Claims the drop for the whole dialog. Without this the browser takes it,
  // navigates to the dropped file, and the draft goes with it.
  const { isDragActive, dropzoneProps } = useComposerDrop({
    onFiles: addFiles,
    disabled: isSubmitting,
  })

  const submit = useCallback(async () => {
    if (
      !form.feedId ||
      !hasContent ||
      hasOversizedFile ||
      !pollOk ||
      isSubmitting
    )
      return

    // Build clean data object - only include travelling if complete
    const cleanData: PostData = {}
    if (form.data.checkin) {
      cleanData.checkin = form.data.checkin
    }
    if (hasTravelling) {
      cleanData.travelling = form.data.travelling
    }

    const hasData = Object.keys(cleanData).length > 0
    setIsSubmitting(true)
    setFailed(false)
    try {
      await onSubmit({
        feedId: form.feedId,
        body: form.body,
        data: hasData ? cleanData : undefined,
        files: form.files,
        captions: form.files.map(
          (file) => form.captions[pendingFileKey(file)] ?? ''
        ),
        accounts: form.accounts ?? undefined,
        features: {
          ...form.features,
          language: form.features.language ?? i18n.locale.split('-')[0],
        },
        poll: form.poll
          ? {
              options: form.poll.options.map((o) => o.trim()),
              multiple: form.poll.multiple,
              duration: form.poll.duration ?? 86400,
            }
          : undefined,
        mentions: mentionIds(form.body, form.picked),
      })
      setForm(clearedDraft)
      setIsOpen(false)
    } catch {
      // The caller reports the reason; this only has to leave the dialog open
      // with the draft in it and the composer offering a retry.
      setFailed(true)
    } finally {
      setIsSubmitting(false)
    }
  }, [
    form,
    hasContent,
    hasOversizedFile,
    hasTravelling,
    i18n.locale,
    isSubmitting,
    onSubmit,
    pollOk,
    setForm,
    setIsOpen,
    setIsSubmitting,
    setFailed,
  ])

  const handleSubmit = useCallback(
    (event: React.FormEvent<HTMLFormElement>) => {
      event.preventDefault()
      void submit()
    },
    [submit]
  )

  return (
    <form
      className='flex min-h-0 flex-1 flex-col'
      onSubmit={handleSubmit}
      {...dropzoneProps}
    >
      <div
        className={cn(
          'min-h-0 flex-1 space-y-4 overflow-y-auto px-1',
          isDragActive && dropActiveClass
        )}
      >
        {(feeds.length > 1 || showFeedSelector) && (
          <div className='space-y-2'>
            <Label htmlFor='new-post-feed'>
              <Trans>Feed</Trans>
            </Label>
            <Select
              value={form.feedId}
              onValueChange={(value) =>
                setForm((prev) => ({
                  ...prev,
                  feedId: value,
                  accounts: null,
                }))
              }
            >
              <SelectTrigger
                id='new-post-feed'
                className='w-full justify-between'
              >
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                {[...feeds]
                  .sort((a, b) => naturalCompare(a.name, b.name))
                  .map((feed) => (
                    <SelectItem key={feed.id} value={feed.id}>
                      {feed.name}
                    </SelectItem>
                  ))}
              </SelectContent>
            </Select>
          </div>
        )}
        <div className='space-y-2'>
          <Label htmlFor='new-post-body'>
            <Trans>Post content</Trans>
          </Label>
          <MentionTextarea
            id='new-post-body'
            className='max-h-[50vh]'
            rows={8}
            placeholder={t`Markdown supported`}
            value={form.body}
            onValueChange={(value) =>
              setForm((prev) => ({ ...prev, body: value }))
            }
            onSearchPeople={(q) => feedsApi.searchMembers(form.feedId, q)}
            onMentionSelect={(person) =>
              setForm((prev) =>
                prev.picked.some((p) => p.id === person.id)
                  ? prev
                  : { ...prev, picked: [...prev.picked, person] }
              )
            }
          />
        </div>

        <PostFeaturesFields
          value={form.features}
          onChange={(features) => setForm((prev) => ({ ...prev, features }))}
          idPrefix='new-post'
        />

        {form.poll && (
          <PollEditor
            value={form.poll}
            onChange={(poll) => setForm((prev) => ({ ...prev, poll }))}
            onRemove={() => setForm((prev) => ({ ...prev, poll: null }))}
          />
        )}

        {/* Location display */}
        {(form.data.checkin || form.data.travelling) && (
          <div className='space-y-2'>
            {form.data.checkin && (
              <div className='space-y-2 rounded-[8px] border p-3'>
                <div className='flex items-center justify-between'>
                  <div className='flex items-center gap-2 text-sm'>
                    <MapPin className='text-primary size-4' />
                    <span>
                      <Trans>at {form.data.checkin.name}</Trans>
                    </span>
                  </div>
                  <Tooltip>
                    <TooltipTrigger asChild>
                      <Button
                        type='button'
                        variant='ghost'
                        size='icon'
                        className='size-6'
                        onClick={removeCheckin}
                        aria-label={t`Remove check-in`}
                      >
                        <X className='size-4' />
                      </Button>
                    </TooltipTrigger>
                    <TooltipContent>{t`Remove check-in`}</TooltipContent>
                  </Tooltip>
                </div>
                <MapView
                  lat={form.data.checkin.lat}
                  lon={form.data.checkin.lon}
                  category={form.data.checkin.category}
                />
              </div>
            )}
            {hasTravelling && form.data.travelling && (
              <div className='space-y-2 rounded-[8px] border p-3'>
                <div className='flex items-center justify-between'>
                  <div className='flex items-center gap-2 text-sm'>
                    <Plane className='text-primary size-4' />
                    <span>
                      {form.data.travelling.origin.name} –{' '}
                      {form.data.travelling.destination.name}
                    </span>
                  </div>
                  <Tooltip>
                    <TooltipTrigger asChild>
                      <Button
                        type='button'
                        variant='ghost'
                        size='icon'
                        className='size-6'
                        onClick={removeTravelling}
                        aria-label={t`Remove travel route`}
                      >
                        <X className='size-4' />
                      </Button>
                    </TooltipTrigger>
                    <TooltipContent>{t`Remove travel route`}</TooltipContent>
                  </Tooltip>
                </div>
                <MapView
                  lat={form.data.travelling.destination.lat}
                  lon={form.data.travelling.destination.lon}
                  name={form.data.travelling.destination.name}
                  origin={{
                    lat: form.data.travelling.origin.lat,
                    lon: form.data.travelling.origin.lon,
                    name: form.data.travelling.origin.name,
                  }}
                />
              </div>
            )}
          </div>
        )}

        {/* Location buttons - mutually exclusive, so no disabled state */}
        <div className='flex gap-2'>
          <Button
            type='button'
            variant='outline'
            size='sm'
            onClick={() => setPlacePickerMode('checkin')}
          >
            <MapPin className='size-4' />
            <Trans>Check-in</Trans>
          </Button>
          <Button
            type='button'
            variant='outline'
            size='sm'
            onClick={() => setTravellingPickerOpen(true)}
          >
            <Plane className='size-4' />
            <Trans>Travelling</Trans>
          </Button>
          {!form.poll && (
            <Button
              type='button'
              variant='outline'
              size='sm'
              onClick={() =>
                setForm((prev) => ({
                  ...prev,
                  poll: { options: ['', ''], multiple: false, duration: 86400 },
                }))
              }
            >
              <Vote className='size-4' />
              <Trans>Poll</Trans>
            </Button>
          )}
        </div>

        {/* Attachments. The add tile is the last cell of the grid rather
              than a button beneath it: adding files acts on this list, and a
              cell the size of a tile is also what tells an empty composer that
              the area exists at all. */}
        <div className='space-y-2'>
          <AttachmentComposer
            items={attachmentItems}
            layout='grid'
            preview='tile'
            groupMedia
            blockLabels={{
              media: <Trans>Photos and videos</Trans>,
              files: <Trans>Files</Trans>,
            }}
            addSlot={
              <AttachmentAddTile
                label={<Trans>Add files</Trans>}
                onClick={() => fileInputRef.current?.click()}
                disabled={isSubmitting}
              />
            }
            state={isSubmitting ? 'uploading' : failed ? 'error' : 'idle'}
            onRetry={() => void submit()}
            onRemove={(index) =>
              setForm((prev) => ({
                ...prev,
                files: prev.files.filter((_, i) => i !== index),
              }))
            }
            onReorder={(from, to) =>
              setForm((prev) => ({
                ...prev,
                files: moveItem(prev.files, from, to),
              }))
            }
            onCaption={(index, caption) =>
              setForm((prev) => {
                const file = prev.files[index]
                if (!file) return prev
                const captions = { ...prev.captions }
                if (caption) captions[pendingFileKey(file)] = caption
                else delete captions[pendingFileKey(file)]
                return { ...prev, captions }
              })
            }
          />

          {/* Hidden file input. It takes any file, as a drop and the
                    edit form do: the size check and the server decide what
                    is refused. */}
          <input
            ref={fileInputRef}
            type='file'
            multiple
            className='hidden'
            onChange={handleFileChange}
          />
        </div>

        <PublishChoice
          label={t`Also post to`}
          accounts={publishAccounts}
          selected={publishChosen}
          onChange={(accounts) => setForm((prev) => ({ ...prev, accounts }))}
        />
      </div>
      <UploadProgress progress={progress ?? null} className='pt-2' />
      <ResponsiveDialogFooter className='gap-2 pt-4'>
        <ResponsiveDialogClose asChild>
          <Button type='button' variant='outline' disabled={isSubmitting}>
            <Trans>Cancel</Trans>
          </Button>
        </ResponsiveDialogClose>
        <Button
          type='submit'
          loading={isSubmitting}
          icon={<Send className='size-4' />}
          disabled={!form.feedId || !hasContent || hasOversizedFile || !pollOk}
        >
          <Trans>Post</Trans>
        </Button>
      </ResponsiveDialogFooter>
    </form>
  )
}

// The pickers the form's Check-in and Travelling open. Beside the dialog
// rather than in it, as they always were.
export function NewPostPickers({ draft }: { draft: NewPostDraft }) {
  const { t } = useLingui()
  const {
    setForm,
    placePickerMode,
    setPlacePickerMode,
    travellingPickerOpen,
    setTravellingPickerOpen,
  } = draft

  const handlePlaceSelect = (place: PlaceData) => {
    if (placePickerMode === 'checkin') {
      // Checkin and travelling are mutually exclusive
      setForm((prev) => {
        const { travelling, ...rest } = prev.data
        return { ...prev, data: { ...rest, checkin: place } }
      })
      setPlacePickerMode(null)
    }
  }

  const handleTravellingSelect = (
    origin: PlaceData,
    destination: PlaceData
  ) => {
    // Checkin and travelling are mutually exclusive
    setForm((prev) => {
      const { checkin, ...rest } = prev.data
      return { ...prev, data: { ...rest, travelling: { origin, destination } } }
    })
    setPlacePickerMode(null)
  }

  return (
    <>
      <PlacePicker
        open={placePickerMode !== null}
        onOpenChange={(open) => !open && setPlacePickerMode(null)}
        onSelect={handlePlaceSelect}
        title={placePickerMode === 'checkin' ? t`Check in` : t`Select location`}
      />
      <TravellingPicker
        open={travellingPickerOpen}
        onOpenChange={setTravellingPickerOpen}
        onSelect={handleTravellingSelect}
      />
    </>
  )
}
