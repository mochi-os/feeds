// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// The bookmark on a saved post brings the post's stored copy up to date, so
// the Saved page shows what the post carries now.
import type { FeedPost } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { TooltipProvider } from '@mochi/web'
import { render } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'

const { isSaved, refreshSaved } = vi.hoisted(() => ({
  isSaved: vi.fn(),
  refreshSaved: vi.fn(),
}))

vi.mock('@/lib/saved', () => ({
  isSaved,
  refreshSaved,
  savedKey: (feed: string | undefined, post: string) =>
    JSON.stringify([feed ?? '', post]),
  onSavedChange: () => () => {},
  toggleSaved: vi.fn(),
}))

const { SavedButton } = await import('./saved-button')

const post = {
  id: 'post-1',
  feedId: 'feed-1',
  body: 'Hello',
} as unknown as FeedPost

function show() {
  return render(
    <I18nProvider i18n={i18n}>
      <TooltipProvider>
        <SavedButton post={post} />
      </TooltipProvider>
    </I18nProvider>
  )
}

describe('SavedButton', () => {
  beforeEach(() => {
    i18n.load('en', {})
    i18n.activate('en')
    isSaved.mockReset()
    refreshSaved.mockReset()
  })

  it('brings a saved post’s stored copy up to date', () => {
    isSaved.mockReturnValue(true)
    show()
    expect(refreshSaved).toHaveBeenCalledWith(post)
  })

  // Saved from its own feed: the key names the feed beside the post.
  it('asks whether the post is saved from its own feed', () => {
    isSaved.mockReturnValue(false)
    show()
    expect(isSaved).toHaveBeenCalledWith(JSON.stringify(['feed-1', 'post-1']))
  })

  it('leaves a post that is not saved alone', () => {
    isSaved.mockReturnValue(false)
    show()
    expect(refreshSaved).not.toHaveBeenCalled()
  })
})
