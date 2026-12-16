// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { Post, Reaction } from '@/types'
import { describe, expect, it } from 'vitest'
import { mapPosts, storedMentions } from './adapters'

function reaction(subscriber: string, r: Reaction['reaction']): Reaction {
  return { feed: 'f1', post: 'p1', subscriber, name: subscriber, reaction: r }
}

function post(overrides: Partial<Post>): Post {
  return {
    id: 'p1',
    feed: 'feeds/f1',
    feed_fingerprint: 'fp',
    feed_name: 'Feed',
    body: '',
    body_markdown: '',
    data: {},
    created: 0,
    created_string: '',
    updated: 0,
    attachments: [],
    my_reaction: '',
    reactions: [],
    comments: [],
    up: 0,
    down: 0,
    read: 0,
    ...overrides,
  } as Post
}

describe('mapPosts own-reaction counting', () => {
  it("counts the caller's own reaction when another subscriber shares it and the caller's row is absent", () => {
    // The server omitted the caller's own row but a different subscriber holds
    // the same reaction. The caller's reaction must still be counted.
    const p = post({
      my_reaction: 'like',
      reactions: [reaction('other-user', 'like')],
    })

    const [mapped] = mapPosts([p], 'me')

    // other-user's like + the caller's own like. The pre-fix predicate matched
    // ANY subscriber with the reaction, so it dropped the caller's own and
    // returned 1.
    expect(mapped.reactions.like).toBe(2)
    expect(mapped.userReaction).toBe('like')
  })

  it("does not double-count when the server already includes the caller's own row", () => {
    const p = post({
      my_reaction: 'like',
      reactions: [reaction('me', 'like')],
    })

    const [mapped] = mapPosts([p], 'me')

    expect(mapped.reactions.like).toBe(1)
  })

  it('applies the same rule to comment reactions', () => {
    const p = post({
      comments: [
        {
          id: 'c1',
          feed: 'f1',
          feed_fingerprint: 'fp',
          post: 'p1',
          parent: '',
          subscriber: 'author',
          name: 'Author',
          body: 'hi',
          body_markdown: 'hi',
          created: 0,
          created_string: '',
          user: 'author',
          my_reaction: 'love',
          reactions: [
            {
              feed: 'f1',
              post: 'p1',
              comment: 'c1',
              subscriber: 'other-user',
              name: 'Other',
              reaction: 'love',
            },
          ],
          children: [],
        },
      ] as Post['comments'],
    })

    const [mapped] = mapPosts([p], 'me')

    expect(mapped.comments[0].reactions.love).toBe(2)
  })
})

// A comment carries the ids its writer picked, as the JSON the server keeps,
// so an edit can send them on.
describe('comment mentions', () => {
  it('reads the stored ids, and none from an empty or unreadable value', () => {
    expect(storedMentions('["ann","bob"]')).toEqual(['ann', 'bob'])
    expect(storedMentions('')).toEqual([])
    expect(storedMentions(undefined)).toEqual([])
    expect(storedMentions('{not json')).toEqual([])
    expect(storedMentions('[1, "ann"]')).toEqual(['ann'])
  })

  it("maps a comment's stored ids", () => {
    const p = post({
      comments: [
        {
          id: 'c1',
          feed: 'f1',
          feed_fingerprint: 'fp',
          post: 'p1',
          parent: '',
          subscriber: 'author',
          name: 'Author',
          body: 'hi',
          body_markdown: 'hi',
          created: 0,
          created_string: '',
          user: 'author',
          my_reaction: '',
          reactions: [],
          mentions: '["ann"]',
          children: [],
        },
      ] as Post['comments'],
    })
    expect(mapPosts([p], 'me')[0].comments[0].mentions).toEqual(['ann'])
  })
})

// The reader's own comment their server kept from a send the feed's owner
// never answered is pending, with the comment it answers, for a retry under
// its id; and a post's copies on other networks still being made say so.
describe('pending comments and publishing posts', () => {
  const comment = (id: string, extra: object = {}) => ({
    id,
    feed: 'f1',
    feed_fingerprint: 'fp',
    post: 'p1',
    parent: '',
    subscriber: 'me',
    name: 'Me',
    body: 'hi',
    body_markdown: 'hi',
    created: 0,
    created_string: '',
    user: 'me',
    my_reaction: '',
    reactions: [],
    children: [],
    ...extra,
  })

  it('maps a pending reply with the comment it answers', () => {
    const p = post({
      comments: [
        comment('c1', {
          children: [comment('c2', { parent: 'c1', pending: true })],
        }),
      ] as Post['comments'],
    })
    const [top] = mapPosts([p], 'me')[0].comments
    expect(top.pending).toBeUndefined()
    expect(top.parent).toBeUndefined()
    expect(top.replies?.[0]).toMatchObject({ pending: true, parent: 'c1' })
  })

  it("maps a post's publishing state", () => {
    const failed = { state: 'failed' as const, unsent: ['Not on Bluesky'] }
    const [mapped] = mapPosts([post({ publishing: failed })], 'me')
    expect(mapped.publishing).toEqual(failed)
  })
})

describe('mapPosts per-post permissions (aggregate)', () => {
  it('carries the server-stamped per-feed permissions through to the mapped post', () => {
    // The aggregate ("All feeds") endpoint stamps each post with its own feed's
    // access (#152). mapPosts must pass it through so feed-posts.tsx can gate
    // react/comment/manage per feed instead of granting by fallback.
    const p = post({
      permissions: { view: true, react: true, comment: true, manage: false },
    })

    const [mapped] = mapPosts([p], 'me')

    expect(mapped.permissions).toEqual({
      view: true,
      react: true,
      comment: true,
      manage: false,
    })
  })

  it('leaves permissions undefined when the server did not stamp one', () => {
    const [mapped] = mapPosts([post({})], 'me')

    expect(mapped.permissions).toBeUndefined()
  })
})

describe('mapPosts memories', () => {
  it("keeps a memory's text as the server sent it, which the editor and a saved copy take", () => {
    const [mapped] = mapPosts(
      [
        post({
          body: 'Three years on',
          data: { memory: { year: 2023, years_ago: 3 } },
        }),
      ],
      'me'
    )

    expect(mapped.body).toBe('Three years on')
    expect(mapped.data?.memory?.years_ago).toBe(3)
  })
})
