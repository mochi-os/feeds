// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import type { FeedSummary } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { useAuthStore } from '@mochi/web'
import { act, fireEvent, render, screen, within } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { useFeedsStore } from '@/stores/feeds-store'
import { loadSaved } from '@/lib/saved'
import { newPostForm } from '@/features/feeds/components/new-post-part'
import { FeedsLayout } from './feeds-layout'

const state = vi.hoisted(() => ({
  listeners: [] as Array<(message: Record<string, unknown>) => void>,
  routed: false,
  /** Lets the new post form's code arrive, which waits until then. */
  release: undefined as unknown as () => void,
  arrived: undefined as unknown as Promise<void>,
  /** The parts asked for once the page has settled. */
  preloaded: new Set<unknown>(),
  /** The feed saved as the one the app opens on. */
  last: vi.fn(),
  /** The error toasts shown. */
  error: vi.fn(),
}))
state.arrived = new Promise<void>((resolve) => {
  state.release = resolve
})

vi.mock('@/api/feeds', () => ({ feedsApi: { view: vi.fn() } }))
vi.mock('@/lib/saved', async (original) => ({
  ...(await original<typeof import('@/lib/saved')>()),
  loadSaved: vi.fn(),
}))
vi.mock('@/hooks/use-feeds-storage', () => ({ setLastFeed: state.last }))
vi.mock('@/features/feeds/components/create-feed-dialog', () => ({
  CreateFeedDialog: () => null,
}))
vi.mock('@/features/feeds/components/new-post-form', async () => {
  await state.arrived
  return {
    NewPostForm: () => (
      <div data-testid='new-post-form'>
        <textarea aria-label='Post content' />
      </div>
    ),
    NewPostPickers: () => null,
  }
})

vi.mock('@mochi/web', async (original) => {
  const { useSidebarContext } = await import('@/context/sidebar-context')
  const actual = await original<typeof import('@mochi/web')>()
  return {
    ...actual,
    toast: { ...actual.toast, error: state.error },
    // The sidebar's entries, each a button, and a feed page's New post.
    AuthenticatedLayout: ({
      sidebarData,
    }: {
      sidebarData: {
        navGroups: {
          items: {
            title: string
            meta?: string
            onClick?: () => void
            onSelect?: () => void
          }[]
        }[]
      }
    }) => {
      const { openNewPostDialog } = useSidebarContext()
      return (
        <ul>
          {sidebarData.navGroups
            .flatMap((group) => group.items)
            .map((item) => (
              <li key={item.title}>
                <button type='button' onClick={item.onClick ?? item.onSelect}>
                  {item.title}
                </button>
                {item.meta && <span>{item.meta}</span>}
              </li>
            ))}
          <li>
            <button
              type='button'
              onClick={() =>
                openNewPostDialog({
                  id: 'f1',
                  fingerprint: 'f1',
                  name: 'Mine',
                  unreadPosts: 0,
                } as FeedSummary)
              }
            >
              Open new post
            </button>
          </li>
        </ul>
      )
    },
    isDomainEntityRouting: () => state.routed,
    usePreloadWhenIdle: (part: unknown) => {
      state.preloaded.add(part)
    },
    MapTilesProvider: ({ children }: { children: ReactNode }) => children,
    onShellMessage: (listener: (message: Record<string, unknown>) => void) => {
      state.listeners.push(listener)
      return () => {}
    },
  }
})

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
    // Nor does the sidebar lead to a Saved page that could only fail there.
    expect(screen.queryByRole('button', { name: 'Saved' })).toBeNull()
    expect(screen.getByRole('button', { name: 'Find feeds' })).toBeTruthy()
  })

  it('offers a signed-in reader the Saved page', async () => {
    useFeedsStore.setState({ loaded: true })
    show()
    await act(async () => {})
    expect(screen.getByRole('button', { name: 'Saved' })).toBeTruthy()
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
    // The server's reason is on the entry, not only in the store.
    expect(screen.getByText('Database busy')).toBeTruthy()

    await act(async () => retry.click())
    await vi.waitFor(() => expect(feedsApi.view).toHaveBeenCalledTimes(2))
    await vi.waitFor(() =>
      expect(
        screen.queryByRole('button', { name: 'Retry feeds load' })
      ).toBeNull()
    )
    expect(screen.queryByText('Database busy')).toBeNull()
    expect(state.error).not.toHaveBeenCalled()
  })

  // A retry the reader pressed that fails again says why, as a refusal a
  // retry cannot lift would otherwise look like nothing happened.
  it('says why when a retry fails again', async () => {
    vi.mocked(feedsApi.view).mockRejectedValue({
      response: { status: 403, data: { error: 'You are blocked' } },
    })
    show()

    const retry = await screen.findByRole('button', {
      name: 'Retry feeds load',
    })
    expect(state.error).not.toHaveBeenCalled()
    await act(async () => retry.click())
    await vi.waitFor(() =>
      expect(state.error).toHaveBeenCalledWith('You are blocked')
    )
    expect(feedsApi.view).toHaveBeenCalledTimes(2)
    expect(screen.getByText('You are blocked')).toBeTruthy()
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
})

// The new post form's code loads when it is first wanted. Until it is here
// the dialog opens waiting, so the press that asked for it is answered at once,
// and the form arrives in that same dialog, which does not open a second time.
describe('feeds layout new post while its code loads', () => {
  it('opens the dialog waiting, and the form arrives in it', async () => {
    useFeedsStore.setState({
      loaded: true,
      feeds: [
        { id: 'f1', fingerprint: 'f1', name: 'Mine', unreadPosts: 0 },
      ] as never,
    })
    show()
    await act(async () =>
      screen.getByRole('button', { name: 'Open new post' }).click()
    )
    const dialog = await screen.findByRole('dialog', { name: 'New post' })
    expect(screen.queryByTestId('new-post-form')).toBeNull()
    // CONTROL: waiting, the dialog gave the focus to its close button.
    await vi.waitFor(() =>
      expect(document.activeElement).toBe(
        within(dialog).getByRole('button', { name: 'Close' })
      )
    )
    state.release()
    expect(
      await within(dialog).findByTestId('new-post-form')
    ).toBeInTheDocument()
    // The form takes the focus as it arrives, so typing goes into it.
    await vi.waitFor(() =>
      expect(document.activeElement).toBe(
        within(dialog).getByLabelText('Post content')
      )
    )
    // THE POINT: the same dialog, not a second one opening in its place.
    expect(dialog).toBeInTheDocument()
    expect(screen.getByRole('dialog', { name: 'New post' })).toBe(dialog)
  })
})

// The dialog mounts only once a feed's New post names it, so the layout asks
// for the form itself once the page has settled, to have it for the first
// press.
describe('feeds layout new post before any press', () => {
  it('asks for the form once the page has settled', () => {
    state.preloaded.clear()
    useFeedsStore.setState({ loaded: true, feeds: [] as never })
    show()
    expect(state.preloaded.has(newPostForm)).toBe(true)
  })
})

// Closing leaves the dialog mounted, closed, so its closing animation plays:
// Radix keeps a closing element in the page until its animation ends.
describe('feeds layout new post closing', () => {
  it('keeps the dialog in the page as it closes, for its animation', async () => {
    const style = document.createElement('style')
    // As the dialog's animate-in and animate-out classes do: an animation of
    // its own for each state.
    style.textContent =
      '[role=dialog][data-state=open] { animation-name: opening; }' +
      '[role=dialog][data-state=closed] { animation-name: closing; }'
    document.head.append(style)
    // Radix reads the animation from the computed style it took as the
    // element mounted. A browser's is live; jsdom's is a snapshot, so the
    // animation name is read afresh here. jsdom has no CSS.escape either,
    // which Radix matches an ending animation's name with.
    vi.stubGlobal('CSS', { escape: (name: string) => name })
    const computed = window.getComputedStyle.bind(window)
    const live = vi
      .spyOn(window, 'getComputedStyle')
      .mockImplementation((element, pseudo) => {
        const styles = computed(element, pseudo)
        return new Proxy(styles, {
          get: (target, key) => {
            if (key === 'animationName') return computed(element).animationName
            const value = Reflect.get(target, key)
            return typeof value === 'function' ? value.bind(target) : value
          },
        })
      })
    try {
      useFeedsStore.setState({
        loaded: true,
        feeds: [
          { id: 'f1', fingerprint: 'f1', name: 'Mine', unreadPosts: 0 },
        ] as never,
      })
      show()
      await act(async () =>
        screen.getByRole('button', { name: 'Open new post' }).click()
      )
      const dialog = await screen.findByRole('dialog', { name: 'New post' })

      fireEvent.keyDown(dialog, { key: 'Escape' })

      // THE POINT: still in the page, closed, while it animates out.
      await vi.waitFor(() =>
        expect(dialog).toHaveAttribute('data-state', 'closed')
      )
      expect(dialog).toBeInTheDocument()
      // jsdom has no AnimationEvent to carry the name.
      const ended = new Event('animationend', { bubbles: true })
      Object.defineProperty(ended, 'animationName', { value: 'closing' })
      act(() => {
        dialog.dispatchEvent(ended)
      })
      await vi.waitFor(() => expect(dialog).not.toBeInTheDocument())
    } finally {
      live.mockRestore()
      vi.unstubAllGlobals()
      style.remove()
    }
  })
})

// New post on a feed page opens with the page's own record of the feed, so a
// press before the sidebar's list holds the feed (still loading, or a feed
// just made) opens the dialog then, not later by itself when the list does.
describe('feeds layout new post for a feed the sidebar does not hold', () => {
  it("opens at once with the page's feed", async () => {
    useFeedsStore.setState({ loaded: true, feeds: [] as never })
    show()
    await act(async () =>
      screen.getByRole('button', { name: 'Open new post' }).click()
    )
    expect(
      await screen.findByRole('dialog', { name: 'New post' })
    ).toBeInTheDocument()
  })
})

// The app opens on the feed last picked in its sidebar. Opening a feed from a
// notification or a link does not change it: only a pick here does.
describe('feeds layout picks', () => {
  it('keeps the feed picked in the sidebar, or All feeds, as the one the app opens on', async () => {
    useFeedsStore.setState({
      loaded: true,
      feeds: [
        { id: '1Entity', fingerprint: 'fp', name: 'Mine', unreadPosts: 0 },
      ] as never,
    })
    show()
    fireEvent.click(await screen.findByRole('button', { name: 'Mine' }))
    expect(state.last).toHaveBeenLastCalledWith('fp')
    fireEvent.click(screen.getByRole('button', { name: 'All feeds' }))
    expect(state.last).toHaveBeenLastCalledWith(null)
    fireEvent.click(screen.getByRole('button', { name: 'Saved' }))
    expect(state.last).toHaveBeenCalledTimes(2)
  })
})
