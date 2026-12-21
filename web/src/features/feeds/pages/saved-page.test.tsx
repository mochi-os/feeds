// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { FeedPost, SavedItem } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { toSnapshot } from '@/api/saved'
import { createReactionCounts } from '@/features/feeds/constants'
import { SavedPage } from './saved-page'

const state = vi.hoisted(() => ({ saved: [] as SavedItem[] }))

vi.mock('@/lib/saved', () => ({
  getSaved: () => state.saved,
  loadSaved: vi.fn(),
  clearSaved: vi.fn(),
  onSavedChange: () => () => {},
  savedOffered: () => true,
}))
vi.mock('@mochi/web', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@mochi/web')>()),
  usePageTitle: () => {},
}))
// Each post as the features the card draws it with.
vi.mock('../components/feed-posts', () => ({
  FeedPosts: ({ posts }: { posts: FeedPost[] }) => (
    <ul>
      {posts.map((post) => (
        <li key={post.id}>
          {`${post.id} warning=${post.warning ?? ''} sensitive=${String(!!post.sensitive)} visibility=${post.visibility ?? ''} language=${post.language ?? ''}`}
        </li>
      ))}
    </ul>
  ),
}))

const post: FeedPost = {
  id: 'p1',
  feedId: 'f1',
  author: 'Feed',
  created: 1,
  body: 'Behind a warning',
  reactions: createReactionCounts(),
  comments: [],
  warning: 'Spiders',
  sensitive: true,
  visibility: 'followers',
  language: 'de',
}

describe('a saved post', () => {
  beforeEach(() => {
    i18n.loadAndActivate({ locale: 'en', messages: {} })
  })

  it('keeps its content warning, sensitive mark, visibility and language', () => {
    const snapshot = toSnapshot(post)
    expect(snapshot).toMatchObject({
      warning: 'Spiders',
      sensitive: true,
      visibility: 'followers',
      language: 'de',
    })
  })

  it('is shown on the Saved page as the feed shows it', () => {
    state.saved = [{ post: toSnapshot(post), created: 1 }]
    render(
      <I18nProvider i18n={i18n}>
        <SavedPage />
      </I18nProvider>
    )
    // THE POINT: warned as the feed shows it, not open.
    expect(
      screen.getByText(
        'p1 warning=Spiders sensitive=true visibility=followers language=de'
      )
    ).toBeTruthy()
  })
})
