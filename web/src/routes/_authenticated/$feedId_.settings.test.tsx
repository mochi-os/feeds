// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { toast } from '@mochi/web'
import { act, fireEvent, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { feedsApi } from '@/api/feeds'
import {
  PrivacyRow,
  SubscribersSection,
  settingsTabs,
} from './$feedId_.settings'

vi.mock('@/api/feeds', () => ({
  feedsApi: {
    listMembers: vi.fn(),
    removeMember: vi.fn(),
    setAccessLevel: vi.fn(),
    setPrivacy: vi.fn(),
  },
}))
vi.mock('@/stores/feeds-store', () => ({
  useFeedsStore: { getState: () => ({ refresh: vi.fn() }) },
}))

const OWNER = '1OwnerEntityAbcdefghijkmnopqrstuvwxyz23456789ABCD'
const SUB = '1SubscriberEntityAbcdefghijkmnopqrstuvwxyz2345678'
const members = [
  { id: OWNER, name: 'Owner Person' },
  { id: SUB, name: 'Subscriber One' },
]

function renderSection(canRemove: boolean) {
  const client = new QueryClient({
    defaultOptions: { queries: { retry: false }, mutations: { retry: false } },
  })
  return render(
    <I18nProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <SubscribersSection
          feedId='f1'
          ownerId={OWNER}
          canRemove={canRemove}
        />
      </QueryClientProvider>
    </I18nProvider>
  )
}

beforeEach(() => {
  vi.clearAllMocks()
  vi.mocked(feedsApi.listMembers).mockResolvedValue({
    data: { members },
  } as never)
})

describe('SubscribersSection', () => {
  it('renders the roster and never offers to remove the owner', async () => {
    renderSection(true)

    await screen.findByText('Subscriber One')
    expect(screen.getByText('Owner Person')).toBeInTheDocument()
    expect(screen.getByText('Owner')).toBeInTheDocument()
    // Avatars come through the feed's own roster route, never cross-app.
    expect(
      document.querySelector(`img[src*="/f1/-/members/${SUB}/asset/avatar"]`)
    ).not.toBeNull()
    expect(
      screen.queryByRole('button', { name: /Remove Owner Person/ })
    ).not.toBeInTheDocument()
    expect(
      screen.queryByRole('button', { name: /Block Owner Person/ })
    ).not.toBeInTheDocument()
  })

  // The roster route serves a Mochi member only, so a member named by a web
  // address is asked for nothing and shows their initials.
  it('asks no asset for a member on another network', async () => {
    vi.mocked(feedsApi.listMembers).mockResolvedValue({
      data: {
        members: [
          ...members,
          { id: 'https://mastodon.example/users/ann', name: 'Ann Fediverse' },
        ],
      },
    } as never)
    renderSection(true)

    await screen.findByText('Ann Fediverse')
    const sources = [...document.querySelectorAll('img')].map((img) =>
      img.getAttribute('src')
    )
    expect(sources.some((src) => src?.includes('mastodon'))).toBe(false)
    expect(
      sources.some((src) => src?.includes(`/members/${SUB}/asset/avatar`))
    ).toBe(true)
  })

  it('hides the remove and block controls on every row when canRemove is false', async () => {
    renderSection(false)

    await screen.findByText('Subscriber One')
    expect(
      screen.queryByRole('button', { name: /Remove/ })
    ).not.toBeInTheDocument()
    expect(
      screen.queryByRole('button', { name: /Block/ })
    ).not.toBeInTheDocument()
  })

  it('blocks a subscriber through the No access level after the confirm dialog is accepted', async () => {
    vi.mocked(feedsApi.setAccessLevel).mockResolvedValue({
      data: { success: true },
    } as never)
    const user = userEvent.setup()
    renderSection(true)

    await user.click(
      await screen.findByRole('button', { name: /Block Subscriber One/ })
    )
    await user.click(await screen.findByRole('button', { name: 'Block' }))

    await waitFor(() =>
      expect(feedsApi.setAccessLevel).toHaveBeenCalledWith(
        'f1',
        SUB,
        'none'
      )
    )
    expect(feedsApi.removeMember).not.toHaveBeenCalled()
    await waitFor(() =>
      expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    )
  })

  it('removes a subscriber after the confirm dialog is accepted', async () => {
    vi.mocked(feedsApi.removeMember).mockResolvedValue({
      data: { success: true },
    } as never)
    const user = userEvent.setup()
    renderSection(true)

    await user.click(
      await screen.findByRole('button', { name: /Remove Subscriber One/ })
    )
    await user.click(await screen.findByRole('button', { name: 'Remove' }))

    await waitFor(() =>
      expect(feedsApi.removeMember).toHaveBeenCalledWith('f1', SUB)
    )
    await waitFor(() =>
      expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    )
  })

  it('keeps the subscriber listed when removal fails', async () => {
    vi.mocked(feedsApi.removeMember).mockRejectedValue(new Error('nope'))
    const user = userEvent.setup()
    renderSection(true)

    await user.click(
      await screen.findByRole('button', { name: /Remove Subscriber One/ })
    )
    await user.click(await screen.findByRole('button', { name: 'Remove' }))

    await waitFor(() => expect(feedsApi.removeMember).toHaveBeenCalled())
    expect(screen.getByText('Subscriber One')).toBeInTheDocument()
  })

  it('shows the inline error view when the roster fails to load', async () => {
    vi.mocked(feedsApi.listMembers).mockRejectedValue(new Error('offline'))
    renderSection(true)

    await screen.findByRole('status')
    expect(screen.queryByText('Subscriber One')).not.toBeInTheDocument()
  })
})

describe('settingsTabs', () => {
  it('puts Publish to before Access where the feed has somewhere to publish', () => {
    expect(settingsTabs(undefined, true)).toEqual({
      tabs: ['general', 'publish', 'access'],
      active: 'general',
    })
    expect(settingsTabs('publish', true).active).toBe('publish')
  })

  it('leaves Publish to out where there is nowhere to publish, and opens the settings for a link to it', () => {
    expect(settingsTabs('publish', false)).toEqual({
      tabs: ['general', 'access'],
      active: 'general',
    })
    expect(settingsTabs('access', false).active).toBe('access')
  })

  it('draws no tabs while Publish to is asked, keeping a link to it', () => {
    expect(settingsTabs('publish', undefined)).toEqual({
      tabs: null,
      active: 'publish',
    })
    expect(settingsTabs(undefined, undefined).tabs).toBeNull()
  })
})

// A feed's privacy is changed after it is made, and Publish to is asked again,
// since only a public feed publishes.
describe('PrivacyRow', () => {
  function show(privacy: string, onChanged = vi.fn()) {
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    client.setQueryData(['feeds', 'publish', 'f1'], { accounts: [] })
    render(
      <I18nProvider i18n={i18n}>
        <QueryClientProvider client={client}>
          <PrivacyRow feedId='f1' privacy={privacy} onChanged={onChanged} />
        </QueryClientProvider>
      </I18nProvider>
    )
    return { client, onChanged }
  }

  it('makes a public feed private, and asks Publish to again', async () => {
    vi.mocked(feedsApi.setPrivacy).mockResolvedValue({ privacy: 'private' })
    const user = userEvent.setup()
    const { client, onChanged } = show('public')
    const toggle = screen.getByRole('switch', {
      name: 'Allow anyone to search for feed',
    })
    expect(toggle).toBeChecked()
    await user.click(toggle)
    await waitFor(() => expect(onChanged).toHaveBeenCalledWith('private'))
    expect(feedsApi.setPrivacy).toHaveBeenCalledWith('f1', 'private')
    expect(
      client.getQueryState(['feeds', 'publish', 'f1'])?.isInvalidated
    ).toBe(true)
  })

  it('makes a private feed public', async () => {
    vi.mocked(feedsApi.setPrivacy).mockResolvedValue({ privacy: 'public' })
    const user = userEvent.setup()
    const { onChanged } = show('private')
    await user.click(
      screen.getByRole('switch', { name: 'Allow anyone to search for feed' })
    )
    await waitFor(() => expect(onChanged).toHaveBeenCalledWith('public'))
    expect(feedsApi.setPrivacy).toHaveBeenCalledWith('f1', 'public')
  })

  // The switch moves when clicked, not once the server has answered, and
  // goes back when the change is refused.
  it('moves at once, and back when the change is refused', async () => {
    let refuse: (error: Error) => void = () => {}
    vi.mocked(feedsApi.setPrivacy).mockImplementation(
      () => new Promise((_, reject) => (refuse = reject))
    )
    vi.spyOn(toast, 'error').mockImplementation(() => '')
    show('private')
    const toggle = screen.getByRole('switch', {
      name: 'Allow anyone to search for feed',
    })
    fireEvent.click(toggle)
    expect(toggle).toBeChecked()
    await act(async () => refuse(new Error('Not feed owner')))
    await waitFor(() => expect(toggle).not.toBeChecked())
  })

  it("shows the server's refusal and changes nothing", async () => {
    vi.mocked(feedsApi.setPrivacy).mockRejectedValue(
      new Error('Not feed owner')
    )
    const error = vi.spyOn(toast, 'error').mockImplementation(() => '')
    const user = userEvent.setup()
    const { onChanged } = show('public')
    await user.click(
      screen.getByRole('switch', { name: 'Allow anyone to search for feed' })
    )
    await waitFor(() => expect(error).toHaveBeenCalledWith('Not feed owner'))
    expect(onChanged).not.toHaveBeenCalled()
    error.mockRestore()
  })
})
