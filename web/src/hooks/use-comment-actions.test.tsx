// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useState, type ReactNode } from 'react'
import {
  QueryClient,
  QueryClientProvider,
  type InfiniteData,
} from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { connectionErrorMessage, HttpError, toast } from '@mochi/web'
import { act, renderHook, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { createReactionCounts } from '@/features/feeds/constants'
import { useCommentActions } from './use-comment-actions'

const { createComment, reactToComment } = vi.hoisted(() => ({
  createComment: vi.fn().mockResolvedValue({ data: {} }),
  reactToComment: vi.fn(),
}))

vi.mock('@/api/feeds', () => ({ feedsApi: { createComment, reactToComment } }))

function actions() {
  const client = new QueryClient()
  const wrapper = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={client}>
      <I18nProvider i18n={i18n}>{children}</I18nProvider>
    </QueryClientProvider>
  )
  return renderHook(
    () =>
      useCommentActions({
        setPostsByFeed: () => {},
        currentUserId: 'user-1',
        currentUserName: 'Me',
        commentDrafts: {},
        setCommentDrafts: () => {},
      }),
    { wrapper }
  ).result
}

describe('useCommentActions', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    createComment.mockClear()
  })

  // Where a comment goes out is the server's to decide, from where the post
  // and the comment answered are; the client names no account.
  it('sends a reply to a comment by its post, parent and body, naming no account', async () => {
    const result = actions()
    await act(() =>
      result.current.handleReplyToComment(
        'feed-1',
        'post-1',
        'comment-1',
        'An answer'
      )
    )
    expect(createComment).toHaveBeenCalledWith(
      expect.objectContaining({
        feed: 'feed-1',
        post: 'post-1',
        parent: 'comment-1',
        body: 'An answer',
      })
    )
    expect(createComment.mock.calls[0][0]).not.toHaveProperty('account')
  })

  it('sends a comment on the post naming no account', async () => {
    const result = actions()
    await act(() =>
      result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    )
    expect(createComment).toHaveBeenCalledWith(
      expect.objectContaining({ body: 'A comment' })
    )
    expect(createComment.mock.calls[0][0]).not.toHaveProperty('account')
  })

  // A refusal says why - a block, a file over the limit, a feed that is gone -
  // as the post's own page says it, not "Please try again".
  it.each([
    ['comment', 'handleAddComment'],
    ['reply', 'handleReplyToComment'],
  ] as const)(
    'shows the server’s reason a %s was refused',
    async (_kind, handler) => {
      const error = vi.spyOn(toast, 'error')
      createComment.mockRejectedValueOnce({
        response: {
          status: 403,
          data: { error: 'You are blocked from this feed' },
        },
      })
      const result = actions()
      await act(async () => {
        await (
          handler === 'handleAddComment'
            ? result.current.handleAddComment('feed-1', 'post-1', 'A comment')
            : result.current.handleReplyToComment(
                'feed-1',
                'post-1',
                'comment-1',
                'An answer'
              )
        ).catch(() => {})
      })
      expect(error).toHaveBeenCalledWith('You are blocked from this feed')
    }
  )

  // Only files can be too large: one without any that was lost on the way
  // is told about the connection.
  it.each([
    ['comment', 'handleAddComment'],
    ['reply', 'handleReplyToComment'],
  ] as const)(
    'tells a %s without files lost on the network to check the connection',
    async (_kind, handler) => {
      const error = vi.spyOn(toast, 'error')
      createComment.mockRejectedValueOnce(
        new HttpError('Network Error', 'ERR_NETWORK', {})
      )
      const result = actions()
      await act(async () => {
        await (
          handler === 'handleAddComment'
            ? result.current.handleAddComment('feed-1', 'post-1', 'A comment')
            : result.current.handleReplyToComment(
                'feed-1',
                'post-1',
                'comment-1',
                'An answer'
              )
        ).catch(() => {})
      })
      expect(error).toHaveBeenCalledWith(connectionErrorMessage())
    }
  )

  it('shows the server’s reason a comment reaction was refused', async () => {
    const error = vi.spyOn(toast, 'error')
    reactToComment.mockRejectedValueOnce({
      response: { status: 403, data: { error: 'You may not react here' } },
    })
    const result = actions()
    await act(async () => {
      result.current.handleCommentReaction(
        'feed-1',
        'post-1',
        'comment-1',
        'like'
      )
    })
    await waitFor(() =>
      expect(error).toHaveBeenCalledWith('You may not react here')
    )
  })
})

// A comment whose answer was lost was most likely made: the same comment sent
// again goes under the same id, so the server answers with it.
describe('useCommentActions resending', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    createComment.mockReset()
  })

  const sentId = (call: number) => createComment.mock.calls[call][0].id

  it('sends a comment again under the id its failed send had', async () => {
    createComment
      .mockRejectedValueOnce(new Error('lost'))
      .mockResolvedValue({ data: {} })
    const result = actions()
    await act(() =>
      result.current
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    )
    await act(() =>
      result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    )
    expect(sentId(1)).toBe(sentId(0))
  })

  it('sends a different comment, or the same once made, under a new id', async () => {
    createComment.mockResolvedValue({ data: {} })
    const result = actions()
    await act(() =>
      result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    )
    await act(() =>
      result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    )
    await act(() =>
      result.current.handleAddComment('feed-1', 'post-1', 'Another')
    )
    expect(new Set([sentId(0), sentId(1), sentId(2)]).size).toBe(3)
  })

  it('sends a reply again under the id its failed send had', async () => {
    createComment
      .mockRejectedValueOnce(new Error('lost'))
      .mockResolvedValue({ data: {} })
    const result = actions()
    const reply = () =>
      result.current.handleReplyToComment(
        'feed-1',
        'post-1',
        'comment-1',
        'An answer'
      )
    await act(() => reply().catch(() => {}))
    await act(() => reply())
    expect(sentId(1)).toBe(sentId(0))
  })
})

// A comment whose answer was lost and whose draft was given back is settled
// by a read of the post that shows it made: the draft goes, and the id with
// it, so the same words written again are a new comment.
describe('a failed comment shown made after all', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    createComment.mockReset()
  })

  it('takes back the draft it gave back, and lets its id go', async () => {
    const error = vi.spyOn(toast, 'error').mockImplementation(() => '')
    const client = new QueryClient()
    const key = ['posts', 'feed-1', { aggregate: false }]
    const list = (comments: object[]) =>
      client.setQueryData(key, {
        pages: [{ posts: [{ id: 'post-1', feedId: 'feed-1', comments }] }],
        pageParams: [undefined],
      })
    list([])
    const { result } = renderHook(
      () => {
        const [drafts, setDrafts] = useState<Record<string, string>>({})
        return {
          drafts,
          actions: useCommentActions({
            currentUserId: 'user-1',
            currentUserName: 'Me',
            commentDrafts: drafts,
            setCommentDrafts: setDrafts,
          }),
        }
      },
      {
        wrapper: ({ children }: { children: ReactNode }) => (
          <QueryClientProvider client={client}>
            <I18nProvider i18n={i18n}>{children}</I18nProvider>
          </QueryClientProvider>
        ),
      }
    )
    createComment.mockRejectedValueOnce(new Error('lost'))
    await act(() =>
      result.current.actions
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    )
    // CONTROL: the failed send gave its draft back.
    expect(result.current.drafts['post-1']).toBe('A comment')
    const first = createComment.mock.calls[0][0].id
    act(() => list([{ id: first, body: 'A comment', replies: [] }]))
    await waitFor(() => expect(result.current.drafts['post-1']).toBe(''))
    createComment.mockResolvedValue({ data: {} })
    await act(() =>
      result.current.actions.handleAddComment('feed-1', 'post-1', 'A comment')
    )
    expect(createComment.mock.calls[1][0].id).not.toBe(first)
    error.mockRestore()
  })
})

// The list keeps its own copy of the posts, re-synced from the caches: one
// holding the comment already is not given it twice.
describe('a comment in the feed list', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    createComment.mockReset()
  })

  it('is not added again where the list holds it already', async () => {
    createComment.mockRejectedValueOnce(new Error('lost'))
    const listPost = {
      id: 'post-1',
      feedId: 'feed-1',
      comments: [] as unknown[],
    } as unknown as FeedPost
    const { result } = renderHook(
      () => {
        const [postsByFeed, setPostsByFeed] = useState<
          Record<string, FeedPost[]>
        >({ 'feed-1': [listPost] })
        const actions = useCommentActions({
          setPostsByFeed,
          commentDrafts: {},
          setCommentDrafts: () => {},
        })
        return { postsByFeed, setPostsByFeed, actions }
      },
      {
        wrapper: ({ children }: { children: ReactNode }) => (
          <QueryClientProvider client={new QueryClient()}>
            <I18nProvider i18n={i18n}>{children}</I18nProvider>
          </QueryClientProvider>
        ),
      }
    )
    await act(() =>
      result.current.actions
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    )
    const id = createComment.mock.calls[0][0].id
    // The server's copy reaches the list, the caches not yet.
    act(() =>
      result.current.setPostsByFeed({
        'feed-1': [
          {
            ...listPost,
            comments: [{ id, body: 'A comment', replies: [] }],
          } as unknown as FeedPost,
        ],
      })
    )
    createComment.mockResolvedValue({ data: {} })
    await act(() =>
      result.current.actions.handleAddComment('feed-1', 'post-1', 'A comment')
    )
    // CONTROL: sent again under the same id.
    expect(createComment.mock.calls[1][0].id).toBe(id)
    expect(
      result.current.postsByFeed['feed-1'][0].comments.map((c) => c.id)
    ).toEqual([id])
  })
})

describe('a comment reaction in the feed list', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  const listPost = {
    id: 'post-1',
    feedId: 'feed-1',
    comments: [
      {
        id: 'comment-1',
        reactions: createReactionCounts({ like: 1 }),
        userReaction: null,
      },
    ],
  } as unknown as FeedPost
  const likes = (p?: FeedPost) => p?.comments[0].reactions.like
  type Pages = InfiniteData<{ posts: FeedPost[] }>

  // The list re-syncs its posts from the ['posts'] cache, so both hold it.
  it('shows at once in the list and its cache, and goes back when refused', async () => {
    let refuse: (error: unknown) => void = () => {}
    reactToComment.mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          refuse = reject
        })
    )
    const client = new QueryClient()
    const key = ['posts', 'feed-1']
    client.setQueryData<Pages>(key, {
      pages: [{ posts: [listPost] }],
      pageParams: [undefined],
    })
    const { result } = renderHook(
      () => {
        const [postsByFeed, setPostsByFeed] = useState<
          Record<string, FeedPost[]>
        >({ 'feed-1': [listPost] })
        const actions = useCommentActions({
          setPostsByFeed,
          commentDrafts: {},
          setCommentDrafts: () => {},
        })
        return { postsByFeed, actions }
      },
      {
        wrapper: ({ children }: { children: ReactNode }) => (
          <QueryClientProvider client={client}>
            <I18nProvider i18n={i18n}>{children}</I18nProvider>
          </QueryClientProvider>
        ),
      }
    )
    const cached = () => client.getQueryData<Pages>(key)?.pages[0].posts[0]

    act(() =>
      result.current.actions.handleCommentReaction(
        'feed-1',
        'post-1',
        'comment-1',
        'like'
      )
    )
    expect(likes(result.current.postsByFeed['feed-1'][0])).toBe(2)
    expect(likes(cached())).toBe(2)

    await act(async () => refuse(new Error('refused')))
    await waitFor(() =>
      expect(likes(result.current.postsByFeed['feed-1'][0])).toBe(1)
    )
    expect(likes(cached())).toBe(1)
  })
})

// The pages show what the ['posts'] caches hold and rebuild from them on the
// next page or refetch, so a comment written there too survives one; All feeds'
// cache and a single feed's alike.
describe('a comment in the posts caches', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    createComment.mockReset()
  })

  type Pages = InfiniteData<{ posts: FeedPost[] }>
  const listPost = {
    id: 'post-1',
    feedId: 'feed-1',
    comments: [{ id: 'comment-1', replies: [] }],
  } as unknown as FeedPost
  const keys = [
    ['posts', '__all__', { aggregate: true }],
    ['posts', 'feed-1', { aggregate: false }],
  ]

  function cached() {
    const client = new QueryClient()
    for (const key of keys) {
      client.setQueryData<Pages>(key, {
        pages: [{ posts: [listPost] }],
        pageParams: [undefined],
      })
    }
    const { result } = renderHook(
      () =>
        useCommentActions({
          setPostsByFeed: () => {},
          currentUserId: 'user-1',
          currentUserName: 'Me',
          commentDrafts: {},
          setCommentDrafts: () => {},
        }),
      {
        wrapper: ({ children }: { children: ReactNode }) => (
          <QueryClientProvider client={client}>
            <I18nProvider i18n={i18n}>{children}</I18nProvider>
          </QueryClientProvider>
        ),
      }
    )
    const posts = () =>
      keys.map((key) => client.getQueryData<Pages>(key)?.pages[0].posts[0])
    // What a fold of the post from the server leaves: every cache holding it
    // given the server's copy, with these comments.
    const fold = (comments: object[]) =>
      act(() => {
        for (const key of keys)
          client.setQueryData<Pages>(key, {
            pages: [
              { posts: [{ ...listPost, comments } as unknown as FeedPost] },
            ],
            pageParams: [undefined],
          })
      })
    return { result, posts, fold }
  }

  const sentId = (call: number) => createComment.mock.calls[call][0].id

  // Shown on the page as made, the first went through: the same comment
  // sent meanwhile is that one, and nothing more is sent.
  it('sends nothing more once the page shows the comment made', async () => {
    createComment.mockImplementation(() => new Promise(() => {}))
    const { result, fold } = cached()
    act(() => {
      void result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    })
    fold([{ id: sentId(0), body: 'A comment', replies: [] }])
    act(() => {
      void result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    })
    expect(createComment).toHaveBeenCalledTimes(1)
  })

  // A send whose answer is lost, where a read of the post meanwhile shows
  // the comment made, went through: no error, and no draft given back.
  it('takes a lost answer for the comment made where the page shows it', async () => {
    const error = vi.spyOn(toast, 'error').mockImplementation(() => '')
    let refuse: (error: unknown) => void = () => {}
    createComment.mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          refuse = reject
        })
    )
    const { result, posts, fold } = cached()
    let sent: Promise<void> = Promise.resolve()
    act(() => {
      sent = result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    })
    fold([
      { id: sentId(0), body: 'A comment', replies: [] },
      { id: 'comment-1', replies: [] },
    ])
    await act(async () => {
      refuse(new Error('lost'))
      await sent
    })
    expect(error).not.toHaveBeenCalled()
    for (const post of posts())
      expect(post?.comments.map((c) => c.id)).toEqual([sentId(0), 'comment-1'])
    error.mockRestore()
  })

  // THE POINT of #210: the copy a server kept from a send the feed's owner
  // never answered is listed, but pending: the same comment sent again goes
  // under its id, which settles it, not a new one beside it.
  it('sends a comment again under its id where the page lists it pending', async () => {
    createComment.mockRejectedValueOnce(new Error('lost'))
    const { result, fold } = cached()
    await act(() =>
      result.current
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    )
    fold([{ id: sentId(0), body: 'A comment', pending: true, replies: [] }])
    createComment.mockResolvedValue({ data: {} })
    await act(() =>
      result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    )
    expect(sentId(1)).toBe(sentId(0))
  })

  it('sends a reply again under its id where the page lists it pending', async () => {
    createComment.mockRejectedValueOnce(new Error('lost'))
    const { result, fold } = cached()
    const reply = () =>
      result.current.handleReplyToComment(
        'feed-1',
        'post-1',
        'comment-1',
        'An answer'
      )
    await act(() => reply().catch(() => {}))
    fold([
      {
        id: 'comment-1',
        replies: [{ id: sentId(0), body: 'An answer', pending: true }],
      },
    ])
    createComment.mockResolvedValue({ data: {} })
    await act(() => reply())
    expect(sentId(1)).toBe(sentId(0))
  })

  // A reply the page shows made went through though its answer was lost:
  // the same reply sent again sends nothing.
  it('sends no reply again once the page shows it made', async () => {
    createComment.mockRejectedValueOnce(new Error('lost'))
    const { result, fold } = cached()
    const reply = () =>
      result.current.handleReplyToComment(
        'feed-1',
        'post-1',
        'comment-1',
        'An answer'
      )
    await act(() => reply().catch(() => {}))
    fold([{ id: 'comment-1', replies: [{ id: sentId(0), body: 'An answer' }] }])
    await act(() => reply())
    expect(createComment).toHaveBeenCalledTimes(1)
  })

  it('takes a lost answer for the reply made where the page shows it', async () => {
    const error = vi.spyOn(toast, 'error').mockImplementation(() => '')
    let refuse: (error: unknown) => void = () => {}
    createComment.mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          refuse = reject
        })
    )
    const { result, posts, fold } = cached()
    let sent: Promise<void> = Promise.resolve()
    act(() => {
      sent = result.current.handleReplyToComment(
        'feed-1',
        'post-1',
        'comment-1',
        'An answer'
      )
    })
    fold([{ id: 'comment-1', replies: [{ id: sentId(0), body: 'An answer' }] }])
    await act(async () => {
      refuse(new Error('lost'))
      await sent
    })
    expect(error).not.toHaveBeenCalled()
    for (const post of posts())
      expect(post?.comments[0].replies?.map((r) => r.id)).toEqual([sentId(0)])
    error.mockRestore()
  })

  // Retry on a pending copy sends it under its own id, with what it
  // answers; the files that send kept go on from the server.
  it('retries a pending comment under its id, and shows it sent', async () => {
    createComment.mockResolvedValue({ data: {} })
    const { result, posts, fold } = cached()
    const pending = {
      id: 'kept',
      body: 'An answer',
      parent: 'comment-1',
      attachment: 'a1',
      mentions: ['ann'],
      pending: true,
      replies: [],
    }
    fold([{ id: 'comment-1', replies: [pending] }])
    await act(() =>
      result.current.handleRetryComment(
        'feed-1',
        'post-1',
        pending as never
      )
    )
    expect(createComment).toHaveBeenCalledWith({
      feed: 'feed-1',
      post: 'post-1',
      body: 'An answer',
      parent: 'comment-1',
      id: 'kept',
      attachment: 'a1',
      mentions: ['ann'],
    })
    for (const post of posts())
      expect(post?.comments[0].replies?.[0].pending).toBeUndefined()
  })

  it('keeps a pending comment pending when its retry fails', async () => {
    const error = vi.spyOn(toast, 'error').mockImplementation(() => '')
    createComment.mockRejectedValue(new Error('Owner unreachable'))
    const { result, posts, fold } = cached()
    const pending = { id: 'kept', body: 'A comment', pending: true, replies: [] }
    fold([pending])
    await act(() =>
      result.current.handleRetryComment('feed-1', 'post-1', pending as never)
    )
    expect(error).toHaveBeenCalledWith('Owner unreachable')
    for (const post of posts()) expect(post?.comments[0].pending).toBe(true)
    error.mockRestore()
  })

  // Shown only as it is sent, the first is not yet made: the same comment
  // sent meanwhile goes under its id, for the server to make once.
  it('sends the same comment under one id while the first is out', async () => {
    createComment.mockImplementation(() => new Promise(() => {}))
    const { result } = cached()
    act(() => {
      void result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    })
    act(() => {
      void result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    })
    expect(sentId(1)).toBe(sentId(0))
  })

  // Each send takes back the copy it showed and no other.
  it('takes back only the failed one of two comments out at once', async () => {
    const refusals: ((error: unknown) => void)[] = []
    createComment.mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          refusals.push(reject)
        })
    )
    const { result, posts } = cached()
    let first: Promise<void> = Promise.resolve()
    act(() => {
      first = result.current
        .handleAddComment('feed-1', 'post-1', 'First')
        .catch(() => {})
    })
    act(() => {
      void result.current.handleAddComment('feed-1', 'post-1', 'Second')
    })
    // CONTROL: both shown.
    for (const post of posts())
      expect(post?.comments.map((c) => c.body ?? c.id)).toEqual([
        'Second',
        'First',
        'comment-1',
      ])
    await act(async () => {
      refusals[0](new Error('lost'))
      await first
    })
    for (const post of posts())
      expect(post?.comments.map((c) => c.body ?? c.id)).toEqual([
        'Second',
        'comment-1',
      ])
  })

  // The server's copy of the comment, folded in while a resend was out, is
  // the comment made: the resend failing takes back only what it showed.
  it('leaves the comment made when a resend of it fails', async () => {
    let refuse: (error: unknown) => void = () => {}
    createComment.mockRejectedValueOnce(new Error('lost')).mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          refuse = reject
        })
    )
    const { result, posts, fold } = cached()
    await act(() =>
      result.current
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    )
    let sent: Promise<void> = Promise.resolve()
    act(() => {
      sent = result.current
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    })
    // CONTROL: the resend went under the first's id.
    expect(sentId(1)).toBe(sentId(0))
    fold([
      { id: sentId(0), body: 'A comment', replies: [] },
      { id: 'comment-1', replies: [] },
    ])
    await act(async () => {
      refuse(new Error('lost'))
      await sent
    })
    for (const post of posts())
      expect(post?.comments.map((c) => c.id)).toEqual([sentId(0), 'comment-1'])
  })

  it('writes a comment into every cache holding its post, and takes it out when refused', async () => {
    let refuse: (error: unknown) => void = () => {}
    createComment.mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          refuse = reject
        })
    )
    const { result, posts } = cached()

    let sent: Promise<void> = Promise.resolve()
    act(() => {
      sent = result.current
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    })
    for (const post of posts()) {
      expect(post?.comments.map((c) => c.body ?? c.id)).toEqual([
        'A comment',
        'comment-1',
      ])
    }

    await act(async () => {
      refuse(new Error('refused'))
      await sent
    })
    for (const post of posts()) {
      expect(post?.comments.map((c) => c.id)).toEqual(['comment-1'])
    }
  })

  it('writes a reply under its comment in every cache, once', async () => {
    createComment.mockResolvedValue({ data: {} })
    const { result, posts } = cached()

    await act(() =>
      result.current.handleReplyToComment(
        'feed-1',
        'post-1',
        'comment-1',
        'An answer'
      )
    )
    for (const post of posts()) {
      expect(post?.comments[0].replies?.map((r) => r.body)).toEqual([
        'An answer',
      ])
    }
  })
})

// The post's own page has no list copy: it shows the single-post cache, and
// reads the post again once the server has taken what was written.
describe('a comment on the post page', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    createComment.mockReset()
    reactToComment.mockReset()
  })

  const key = ['feeds', 'single-post', 'feed-1', 'post-1']

  function page() {
    const client = new QueryClient()
    client.setQueryData(key, {
      post: {
        id: 'post-1',
        feedId: 'feed-1',
        comments: [
          {
            id: 'comment-1',
            replies: [],
            reactions: createReactionCounts(),
            userReaction: null,
          },
        ],
      } as unknown as FeedPost,
    })
    const refresh = vi.fn().mockResolvedValue(undefined)
    const { result } = renderHook(
      () =>
        useCommentActions({
          currentUserId: 'user-1',
          currentUserName: 'Me',
          commentDrafts: {},
          setCommentDrafts: () => {},
          refresh,
        }),
      {
        wrapper: ({ children }: { children: ReactNode }) => (
          <QueryClientProvider client={client}>
            <I18nProvider i18n={i18n}>{children}</I18nProvider>
          </QueryClientProvider>
        ),
      }
    )
    const post = () => client.getQueryData<{ post: FeedPost }>(key)?.post
    return { result, post, refresh }
  }

  it('shows the comment at once and reads the post again once it is taken', async () => {
    let take: (value: unknown) => void = () => {}
    createComment.mockImplementation(
      () =>
        new Promise((resolve) => {
          take = resolve
        })
    )
    const { result, post, refresh } = page()

    let sent: Promise<void> = Promise.resolve()
    act(() => {
      sent = result.current.handleAddComment('feed-1', 'post-1', 'A comment')
    })
    expect(post()?.comments.map((c) => c.body ?? c.id)).toEqual([
      'A comment',
      'comment-1',
    ])
    expect(refresh).not.toHaveBeenCalled()

    await act(async () => {
      take({ data: {} })
      await sent
    })
    expect(refresh).toHaveBeenCalledTimes(1)
  })

  it('takes a refused comment back off the page and reads nothing', async () => {
    createComment.mockRejectedValue(new Error('refused'))
    const { result, post, refresh } = page()

    await act(() =>
      result.current
        .handleAddComment('feed-1', 'post-1', 'A comment')
        .catch(() => {})
    )
    expect(post()?.comments.map((c) => c.id)).toEqual(['comment-1'])
    expect(refresh).not.toHaveBeenCalled()
  })

  it('reads the post again once a reply is taken', async () => {
    createComment.mockResolvedValue({ data: {} })
    const { result, post, refresh } = page()

    await act(() =>
      result.current.handleReplyToComment(
        'feed-1',
        'post-1',
        'comment-1',
        'An answer'
      )
    )
    expect(post()?.comments[0].replies?.map((r) => r.body)).toEqual([
      'An answer',
    ])
    expect(refresh).toHaveBeenCalledTimes(1)
  })

  it('reads the post again once a reaction is taken, and not when refused', async () => {
    reactToComment.mockResolvedValueOnce({ data: {} })
    const { result, post, refresh } = page()

    act(() =>
      result.current.handleCommentReaction(
        'feed-1',
        'post-1',
        'comment-1',
        'like'
      )
    )
    expect(post()?.comments[0].reactions.like).toBe(1)
    await waitFor(() => expect(refresh).toHaveBeenCalledTimes(1))

    reactToComment.mockRejectedValueOnce(new Error('refused'))
    act(() =>
      result.current.handleCommentReaction(
        'feed-1',
        'post-1',
        'comment-1',
        'dislike'
      )
    )
    await waitFor(() => expect(post()?.comments[0].userReaction).toBe('like'))
    expect(refresh).toHaveBeenCalledTimes(1)
  })
})
