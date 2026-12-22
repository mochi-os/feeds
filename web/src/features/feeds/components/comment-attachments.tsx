// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { Attachment } from '@/types/posts'
import {
  AttachmentGallery,
  authenticatedUrl,
  normalizeEntityUrl,
} from '@mochi/web'
import { attachmentAddress } from '../attachment-url'

interface CommentAttachmentsProps {
  attachments?: Attachment[]
  feedId: string
}

export function CommentAttachments({
  attachments,
  feedId,
}: CommentAttachmentsProps) {
  // A remote feed's answer carries no url: the owner's server built it for its
  // own routes. The address is then this app's own, from the id, as a post's;
  // an attachment whose id cannot be one path segment is left out.
  const shown = (attachments ?? []).filter(
    (att) => attachmentAddress(feedId, att.id) !== undefined
  )
  if (shown.length === 0) return null
  const address = (att: { id: string; url?: string }) =>
    att.url ?? attachmentAddress(feedId, att.id) ?? ''

  // A gap of its own above the files: the text above ends on its line
  // height alone, which leaves a one-line comment's image too close.
  return (
    <div className='mt-2'>
      <AttachmentGallery
        attachments={shown}
        // authenticatedUrl, as the post gallery does: inside the sandboxed shell
        // iframe an <img> sends no cookies, so a private container's attachment
        // 401s and the thumbnail silently never appears. Only the post gallery
        // had this; comment attachments in a private feed/forum were invisible.
        getUrl={(att) => authenticatedUrl(normalizeEntityUrl(address(att)))}
        getThumbnailUrl={(att) =>
          authenticatedUrl(
            normalizeEntityUrl(
              att.thumbnail_url ??
                `${address(att)}${att.url ? '' : '/thumbnail'}`
            )
          )
        }
        rowHeight={80}
      />
    </div>
  )
}
