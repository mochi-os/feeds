// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute, redirect } from '@tanstack/react-router'
import { useAuthStore } from '@mochi/web'
import { savedOffered } from '@/lib/saved'
import { SavedPage } from '@/features/feeds/pages'

// Where saved posts are not offered (a visitor, or a domain routed to one
// feed), the address leads to the feeds rather than a page that cannot load.
export const Route = createFileRoute('/_authenticated/saved')({
  beforeLoad: () => {
    if (!savedOffered(useAuthStore.getState().isAuthenticated)) {
      throw redirect({ to: '/' })
    }
  },
  component: SavedPage,
})
