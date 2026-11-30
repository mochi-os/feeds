// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { act, renderHook } from '@testing-library/react'
import { useAuthStore } from '@mochi/web'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { useMarkAsRead } from './use-mark-as-read'

vi.mock('@/api/feeds', () => ({ feedsApi: { postsRead: vi.fn() } }))

function render() {
  const client = new QueryClient()
  return renderHook(() => useMarkAsRead('feed'), {
    wrapper: ({ children }: { children: ReactNode }) => (
      <QueryClientProvider client={client}>{children}</QueryClientProvider>
    ),
  })
}

describe('useMarkAsRead', () => {
  beforeEach(() => {
    vi.mocked(feedsApi.postsRead).mockReset()
    vi.mocked(feedsApi.postsRead).mockResolvedValue(undefined)
  })

  afterEach(() => {
    useAuthStore.setState({ isAuthenticated: false })
  })

  it('sends the posts a signed-in reader saw', () => {
    useAuthStore.setState({ isAuthenticated: true })
    const view = render()

    act(() => {
      view.result.current.markRead('post')
      view.result.current.flush()
    })

    expect(feedsApi.postsRead).toHaveBeenCalledWith('feed', ['post'])
  })

  it('sends nothing for a visitor who is not signed in', () => {
    useAuthStore.setState({ isAuthenticated: false })
    const view = render()

    act(() => {
      view.result.current.markRead('post')
      view.result.current.flush()
    })

    // THE POINT: the action refuses an anonymous caller, so asking it was a
    // request answered 401 for every batch of posts the visitor scrolled past.
    expect(feedsApi.postsRead).not.toHaveBeenCalled()
  })
})
