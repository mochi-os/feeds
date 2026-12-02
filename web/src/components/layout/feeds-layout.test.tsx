// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { useAuthStore } from '@mochi/web'
import { act, render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'
import { loadSaved } from '@/lib/saved'
import { FeedsLayout } from './feeds-layout'

const state = vi.hoisted(() => ({
  listeners: [] as Array<(message: Record<string, unknown>) => void>,
  routed: false,
}))

vi.mock('@/api/feeds', () => ({ feedsApi: { view: vi.fn() } }))
vi.mock('@/lib/saved', () => ({ loadSaved: vi.fn() }))
vi.mock('@/features/feeds/components/create-feed-dialog', () => ({
  CreateFeedDialog: () => null,
}))
vi.mock('@/features/feeds/components/new-post-dialog', () => ({
  NewPostDialog: () => null,
}))

vi.mock('@mochi/web', async (original) => ({
  ...(await original<typeof import('@mochi/web')>()),
  // The sidebar's entries, each a button.
  AuthenticatedLayout: ({
    sidebarData,
  }: {
    sidebarData: {
      navGroups: { items: { title: string; onClick?: () => void }[] }[]
    }
  }) => (
    <ul>
      {sidebarData.navGroups
        .flatMap((group) => group.items)
        .map((item) => (
          <li key={item.title}>
            <button type='button' onClick={item.onClick}>
              {item.title}
            </button>
          </li>
        ))}
    </ul>
  ),
  isDomainEntityRouting: () => state.routed,
  CommandMenu: () => <div data-testid='command-menu' />,
  MapTilesProvider: ({ children }: { children: ReactNode }) => children,
  onShellMessage: (listener: (message: Record<string, unknown>) => void) => {
    state.listeners.push(listener)
    return () => {}
  },
}))

/** A request for the feed list that answers when told to. */
function pending() {
  let answer: (value: unknown) => void = () => {}
  const promise = new Promise((resolve) => {
    answer = resolve
  })
  return { promise, answer: () => answer({ data: { feeds: [] } }) }
}

function show() {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <I18nProvider i18n={i18n}>
        <FeedsLayout />
      </I18nProvider>
    </QueryClientProvider>
  )
}

/** The shell passes on a change to the reader's notifications. */
function notify(event: string) {
  act(() => {
    for (const listener of state.listeners) {
      listener({ type: 'notification-update', event })
    }
  })
}

beforeEach(() => {
  vi.clearAllMocks()
  state.listeners = []
  state.routed = false
  i18n.loadAndActivate({ locale: 'en', messages: {} })
  useFeedsStore.setState({ feeds: [], loaded: false, error: null })
  useAuthStore.setState({ isAuthenticated: true })
})

describe('feeds layout saved posts', () => {
  it('loads a signed-in reader’s saved posts', async () => {
    useFeedsStore.setState({ loaded: true })
    show()
    await act(async () => {})
    expect(loadSaved).toHaveBeenCalledTimes(1)
  })

  it('asks nothing on a domain routed to one feed, which cannot answer it', async () => {
    state.routed = true
    useFeedsStore.setState({ loaded: true })
    show()
    await act(async () => {})
    // THE POINT: the saved list is the app's own action, which such a domain
    // resolves only as the feed's, and refuses.
    expect(loadSaved).not.toHaveBeenCalled()
  })

  it('asks nothing for a visitor who is not signed in', async () => {
    useAuthStore.setState({ isAuthenticated: false })
    useFeedsStore.setState({ loaded: true })
    show()
    await act(async () => {})
    expect(loadSaved).not.toHaveBeenCalled()
  })
})

describe('feeds layout failed roster', () => {
  it('says the roster failed with a way to ask again', async () => {
    vi.mocked(feedsApi.view)
      .mockRejectedValueOnce({
        response: { status: 500, data: { error: 'Database busy' } },
      })
      .mockResolvedValue({ data: { feeds: [] } })
    show()

    const retry = await screen.findByRole('button', {
      name: 'Retry feeds load',
    })
    expect(useFeedsStore.getState().error).toBe('Database busy')

    await act(async () => retry.click())
    await vi.waitFor(() => expect(feedsApi.view).toHaveBeenCalledTimes(2))
    await vi.waitFor(() =>
      expect(
        screen.queryByRole('button', { name: 'Retry feeds load' })
      ).toBeNull()
    )
  })
})

describe('feeds layout', () => {
  it('does not ask for the feed list again when the route loader already holds it', async () => {
    useFeedsStore.setState({ loaded: true })

    show()
    await act(async () => {})

    expect(feedsApi.view).not.toHaveBeenCalled()
  })

  it('asks for the feed list once when nothing holds it', async () => {
    vi.mocked(feedsApi.view).mockResolvedValue({ data: { feeds: [] } })

    show()
    await act(async () => {})

    expect(feedsApi.view).toHaveBeenCalledTimes(1)
  })

  it('shares the load under way when notifications are read or cleared', async () => {
    const request = pending()
    vi.mocked(feedsApi.view).mockReturnValueOnce(request.promise as never)
    show()

    // Opening a feed clears its notifications while the sidebar is loading.
    notify('clear_object')
    await act(async () => request.answer())
    await act(async () => {})

    expect(feedsApi.view).toHaveBeenCalledTimes(1)
  })

  it('asks nothing when notifications are cleared after the list has loaded', async () => {
    vi.mocked(feedsApi.view).mockResolvedValue({ data: { feeds: [] } })
    show()
    await vi.waitFor(() => expect(useFeedsStore.getState().loaded).toBe(true))

    // The service announces a clear whether or not it cleared anything.
    notify('clear_object')
    await act(async () => {})

    expect(feedsApi.view).toHaveBeenCalledTimes(1)
  })

  it('asks again after the load under way when a notification arrives', async () => {
    const request = pending()
    vi.mocked(feedsApi.view)
      .mockReturnValueOnce(request.promise as never)
      .mockResolvedValue({ data: { feeds: [] } })
    show()

    // A new notification can come with a post the load under way predates.
    notify('new')
    expect(feedsApi.view).toHaveBeenCalledTimes(1)
    await act(async () => request.answer())

    await vi.waitFor(() => expect(feedsApi.view).toHaveBeenCalledTimes(2))
  })

  it('mounts the command menu itself, under the router it navigates with', async () => {
    useFeedsStore.setState({ loaded: true })
    show()
    await act(async () => {})

    expect(screen.getByTestId('command-menu')).toBeInTheDocument()
  })
})
