// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// What the new post dialog holds for its form: the draft and the form's own
// state, kept by the dialog so a remount of the form loses none of it.
import type { Dispatch, SetStateAction } from 'react'
import type { PostFeatures, PostPollInput } from '@/types'
import type { MentionUser, PostData } from '@mochi/web'

/** What the dialog posts. */
export type NewPostInput = {
  feedId: string
  body: string
  data?: PostData
  files: File[]
  captions: string[]
  accounts?: string[]
  features?: PostFeatures
  poll?: PostPollInput
  /** The ids of the people picked in the body whose tokens it still holds. */
  mentions?: string[]
}

export type NewPostFormState = {
  feedId: string
  body: string
  data: PostData
  files: File[]
  // Keyed by pendingFileKey so a reorder or removal never re-attaches a
  // caption to the wrong file.
  captions: Record<string, string>
  // The accounts on other networks this post goes to, once the writer has
  // changed the feed's own list; null leaves it to the feed.
  accounts: string[] | null
  // Visibility, content warning and sensitive flag; a poll while one is
  // being made (phase 17).
  features: PostFeatures
  poll: PostPollInput | null
  // The people picked from the mention list while writing the body.
  picked: MentionUser[]
}

export type PlacePickerMode = 'checkin' | null

export type NewPostDraft = {
  form: NewPostFormState
  setForm: Dispatch<SetStateAction<NewPostFormState>>
  placePickerMode: PlacePickerMode
  setPlacePickerMode: Dispatch<SetStateAction<PlacePickerMode>>
  travellingPickerOpen: boolean
  setTravellingPickerOpen: Dispatch<SetStateAction<boolean>>
  isSubmitting: boolean
  setIsSubmitting: Dispatch<SetStateAction<boolean>>
  // A rejected post keeps its draft and offers it back.
  failed: boolean
  setFailed: Dispatch<SetStateAction<boolean>>
}

/** The draft emptied, as a sent post or a discard leaves it, on its feed. */
export function clearedDraft(previous: NewPostFormState): NewPostFormState {
  return {
    ...previous,
    body: '',
    data: {},
    files: [],
    captions: {},
    accounts: null,
    features: {},
    poll: null,
    picked: [],
  }
}
