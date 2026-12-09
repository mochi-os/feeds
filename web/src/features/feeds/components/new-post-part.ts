// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { lazyPart } from '@mochi/web'

// The new post form's code and what it brings, which load with the share
// page, once the feeds layout has settled, or when the dialog first opens,
// not with every page.
export const newPostForm = lazyPart(() => import('./new-post-form'))
