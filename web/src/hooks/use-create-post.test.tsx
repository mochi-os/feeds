// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { act, renderHook } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { NewPostInput } from '@/features/feeds/components/new-post-dialog'
import { useCreatePost } from './use-create-post'

const { createPost } = vi.hoisted(() => ({ createPost: vi.fn() }))
vi.mock('@/api/feeds', () => ({ feedsApi: { createPost } }))

function submitter(client = new QueryClient()) {
  const wrapper = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={client}>
      <I18nProvider i18n={i18n}>{children}</I18nProvider>
    </QueryClientProvider>
  )
  return renderHook(() => useCreatePost(), { wrapper }).result
}

const input = (body: string) =>
  ({ feedId: 'f1', body, files: [], captions: [] }) as unknown as NewPostInput

const sentId = (call: number) => createPost.mock.calls[call][0].id as string

// A post whose answer was lost was most likely made: the same post sent again
// goes under the same id, so the server answers with it instead of a second.
describe('useCreatePost resending', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    createPost.mockReset()
  })

  it('sends a post again under the id its failed send had', async () => {
    createPost.mockRejectedValueOnce(new Error('lost')).mockResolvedValue({})
    const result = submitter()
    await act(() => result.current.submit(input('Hello')).catch(() => {}))
    await act(() => result.current.submit(input('Hello')))
    expect(sentId(0)).toMatch(/^[0-9a-f]{32}$/)
    expect(sentId(1)).toBe(sentId(0))
  })

  it('sends the next post, once one is made, under an id of its own', async () => {
    createPost.mockResolvedValue({})
    const result = submitter()
    await act(() => result.current.submit(input('Hello')))
    await act(() => result.current.submit(input('Hello')))
    expect(sentId(1)).not.toBe(sentId(0))
  })

  // Shown in the feed, the first was made though its answer was lost: the
  // retry settles the draft rather than sending it, or its files, again.
  it('settles the draft, sending nothing, once the first shows in the feed', async () => {
    createPost.mockRejectedValue(new Error('lost'))
    const client = new QueryClient()
    const result = submitter(client)
    await act(() => result.current.submit(input('Hello')).catch(() => {}))
    // CONTROL: not yet shown, the same post goes under the same id.
    await act(() => result.current.submit(input('Hello')).catch(() => {}))
    expect(sentId(1)).toBe(sentId(0))
    const first = sentId(0)
    client.setQueryData(['posts', 'f1', { aggregate: false }], {
      pages: [{ posts: [{ id: first }] }],
      pageParams: [undefined],
    })
    createPost.mockClear().mockResolvedValue({})
    await act(() => result.current.submit(input('Hello')))
    expect(createPost).not.toHaveBeenCalled()
    // Settled, the id is let go: the same post written again is a new one.
    await act(() => result.current.submit(input('Hello')))
    expect(sentId(0)).toMatch(/^[0-9a-f]{32}$/)
    expect(sentId(0)).not.toBe(first)
  })

  it('sends an edited post as a new one', async () => {
    createPost.mockRejectedValueOnce(new Error('lost')).mockResolvedValue({})
    const result = submitter()
    await act(() => result.current.submit(input('Hello')).catch(() => {}))
    await act(() => result.current.submit(input('Hello again')))
    expect(sentId(1)).not.toBe(sentId(0))
  })
})
