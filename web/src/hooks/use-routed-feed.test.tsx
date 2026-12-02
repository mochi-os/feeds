// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { act, renderHook, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { useRoutedFeed } from './use-routed-feed'

vi.mock('@/api/feeds', () => ({ feedsApi: { view: vi.fn(), get: vi.fn() } }))

const mine = { id: 'f1', fingerprint: 'fp1', name: 'Mine', owner: 1 }
const theirs = { id: 'f2', fingerprint: 'fp2', name: 'Theirs' }

function lookup(feedId: string) {
  return renderHook(
    () => useRoutedFeed(feedId, 'Failed to load feed sources'),
    {
      wrapper: ({ children }: { children: ReactNode }) => (
        <I18nProvider i18n={i18n}>{children}</I18nProvider>
      ),
    }
  )
}

describe('useRoutedFeed', () => {
  beforeEach(() => {
    i18n.loadAndActivate({ locale: 'en', messages: {} })
    vi.mocked(feedsApi.view).mockReset()
    vi.mocked(feedsApi.get).mockReset()
    vi.mocked(feedsApi.view).mockResolvedValue({
      data: { feeds: [mine] },
    } as never)
  })

  it("finds a feed in the reader's own list without fetching it", async () => {
    const { result } = lookup('fp1')
    await waitFor(() => expect(result.current.feed?.name).toBe('Mine'))
    expect(feedsApi.get).not.toHaveBeenCalled()
  })

  it('fetches a feed that is not in the list, by itself', async () => {
    vi.mocked(feedsApi.get).mockResolvedValue({
      data: { feed: theirs },
    } as never)
    const { result } = lookup('fp2')
    await waitFor(() => expect(result.current.feed?.name).toBe('Theirs'))
    expect(feedsApi.get).toHaveBeenCalledWith('fp2')
  })

  it('says a feed the server does not have is not found', async () => {
    vi.mocked(feedsApi.get).mockRejectedValue({ response: { status: 404 } })
    const { result } = lookup('fp2')
    await waitFor(() => expect(result.current.notFound).toBe(true))
    expect(result.current.error).toBeNull()
    expect(result.current.isLoading).toBe(false)
  })

  it("words a failure with the server's own reason, and asks again on retry", async () => {
    vi.mocked(feedsApi.get)
      .mockRejectedValueOnce({
        response: { status: 500, data: { error: 'Database busy' } },
      })
      .mockResolvedValue({ data: { feed: theirs } } as never)
    const { result } = lookup('fp2')

    // THE POINT: one wording for one failure, on the settings page and the
    // sources page alike: the server's reason, not the fallback.
    await waitFor(() =>
      expect(result.current.error?.message).toBe('Database busy')
    )

    act(() => result.current.retry())
    await waitFor(() => expect(result.current.feed?.name).toBe('Theirs'))
    expect(feedsApi.get).toHaveBeenCalledTimes(2)
  })
})
