// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { FeedComment, ReactionCounts, ReactionId } from '@/types'
import { plural } from '@lingui/core/macro'
import { getErrorMessage, type SortType } from '@mochi/web'
import DOMPurify from 'dompurify'

/**
 * An address Find looks someone up on another network by, shown as an example
 * in its field: the fediverse's form where the server is on it, else
 * Bluesky's; none where it is on neither.
 */
export function addressExample(networks: string[]): string | null {
  if (networks.includes('fediverse')) return '@name@example.social'
  if (networks.includes('bluesky')) return 'name.bsky.social'
  return null
}

/**
 * The sort a feed's posts open in: the feed's own, else the reader's default,
 * else by interest. Someone not signed in sees the newest first.
 */
export function initialSort(
  own: string | undefined,
  fallback: string,
  loggedIn: boolean
): SortType {
  return (loggedIn ? own || fallback || 'interests' : 'new') as SortType
}

/**
 * Build the aggregate "All feeds" section error. Surfaces the real error's
 * message (already translated by the server) rather than a hardcoded English
 * string, falling back to the given (translated) message only when the error
 * carries none.
 */
/**
 * `posts` in the order the server listed them. The All feeds page holds its
 * posts in buckets by feed, which lose the order they arrived in, and only
 * the server knows the order a sort means: Top and Hot rank by reactions, the
 * relevance sorts by a score it computes. So the sequence is taken back from
 * `listed`, the server's own, rather than worked out again here. A post the
 * server has not listed goes after those it has, newest first.
 */
export function inListedOrder<T extends { id: string; created?: number }>(
  posts: T[],
  listed: { id: string }[]
): T[] {
  const place = new Map(listed.map((post, index) => [post.id, index]))
  return [...posts].sort((first, second) => {
    const before = place.get(first.id)
    const after = place.get(second.id)
    if (before !== undefined && after !== undefined) return before - after
    if (before !== undefined) return -1
    if (after !== undefined) return 1
    return (second.created ?? 0) - (first.created ?? 0)
  })
}

/**
 * An error to show for `error`: the server's own message (already translated),
 * else the given (translated) fallback.
 */
export const toError = (error: unknown, fallback: string): Error =>
  new Error(getErrorMessage(error, fallback))

export const sectionErrorFrom = (
  error: unknown,
  fallback: string
): Error | null => (error ? toError(error, fallback) : null)

/**
 * How long something lasts, as a reader says it: seconds, minutes, hours or
 * days, whichever reads best.
 */
export function formatInterval(seconds: number): string {
  if (seconds < 60)
    return plural(seconds, { one: '# second', other: '# seconds' })
  if (seconds < 3600) {
    const m = Math.round(seconds / 60)
    return plural(m, { one: '# minute', other: '# minutes' })
  }
  if (seconds < 86400) {
    const h = Math.round(seconds / 3600)
    return plural(h, { one: '# hour', other: '# hours' })
  }
  const d = Math.round(seconds / 86400)
  return plural(d, { one: '# day', other: '# days' })
}

/**
 * The URL only if it is http(s), else undefined - a javascript:/data: href from
 * RSS or remote post data executes on click.
 */
export const safeHref = (
  url: string | undefined | null
): string | undefined => {
  if (!url) return undefined
  const scheme = url.trim().toLowerCase()
  return scheme.startsWith('http://') || scheme.startsWith('https://')
    ? url
    : undefined
}

const ALLOWED_IFRAME_HOSTS = [
  'www.youtube.com',
  'www.youtube-nocookie.com',
  'player.vimeo.com',
]

// Social share link patterns common in RSS feeds
const SHARE_LINK_RE =
  /twitter\.com\/(?:home\?status|intent\/tweet)|x\.com\/intent\/tweet|facebook\.com\/sharer|linkedin\.com\/shareArticle|reddit\.com\/submit/i

// A custom emoji is written :name: in a post from another network (phase 17).
const EMOJI_RE = /:([A-Za-z0-9_+-]{1,100}):/g

// The styles the sanitiser's own changes carry. `style` is not allowed in the
// HTML it is given, so these are the only ones on the page.
const IMAGE_STYLE = 'max-width:600px'
const EMOJI_STYLE = 'display:inline;vertical-align:middle;max-width:20px'
const PLAYER_STYLE =
  'width:267px;height:150px;overflow:hidden;border-radius:8px'
const FRAME_STYLE = 'width:100%;height:100%'

// Elements the sanitiser drops together with their text, which therefore does
// not count towards an excerpt's length (DOMPurify's FORBID_CONTENTS, and the
// iframe, whose text is never shown).
const TEXTLESS = new Set([
  'annotation-xml',
  'audio',
  'colgroup',
  'desc',
  'foreignobject',
  'head',
  'iframe',
  'math',
  'mi',
  'mn',
  'mo',
  'ms',
  'mtext',
  'noembed',
  'noframes',
  'noscript',
  'plaintext',
  'script',
  'style',
  'svg',
  'template',
  'thead',
  'title',
  'video',
  'xmp',
])

/** What `sanitizeHtml` does to one body besides cleaning it. */
export interface SanitizeOptions {
  /**
   * The address of the item the HTML came from. A relative link or image
   * resolves against it; one that cannot is dropped.
   */
  link?: string
  /** Custom emoji the text names as :name:, shown as their pictures. */
  emoji?: Array<{ name: string; url: string }>
  /**
   * The body is a list's excerpt of an article: its images and figures are
   * left out, and a long one loses its ellipses, which the clamp shows.
   */
  excerpt?: boolean
  /** A paragraph holding only a YouTube or Vimeo link becomes its player. */
  videos?: boolean
}

// One call's options, read by the hooks while DOMPurify walks its document.
// Every change is made to that document's nodes as the walk reaches them, so
// no address or text ever passes through markup the sanitiser has not read:
// a node made here is placed ahead of the walk and is sanitised like the rest.
interface Pass {
  base: string | null
  emoji: Map<string, string>
  excerpt: boolean
  videos: boolean
  ellipsis: boolean
  started: boolean
  // The nodes this pass made, with the style each is given.
  own: WeakMap<Node, string>
}

let pass: Pass | null = null

// A document of its own: the hooks act only on what sanitizeHtml hands it.
const purifier = DOMPurify(window)

/** An absolute http(s) address, else null. */
function absolute(address: string | undefined): string | null {
  const safe = safeHref(address)
  if (!safe) return null
  try {
    return new URL(safe.trim()).href
  } catch {
    return null
  }
}

/**
 * `value` as an address the reader can follow: an absolute one as it is (the
 * sanitiser has already checked its scheme), a relative one against the
 * item's own address, else null.
 */
function resolve(value: string, base: string | null): string | null {
  const trimmed = value.trim()
  if (/^[a-z][a-z0-9+.-]*:/i.test(trimmed)) return value
  if (!base) return null
  try {
    return new URL(trimmed, base).href
  } catch {
    return null
  }
}

/** Whether `address` is a web page on another site than this server. */
function external(address: string): boolean {
  if (!/^https?:/i.test(address.trim())) return false
  try {
    return new URL(address.trim()).origin !== window.location.origin
  } catch {
    return false
  }
}

/** The player address for a YouTube or Vimeo page, else null. */
function player(address: string): string | null {
  let url: URL
  try {
    url = new URL(address)
  } catch {
    return null
  }
  const host = url.hostname.toLowerCase()
  if (host === 'youtube.com' || host === 'www.youtube.com') {
    const id = url.pathname === '/watch' ? url.searchParams.get('v') : null
    return id && /^[A-Za-z0-9_-]+$/.test(id)
      ? `https://www.youtube.com/embed/${id}`
      : null
  }
  if (host === 'youtu.be') {
    const id = url.pathname.slice(1)
    return /^[A-Za-z0-9_-]+$/.test(id)
      ? `https://www.youtube.com/embed/${id}`
      : null
  }
  if (host === 'vimeo.com' || host === 'www.vimeo.com') {
    const id = url.pathname.slice(1)
    return /^\d+$/.test(id) ? `https://player.vimeo.com/video/${id}` : null
  }
  return null
}

/** The length of the text the sanitiser keeps under `root`. */
function keptText(root: Node, excerpt: boolean): number {
  const document = root.ownerDocument ?? (root as Document)
  const walker = document.createTreeWalker(root, 4 /* NodeFilter.SHOW_TEXT */)
  let length = 0
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    let kept = true
    for (
      let up = node.parentElement;
      up && up !== root;
      up = up.parentElement
    ) {
      const name = up.localName
      if (TEXTLESS.has(name) || (excerpt && name === 'figure')) {
        kept = false
        break
      }
    }
    if (kept) length += (node as Text).data.length
  }
  return length
}

/**
 * Shows the first custom emoji `text` names as its picture: the text is cut
 * there and the picture and the rest placed after it, where the walk reaches
 * them next, so the rest is looked at in its turn.
 */
function emojify(text: Text, state: Pass) {
  EMOJI_RE.lastIndex = 0
  for (
    let match = EMOJI_RE.exec(text.data);
    match;
    match = EMOJI_RE.exec(text.data)
  ) {
    const address = state.emoji.get(match[1])
    if (!address) continue
    const parent = text.parentNode
    if (!parent) return
    const document = text.ownerDocument
    const image = document.createElement('img')
    image.setAttribute('src', address)
    image.setAttribute('alt', match[0])
    image.setAttribute('title', match[0])
    image.setAttribute('width', '20')
    image.setAttribute('height', '20')
    state.own.set(image, EMOJI_STYLE)
    const rest = document.createTextNode(
      text.data.slice(match.index + match[0].length)
    )
    text.data = text.data.slice(0, match.index)
    parent.insertBefore(rest, text.nextSibling)
    parent.insertBefore(image, rest)
    return
  }
}

/**
 * Replaces the paragraph `anchor` is alone in with the player of the video it
 * links to. The paragraph is taken out before the player goes in its place,
 * so the walk, which stands on the link, goes on to the player.
 */
function embed(anchor: Element, address: string, state: Pass): boolean {
  const paragraph = anchor.parentElement
  const parent = paragraph?.parentNode
  if (!paragraph || !parent || paragraph.localName !== 'p') return false
  if (anchor.children.length > 0) return false
  for (const child of Array.from(paragraph.childNodes)) {
    if (child === anchor) continue
    if (child.nodeType === 3 && !(child.textContent ?? '').trim()) continue
    return false
  }
  const source = player(address)
  if (!source) return false
  const document = anchor.ownerDocument
  const box = document.createElement('div')
  const frame = document.createElement('iframe')
  frame.setAttribute('src', source)
  frame.setAttribute('frameborder', '0')
  frame.setAttribute(
    'allow',
    'accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture'
  )
  frame.setAttribute('allowfullscreen', '')
  box.appendChild(frame)
  state.own.set(box, PLAYER_STYLE)
  state.own.set(frame, FRAME_STYLE)
  const next = paragraph.nextSibling
  paragraph.remove()
  parent.insertBefore(box, next)
  return true
}

/**
 * Takes `anchor` out and keeps what it holds. The children go after it, then
 * it goes, so the walk, which stands on it, still reaches them.
 */
function unwrap(anchor: Element) {
  const parent = anchor.parentNode
  if (!parent) return
  const next = anchor.nextSibling
  while (anchor.firstChild) parent.insertBefore(anchor.firstChild, next)
  anchor.remove()
}

// Enforce the iframe host allowlist inside DOMPurify, after the parser has
// normalized the markup; a pre-parse regex misses unquoted or unclosed
// iframes. A list's excerpt leaves out images and figures here too.
purifier.addHook('uponSanitizeElement', (node, data) => {
  if (data.tagName === 'iframe') {
    const el = node as Element
    let host = ''
    try {
      // Sentinel base resolves protocol-relative/relative srcs
      // deterministically; a genuine allowlisted host in a `//host/...` src is
      // unaffected.
      host = new URL(el.getAttribute('src') ?? '', 'https://invalid.invalid')
        .hostname
    } catch {
      host = ''
    }
    if (!ALLOWED_IFRAME_HOSTS.includes(host)) {
      el.parentNode?.removeChild(el)
    }
    return
  }
  if (
    pass?.excerpt &&
    (data.tagName === 'img' || data.tagName === 'figure') &&
    !pass.own.has(node)
  ) {
    node.parentNode?.removeChild(node)
  }
})

// The walk's first node is its root, the whole body: an excerpt's length is
// taken there, before anything is cut.
purifier.addHook('beforeSanitizeElements', (node) => {
  if (!pass || pass.started) return
  pass.started = true
  if (pass.excerpt) pass.ellipsis = keptText(node, true) > 400
})

// Text is changed as text: an emoji's address never meets markup, and nothing
// inside an attribute is touched.
purifier.addHook('afterSanitizeElements', (node) => {
  if (!pass || node.nodeType !== 3) return
  const text = node as Text
  if (pass.ellipsis) {
    const data = text.data.replace(/…/g, '').replace(/\.{3,}/g, '')
    if (data !== text.data) text.data = data
  }
  if (pass.emoji.size > 0) emojify(text, pass)
})

purifier.addHook('afterSanitizeAttributes', (node) => {
  if (!pass) return
  const element = node as Element
  const name = element.localName
  if (name === 'a') {
    const href = element.getAttribute('href')
    if (href === null) return
    if (SHARE_LINK_RE.test(href)) {
      element.remove()
      return
    }
    const address = resolve(href, pass.base)
    if (!address) {
      unwrap(element)
      return
    }
    if (address !== href) element.setAttribute('href', address)
    if (pass.videos && embed(element, address, pass)) return
    // Inside the shell a link that is not opened in a new tab would navigate
    // the app's own frame away.
    if (external(address)) {
      element.setAttribute('target', '_blank')
      element.setAttribute('rel', 'noopener noreferrer')
    }
    return
  }
  if (name === 'img') {
    const source = element.getAttribute('src')
    if (source !== null) {
      const address = resolve(source, pass.base)
      if (!address) {
        element.remove()
        return
      }
      if (address !== source) element.setAttribute('src', address)
    }
    element.setAttribute('referrerpolicy', 'no-referrer')
    element.setAttribute('style', pass.own.get(element) ?? IMAGE_STYLE)
    return
  }
  const style = pass.own.get(element)
  if (style) element.setAttribute('style', style)
})

/**
 * Sanitize HTML content to prevent XSS attacks, and make the changes
 * `options` asks for to the parsed document as it is cleaned. Use it before
 * rendering any HTML from a post, a comment or a feed's banner; nothing may
 * edit its result as text.
 *
 * `style` is not allowed: inline styles enable clickjacking overlays. `class`
 * is not allowed either: the app's own utilities (fixed, inset-0, z-50,
 * opacity-0) are in the stylesheet, so a class attribute is the same overlay
 * by another route. Links are styled by the rendering wrapper.
 */
export const sanitizeHtml = (
  html: string,
  options: SanitizeOptions = {}
): string => {
  const emoji = new Map<string, string>()
  for (const item of options.emoji ?? []) {
    const address = absolute(item.url)
    if (address) emoji.set(item.name, address)
  }
  pass = {
    base: absolute(options.link),
    emoji,
    excerpt: !!options.excerpt,
    videos: !!options.videos,
    ellipsis: false,
    started: false,
    own: new WeakMap(),
  }
  try {
    // The walk is always made, even for HTML with no markup, which DOMPurify
    // would otherwise hand back unread; the fragment stays in DOMPurify's
    // own document, which loads nothing, until it is written out once.
    const fragment = purifier.sanitize(html, {
      RETURN_DOM_FRAGMENT: true,
      ALLOWED_TAGS: [
        'b',
        'i',
        'em',
        'strong',
        'a',
        'p',
        'br',
        'ul',
        'ol',
        'li',
        'code',
        'pre',
        'blockquote',
        'img',
        'figure',
        'figcaption',
        'h1',
        'h2',
        'h3',
        'h4',
        'h5',
        'h6',
        'iframe',
        'div',
      ],
      ALLOWED_ATTR: [
        'href',
        'target',
        'rel',
        'src',
        'alt',
        'title',
        'width',
        'height',
        'allow',
        'allowfullscreen',
        'frameborder',
      ],
      ADD_ATTR: ['target'], // Allow target="_blank" for links
    })
    const holder = fragment.ownerDocument.createElement('div')
    holder.appendChild(fragment)
    return holder.innerHTML
  } finally {
    pass = null
  }
}

// Convert URLs in plain text to clickable <a> tags
const urlPattern = /https?:\/\/[^\s<>"')\]]+/g
export const linkifyText = (text: string): string => {
  const escaped = text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
  return escaped.replace(
    urlPattern,
    (url) =>
      `<a href="${url}" target="_blank" rel="noopener noreferrer">${url}</a>`
  )
}

export function stripHtml(text: string): string {
  const doc = new DOMParser().parseFromString(text, 'text/html')
  return doc.body.textContent || ''
}

export function extractImgAttrs(html: string | undefined): {
  alt: string
  title: string
} {
  if (!html) return { alt: '', title: '' }
  const match = html.match(/<img[^>]*>/)
  if (!match) return { alt: '', title: '' }
  const altMatch = match[0].match(/alt="([^"]*)"/)
  const titleMatch = match[0].match(/title="([^"]*)"/)
  return {
    alt: altMatch?.[1] || '',
    title: titleMatch?.[1] || '',
  }
}

export function updateCommentTree(
  comments: FeedComment[],
  targetId: string,
  updater: (comment: FeedComment) => FeedComment
): FeedComment[] {
  let changed = false

  const next = comments.map<FeedComment>((comment) => {
    if (comment.id === targetId) {
      changed = true
      return updater(comment)
    }
    if (comment.replies?.length) {
      const replies = updateCommentTree(comment.replies, targetId, updater)
      if (replies !== comment.replies) {
        changed = true
        return { ...comment, replies }
      }
    }
    return comment
  })

  return changed ? next : comments
}

/**
 * Whether a comment, or a reply at any depth, has this id; with made, only a
 * copy that is made: not one shown while it is sent, nor one the server kept
 * from a send the feed's owner never answered (pending).
 */
export function commentInTree(
  comments: FeedComment[],
  id: string,
  made = false
): boolean {
  return comments.some(
    (comment) =>
      (comment.id === id && !(made && (comment.sending || comment.pending))) ||
      commentInTree(comment.replies ?? [], id, made)
  )
}

/**
 * Takes back the copy a send showed: the one it marked, not another under
 * its id. A copy the server has since answered with is the comment made, and
 * stays.
 */
export function removeCommentFromTree(
  comments: FeedComment[],
  send: string
): FeedComment[] {
  let changed = false

  const next = comments.flatMap<FeedComment>((comment) => {
    if (comment.sending === send) {
      changed = true
      return []
    }
    if (comment.replies?.length) {
      const replies = removeCommentFromTree(comment.replies, send)
      if (replies !== comment.replies) {
        changed = true
        return [{ ...comment, replies }]
      }
    }
    return [comment]
  })

  return changed ? next : comments
}

export const applyReaction = (
  counts: ReactionCounts,
  currentReaction: ReactionId | null | undefined,
  reaction: ReactionId | ''
) => {
  const updated: ReactionCounts = { ...counts }
  let nextReaction: ReactionId | null = currentReaction ?? null

  // Empty string means remove reaction
  if (reaction === '' || currentReaction === reaction) {
    if (currentReaction) {
      updated[currentReaction] = Math.max(
        0,
        (updated[currentReaction] ?? 0) - 1
      )
    }
    nextReaction = null
  } else {
    if (currentReaction) {
      updated[currentReaction] = Math.max(
        0,
        (updated[currentReaction] ?? 0) - 1
      )
    }
    updated[reaction] = (updated[reaction] ?? 0) + 1
    nextReaction = reaction
  }

  return { reactions: updated, userReaction: nextReaction }
}

export function patchPostReaction<
  T extends {
    id: string
    reactions: ReactionCounts
    userReaction?: ReactionId | null
  },
>(post: T, reaction: ReactionId | ''): T {
  return {
    ...post,
    ...applyReaction(post.reactions, post.userReaction, reaction),
  }
}
