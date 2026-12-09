// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// Where a new post also goes is the last thing chosen before posting, below
// what the post says and carries: one line naming the feed's accounts it goes
// to, which opens into a switch per account for this post alone.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import type { FeedSummary } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { act, fireEvent, render, screen } from '@testing-library/react'
import {
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  vi,
} from 'vitest'
import { NewPostDialog } from './new-post-dialog'
import { newPostForm } from './new-post-part'
import { PollEditor } from './post-features'

// The form loads apart from the dialog; asked for once here, so each test's
// dialog finds it as quickly as a settled page's does.
beforeAll(async () => {
  await import('./new-post-form')
}, 60_000)

vi.mock('@/api/feeds', () => ({
  feedsApi: {
    searchMembers: vi.fn().mockResolvedValue([]),
    getPublish: vi.fn().mockResolvedValue({
      accounts: [
        {
          id: 'account-1',
          type: 'fediverse',
          identifier: '@me@example.com',
          name: 'Me',
          server: 'example.com',
          hosted: true,
        },
        {
          id: 'account-2',
          type: 'bluesky',
          identifier: 'me.example.com',
          name: 'Me',
          server: 'example.com',
          hosted: true,
        },
      ],
      publish: ['account-1', 'account-2'],
    }),
  },
}))

const feed = {
  id: 'feed-1',
  name: 'Test feed',
  privacy: 'public',
} as FeedSummary

describe('NewPostDialog publishing', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  const open = (onSubmit = vi.fn()) => {
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    render(
      <QueryClientProvider client={client}>
        <I18nProvider i18n={i18n}>
          <NewPostDialog
            feeds={[feed]}
            onSubmit={onSubmit}
            open
            onOpenChange={() => {}}
            hideTrigger
          />
        </I18nProvider>
      </QueryClientProvider>
    )
    return onSubmit
  }

  it('offers where the post also goes last, below its content and attachments', async () => {
    open()
    const line = await screen.findByRole('button', { name: /Also post to/ })
    for (const above of [
      screen.getByLabelText('Post content'),
      screen.getByText('Add files'),
    ]) {
      expect(
        above.compareDocumentPosition(line) & Node.DOCUMENT_POSITION_FOLLOWING
      ).toBeTruthy()
    }
    expect(screen.queryByText('Publish to')).toBeNull()
    expect(line.textContent).toContain('@me@example.com')
    expect(screen.queryByRole('switch', { name: '@me@example.com' })).toBeNull()
    fireEvent.click(line)
    expect(
      screen
        .getByRole('switch', { name: '@me@example.com' })
        .getAttribute('aria-checked')
    ).toBe('true')
  })

  it('sends the accounts chosen for this post alone', async () => {
    const onSubmit = open()
    fireEvent.click(await screen.findByRole('button', { name: /Also post to/ }))
    fireEvent.click(screen.getByRole('switch', { name: '@me@example.com' }))
    fireEvent.change(screen.getByLabelText('Post content'), {
      target: { value: 'Hello' },
    })
    fireEvent.click(screen.getByRole('button', { name: 'Post' }))
    await vi.waitFor(() => expect(onSubmit).toHaveBeenCalled())
    expect(onSubmit.mock.calls[0][0].accounts).toEqual(['account-2'])
  })

  it('leaves the accounts to the feed when none was changed', async () => {
    const onSubmit = open()
    await screen.findByRole('button', { name: /Also post to/ })
    fireEvent.change(screen.getByLabelText('Post content'), {
      target: { value: 'Hello' },
    })
    fireEvent.click(screen.getByRole('button', { name: 'Post' }))
    await vi.waitFor(() => expect(onSubmit).toHaveBeenCalled())
    expect(onSubmit.mock.calls[0][0].accounts).toBeUndefined()
  })
})

describe('NewPostDialog closing', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  const show = (onOpenChange = vi.fn(), onSubmit = vi.fn()) => {
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    render(
      <QueryClientProvider client={client}>
        <I18nProvider i18n={i18n}>
          <NewPostDialog
            feeds={[feed]}
            onSubmit={onSubmit}
            open
            onOpenChange={onOpenChange}
            hideTrigger
          />
        </I18nProvider>
      </QueryClientProvider>
    )
    return onOpenChange
  }

  it('asks before Cancel throws a draft away, and keeps it when the reader says no', async () => {
    const onOpenChange = show()
    fireEvent.change(await screen.findByLabelText('Post content'), {
      target: { value: 'A long post' },
    })
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))

    // THE POINT: the draft is not gone on the click.
    expect(await screen.findByText('Discard draft?')).toBeTruthy()
    expect(onOpenChange).not.toHaveBeenCalledWith(false)
    expect(screen.getByLabelText('Post content')).toHaveValue('A long post')

    fireEvent.click(screen.getByRole('button', { name: 'Discard' }))
    expect(onOpenChange).toHaveBeenCalledWith(false)
  })

  // The dialog stays mounted between openings, so a failed send's retry must
  // go with the draft it was for.
  it("drops a failed send's retry with the draft it discards", async () => {
    const onOpenChange = show(
      vi.fn(),
      vi.fn().mockRejectedValue(new Error('refused'))
    )
    fireEvent.change(await screen.findByLabelText('Post content'), {
      target: { value: 'A long post' },
    })
    fireEvent.click(screen.getByRole('button', { name: 'Post' }))
    // CONTROL: the send failed, and the composer offers to try again.
    expect(await screen.findByRole('button', { name: 'Retry' })).toBeTruthy()

    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
    fireEvent.click(await screen.findByRole('button', { name: 'Discard' }))
    expect(onOpenChange).toHaveBeenCalledWith(false)

    // THE POINT: the next opening starts afresh.
    expect(screen.getByLabelText('Post content')).toHaveValue('')
    expect(screen.queryByRole('button', { name: 'Retry' })).toBeNull()
  })

  it('closes at once when there is nothing to lose', async () => {
    const onOpenChange = show()
    await screen.findByLabelText('Post content')
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
    expect(onOpenChange).toHaveBeenCalledWith(false)
    expect(screen.queryByText('Discard draft?')).toBeNull()
  })

  it('takes any file in its picker, as a drop and the edit form do', async () => {
    show()
    await screen.findByLabelText('Post content')
    const picker =
      document.querySelector<HTMLInputElement>('input[type="file"]')
    expect(picker).not.toBeNull()
    expect(picker!.hasAttribute('accept')).toBe(false)
  })
})

describe('PollEditor', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  it('says how long a poll runs in the singular where it is one', () => {
    render(
      <I18nProvider i18n={i18n}>
        <PollEditor
          value={{ options: ['', ''], multiple: false, duration: 86400 }}
          onChange={() => {}}
          onRemove={() => {}}
        />
      </I18nProvider>
    )
    // THE POINT: the default the editor opens with read "1 days".
    expect(screen.getByText('1 day')).toBeTruthy()
    expect(screen.queryByText('1 days')).toBeNull()
  })
})

// The dialog is a drawer on a narrow screen, and a phone turned on its side
// swaps one for the other, remounting all the dialog holds. The draft is kept
// above it, so the swap loses none of it.
describe('NewPostDialog turned on its side', () => {
  const wide = window.innerWidth
  const width = (value: number) => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, value })
    window.dispatchEvent(new Event('resize'))
  }

  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  afterEach(() => {
    act(() => width(wide))
  })

  it('keeps the draft when the dialog becomes a drawer', async () => {
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    render(
      <QueryClientProvider client={client}>
        <I18nProvider i18n={i18n}>
          <NewPostDialog
            feeds={[feed]}
            onSubmit={vi.fn()}
            open
            onOpenChange={() => {}}
            hideTrigger
          />
        </I18nProvider>
      </QueryClientProvider>
    )
    fireEvent.change(await screen.findByLabelText('Post content'), {
      target: { value: 'A long post' },
    })
    expect(document.querySelector('[data-vaul-drawer]')).toBeNull()

    act(() => width(400))

    // CONTROL: the dialog did become a drawer, remounting the form.
    await vi.waitFor(() =>
      expect(document.querySelector('[data-vaul-drawer]')).not.toBeNull()
    )
    // THE POINT: with the draft in it.
    expect(await screen.findByLabelText('Post content')).toHaveValue(
      'A long post'
    )
  })

  // The dialog starts at the post's body, but a drawer gives no field the
  // focus, so a phone's keyboard does not come up over it the moment it opens.
  it('opens as a drawer with no field focused', async () => {
    await newPostForm.load()
    act(() => width(400))
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    render(
      <QueryClientProvider client={client}>
        <I18nProvider i18n={i18n}>
          <NewPostDialog
            feeds={[feed]}
            onSubmit={vi.fn()}
            open
            onOpenChange={() => {}}
            hideTrigger
          />
        </I18nProvider>
      </QueryClientProvider>
    )
    const body = await screen.findByLabelText('Post content')
    // CONTROL: a drawer, holding the form.
    const drawer = document.querySelector('[data-vaul-drawer]')
    expect(drawer?.contains(body)).toBe(true)
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 50))
    })
    // THE POINT: not the body, nor any other field.
    expect(
      document.activeElement?.matches('input, textarea, [contenteditable=true]')
    ).toBe(false)
  })
})

describe('NewPostDialog filled in by a share', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  const share = (onSubmit = vi.fn()) => {
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    render(
      <QueryClientProvider client={client}>
        <I18nProvider i18n={i18n}>
          <NewPostDialog
            feeds={[feed]}
            onSubmit={onSubmit}
            open
            onOpenChange={() => {}}
            hideTrigger
            body={'Launch party\n\nhttps://example.org/e1'}
          />
        </I18nProvider>
      </QueryClientProvider>
    )
    return onSubmit
  }

  it('starts with what was shared', async () => {
    share()
    expect(await screen.findByLabelText('Post content')).toHaveValue(
      'Launch party\n\nhttps://example.org/e1'
    )
  })

  it('posts what was shared, leaving the accounts to the feed', async () => {
    const onSubmit = share()
    await screen.findByRole('button', { name: /Also post to/ })
    fireEvent.click(screen.getByRole('button', { name: 'Post' }))
    await vi.waitFor(() => expect(onSubmit).toHaveBeenCalled())
    expect(onSubmit.mock.calls[0][0].body).toBe(
      'Launch party\n\nhttps://example.org/e1'
    )
    expect(onSubmit.mock.calls[0][0].accounts).toBeUndefined()
  })
})
