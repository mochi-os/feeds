// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// A post made at a place shows its map, whatever else it holds, until the
// writer takes the map away.
import { useState } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import type { FeedSummary } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import {
  ResponsiveDialog,
  ResponsiveDialogContent,
  type PostData,
} from '@mochi/web'
import {
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { NewPostFormState } from './new-post-draft'
import { NewPostForm } from './new-post-form'

vi.mock('@/api/feeds', () => ({
  feedsApi: { searchMembers: vi.fn(), getPublish: vi.fn() },
}))

const feed = { id: 'feed-1', name: 'Feed', privacy: 'private' } as FeedSummary
const place = { name: 'Tallinn', lat: 59.437, lon: 24.7536 }
const photo = new File(['x'], 'photo.jpg', { type: 'image/jpeg' })
const video = new File(['x'], 'video.mp4', { type: 'video/mp4' })
const paper = new File(['x'], 'paper.pdf', { type: 'application/pdf' })

function Form({
  data,
  onSubmit,
}: {
  data: PostData
  onSubmit: (input: unknown) => void
}) {
  const [form, setForm] = useState<NewPostFormState>({
    feedId: 'feed-1',
    body: '',
    data,
    files: [],
    captions: {},
    accounts: null,
    features: {},
    poll: null,
    picked: [],
  })
  return (
    <NewPostForm
      feeds={[feed]}
      onSubmit={onSubmit}
      isOpen
      setIsOpen={vi.fn()}
      draft={{
        form,
        setForm,
        placePickerMode: null,
        setPlacePickerMode: vi.fn(),
        travellingPickerOpen: false,
        setTravellingPickerOpen: vi.fn(),
        isSubmitting: false,
        setIsSubmitting: vi.fn(),
        failed: false,
        setFailed: vi.fn(),
      }}
    />
  )
}

describe("NewPostForm's map of its place", () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  const open = (data: PostData) => {
    const onSubmit = vi.fn()
    render(
      <QueryClientProvider client={new QueryClient()}>
        <I18nProvider i18n={i18n}>
          <ResponsiveDialog open>
            <ResponsiveDialogContent>
              <Form data={data} onSubmit={onSubmit} />
            </ResponsiveDialogContent>
          </ResponsiveDialog>
        </I18nProvider>
      </QueryClientProvider>
    )
    return {
      tile: () => screen.queryByRole('group', { name: 'Map' }),
      back: () => screen.queryByRole('button', { name: 'Map' }),
      add: (...files: File[]) =>
        fireEvent.change(document.querySelector('input[type=file]')!, {
          target: { files },
        }),
      post: async () => {
        fireEvent.submit(document.querySelector('form')!)
        await waitFor(() => expect(onSubmit).toHaveBeenCalledTimes(1))
        return onSubmit.mock.calls[0][0].data
      },
    }
  }

  it('leads the attachments, whatever they are, and is left unsaid', async () => {
    const { tile, back, add, post } = open({ checkin: place })
    add(paper, photo, video)
    const files = screen.getByRole('button', { name: 'Add files' })
    expect(tile()!.parentElement).toBe(files.parentElement)
    expect(tile()!.parentElement!.firstElementChild).toBe(tile())
    expect(tile()!.querySelector('.isolate')).not.toBeNull()
    expect(back()).toBeNull()
    expect(await post()).toEqual({ checkin: place })
  })

  it('goes with its button, leaving the place', async () => {
    const travelling = {
      origin: place,
      destination: { ...place, name: 'Tartu' },
    }
    const { tile, back, post } = open({ travelling })
    fireEvent.click(within(tile()!).getByRole('button', { name: 'Remove' }))
    expect(tile()).toBeNull()
    expect(back()).not.toBeNull()
    expect(screen.getByText('Tallinn – Tartu')).toBeInTheDocument()
    expect(await post()).toEqual({ travelling: { ...travelling, map: false } })
  })

  it('comes back as it was', async () => {
    const { tile, back, post } = open({ checkin: place })
    fireEvent.click(within(tile()!).getByRole('button', { name: 'Remove' }))
    fireEvent.click(back()!)
    expect(tile()).not.toBeNull()
    expect(back()).toBeNull()
    expect(await post()).toEqual({ checkin: place })
  })

  it('is not offered on a post with no place', () => {
    const { tile, back } = open({})
    expect(tile()).toBeNull()
    expect(back()).toBeNull()
  })
})
