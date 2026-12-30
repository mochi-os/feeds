// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { renderHook } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { feedsKey, useFeedsWebsocket } from './useFeedsWebsocket'

const { subscribe, applyFrame, adjustUnread, refresh, auth } = vi.hoisted(
  () => ({
    subscribe: vi.fn(),
    applyFrame: vi.fn(),
    adjustUnread: vi.fn(),
    refresh: vi.fn(),
    auth: {
      isInitialized: true,
      isAuthenticated: true,
      token: 'token',
      identity: 'me',
    },
  })
)

vi.mock('@mochi/web', () => ({
  useAuthStore: (selector: (state: unknown) => unknown) => selector(auth),
  entityWebsocketManager: { subscribe },
}))
vi.mock('@/stores/feeds-store', () => ({
  useFeedsStore: { getState: () => ({ adjustUnread, refresh }) },
}))
vi.mock('@/lib/patch', () => ({ applyFrame }))

type Handler = (event: Record<string, unknown>) => void

/** Mounts the hook over one feed and gives its frame handler, with every reload of the post lists it asks for. */
function listen(onUpdate?: (feedId: string) => void, onSync?: () => void) {
  const client = new QueryClient()
  const invalidate = vi.spyOn(client, 'invalidateQueries')
  const wrapper = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={client}>{children}</QueryClientProvider>
  )
  renderHook(
    () =>
      useFeedsWebsocket(
        [{ id: 'feed-1', fingerprint: 'fp1' }],
        'me',
        onUpdate,
        vi.fn(),
        onSync
      ),
    { wrapper }
  )
  const handle = subscribe.mock.calls[0][1] as Handler
  const reloads = () =>
    invalidate.mock.calls.filter(
      ([filters]) =>
        (filters?.queryKey as string[] | undefined)?.[0] === 'posts'
    ).length
  return { handle, client, reloads }
}

beforeEach(() => {
  vi.clearAllMocks()
  subscribe.mockReturnValue(() => {})
  Object.assign(auth, {
    isAuthenticated: true,
    token: 'token',
    identity: 'me',
  })
})

// Core refuses a socket with no signed-in user, and a refused one is retried
// for as long as the page is open.
describe('useFeedsWebsocket for a reader who is not signed in', () => {
  function anonymous() {
    Object.assign(auth, { isAuthenticated: false, token: '' })
    const client = new QueryClient()
    const wrapper = ({ children }: { children: ReactNode }) => (
      <QueryClientProvider client={client}>{children}</QueryClientProvider>
    )
    return renderHook(
      () => useFeedsWebsocket([{ id: 'feed-1', fingerprint: 'fp1' }]),
      { wrapper }
    )
  }

  it('opens no socket', () => {
    anonymous()
    expect(subscribe).not.toHaveBeenCalled()
  })

  it('opens it once the reader signs in', () => {
    const { rerender } = anonymous()
    Object.assign(auth, { isAuthenticated: true, token: 'token' })
    rerender()
    expect(subscribe).toHaveBeenCalledWith(feedsKey, expect.any(Function))
  })
})

describe('useFeedsWebsocket sockets', () => {
  it('holds one socket on the aggregate key, however many feeds there are', () => {
    const client = new QueryClient()
    const wrapper = ({ children }: { children: ReactNode }) => (
      <QueryClientProvider client={client}>{children}</QueryClientProvider>
    )
    renderHook(
      () =>
        useFeedsWebsocket(
          [
            { id: 'feed-1', fingerprint: 'fp1' },
            { id: 'feed-2', fingerprint: 'fp2' },
            { id: 'feed-3', fingerprint: 'fp3' },
          ],
          'me'
        ),
      { wrapper }
    )

    expect(subscribe).toHaveBeenCalledTimes(1)
    expect(subscribe.mock.calls[0][0]).toBe(feedsKey)
  })
})

describe('useFeedsWebsocket frames about posts', () => {
  it('changes the one post and does not reload the list', () => {
    applyFrame.mockReturnValue(true)
    const { handle, client, reloads } = listen()
    const frame = {
      type: 'comment/create',
      feed: 'feed-1',
      post: 'p1',
      sender: 'other',
    }

    handle(frame)

    expect(applyFrame).toHaveBeenCalledWith(client, frame)
    expect(reloads()).toBe(0)
  })

  it('reloads the list for a frame that is not about one post', () => {
    applyFrame.mockReturnValue(false)
    const { handle, reloads } = listen()

    handle({ type: 'feed/update', feed: 'feed-1', sender: 'other' })

    expect(reloads()).toBe(1)
  })
})

// The page counts new posts in its header, and stops once the list holds them.
describe('useFeedsWebsocket frames about a feed as a whole', () => {
  it.each(['feed/update', 'feed/resynced'])(
    'tells the page the list reloads on %s',
    (type) => {
      applyFrame.mockReturnValue(false)
      const onSync = vi.fn()
      const { handle, reloads } = listen(undefined, onSync)

      handle({ type: 'feeds/frame', frame: { type, feed: 'feed-1' } })

      expect(onSync).toHaveBeenCalledTimes(1)
      expect(reloads()).toBe(1)
    }
  )

  it('says nothing for a new post, which waits to be shown', () => {
    const onSync = vi.fn()
    const { handle, reloads } = listen(undefined, onSync)

    handle({
      type: 'feeds/frame',
      frame: { type: 'post/create', feed: 'feed-1', post: 'p1' },
    })

    expect(onSync).not.toHaveBeenCalled()
    expect(reloads()).toBe(0)
  })
})

describe('useFeedsWebsocket frames on the aggregate key', () => {
  it('unwraps a feed frame and applies the frame inside it', () => {
    applyFrame.mockReturnValue(true)
    const { handle, client } = listen()
    const frame = {
      type: 'comment/create',
      feed: 'feed-1',
      post: 'p1',
      sender: 'other',
    }

    handle({ type: 'feeds/frame', feed: 'feed-1', frame })

    expect(applyFrame).toHaveBeenCalledWith(client, frame)
  })

  it('ignores a frame from a feed the page does not list', () => {
    applyFrame.mockReturnValue(false)
    const { handle, reloads } = listen()

    handle({
      type: 'feeds/frame',
      feed: 'source-1',
      frame: { type: 'post/create', feed: 'source-1', post: 'p9' },
    })
    handle({
      type: 'feeds/frame',
      feed: 'source-1',
      frame: { type: 'feed/update', feed: 'source-1' },
    })

    expect(adjustUnread).not.toHaveBeenCalled()
    expect(applyFrame).not.toHaveBeenCalled()
    expect(reloads()).toBe(0)
  })

  it('reloads the list when the socket reopens, and tells the page', () => {
    applyFrame.mockReturnValue(false)
    const onSync = vi.fn()
    const { handle, reloads } = listen(undefined, onSync)

    handle({ type: 'socket/reopen' })

    expect(onSync).toHaveBeenCalledTimes(1)
    expect(reloads()).toBe(1)
  })
})

// The owner removed the reader from a feed, or deleted it: the sidebar and the
// page's feeds are fetched again, as the single-feed page does, and the posts
// reload without the feed's.
describe('useFeedsWebsocket frames about a feed gone', () => {
  it.each(['feed/removed', 'feed/deleted'])(
    'fetches the feeds again and reloads the posts on %s',
    (type) => {
      applyFrame.mockReturnValue(false)
      const onUpdate = vi.fn()
      const { handle, reloads } = listen(onUpdate)

      handle({ type: 'feeds/frame', frame: { type, feed: 'feed-1' } })

      expect(refresh).toHaveBeenCalledTimes(1)
      expect(onUpdate).toHaveBeenCalledWith('feed-1')
      expect(reloads()).toBe(1)
    }
  )

  it('leaves the feeds alone for a frame about a post', () => {
    applyFrame.mockReturnValue(true)
    const { handle } = listen()

    handle({
      type: 'feeds/frame',
      frame: { type: 'post/edit', feed: 'feed-1', post: 'post-1' },
    })

    expect(refresh).not.toHaveBeenCalled()
  })
})

// The shell sends a fresh token every ten minutes: closing the socket on each
// lost whatever was sent in the gap.
describe('useFeedsWebsocket and the account', () => {
  function signed() {
    const client = new QueryClient()
    const wrapper = ({ children }: { children: ReactNode }) => (
      <QueryClientProvider client={client}>{children}</QueryClientProvider>
    )
    return renderHook(() => useFeedsWebsocket([{ id: 'feed-1' }], 'me'), {
      wrapper,
    })
  }

  it('keeps the socket through a token refresh', () => {
    const unsubscribe = vi.fn()
    subscribe.mockReturnValue(unsubscribe)
    const { rerender } = signed()

    Object.assign(auth, { token: 'token-2' })
    rerender()

    expect(unsubscribe).not.toHaveBeenCalled()
    expect(subscribe).toHaveBeenCalledTimes(1)
  })

  it('opens another for another account', () => {
    const unsubscribe = vi.fn()
    subscribe.mockReturnValue(unsubscribe)
    const { rerender } = signed()

    Object.assign(auth, { identity: 'other', token: 'token-2' })
    rerender()

    expect(unsubscribe).toHaveBeenCalledTimes(1)
    expect(subscribe).toHaveBeenCalledTimes(2)
  })
})
