// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { i18n } from '@lingui/core'
import { msg } from '@lingui/core/macro'
import { useFeedsStore } from '@/stores/feeds-store'
import { newPostForm } from '@/features/feeds/components/new-post-part'
import { SharePage } from '@/features/feeds/pages'

// The feeds the page offers to post to. The store keeps a failure as its
// error rather than throwing it, so a roster that could not be read is
// thrown here, with the server's reason.
async function roster(): Promise<void> {
  if (!useFeedsStore.getState().loaded) await useFeedsStore.getState().load()
  const { loaded, error } = useFeedsStore.getState()
  if (!loaded) throw new Error(error ?? i18n._(msg`Failed to load feeds`))
}

// Another app's "Post to a feed": /feeds/share?text=&url=, which feedSharePath
// builds. The page is the new post dialog, so its form and the feeds it posts
// to load with the page: a load that fails is the page's error, the shared
// text still in the address for a retry, rather than a dialog that closes and
// goes back without it, or a page left blank.
export const Route = createFileRoute('/_authenticated/share')({
  loader: async () => (await Promise.all([newPostForm.load(), roster()]))[0],
  component: SharePage,
})
