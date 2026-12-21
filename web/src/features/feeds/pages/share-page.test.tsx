// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
//
// /feeds/share, where another app's "Post to a feed" lands: the new post
// dialog filled in from the address, posting only when the user posts.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { Route } from '@/routes/_authenticated/share'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { newPostForm } from '@/features/feeds/components/new-post-part'
import { SharePage } from './share-page'

const state = vi.hoisted(() => ({
  feeds: [] as unknown[],
  loaded: true,
  error: null as string | null,
  /** The store's roster load, which keeps a failure as its error. */
  load: vi.fn(),
  submit: vi.fn(),
  navigate: vi.fn(),
  /** The window's history length: above one, there is a page to go back to. */
  length: 1,
  back: vi.fn(),
  shellBack: vi.fn(),
  shell: false,
  create: vi.fn(),
}))

vi.mock('@/stores/feeds-store', () => {
  const read = () => ({
    feeds: state.feeds,
    loaded: state.loaded,
    error: state.error,
    load: state.load,
  })
  return {
    useFeedsStore: Object.assign(
      (select: (s: unknown) => unknown) => select(read()),
      { getState: read }
    ),
  }
})
vi.mock('@/context/sidebar-context', () => ({
  useSidebarContext: () => ({ openCreateFeedDialog: state.create }),
}))
vi.mock('@/hooks/use-create-post', () => ({
  useCreatePost: () => ({ submit: state.submit, progress: null }),
}))
vi.mock('@/api/feeds', () => ({
  feedsApi: {
    searchMembers: vi.fn().mockResolvedValue([]),
    getPublish: vi.fn().mockResolvedValue({
      accounts: [
        {
          id: 'm1',
          type: 'mastodon',
          identifier: '@me@social.example',
          name: 'Me',
          hosted: true,
        },
        {
          id: 'b1',
          type: 'bluesky',
          identifier: 'me.bsky.example',
          name: 'Me',
          hosted: true,
        },
      ],
      publish: ['m1', 'b1'],
    }),
  },
}))
vi.mock('@tanstack/react-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@tanstack/react-router')>()),
  useNavigate: () => state.navigate,
}))
// In the shell, the shell decides; outside it, lib/web's own decision runs,
// on the window's history.
vi.mock('@mochi/web', async (importOriginal) => {
  const original = await importOriginal<typeof import('@mochi/web')>()
  return {
    ...original,
    useScreenSize: () => ({ isMobile: false }),
    isInShell: () => state.shell,
    shellNavigateBack: (otherwise?: () => void) =>
      state.shell
        ? state.shellBack(otherwise)
        : original.shellNavigateBack(otherwise),
  }
})

const journal = {
  id: 'feeds/f1',
  fingerprint: 'abcdefghi',
  name: 'Journal',
  privacy: 'public',
  isOwner: true,
}

function show() {
  const client = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  })
  render(
    <QueryClientProvider client={client}>
      <I18nProvider i18n={i18n}>
        <SharePage />
      </I18nProvider>
    </QueryClientProvider>
  )
}

/**
 * Closes the dialog without posting. What was shared is a draft, so Cancel
 * asks first, and the reader throws it away.
 */
async function cancel() {
  fireEvent.click(await screen.findByRole('button', { name: 'Cancel' }))
  fireEvent.click(await screen.findByRole('button', { name: 'Discard' }))
}

describe('the share address', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    state.feeds = [
      journal,
      { id: 'feeds/f2', name: 'Someone else', isOwner: false },
    ]
    state.loaded = true
    state.submit = vi.fn().mockResolvedValue(undefined)
    state.navigate = vi.fn()
    state.length = 1
    state.back = vi
      .spyOn(window.history, 'back')
      .mockImplementation(() => undefined)
    vi.spyOn(window.history, 'length', 'get').mockImplementation(
      () => state.length
    )
    state.shellBack = vi.fn()
    state.shell = false
    state.create = vi.fn()
    window.history.replaceState(
      null,
      '',
      '/feeds/share?text=Launch+party&url=https%3A%2F%2Fexample.org%2Fe1'
    )
  })

  afterEach(() => {
    vi.restoreAllMocks()
    window.history.replaceState(null, '', '/')
  })

  it('opens the new post dialog filled in from the address', async () => {
    show()
    expect(await screen.findByLabelText('Post content')).toHaveValue(
      'Launch party\n\nhttps://example.org/e1'
    )
    // Only the user's own feeds, to choose from.
    expect(screen.getByText('Feed')).toBeTruthy()
    expect(screen.queryByText('Someone else')).toBeNull()
    expect(state.submit).not.toHaveBeenCalled()
  })

  // The feed picker comes first, and a picker with the focus takes typed
  // letters as a search: the first keys of the post would choose another
  // feed instead of reaching the body.
  it('starts at the post, not the feed picker', async () => {
    // As the share route's loader does, the form is here as the page opens.
    await newPostForm.load()
    show()
    const body = await screen.findByLabelText('Post content')
    // CONTROL: the picker is there, ahead of the body.
    const picker = screen.getByLabelText('Feed')
    expect(
      picker.compareDocumentPosition(body) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy()
    // THE POINT: the body has the focus.
    await waitFor(() => expect(document.activeElement).toBe(body))
  })

  it("posts to the chosen feed and opens that feed's page", async () => {
    show()
    await screen.findByRole('button', { name: /Also post to/ })
    fireEvent.click(screen.getByRole('button', { name: 'Post' }))
    await waitFor(() => expect(state.submit).toHaveBeenCalledTimes(1))
    expect(state.submit.mock.calls[0][0]).toMatchObject({
      feedId: 'feeds/f1',
      body: 'Launch party\n\nhttps://example.org/e1',
    })
    // The feed's own Also post to, unchanged.
    expect(state.submit.mock.calls[0][0].accounts).toBeUndefined()
    await waitFor(() =>
      expect(state.navigate).toHaveBeenCalledWith({
        to: '/$feedId',
        params: { feedId: 'abcdefghi' },
        replace: true,
      })
    )
    expect(state.back).not.toHaveBeenCalled()
  })

  // A share whose words already hold its address, with space around them,
  // fills the post as Chat's share words it: the address once, no stray
  // space.
  it('words the share through the one function Chat uses', async () => {
    window.history.replaceState(
      null,
      '',
      '/feeds/share?text=++See+https%3A%2F%2Fexample.org%2Fe1+tonight++&url=https%3A%2F%2Fexample.org%2Fe1'
    )
    show()
    expect(await screen.findByLabelText('Post content')).toHaveValue(
      'See https://example.org/e1 tonight'
    )
  })

  it('trims the words before the address', async () => {
    window.history.replaceState(
      null,
      '',
      '/feeds/share?text=Launch+party++&url=https%3A%2F%2Fexample.org%2Fe1'
    )
    show()
    expect(await screen.findByLabelText('Post content')).toHaveValue(
      'Launch party\n\nhttps://example.org/e1'
    )
  })

  it('asks before Cancel throws away what was shared, and stays when told to keep it', async () => {
    state.length = 2
    show()
    fireEvent.click(await screen.findByRole('button', { name: 'Cancel' }))
    expect(await screen.findByText('Discard draft?')).toBeTruthy()
    // The shared draft cannot be opened again once the page goes back.
    expect(state.back).not.toHaveBeenCalled()
    expect(state.navigate).not.toHaveBeenCalled()
  })

  it('goes back when closed without posting', async () => {
    state.length = 2
    show()
    await cancel()
    await waitFor(() => expect(state.back).toHaveBeenCalledTimes(1))
    expect(state.submit).not.toHaveBeenCalled()
    expect(state.navigate).not.toHaveBeenCalled()
  })

  it('goes back through the shell when inside it', async () => {
    state.length = 2
    state.shell = true
    show()
    await cancel()
    await waitFor(() => expect(state.shellBack).toHaveBeenCalledTimes(1))
    expect(state.back).not.toHaveBeenCalled()
    expect(state.navigate).not.toHaveBeenCalled()
  })

  it("opens Feeds' home when the shell has nowhere to go back to", async () => {
    // Opened straight into the shell in a tab with history: the window's
    // history counts other sites' pages, which the shell will not go back to.
    state.shell = true
    show()
    await cancel()
    await waitFor(() => expect(state.shellBack).toHaveBeenCalledTimes(1))
    // THE POINT: the shell's refusal runs the page's way out, not nothing.
    const otherwise = state.shellBack.mock.calls[0][0] as () => void
    otherwise()
    expect(state.navigate).toHaveBeenCalledWith({ to: '/', replace: true })
  })

  it("opens Feeds' home when closed with nowhere to go back to", async () => {
    show()
    await cancel()
    await waitFor(() =>
      expect(state.navigate).toHaveBeenCalledWith({ to: '/', replace: true })
    )
    expect(state.back).not.toHaveBeenCalled()
    expect(state.shellBack).not.toHaveBeenCalled()
  })

  it('offers to create a feed to a user who has none', () => {
    state.feeds = [{ id: 'feeds/f2', name: 'Someone else', isOwner: false }]
    show()
    expect(screen.queryByLabelText('Post content')).toBeNull()
    fireEvent.click(screen.getByRole('button', { name: 'Create a new feed' }))
    expect(state.create).toHaveBeenCalledTimes(1)
  })
})

// The page is the new post dialog, so its form loads with the page, before it
// shows: a load that fails is the page's error, with the shared text still in
// the address, not a dialog that closes and goes back without it.
describe('share route', () => {
  const loader = Route.options.loader as unknown as
    | (() => Promise<unknown>)
    | undefined

  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    state.loaded = true
    state.error = null
    state.load = vi.fn()
  })

  it('loads the new post form with the page', async () => {
    expect(loader).toBeDefined()
    expect(await loader!()).toHaveProperty('NewPostForm')
    expect(state.load).not.toHaveBeenCalled()
  })

  it('loads the feeds the page posts to with it', async () => {
    state.loaded = false
    state.load = vi.fn(async () => {
      state.loaded = true
    })
    expect(await loader!()).toHaveProperty('NewPostForm')
    expect(state.load).toHaveBeenCalledTimes(1)
  })

  // THE POINT: a roster that cannot be read is the page's error, with the
  // server's reason and the boundary's retry, not a page left blank.
  it("throws the server's reason when the feeds cannot be read", async () => {
    state.loaded = false
    state.load = vi.fn(async () => {
      state.error = 'Database busy'
    })
    await expect(loader!()).rejects.toThrow('Database busy')
  })
})
