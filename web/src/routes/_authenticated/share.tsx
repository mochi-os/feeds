// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { newPostForm } from '@/features/feeds/components/new-post-part'
import { SharePage } from '@/features/feeds/pages'

// Another app's "Post to a feed": /feeds/share?text=&url=, which feedSharePath
// builds. The page is the new post dialog, so its form loads with the page: a
// load that fails is the page's error, the shared text still in the address
// for a retry, rather than a dialog that closes and goes back without it.
export const Route = createFileRoute('/_authenticated/share')({
  loader: () => newPostForm.load(),
  component: SharePage,
})
