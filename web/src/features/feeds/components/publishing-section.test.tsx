// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import {
  act,
  fireEvent,
  render,
  renderHook,
  screen,
  waitFor,
} from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { PublishingSection, usePublishOffered } from './publishing-section'

const state = vi.hoisted(() => ({
  getPublish: vi.fn(),
  setPublish: vi.fn(),
  forgetCopies: vi.fn(),
  importAccount: vi.fn(),
  setGenerator: vi.fn(),
  success: vi.fn(),
  error: vi.fn(),
  info: vi.fn(),
  allowWaiting: vi.fn(),
  request: vi.fn(),
  getBackups: vi.fn(),
  downloadBackup: vi.fn(),
}))

vi.mock('@/api/feeds', () => ({
  feedsApi: {
    getPublish: state.getPublish,
    setPublish: state.setPublish,
    forgetCopies: state.forgetCopies,
    importAccount: state.importAccount,
    allowWaiting: state.allowWaiting,
    setGenerator: state.setGenerator,
    getBackups: state.getBackups,
    downloadBackup: state.downloadBackup,
  },
}))

vi.mock('@mochi/web', async (original) => ({
  ...(await original<typeof import('@mochi/web')>()),
  toast: {
    success: state.success,
    error: state.error,
    info: state.info,
    loading: () => 'progress',
  },
  isInShell: () => true,
  shellRequestPermission: state.request,
}))

const accounts = [
  {
    id: 'm1',
    type: 'mastodon',
    identifier: '@alice@mastodon.social',
    name: 'Alice',
    server: 'mastodon.social',
  },
  {
    id: 'b1',
    type: 'bluesky',
    identifier: 'alice.bsky.social',
    name: 'Alice',
    server: 'bsky.social',
  },
  {
    id: 'b2',
    type: 'bluesky',
    identifier: 'alice.example.com',
    name: 'Alice',
    server: 'example.com',
    hosted: true,
  },
]

function show(privacy = 'public') {
  const client = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  })
  render(
    <QueryClientProvider client={client}>
      <I18nProvider i18n={i18n}>
        <PublishingSection feedId='feed-1' privacy={privacy} />
      </I18nProvider>
    </QueryClientProvider>
  )
}

describe('Publishing section', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    state.getPublish.mockReset().mockResolvedValue({
      accounts,
      publish: ['m1'],
      copies: { m1: 3 },
    })
    state.setPublish.mockReset()
    state.forgetCopies.mockReset()
    state.importAccount.mockReset()
    state.setGenerator.mockReset()
    state.getBackups.mockReset().mockResolvedValue({ files: [] })
    state.success.mockReset()
    state.error.mockReset()
  })

  it('says why a private feed publishes nowhere, with nothing to retry', async () => {
    state.getPublish.mockRejectedValue(
      new Error('Only a public feed publishes to other networks')
    )
    show('private')
    expect(
      await screen.findByText('Only a public feed publishes to other networks')
    ).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull()
  })

  it('lists the accounts with a switch each, on for those the feed publishes to', async () => {
    show()
    expect(await screen.findByText('@alice@mastodon.social')).toBeTruthy()
    expect(screen.getByText('alice.bsky.social')).toBeTruthy()
    expect(screen.getByText('Mastodon · 3 copies')).toBeTruthy()
    const switches = screen.getAllByRole('switch')
    expect(switches).toHaveLength(3)
    expect(switches[0]).toHaveAttribute('aria-checked', 'true')
    expect(switches[1]).toHaveAttribute('aria-checked', 'false')
  })

  it('lists a network the server offers that no account is on, to set one up', async () => {
    state.getPublish.mockResolvedValue({
      accounts: accounts.slice(1),
      publish: [],
      copies: {},
      offered: ['fediverse', 'bluesky'],
    })
    show()
    expect(await screen.findByText('alice.bsky.social')).toBeTruthy()
    expect(screen.getByText('ActivityPub')).toBeTruthy()
    expect(screen.getAllByRole('button', { name: 'Set up' })).toHaveLength(1)
  })

  it('counts a linked Mastodon account as being on the fediverse', async () => {
    state.getPublish.mockResolvedValue({
      accounts,
      publish: [],
      copies: {},
      offered: ['fediverse', 'bluesky'],
    })
    show()
    expect(await screen.findByText('@alice@mastodon.social')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Set up' })).toBeNull()
  })

  it('shows the networks to set up where there is no account at all', async () => {
    state.getPublish.mockResolvedValue({
      accounts: [],
      publish: [],
      copies: {},
      offered: ['fediverse', 'bluesky'],
    })
    show()
    expect(await screen.findByText('ActivityPub')).toBeTruthy()
    expect(screen.getByText('Bluesky')).toBeTruthy()
    expect(screen.getAllByRole('button', { name: 'Set up' })).toHaveLength(2)
  })

  it('publishes the feed as a Bluesky feed from a hosted Bluesky account only', async () => {
    state.setGenerator.mockResolvedValue({ generators: { b2: 'at://x' } })
    const user = userEvent.setup()
    show()
    await screen.findByText('alice.example.com')
    // A linked Bluesky account is not a generator's home.
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[1]
    )
    await screen.findByRole('menuitem', { name: 'Backups' })
    expect(
      screen.queryByRole('menuitem', { name: 'Publish as a Bluesky feed' })
    ).toBeNull()
    await user.keyboard('{Escape}')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[2]
    )
    await user.click(
      await screen.findByRole('menuitem', { name: 'Publish as a Bluesky feed' })
    )
    await waitFor(() =>
      expect(state.setGenerator).toHaveBeenCalledWith('feed-1', 'b2', true)
    )
    expect(state.success).toHaveBeenCalledWith('Published as a Bluesky feed')
  })

  it('offers to stop publishing where the feed is a Bluesky feed already', async () => {
    state.getPublish.mockResolvedValue({
      accounts,
      publish: [],
      copies: {},
      generators: { b2: 'at://did:plc:x/app.bsky.feed.generator/1' },
    })
    state.setGenerator.mockResolvedValue({ generators: {} })
    const user = userEvent.setup()
    show()
    await screen.findByText('alice.example.com')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[2]
    )
    await user.click(
      await screen.findByRole('menuitem', {
        name: 'Stop publishing as a Bluesky feed',
      })
    )
    await waitFor(() =>
      expect(state.setGenerator).toHaveBeenCalledWith('feed-1', 'b2', false)
    )
  })

  // A switch moves when clicked, not once the server has answered and the
  // list has been read again, and goes back when the change is refused.
  it('moves a switch at once, and back when the change is refused', async () => {
    let refuse: (error: Error) => void = () => {}
    state.setPublish.mockImplementation(
      () => new Promise((_, reject) => (refuse = reject))
    )
    show()
    const toggle = await screen.findByRole('switch', {
      name: 'Publish to alice.bsky.social',
    })
    expect(toggle).toHaveAttribute('aria-checked', 'false')
    fireEvent.click(toggle)
    expect(toggle).toHaveAttribute('aria-checked', 'true')
    await act(async () => refuse(new Error('refused')))
    await waitFor(() => expect(toggle).toHaveAttribute('aria-checked', 'false'))
  })

  it('switching an account on adds it to the list', async () => {
    state.setPublish.mockResolvedValue({ publish: ['m1', 'b1'], kept: {} })
    show()
    await screen.findByText('alice.bsky.social')
    await act(async () => {
      fireEvent.click(screen.getAllByRole('switch')[1])
    })
    await waitFor(() =>
      expect(state.setPublish).toHaveBeenCalledWith('feed-1', 'b1', true)
    )
    expect(screen.queryByText(/Delete the copies/)).toBeNull()
  })

  // Each switch sends its own account's change and keeps its own moved
  // state: a second switch moved before the first is answered neither
  // undoes the first's change nor puts its switch back.
  it('keeps two switches moved at once, each sending its own change', async () => {
    const answers: Record<string, () => void> = {}
    state.setPublish.mockImplementation(
      (_feed: string, account: string) =>
        new Promise((resolve) => {
          answers[account] = () => resolve({ publish: ['m1'], kept: {} })
        })
    )
    show()
    const first = await screen.findByRole('switch', {
      name: 'Publish to alice.bsky.social',
    })
    const second = screen.getByRole('switch', {
      name: 'Publish to alice.example.com',
    })
    fireEvent.click(first)
    fireEvent.click(second)
    expect(state.setPublish).toHaveBeenCalledWith('feed-1', 'b1', true)
    expect(state.setPublish).toHaveBeenCalledWith('feed-1', 'b2', true)
    expect(first).toHaveAttribute('aria-checked', 'true')
    expect(second).toHaveAttribute('aria-checked', 'true')
    // The second is answered first. The list read again holds neither, so
    // the second shows what the server holds, while the first stays where
    // it was moved until its own answer.
    await act(async () => answers.b2())
    await waitFor(() =>
      expect(state.getPublish.mock.calls.length).toBeGreaterThan(1)
    )
    await waitFor(() => expect(second).toHaveAttribute('aria-checked', 'false'))
    expect(first).toHaveAttribute('aria-checked', 'true')
  })

  it('switching an account off keeps its copies and offers to delete them', async () => {
    state.setPublish.mockResolvedValue({ publish: [], kept: { m1: 3 } })
    state.forgetCopies.mockResolvedValue({ deleted: 3 })
    show()
    await screen.findByText('@alice@mastodon.social')
    await act(async () => {
      fireEvent.click(screen.getAllByRole('switch')[0])
    })
    await waitFor(() =>
      expect(state.setPublish).toHaveBeenCalledWith('feed-1', 'm1', false)
    )
    expect(
      await screen.findByText('Delete the copies on @alice@mastodon.social?')
    ).toBeTruthy()
    // Keeping is the default; deleting is the explicit choice.
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Delete copies' }))
    })
    await waitFor(() =>
      expect(state.forgetCopies).toHaveBeenCalledWith('feed-1', 'm1')
    )
    expect(state.success).toHaveBeenCalledWith('Deleted 3 copies')
  })

  // Each count is a plural of its own, so one copy, post or source reads in
  // the singular.
  it('says one copy deleted in the singular', async () => {
    state.setPublish.mockResolvedValue({ publish: [], kept: { m1: 1 } })
    state.forgetCopies.mockResolvedValue({ deleted: 1 })
    show()
    await screen.findByText('@alice@mastodon.social')
    await act(async () => {
      fireEvent.click(screen.getAllByRole('switch')[0])
    })
    expect(
      await screen.findByText(
        'The feed published 1 post there. It stays unless you delete it.'
      )
    ).toBeTruthy()
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Delete copies' }))
    })
    await waitFor(() =>
      expect(state.success).toHaveBeenCalledWith('Deleted 1 copy')
    )
  })

  it.each([
    [{ imported: 1, more: true }, 'Imported 1 post so far; the rest follow'],
    [{ imported: 1, more: false }, 'Imported 1 post'],
    [{ imported: 5, more: false }, 'Imported 5 posts'],
  ])('says how many posts an import brought: %o', async (answer, said) => {
    state.importAccount.mockResolvedValue(answer)
    const user = userEvent.setup()
    show()
    await screen.findByText('@alice@mastodon.social')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[0]
    )
    await user.click(
      await screen.findByRole('menuitem', { name: 'Import posts' })
    )
    await waitFor(() =>
      expect(state.success).toHaveBeenCalledWith(said, { id: 'progress' })
    )
  })

  it('says one source added so far in the singular', async () => {
    state.importAccount.mockResolvedValue({ imported: 1, more: true })
    const user = userEvent.setup()
    show()
    await screen.findByText('@alice@mastodon.social')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[0]
    )
    await user.click(
      await screen.findByRole('menuitem', { name: 'Import follows as sources' })
    )
    await waitFor(() =>
      expect(state.success).toHaveBeenCalledWith(
        'Added 1 source so far; the rest follow',
        { id: 'progress' }
      )
    )
  })

  it('imports an account’s follows as sources', async () => {
    state.importAccount.mockResolvedValue({ imported: 4, more: false })
    const user = userEvent.setup()
    show()
    await screen.findByText('@alice@mastodon.social')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[0]
    )
    await user.click(
      await screen.findByRole('menuitem', { name: 'Import follows as sources' })
    )
    await waitFor(() =>
      expect(state.importAccount).toHaveBeenCalledWith(
        'feed-1',
        'm1',
        'follows'
      )
    )
    expect(state.success).toHaveBeenCalledWith('Added 4 sources', {
      id: 'progress',
    })
  })

  // A person whose server the app may not read is not added by the import
  // itself: the user is asked for the server there and then, and allowing it
  // adds them. One toast says what came of both.
  const refused = {
    response: {
      data: {
        error: 'permission_required',
        app: 'feeds',
        permission: 'url:wasabi.example',
        restricted: false,
      },
    },
  }
  const importWaiting = async () => {
    state.importAccount.mockResolvedValue({
      imported: 1,
      more: false,
      waiting: [{ server: 'wasabi.example', count: 2 }],
    })
    state.allowWaiting
      .mockReset()
      .mockRejectedValueOnce(refused)
      .mockResolvedValue({ imported: 2, more: false })
    state.info.mockReset()
    const user = userEvent.setup()
    show()
    await screen.findByText('@alice@mastodon.social')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[0]
    )
    await user.click(
      await screen.findByRole('menuitem', { name: 'Import follows as sources' })
    )
  }

  it('asks for each server the import left people waiting on, and adds them', async () => {
    state.request.mockReset().mockResolvedValue('granted')
    await importWaiting()
    await waitFor(() =>
      expect(state.success).toHaveBeenCalledWith('Added 3 sources', {
        id: 'progress',
      })
    )
    expect(state.request).toHaveBeenCalledWith('url:wasabi.example')
    expect(state.allowWaiting).toHaveBeenCalledWith('feed-1', 'wasabi.example')
    expect(state.info).not.toHaveBeenCalled()
  })

  it('names beneath what was added the servers the user does not allow', async () => {
    state.request.mockReset().mockResolvedValue('denied')
    await importWaiting()
    await waitFor(() =>
      expect(state.success).toHaveBeenCalledWith('Added 1 source', {
        id: 'progress',
        description: 'Waiting for permission: wasabi.example',
      })
    )
    expect(state.allowWaiting).toHaveBeenCalledTimes(1)
  })

  // Each file of an account's Backups downloads when clicked; one the shell
  // could not save says so.
  const openBackups = async () => {
    state.getBackups
      .mockReset()
      .mockResolvedValue({ files: ['posts-2026-11.jsonl'] })
    const user = userEvent.setup()
    show()
    await screen.findByText('@alice@mastodon.social')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[0]
    )
    await user.click(await screen.findByRole('menuitem', { name: 'Backups' }))
    await user.click(
      await screen.findByRole('button', { name: 'posts-2026-11.jsonl' })
    )
  }

  it('downloads a backup file when it is clicked', async () => {
    state.downloadBackup.mockReset().mockResolvedValue(true)
    await openBackups()
    await waitFor(() =>
      expect(state.downloadBackup).toHaveBeenCalledWith(
        'feed-1',
        'm1',
        'posts-2026-11.jsonl'
      )
    )
    expect(state.error).not.toHaveBeenCalled()
  })

  it('says so when a backup file could not be saved', async () => {
    state.downloadBackup.mockReset().mockResolvedValue(false)
    await openBackups()
    await waitFor(() =>
      expect(state.error).toHaveBeenCalledWith('Download failed')
    )
  })

  it('says the backups failed to load rather than that none was made', async () => {
    state.getBackups
      .mockReset()
      .mockRejectedValueOnce(new Error('backups are down'))
      .mockResolvedValue({ files: ['posts-2026-11.jsonl'] })
    const user = userEvent.setup()
    show()
    await screen.findByText('@alice@mastodon.social')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[0]
    )
    await user.click(await screen.findByRole('menuitem', { name: 'Backups' }))
    expect(await screen.findByText('backups are down')).toBeInTheDocument()
    expect(screen.queryByText(/No backup has been made yet/)).toBeNull()

    await user.click(screen.getByRole('button', { name: 'Try again' }))
    expect(
      await screen.findByRole('button', { name: 'posts-2026-11.jsonl' })
    ).toBeInTheDocument()
  })

  it('says why the last backup kept no repository', async () => {
    state.getBackups.mockReset().mockResolvedValue({
      files: ['posts-2026-11.jsonl'],
      repository:
        'The repository could not be saved: bsky.example answered 400: RepoNotFound',
    })
    const user = userEvent.setup()
    show()
    await screen.findByText('@alice@mastodon.social')
    await user.click(
      screen.getAllByRole('button', { name: 'Account actions' })[0]
    )
    await user.click(await screen.findByRole('menuitem', { name: 'Backups' }))
    expect(
      await screen.findByText(
        'The repository could not be saved: bsky.example answered 400: RepoNotFound'
      )
    ).toBeTruthy()
    expect(
      screen.getByRole('button', { name: 'posts-2026-11.jsonl' })
    ).toBeTruthy()
  })
})

describe('usePublishOffered', () => {
  const offered = (owner: boolean) => {
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    return renderHook(() => usePublishOffered('feed-1', owner), {
      wrapper: ({ children }) => (
        <QueryClientProvider client={client}>{children}</QueryClientProvider>
      ),
    }).result
  }

  beforeEach(() => {
    state.getPublish.mockReset()
  })

  it("offers the tab for an owner's public feed with an account, once that is known", async () => {
    state.getPublish.mockResolvedValue({ accounts, publish: [], copies: {} })
    const result = offered(true)
    expect(result.current).toBeUndefined()
    await waitFor(() => expect(result.current).toBe(true))
  })

  it('offers no tab where there is no account to publish to', async () => {
    state.getPublish.mockResolvedValue({
      accounts: [],
      publish: [],
      copies: {},
    })
    const result = offered(true)
    await waitFor(() => expect(result.current).toBe(false))
  })

  it('offers the tab where the server offers a network to set an account up on', async () => {
    state.getPublish.mockResolvedValue({
      accounts: [],
      publish: [],
      copies: {},
      offered: ['bluesky'],
    })
    const result = offered(true)
    await waitFor(() => expect(result.current).toBe(true))
  })

  it('offers the tab where the answer failed, so the error shows', async () => {
    state.getPublish.mockRejectedValue(new Error('no'))
    const result = offered(true)
    await waitFor(() => expect(result.current).toBe(true))
  })

  // A private feed's tab says why it publishes nowhere, rather than vanish.
  it("offers the tab for an owner's private feed, whose answer says why", async () => {
    state.getPublish.mockRejectedValue(
      new Error('Only a public feed publishes to other networks')
    )
    const result = offered(true)
    await waitFor(() => expect(result.current).toBe(true))
  })

  it('offers no tab, and asks nothing, for a subscriber', () => {
    expect(offered(false).current).toBe(false)
    expect(state.getPublish).not.toHaveBeenCalled()
  })
})
