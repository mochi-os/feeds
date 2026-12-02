// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { i18n } from '@lingui/core'
import { beforeAll, describe, expect, it } from 'vitest'
import {
  addressExample,
  formatInterval,
  inListedOrder,
  linkifyText,
  randomId,
  sanitizeHtml,
  sectionErrorFrom,
} from './utils'

beforeAll(() => {
  i18n.loadAndActivate({ locale: 'en', messages: {} })
})

describe('randomId', () => {
  it('mints the id shape the server accepts from a client', () => {
    for (let i = 0; i < 50; i++) {
      expect(randomId()).toMatch(/^[0-9a-z]{32}$/)
    }
  })

  it('does not repeat', () => {
    const ids = new Set(Array.from({ length: 1000 }, () => randomId()))
    expect(ids.size).toBe(1000)
  })
})

describe('sectionErrorFrom', () => {
  it('surfaces the real error message rather than a hardcoded string', () => {
    const error = sectionErrorFrom(
      new Error('Feed service unavailable'),
      'fallback'
    )
    // Pre-fix this returned new Error('Unable to load posts right now.'),
    // discarding the server's (already-translated) message.
    expect(error?.message).toBe('Feed service unavailable')
  })

  it('uses the given fallback when the error carries no message', () => {
    expect(sectionErrorFrom({ status: 500 }, 'Fallback message')?.message).toBe(
      'Fallback message'
    )
  })

  it('returns null when there is no error', () => {
    expect(sectionErrorFrom(null, 'fallback')).toBeNull()
    expect(sectionErrorFrom(undefined, 'fallback')).toBeNull()
  })
})

/** The sanitiser's output as the page parses it. */
function parsed(html: string): HTMLElement {
  const box = document.createElement('div')
  box.innerHTML = html
  return box
}

/** Every attribute name on every element of `box`. */
function attributes(box: HTMLElement): string[] {
  return Array.from(box.querySelectorAll('*')).flatMap((element) =>
    element.getAttributeNames()
  )
}

describe('sanitizeHtml', () => {
  it("drops class, so remote HTML cannot reach the app's own overlay utilities", () => {
    const html = sanitizeHtml(
      '<a href="https://evil.example" class="fixed inset-0 z-50 opacity-0">x</a>'
    )
    expect(html).toContain('href="https://evil.example"')
    expect(html).not.toContain('class=')
  })

  it('keeps the attributes a link needs', () => {
    const html = sanitizeHtml(
      '<a href="https://example.com" target="_blank" rel="noopener">x</a>'
    )
    expect(html).toContain('href="https://example.com"')
    expect(html).toContain('target="_blank"')
  })

  it('gives an image its referrer policy and width as attributes of the image itself', () => {
    const box = parsed(
      sanitizeHtml('<p><img src="https://e.example/x.png" alt="x"></p>')
    )
    const image = box.querySelector('img')!
    expect(image.getAttribute('referrerpolicy')).toBe('no-referrer')
    expect(image.getAttribute('style')).toBe('max-width:600px')
  })

  it('does not let an image tag written inside an attribute become one', () => {
    // A browser that writes `<` unescaped in an attribute serialised this
    // title as it came; a string edit of `<img ` then closed the title and
    // gave the real image an onload.
    const title = '<img onload=alert(1) '
    const box = parsed(
      sanitizeHtml(`<img src="https://e.example/x.png" title="${title}">`)
    )
    expect(box.querySelectorAll('img')).toHaveLength(1)
    expect(attributes(box)).not.toContain('onload')
    // The title stays a title (trimmed, as the sanitiser trims every value).
    expect(box.querySelector('img')!.getAttribute('title')).toBe(title.trim())
  })

  it('leaves out the images and figures of a list excerpt, as elements', () => {
    const box = parsed(
      sanitizeHtml(
        '<p>Lead</p><figure><img src="https://e.example/a.png"><figcaption>Cap</figcaption></figure><img src="https://e.example/b.png" title="<img src=x>"><p>Tail</p>',
        { excerpt: true }
      )
    )
    expect(box.querySelectorAll('img, figure')).toHaveLength(0)
    expect(box.textContent).toBe('LeadTail')
  })

  it("drops a long excerpt's ellipses from its text, and leaves a short one's", () => {
    const long = sanitizeHtml(`<p>${'word '.repeat(100)}…</p>`, {
      excerpt: true,
    })
    expect(long).not.toContain('…')
    const short = sanitizeHtml('<p>A short teaser…</p>', { excerpt: true })
    expect(short).toContain('…')
  })

  it('shows a custom emoji the text names as its picture, and leaves the rest', () => {
    const box = parsed(
      sanitizeHtml('<p>Hi :mochi: and :nope:</p>', {
        emoji: [
          { name: 'mochi', url: 'https://remote.example/mochi.png' },
          { name: 'bad', url: 'javascript:alert(1)' },
        ],
      })
    )
    const image = box.querySelector('img')!
    expect(image.getAttribute('src')).toBe('https://remote.example/mochi.png')
    expect(image.getAttribute('alt')).toBe(':mochi:')
    expect(image.getAttribute('width')).toBe('20')
    expect(image.getAttribute('referrerpolicy')).toBe('no-referrer')
    expect(image.getAttribute('style')).toContain('max-width:20px')
    expect(box.textContent).toBe('Hi  and :nope:')
  })

  it('shows emoji in text with no markup at all', () => {
    const box = parsed(
      sanitizeHtml('Hi :mochi:', {
        emoji: [{ name: 'mochi', url: 'https://remote.example/mochi.png' }],
      })
    )
    expect(box.querySelector('img')?.getAttribute('src')).toBe(
      'https://remote.example/mochi.png'
    )
  })

  it("never lets an emoji's address out of its src", () => {
    const box = parsed(
      sanitizeHtml('<p>:bad:</p>', {
        emoji: [{ name: 'bad', url: 'https://e.example/x" onerror="alert(1)' }],
      })
    )
    expect(box.querySelectorAll('img')).toHaveLength(1)
    expect(attributes(box)).not.toContain('onerror')
  })

  it('does not look for emoji inside an attribute', () => {
    const box = parsed(
      sanitizeHtml('<a href="https://x.example/:a:">link</a>', {
        emoji: [
          { name: 'a', url: 'https://e.example/ onmouseover=alert(1) x=' },
        ],
      })
    )
    expect(box.querySelectorAll('img')).toHaveLength(0)
    expect(attributes(box)).not.toContain('onmouseover')
    expect(box.querySelector('a')!.getAttribute('href')).toBe(
      'https://x.example/:a:'
    )
  })

  it('leaves an emoji whose address is not a web address as text', () => {
    const html = sanitizeHtml('<p>:bad:</p>', {
      emoji: [{ name: 'bad', url: 'javascript:x' }],
    })
    expect(html).toBe('<p>:bad:</p>')
  })

  it('opens a link to another site in a new tab', () => {
    const anchor = parsed(
      sanitizeHtml('<p><a href="https://news.example/story">story</a></p>')
    ).querySelector('a')!
    expect(anchor.getAttribute('target')).toBe('_blank')
    expect(anchor.getAttribute('rel')).toBe('noopener noreferrer')
  })

  it('leaves a link to this server to the app', () => {
    const anchor = parsed(
      sanitizeHtml(`<a href="${window.location.origin}/feeds/x">here</a>`)
    ).querySelector('a')!
    expect(anchor.getAttribute('target')).toBeNull()
  })

  it("resolves a relative link and image against the item's own address", () => {
    const box = parsed(
      sanitizeHtml(
        '<p><a href="/about">about</a> <a href="more">more</a><img src="pic.png"></p>',
        { link: 'https://site.example/posts/one' }
      )
    )
    const [about, more] = Array.from(box.querySelectorAll('a'))
    expect(about.getAttribute('href')).toBe('https://site.example/about')
    expect(about.getAttribute('target')).toBe('_blank')
    expect(more.getAttribute('href')).toBe('https://site.example/posts/more')
    expect(box.querySelector('img')!.getAttribute('src')).toBe(
      'https://site.example/posts/pic.png'
    )
  })

  it('drops a relative link or image there is no address to resolve against', () => {
    const box = parsed(
      sanitizeHtml(
        '<p>See <a href="/about">about <b>us</b></a><img src="pic.png"></p>'
      )
    )
    expect(box.querySelectorAll('a, img')).toHaveLength(0)
    expect(box.textContent).toBe('See about us')
  })

  it('takes out social share links', () => {
    const box = parsed(
      sanitizeHtml(
        '<p>Read <a href="https://twitter.com/intent/tweet?text=x">Tweet</a></p>'
      )
    )
    expect(box.querySelector('a')).toBeNull()
    expect(box.textContent).toBe('Read ')
  })

  it('turns a paragraph holding only a video link into its player', () => {
    const box = parsed(
      sanitizeHtml(
        '<p><a href="https://www.youtube.com/watch?v=abc_D-1&t=3">watch</a></p><p><a href="https://vimeo.com/76979871">film</a> and more</p>',
        { videos: true }
      )
    )
    const frames = box.querySelectorAll('iframe')
    expect(frames).toHaveLength(1)
    expect(frames[0].getAttribute('src')).toBe(
      'https://www.youtube.com/embed/abc_D-1'
    )
    expect(frames[0].parentElement!.getAttribute('style')).toContain(
      'width:267px'
    )
    // Not alone in its paragraph: stays a link.
    expect(box.querySelector('a')!.textContent).toBe('film')
  })

  it('removes an iframe from a host that is not allowed', () => {
    const box = parsed(
      sanitizeHtml('<iframe src="https://evil.example/frame"></iframe>')
    )
    expect(box.querySelector('iframe')).toBeNull()
  })
})

describe('formatInterval', () => {
  it('says each poll duration in its own plural', () => {
    expect(formatInterval(300)).toBe('5 minutes')
    expect(formatInterval(3600)).toBe('1 hour')
    expect(formatInterval(21600)).toBe('6 hours')
    expect(formatInterval(86400)).toBe('1 day')
    expect(formatInterval(604800)).toBe('7 days')
  })
})

describe('linkifyText', () => {
  it('emits anchors the wrapper styles, with no class of their own', () => {
    const html = linkifyText('see https://example.com/page now')
    expect(html).toContain('<a href="https://example.com/page"')
    expect(html).not.toContain('class=')
  })
})

describe('inListedOrder', () => {
  const post = (id: string, created: number) => ({ id, created })
  const ids = (posts: { id: string }[]) => posts.map((item) => item.id)

  it('puts posts in the order the server listed them, whatever their dates', () => {
    // Top: the server ranks the two liked posts first, though both are older.
    const listed = [post('p2', 2), post('p5', 5), post('p8', 8), post('p7', 7)]
    // The page holds them in buckets by feed.
    const bucketed = [
      post('p8', 8),
      post('p5', 5),
      post('p7', 7),
      post('p2', 2),
    ]

    expect(ids(inListedOrder(bucketed, listed))).toEqual([
      'p2',
      'p5',
      'p8',
      'p7',
    ])
  })

  it('puts a post the server has not listed after those it has, newest first', () => {
    const listed = [post('p2', 2), post('p8', 8)]
    const held = [post('old', 1), post('p8', 8), post('new', 9), post('p2', 2)]

    expect(ids(inListedOrder(held, listed))).toEqual(['p2', 'p8', 'new', 'old'])
  })

  it('leaves the list it was given as it was', () => {
    const held = [post('b', 1), post('a', 2)]

    inListedOrder(held, [post('a', 2), post('b', 1)])

    expect(ids(held)).toEqual(['b', 'a'])
  })
})

describe('addressExample', () => {
  it("shows the fediverse's form where the server is on it, else Bluesky's", () => {
    expect(addressExample(['bluesky', 'fediverse'])).toBe(
      '@name@example.social'
    )
    expect(addressExample(['bluesky', 'matrix'])).toBe('name.bsky.social')
  })

  it('shows none where people cannot be looked up on another network', () => {
    expect(addressExample(['matrix', 'xmpp'])).toBeNull()
    expect(addressExample([])).toBeNull()
  })
})
