// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it } from 'vitest'
import { createReactionCounts } from '@/features/feeds/constants'
import { PostHeadline } from './post-headline'

const base: FeedPost = {
  id: 'p1',
  feedId: 'f1',
  author: 'Feed',
  created: 1,
  body: 'Hello',
  reactions: createReactionCounts(),
  comments: [],
}

function show(post: FeedPost) {
  return render(
    <QueryClientProvider client={new QueryClient()}>
      <I18nProvider i18n={i18n}>
        <PostHeadline post={post} />
      </I18nProvider>
    </QueryClientProvider>
  )
}

describe('PostHeadline', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
  })

  it('says who boosted it and its state, and names no author', () => {
    const { container } = show({
      ...base,
      pinned: 5,
      visibility: 'followers',
      data: {
        person: {
          id: 'https://remote.example/u/bob',
          name: 'Bob',
          address: '@bob@remote.example',
          page: 'https://remote.example/@bob',
          avatar: 'https://remote.example/bob.png',
        },
        boost: { name: 'Carol', page: 'https://remote.example/@carol' },
      },
    })
    expect(screen.getByText('Boosted by Carol')).toBeTruthy()
    expect(screen.getByText('Pinned')).toBeTruthy()
    expect(screen.getByText('Followers only')).toBeTruthy()
    // A feed's posts are the feed's: no avatar, name or address of the
    // person on another network who wrote it.
    expect(screen.queryByText('Bob')).toBeNull()
    expect(screen.queryByText('@bob@remote.example')).toBeNull()
    expect(container.querySelector('img')).toBeNull()
  })

  it('shows nothing for a post from another network with nothing else to say', () => {
    const { container } = show({
      ...base,
      data: { person: { name: 'Bob', address: '@bob@remote.example' } },
    })
    expect(container).toBeEmptyDOMElement()
  })

  it('shows nothing for a plain public post of the feed', () => {
    const { container } = show(base)
    expect(container).toBeEmptyDOMElement()
  })

  it('says a memory is one, in one plural message', () => {
    show({ ...base, data: { memory: { year: 2023, years_ago: 3 } } })
    expect(screen.getByText('3 years ago today')).toBeTruthy()
  })

  it('says a memory of one year in the singular', () => {
    show({ ...base, data: { memory: { year: 2025, years_ago: 1 } } })
    expect(screen.getByText('1 year ago today')).toBeTruthy()
  })

  // A post's copies on other networks are made after it, so its owner's card
  // says they are on their way, and then what they went without, a line
  // each as the server words it.
  it('says its copies on other networks are being made', () => {
    show({ ...base, publishing: { state: 'pending' } })
    expect(screen.getByText('Publishing to other networks')).toBeTruthy()
  })

  it('says each thing its copies on other networks went without', () => {
    show({
      ...base,
      publishing: {
        state: 'failed',
        unsent: ['Not published to @me@social.example', 'The copy went without a.png'],
      },
    })
    expect(screen.getByText('Not published to @me@social.example')).toBeTruthy()
    expect(screen.getByText('The copy went without a.png')).toBeTruthy()
    expect(screen.queryByText('Publishing to other networks')).toBeNull()
  })
})
