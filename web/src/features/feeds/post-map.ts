// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// Whether a post draws the map of the place it was made at or the journey it
// tells of: it does unless its author took the map away, to show the photos
// alone, which the place itself says.
import type { PostData } from '@mochi/web'

/** Whether a post draws the map of its check-in or its journey. */
export function mapped(place: { map?: boolean } | undefined): boolean {
  return !!place && place.map !== false
}

/** Whether a post draws a map at all. */
export function drawn({ checkin, travelling }: PostData): boolean {
  return mapped(checkin) || mapped(travelling)
}

/** The data with its places' maps back; a map that is drawn is left unsaid. */
export function withMaps(data: PostData): PostData {
  const shown = { ...data }
  if (shown.checkin) {
    const { map, ...checkin } = shown.checkin
    shown.checkin = checkin
  }
  if (shown.travelling) {
    const { map, ...travelling } = shown.travelling
    shown.travelling = travelling
  }
  return shown
}
