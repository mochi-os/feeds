// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import type { FeedComment } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { act, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { createReactionCounts } from '@/features/feeds/constants'
import { authorAssets } from '../author-assets'
import { CommentThread } from './comment-thread'

// A comment by a person on another network: their own id as the author,
// their page there, and the body as HTML cleaned on arrival.
const outsider: FeedComment = {
  id: 'c1',
  subscriberId: 'https://remote.example/u/bob',
  author: 'Bob',
  page: 'https://remote.example/@bob',
  created: 1,
  body: '<p>Nice <b>post</b><script>alert(1)</script></p>',
  format: 'html',
  reactions: createReactionCounts(),
  userReaction: null,
  replies: [],
}

function show(
  comment: FeedComment,
  props: Partial<Parameters<typeof CommentThread>[0]> = {}
) {
  return render(
    <QueryClientProvider
      client={
        new QueryClient({ defaultOptions: { queries: { retry: false } } })
      }
    >
      <I18nProvider i18n={i18n}>
        <CommentThread
          comment={comment}
          feedId='f1'
          postId='p1'
          replyingTo={null}
          replyDraft=''
          onStartReply={() => {}}
          onCancelReply={() => {}}
          onReplyDraftChange={() => {}}
          onSubmitReply={() => {}}
          onReact={() => {}}
          {...props}
        />
      </I18nProvider>
    </QueryClientProvider>
  )
}

describe('CommentThread with a person from another network', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  it('links the name to their page and shows the body as cleaned HTML', () => {
    show(outsider)
    const name = screen.getByRole('link', { name: 'Bob' })
    expect(name.getAttribute('href')).toBe('https://remote.example/@bob')
    expect(screen.getByText('post').tagName).toBe('B')
    expect(document.querySelector('script')).toBeNull()
  })

  it('names, but does not link to, a page that is not a web address', () => {
    show({ ...outsider, page: 'javascript:alert(1)' })
    // THE POINT: a peer's page goes through safeHref like every other link
    // a peer supplies, not only the framework's refusal of javascript:.
    expect(screen.queryByRole('link', { name: 'Bob' })).toBeNull()
    expect(screen.getByText('Bob')).toBeTruthy()
  })

  it('offers the owner mute, block and report, each confirmed', async () => {
    const onModerate = vi.fn()
    show(outsider, { canManageComments: true, onModerate })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Mute Bob' }))
    })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Mute' }))
    })
    expect(onModerate).toHaveBeenCalledWith('c1', 'mute')
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Report Bob' }))
    })
    await act(async () => {
      fireEvent.change(screen.getByLabelText('Reason'), {
        target: { value: 'Spam' },
      })
    })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Report' }))
    })
    expect(onModerate).toHaveBeenCalledWith('c1', 'report', 'Spam')
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Block Bob' }))
    })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Block' }))
    })
    expect(onModerate).toHaveBeenCalledWith('c1', 'block')
  })

  // A refused report keeps the dialog and the reason typed into it; one
  // the server takes closes it.
  it.each([
    [false, true],
    [true, false],
  ])('a report answered %s keeps the dialog open: %s', async (answer, kept) => {
    const onModerate = vi.fn().mockResolvedValue(answer)
    show(outsider, { canManageComments: true, onModerate })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Report Bob' }))
    })
    expect(screen.getByLabelText('Reason').getAttribute('maxlength')).toBe(
      '2000'
    )
    await act(async () => {
      fireEvent.change(screen.getByLabelText('Reason'), {
        target: { value: 'Spam' },
      })
    })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Report' }))
    })
    expect(onModerate).toHaveBeenCalledWith('c1', 'report', 'Spam')
    if (kept) {
      expect(
        (screen.getByLabelText('Reason') as HTMLTextAreaElement).value
      ).toBe('Spam')
    } else {
      await waitFor(() => expect(screen.queryByLabelText('Reason')).toBeNull())
    }
  })

  it('offers no moderation to a reader, nor on a Mochi member', () => {
    const onModerate = vi.fn()
    show(outsider, { canManageComments: false, onModerate })
    expect(screen.queryByRole('button', { name: 'Mute Bob' })).toBeNull()
    show(
      {
        ...outsider,
        id: 'c2',
        subscriberId: '1' + 'x'.repeat(49),
        page: undefined,
        format: undefined,
        body: 'Hello',
      },
      { canManageComments: true, onModerate }
    )
    expect(screen.queryByRole('button', { name: 'Block Bob' })).toBeNull()
    expect(screen.getByText('Hello')).toBeTruthy()
  })
})

describe('CommentThread avatars', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  function by(
    id: string,
    author: string,
    replies: FeedComment[] = []
  ): FeedComment {
    return {
      id,
      subscriberId: author,
      author,
      created: 1,
      body: `Body ${id}`,
      reactions: createReactionCounts(),
      userReaction: null,
      replies,
    }
  }

  const sources = (name: string) =>
    screen
      .getAllByAltText(`Avatar for ${name}`)
      .map((img) => img.getAttribute('src'))

  // A commenter's avatar route names one of their comments, so a thread that
  // built each comment's own address fetched the same picture once per reply.
  it('draws every reply by one person from their first comment', () => {
    const root = by('c1', 'Ann', [
      by('c2', 'Bob', [by('c3', 'Ann'), by('c4', 'Bob')]),
      by('c5', 'Ann'),
    ])
    show(root, {
      avatars: authorAssets([{ id: 'p1', feedId: 'f1', comments: [root] }]),
    })
    expect(sources('Ann')).toEqual([
      '/f1/-/p1/c1/asset/avatar',
      '/f1/-/p1/c1/asset/avatar',
      '/f1/-/p1/c1/asset/avatar',
    ])
    expect(sources('Bob')).toEqual([
      '/f1/-/p1/c2/asset/avatar',
      '/f1/-/p1/c2/asset/avatar',
    ])
  })

  it('falls back to its own address for a commenter missing from the list', () => {
    show(by('c9', 'Cat'), { avatars: new Map() })
    expect(sources('Cat')).toEqual(['/f1/-/p1/c9/asset/avatar'])
  })

  // The comment's id is the commenter's choice, and the style behind the
  // avatar is fetched with the reader's token.
  it('encodes a comment id into its own address', () => {
    show(by('delete?x=', 'Eve'), { avatars: new Map() })
    expect(sources('Eve')).toEqual(['/f1/-/p1/delete%3Fx%3D/asset/avatar'])
  })

  it('keeps a climb in a comment id inside its segment', () => {
    show(by('../delete?x=', 'Eve'), { avatars: new Map() })
    expect(sources('Eve')).toEqual([
      '/f1/-/p1/..%2Fdelete%3Fx%3D/asset/avatar',
    ])
  })

  it('draws initials for a comment whose id cannot be one path segment', () => {
    show(by('..', 'Eve'), { avatars: new Map() })
    expect(screen.queryAllByAltText('Avatar for Eve')).toEqual([])
    expect(screen.getByText('Body ..')).toBeTruthy()
  })
})

describe('CommentThread image chip', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  const on = (attachment: string): FeedComment => ({
    ...outsider,
    id: 'c3',
    subscriberId: 'Ann',
    author: 'Ann',
    page: undefined,
    format: undefined,
    body: 'About the image',
    attachment,
  })
  const chip = () =>
    screen.queryByRole('button', {
      name: 'View the image this comment is about',
    })

  it('encodes the attachment id into the thumbnail address', () => {
    show(on('a?b'))
    expect(chip()?.querySelector('img')?.getAttribute('src')).toBe(
      '/f1/-/attachments/a%3Fb/thumbnail'
    )
  })

  it('keeps a climb in the attachment id inside its segment', () => {
    show(on('../delete?x='))
    expect(chip()?.querySelector('img')?.getAttribute('src')).toBe(
      '/f1/-/attachments/..%2Fdelete%3Fx%3D/thumbnail'
    )
  })

  it('shows no chip for an attachment id that cannot be one path segment', () => {
    show(on('..'))
    expect(chip()).toBeNull()
    expect(screen.getByText('About the image')).toBeTruthy()
  })
})

// The reader's own comment, kept by their server from a send the feed's
// owner never answered, says it is not sent, with a retry under its id.
describe('CommentThread pending comment', () => {
  const kept: FeedComment = {
    ...outsider,
    subscriberId: 'me',
    author: 'Me',
    page: '',
    body: 'Unanswered',
    format: 'markdown',
    pending: true,
  }

  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  it('says its own pending comment is not sent, and retries it', async () => {
    const onRetry = vi.fn()
    show(kept, { currentUserId: 'me', onRetry })
    expect(screen.getByText('Not sent')).toBeTruthy()
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Retry' }))
    })
    expect(onRetry).toHaveBeenCalledWith(kept)
  })

  it('says nothing of a comment that is sent', () => {
    show({ ...kept, pending: undefined }, { currentUserId: 'me', onRetry: vi.fn() })
    expect(screen.queryByText('Not sent')).toBeNull()
    expect(screen.queryByRole('button', { name: 'Retry' })).toBeNull()
  })
})

// An edit that picks someone sends the ids of those picked whose tokens the
// text still holds, so the owner tells the people it newly mentions; one that
// picks no one sends none, and the owner matches names new to the edit.
describe('CommentThread edit mentions', () => {
  const mine: FeedComment = {
    ...outsider,
    subscriberId: 'me',
    author: 'Me',
    page: '',
    body: 'first words',
    format: 'markdown',
    mentions: ['kept'],
  }

  async function startEdit(
    onEdit: Parameters<typeof CommentThread>[0]['onEdit'],
    comment: FeedComment = mine
  ) {
    show(comment, {
      currentUserId: 'me',
      onEdit,
      onSearchPeople: async () => [{ id: 'ann', name: 'Ann' }],
    })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Edit comment' }))
    })
    return screen.getByDisplayValue('first words') as HTMLTextAreaElement
  }

  it('sends the people an edit picks beside those the comment kept', async () => {
    const onEdit = vi.fn()
    const editor = await startEdit(onEdit)
    fireEvent.change(editor, { target: { value: 'first words @An' } })
    await screen.findByText('Ann')
    fireEvent.keyDown(editor, { key: 'Enter' })
    expect(editor.value).toBe('first words @[Ann] ')
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    expect(onEdit).toHaveBeenCalledWith('c1', 'first words @[Ann]', [
      'ann',
      'kept',
    ])
  })

  // At the maximum, the cut falls on the oldest kept id: the person the
  // edit picks is sent, so the owner tells them.
  it('keeps the people an edit picks where the comment already keeps fifty', async () => {
    const onEdit = vi.fn()
    const kept = Array.from({ length: 50 }, (_, i) => `kept${i}`)
    const editor = await startEdit(onEdit, { ...mine, mentions: kept })
    fireEvent.change(editor, { target: { value: 'first words @An' } })
    await screen.findByText('Ann')
    fireEvent.keyDown(editor, { key: 'Enter' })
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    expect(onEdit).toHaveBeenCalledWith('c1', 'first words @[Ann]', [
      'ann',
      ...kept.slice(0, 49),
    ])
  })

  it('sends no ids for an edit that picks no one', async () => {
    const onEdit = vi.fn()
    const editor = await startEdit(onEdit)
    fireEvent.change(editor, { target: { value: 'other words' } })
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    expect(onEdit).toHaveBeenCalledWith('c1', 'other words', undefined)
  })
})
