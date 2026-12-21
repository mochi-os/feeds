// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { FeedBanner } from './feed-banner'

vi.mock('@mochi/web', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@mochi/web')>()),
  shellStorage: {
    getItem: () => Promise.resolve(null),
    setItem: vi.fn(),
  },
}))

describe('FeedBanner', () => {
  beforeEach(() => {
    i18n.loadAndActivate({ locale: 'en', messages: {} })
  })

  it('places its dismiss button at the inline end, where the text leaves room', async () => {
    render(
      <I18nProvider i18n={i18n}>
        <FeedBanner bannerHtml='<p>Welcome</p>' feedId='f1' />
      </I18nProvider>
    )
    const dismiss = await screen.findByRole('button', {
      name: 'Dismiss banner',
    })
    // THE POINT: in a right-to-left language the inline end is the left,
    // where the text's padding is; a physical right covered the text.
    expect(dismiss.className).toContain('end-2')
    expect(dismiss.className).not.toMatch(/\bright-2\b/)
  })
})
