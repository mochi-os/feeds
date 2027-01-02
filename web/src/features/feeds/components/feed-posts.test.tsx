// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// On the feed page the whole post card navigates to the view-post page on
// click. While the inline edit form is open, that same handler must stand
// down: the form is full of non-interactive targets (attachment tiles, the
// check-in map, whitespace), and a navigation from any of them unmounts the
// form and destroys the draft.
import { useState, type ComponentProps, type ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import type { FeedPost } from '@/types'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import type { MentionUser } from '@mochi/web'
import {
  act,
  render,
  screen,
  fireEvent,
  waitFor,
  within,
} from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { feedsApi } from '@/api/feeds'
import { changePost } from '@/lib/patch'
import { createReactionCounts } from '@/features/feeds/constants'
import { FeedPosts } from './feed-posts'

// Mock navigation
const mockNavigate = vi.fn()
vi.mock('@tanstack/react-router', () => ({
  useNavigate: () => mockNavigate,
  // A post's thread builds its comments' share addresses from the router.
  useRouter: () => ({
    buildLocation: ({ params }: { params: Record<string, string> }) => ({
      publicHref: `/feeds/${params.feedId}/${params.postId}`,
    }),
    history: { createHref: (href: string) => href },
  }),
  // The timestamp permalink renders a Link; there is no router in this test,
  // so it stands in as a plain anchor. The assertions below are about the
  // card's own click handler, not about where the Link points.
  Link: ({ children, ...props }: { children?: ReactNode }) => (
    <a {...props}>{children}</a>
  ),
}))

// Mock feedsApi
vi.mock('@/api/feeds', () => ({
  feedsApi: {
    searchMembers: vi.fn().mockResolvedValue([]),
    boostAccounts: vi.fn().mockResolvedValue([
      {
        id: 'account-1',
        type: 'fediverse',
        identifier: '@me@example.com',
        name: 'Me',
        server: 'example.com',
        hosted: true,
      },
      {
        id: 'account-2',
        type: 'bluesky',
        identifier: 'me.example.com',
        name: 'Me',
        server: 'example.com',
        hosted: true,
      },
    ]),
    boostPost: vi.fn().mockResolvedValue({
      copies: [
        {
          address: 'me.example.com',
          network: 'bluesky',
          remote: 'at://did:plc:me/app.bsky.feed.repost/1',
          url: '',
        },
      ],
    }),
    pinPost: vi.fn().mockResolvedValue({ pinned: 1 }),
    votePoll: vi.fn(),
    moderateComment: vi.fn(),
    getPostImage: vi.fn().mockResolvedValue(''),
  },
}))

// What an action answered changes the post where it is cached.
vi.mock('@/lib/patch', () => ({ changePost: vi.fn() }))

// The card's children each pull their own API/store graph; the behaviour
// under test lives on the card itself, so they render as nothing. The thread
// stands in as what the card hands it for a reply: a draft and a send.
vi.mock('./comment-thread', () => ({
  CommentThread: (props: {
    comment: { id: string; subscriberId: string }
    avatars?: ReadonlyMap<string, string>
    onReplyDraftChange: (value: string) => void
    onSubmitReply: (commentId: string) => void | Promise<void>
    onModerate?: (
      commentId: string,
      action: 'block' | 'mute' | 'report',
      reason?: string
    ) => void | Promise<void | boolean>
  }) => (
    <div>
      <span data-testid='avatar-source'>
        {props.avatars?.get(props.comment.subscriberId)}
      </span>
      <button
        type='button'
        onClick={() => props.onReplyDraftChange('An answer')}
      >
        Type reply
      </button>
      <button
        type='button'
        onClick={() => void props.onSubmitReply(props.comment.id)}
      >
        Send reply
      </button>
      <button
        type='button'
        onClick={() =>
          void Promise.resolve(
            props.onModerate?.(props.comment.id, 'report', 'Spam')
          ).then((done) => {
            document.body.dataset.moderated = String(done)
          })
        }
      >
        Report
      </button>
    </div>
  ),
}))
vi.mock('./saved-button', () => ({
  SavedButton: () => <span data-testid='bookmark' />,
}))
vi.mock('./post-attachments', () => ({ PostAttachments: () => null }))
vi.mock('./attachment-comments', () => ({ AttachmentComments: () => null }))
// PostTagsTooltip now comes straight from the shared library; override just it
// while keeping every other @mochi/web export real.
vi.mock('@mochi/web', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@mochi/web')>()
  return { ...actual, PostTagsTooltip: () => null }
})
vi.mock('./reaction-bar', () => ({ ReactionBar: () => null }))

function post(id = 'post-1', body = 'Hello world'): FeedPost {
  return {
    id,
    feedId: 'feed-1',
    feedFingerprint: 'abcdef123',
    author: 'Author',
    created: 1700000000000,
    body,
    reactions: createReactionCounts(),
    comments: [],
    isOwner: true,
  }
}

function renderPosts(
  posts: FeedPost[] = [post()],
  onReplyToComment: (...args: unknown[]) => void = () => {},
  owner = true,
  onEditPost: ComponentProps<typeof FeedPosts>['onEditPost'] = async () => true
) {
  const client = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  })
  return render(
    <QueryClientProvider client={client}>
      <I18nProvider i18n={i18n}>
        <FeedPosts
          posts={posts}
          commentDrafts={{}}
          onDraftChange={() => {}}
          onAddComment={() => {}}
          onReplyToComment={onReplyToComment}
          onPostReaction={() => {}}
          onCommentReaction={() => {}}
          onEditPost={onEditPost}
          onDeletePost={() => {}}
          isFeedOwner={owner}
          isLoggedIn
          currentUserId='user-1'
        />
      </I18nProvider>
    </QueryClientProvider>
  )
}

function card(id = 'post-1'): HTMLElement {
  // The observer wrapper and the Card both carry data-post-id; the Card - the
  // element with the navigate handler - is the inner one.
  const element = document.querySelector<HTMLElement>(
    `[data-post-id="${id}"] [data-post-id="${id}"]`
  )
  expect(element).not.toBeNull()
  return element!
}

it('shares a view-only post without exposing comment or owner actions', async () => {
  const user = userEvent.setup()
  const item = { ...post(), isOwner: false }
  renderPosts([item], undefined, false)
  const actions = within(card())
  await user.click(actions.getByRole('button', { name: 'Share' }))
  expect(await navigator.clipboard.readText()).toBe(
    `${window.location.origin}/feeds/abcdef123/post-1`
  )
  expect(actions.queryByRole('button', { name: 'Comment' })).toBeNull()
  expect(actions.queryByRole('button', { name: 'More options' })).toBeNull()
})

/** Enter edit mode the way the user does: More options → Edit. */
async function openEdit(id = 'post-1') {
  const user = userEvent.setup()
  // Scoped to the card, so a second post on screen keeps this unambiguous.
  await user.click(
    within(card(id)).getByRole('button', { name: 'More options' })
  )
  await user.click(await screen.findByText('Edit post'))
  // The edit form is open once the body sits in its textarea.
  const body = id === 'post-1' ? 'Hello world' : 'Second post'
  expect(screen.getByDisplayValue(body)).toBeInTheDocument()
}

/** Opens post-1's editor and types into it, so a draft is genuinely at risk. */
async function openDirtyEdit() {
  await openEdit('post-1')
  fireEvent.change(screen.getByDisplayValue('Hello world'), {
    target: { value: 'Edited but not saved' },
  })
  expect(screen.getByDisplayValue('Edited but not saved')).toBeInTheDocument()
}

describe('FeedPosts card navigation', () => {
  beforeEach(() => {
    vi.clearAllMocks()
  })

  // A moderation the server refuses answers false, for the dialog that asked
  // to stay open with the reason typed into it.
  it.each([
    ['refused', 'false'],
    ['taken', 'true'],
  ])('a report %s answers %s', async (outcome, answer) => {
    delete document.body.dataset.moderated
    vi.mocked(feedsApi.moderateComment).mockImplementation(() =>
      outcome === 'refused'
        ? Promise.reject(new Error('The report could not be delivered'))
        : Promise.resolve({} as never)
    )
    renderPosts([
      {
        ...post(),
        comments: [
          {
            id: 'c1',
            subscriberId: 'https://remote.example/u/bob',
            author: 'Bob',
            created: 1,
            body: 'Nice',
            format: 'html',
            reactions: createReactionCounts(),
            userReaction: null,
            replies: [],
          },
        ],
      },
    ])
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Report' }))
    })
    await waitFor(() => expect(document.body.dataset.moderated).toBe(answer))
    expect(feedsApi.moderateComment).toHaveBeenCalledWith(
      'feed-1',
      'post-1',
      'c1',
      'report',
      'Spam'
    )
  })

  it('navigates to the post when the card is clicked', () => {
    renderPosts()

    fireEvent.click(card())

    expect(mockNavigate).toHaveBeenCalledTimes(1)
    expect(mockNavigate).toHaveBeenCalledWith({
      to: '/$feedId/$postId',
      params: { feedId: 'abcdef123', postId: 'post-1' },
    })
  })

  it('stands down while the post is being edited, keeping the draft', async () => {
    renderPosts()
    await openEdit()

    // A click on any non-interactive part of the card - the drag-release of
    // an attachment reorder lands exactly here - must not navigate.
    fireEvent.click(card())

    expect(mockNavigate).not.toHaveBeenCalled()
    expect(screen.getByDisplayValue('Hello world')).toBeInTheDocument()
  })

  // Escape used to drop the edit outright, taking the typed body with it.
  it('asks before Escape drops an edit that has changes', async () => {
    const user = userEvent.setup()
    renderPosts()
    await openEdit()

    const textarea = screen.getByDisplayValue('Hello world')
    await user.clear(textarea)
    await user.type(textarea, 'Changed')

    fireEvent.keyDown(textarea, { key: 'Escape' })

    expect(screen.getByText('Discard draft?')).toBeInTheDocument()
    expect(screen.getByDisplayValue('Changed')).toBeInTheDocument()
  })

  // The other half of the rule: nothing to lose means nothing to confirm.
  it('lets Escape close an edit that has no changes', async () => {
    renderPosts()
    await openEdit()

    fireEvent.keyDown(screen.getByDisplayValue('Hello world'), {
      key: 'Escape',
    })

    expect(screen.queryByText('Discard draft?')).not.toBeInTheDocument()
    expect(screen.queryByDisplayValue('Hello world')).not.toBeInTheDocument()
  })

  // Opening another post's editor replaced the state outright, taking the open
  // draft with it. Both of these are entry points rather than exits, which is
  // why guarding the close paths alone missed them.
  it('asks before editing another post drops an open draft', async () => {
    const user = userEvent.setup()
    renderPosts([post(), post('post-2', 'Second post')])
    await openDirtyEdit()

    await user.click(
      within(card('post-2')).getByRole('button', { name: 'More options' })
    )
    // A prevented click leaves the menu open behind the question in a
    // browser (the test DOM closes it anyway), so the click is checked.
    const item = await screen.findByRole('menuitem', { name: 'Edit post' })
    expect(fireEvent.click(item)).toBe(true)

    expect(screen.getByText('Discard draft?')).toBeInTheDocument()
    await waitFor(() => expect(screen.queryByRole('menu')).toBeNull())
    // Still the first post's editor, still holding what was typed.
    expect(screen.getByDisplayValue('Edited but not saved')).toBeInTheDocument()
    expect(screen.queryByDisplayValue('Second post')).not.toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: 'Discard' }))

    // The armed switch is honoured once the draft is actually gone.
    expect(await screen.findByDisplayValue('Second post')).toBeInTheDocument()
    expect(screen.queryByDisplayValue('Edited but not saved')).toBeNull()
  })

  it('asks before navigating away drops an open draft', async () => {
    const user = userEvent.setup()
    renderPosts([post(), post('post-2', 'Second post')])
    await openDirtyEdit()

    fireEvent.click(card('post-2'))

    expect(mockNavigate).not.toHaveBeenCalled()
    expect(screen.getByText('Discard draft?')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: 'Discard' }))

    expect(mockNavigate).toHaveBeenCalledWith({
      to: '/$feedId/$postId',
      params: { feedId: 'abcdef123', postId: 'post-2' },
    })
  })

  it('navigates again once the edit is cancelled', async () => {
    renderPosts()
    await openEdit()

    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
    expect(screen.queryByDisplayValue('Hello world')).not.toBeInTheDocument()

    fireEvent.click(card())
    expect(mockNavigate).toHaveBeenCalledTimes(1)
  })

  const copies = [
    {
      address: '@alice@mastodon.social',
      network: 'mastodon',
      remote: '101',
      url: 'https://mastodon.social/@alice/101',
    },
    {
      address: 'alice.bsky.social',
      network: 'bluesky',
      remote: 'at://x',
      url: '',
    },
  ]

  it("opens a post's copies on other networks from its menu, not a row on the card", async () => {
    const user = userEvent.setup()
    renderPosts([{ ...post(), copies }])
    expect(within(card()).queryByText(/Also on/)).toBeNull()
    await user.click(
      within(card()).getByRole('button', { name: 'More options' })
    )
    const link = await screen.findByRole('menuitem', {
      name: 'Open on Mastodon',
    })
    expect(link).toHaveAttribute('href', 'https://mastodon.social/@alice/101')
    expect(link).toHaveAttribute('target', '_blank')
    // A copy with no page has nothing to open.
    expect(
      screen.queryByRole('menuitem', { name: 'Open on Bluesky' })
    ).toBeNull()
    expect(screen.getByRole('menuitem', { name: 'Edit post' })).toBeTruthy()
  })

  it('gives a reader who cannot manage the post a menu of its copies alone', async () => {
    const user = userEvent.setup()
    renderPosts([{ ...post(), isOwner: false, copies }], () => {}, false)
    await user.click(
      within(card()).getByRole('button', { name: 'More options' })
    )
    expect(
      await screen.findByRole('menuitem', { name: 'Open on Mastodon' })
    ).toBeTruthy()
    expect(screen.queryByRole('menuitem', { name: 'Edit post' })).toBeNull()
    expect(screen.queryByRole('menuitem', { name: 'Delete post' })).toBeNull()
  })

  // A hosted account's copy is the post on the user's own server, whose link
  // leads straight back to it.
  const hosted = {
    address: '@alice@example.com',
    network: 'fediverse',
    remote: 'https://example.com/~alice/1',
    url: 'https://example.com/~alice/1',
  }

  it("offers no link to a hosted account's copy, which is the post itself", async () => {
    const user = userEvent.setup()
    renderPosts([{ ...post(), copies: [hosted, ...copies] }])
    await user.click(
      within(card()).getByRole('button', { name: 'More options' })
    )
    expect(
      await screen.findByRole('menuitem', { name: 'Open on Mastodon' })
    ).toBeTruthy()
    expect(
      screen.queryByRole('menuitem', { name: /ActivityPub|Fediverse/ })
    ).toBeNull()
  })

  it("gives a reader no menu for a post whose only copy is a hosted account's", () => {
    renderPosts(
      [{ ...post(), isOwner: false, copies: [hosted] }],
      () => {},
      false
    )
    expect(
      within(card()).queryByRole('button', { name: 'More options' })
    ).toBeNull()
  })

  it("counts a post's boosts beside its reactions", () => {
    renderPosts([{ ...post(), boosts: 3 }])
    const count = within(card()).getByText('Boosted 3 times')
    // In the row of reactions and actions, not under the post's text.
    expect(count.closest('.mt-4')).not.toBeNull()
    expect(within(card()).getByText('3')).toBeTruthy()
  })

  it('folds a post behind its content warning, a strip that opens and closes it in place', () => {
    renderPosts([{ ...post('post-1', 'Spoilers ahead'), warning: 'Film plot' }])
    const strip = screen.getByRole('button', { name: /Film plot/ })
    expect(screen.queryByText('Spoilers ahead')).toBeNull()
    expect(strip).toHaveAttribute('aria-expanded', 'false')
    expect(within(strip).getByText('Show post')).toBeTruthy()

    fireEvent.click(strip)
    expect(screen.getByText('Spoilers ahead')).toBeTruthy()
    expect(strip).toHaveAttribute('aria-expanded', 'true')
    expect(within(strip).getByText('Hide post')).toBeTruthy()
    // Opening the warning does not open the post.
    expect(mockNavigate).not.toHaveBeenCalled()

    fireEvent.click(strip)
    expect(screen.queryByText('Spoilers ahead')).toBeNull()
    expect(within(strip).getByText('Show post')).toBeTruthy()
  })

  it('shows the warning, badges and poll of a post with no text', () => {
    renderPosts([
      {
        ...post('post-1', ''),
        warning: 'Spiders',
        pinned: 5,
        data: {
          poll: {
            options: [
              { name: 'Yes', votes: 0 },
              { name: 'No', votes: 0 },
            ],
            multiple: false,
            expires: 0,
            voters: 0,
          },
        },
      },
    ])
    // THE POINT: a photo posted behind a warning with no caption can be
    // opened: the strip is there, and so are the badges.
    const strip = screen.getByRole('button', { name: /Spiders/ })
    expect(screen.getByText('Pinned')).toBeTruthy()
    expect(screen.queryByText('Yes')).toBeNull()

    fireEvent.click(strip)
    expect(screen.getByText('Yes')).toBeTruthy()
  })

  it('says how many more comments there are, one in the singular', () => {
    const comment = (id: string) => ({
      id,
      subscriberId: 'user-2',
      author: 'Two',
      created: 1,
      body: id,
      reactions: createReactionCounts(),
      userReaction: null,
      replies: [],
    })
    renderPosts([
      {
        ...post(),
        comments: ['c1', 'c2', 'c3', 'c4'].map(comment),
      },
    ])
    expect(screen.getByText('View 1 more comment')).toBeTruthy()
  })
})

// Saved posts are the app's own list, which a domain routed to one feed does
// not answer: the bookmark is offered only where it can work.
describe('FeedPosts bookmark', () => {
  it('offers a signed-in reader the bookmark', () => {
    renderPosts()
    expect(screen.getByTestId('bookmark')).toBeTruthy()
  })

  it('offers no bookmark on a domain routed to one feed', () => {
    const meta = document.createElement('meta')
    meta.name = 'mochi:domain'
    meta.content = 'feed.example'
    document.head.appendChild(meta)
    try {
      renderPosts()
      expect(card()).toBeTruthy()
      expect(screen.queryByTestId('bookmark')).toBeNull()
    } finally {
      meta.remove()
    }
  })
})

describe('FeedPosts voting in a poll', () => {
  beforeEach(() => {
    vi.clearAllMocks()
  })

  it("shows the vote's answer on the post wherever it is cached", async () => {
    const poll = {
      options: [
        { name: 'Tea', votes: 3 },
        { name: 'Coffee', votes: 1 },
      ],
      multiple: false,
      expires: 0,
      voters: 4,
    }
    const counted = {
      ...poll,
      options: [
        { name: 'Tea', votes: 3 },
        { name: 'Coffee', votes: 2 },
      ],
      voters: 5,
    }
    vi.mocked(feedsApi.votePoll).mockResolvedValue({
      post: 'post-1',
      poll: counted,
      voted: [1],
    } as never)
    renderPosts([{ ...post(), data: { poll } }])

    await act(async () => {
      fireEvent.click(screen.getByLabelText('Coffee'))
    })
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Vote' }))
    })

    // THE POINT: the answer goes on the post in every list and on its own
    // page - All feeds and the post page included - rather than reloading
    // the one feed's list.
    await waitFor(() =>
      expect(changePost).toHaveBeenCalledWith(expect.anything(), 'post-1', {
        voted: [1],
        data: { poll: counted },
      })
    )
  })
})

describe('FeedPosts replying to a comment from another network', () => {
  beforeEach(() => {
    vi.clearAllMocks()
  })

  // A post published to a hosted fediverse account, with a comment that came
  // back from there.
  function published(): FeedPost {
    return {
      ...post(),
      copies: [
        {
          address: '@me@example.com',
          network: 'fediverse',
          remote: 'https://example.com/~me/1',
          url: '',
        },
      ],
      comments: [
        {
          id: 'comment-1',
          subscriberId: 'https://remote.example/u/bob',
          author: 'Bob',
          created: 1,
          body: 'Nice',
          format: 'html',
          reactions: createReactionCounts(),
          userReaction: null,
          replies: [],
        },
      ],
    }
  }

  // The server sends a comment wherever the post or the comment answered is,
  // so there is nothing to choose before replying.
  it('offers no account to reply from, and sends the reply as written', async () => {
    const user = userEvent.setup()
    const onReplyToComment = vi.fn()
    renderPosts([published()], onReplyToComment)
    await user.click(screen.getByRole('button', { name: 'Comment' }))
    expect(screen.queryByRole('combobox')).toBeNull()
    await user.click(screen.getByRole('button', { name: 'Type reply' }))
    await user.click(screen.getByRole('button', { name: 'Send reply' }))
    expect(onReplyToComment).toHaveBeenCalledWith(
      'feed-1',
      'post-1',
      'comment-1',
      'An answer',
      undefined,
      undefined
    )
  })
})

// A post's comment draft is held by the page, beyond its box, and the people
// picked in it are held with it: a box that goes and comes back sends their
// ids with the draft.
describe('FeedPosts comment draft picks', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(feedsApi.searchMembers).mockResolvedValue([
      { id: 'ann', name: 'Ann' },
    ])
  })

  it("sends a draft's picks after its box was gone and came back", async () => {
    const user = userEvent.setup()
    const onAddComment = vi.fn()
    function Page({ shown }: { shown: boolean }) {
      const [drafts, setDrafts] = useState<Record<string, string>>({})
      const [picks, setPicks] = useState<Record<string, MentionUser[]>>({})
      return (
        <FeedPosts
          posts={shown ? [post()] : []}
          commentDrafts={drafts}
          onDraftChange={(id, value) =>
            setDrafts((prev) => ({ ...prev, [id]: value }))
          }
          commentPicks={picks}
          onPicksChange={(id, picked) =>
            setPicks((prev) => ({ ...prev, [id]: picked }))
          }
          onAddComment={onAddComment}
          onReplyToComment={() => {}}
          onPostReaction={() => {}}
          onCommentReaction={() => {}}
          isFeedOwner
          isLoggedIn
          currentUserId='user-1'
        />
      )
    }
    const client = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    })
    const view = (shown: boolean) => (
      <QueryClientProvider client={client}>
        <I18nProvider i18n={i18n}>
          <Page shown={shown} />
        </I18nProvider>
      </QueryClientProvider>
    )
    const { rerender } = render(view(true))
    await user.click(screen.getByRole('button', { name: 'Comment' }))
    const box = screen.getByPlaceholderText('Leave a comment')
    fireEvent.change(box, { target: { value: 'hi @An' } })
    await screen.findByText('Ann')
    fireEvent.keyDown(box, { key: 'Enter' })

    rerender(view(false))
    rerender(view(true))

    expect(
      (screen.getByPlaceholderText('Leave a comment') as HTMLTextAreaElement)
        .value
    ).toBe('hi @[Ann] ')
    fireEvent.click(screen.getByRole('button', { name: 'Submit comment' }))
    await waitFor(() =>
      expect(onAddComment).toHaveBeenCalledWith(
        'feed-1',
        'post-1',
        'hi @[Ann]',
        undefined,
        undefined,
        ['ann']
      )
    )
  })
})

// A post from another network is boosted from the user's hosted account on
// its own network: one from Bluesky had been offered the fediverse account,
// which the server refuses for it.
describe('FeedPosts boosting a post from another network', () => {
  beforeEach(() => {
    vi.clearAllMocks()
  })

  function from(remote: string, copies: FeedPost['copies'] = []): FeedPost {
    const bluesky = remote.startsWith('at://')
    return {
      ...post(),
      remote,
      authorId: bluesky ? 'did:plc:alice' : 'https://there.example/u/alice',
      copies,
    }
  }

  async function boost(label: string) {
    const user = userEvent.setup()
    await user.click(
      within(card()).getByRole('button', { name: 'More options' })
    )
    await user.click(await screen.findByText(label))
    // The menu closes once the item is chosen.
    await waitFor(() => expect(screen.queryByRole('menu')).toBeNull())
  }

  it('boosts a post from Bluesky from the hosted Bluesky account', async () => {
    renderPosts([from('at://did:plc:alice/app.bsky.feed.post/1')])
    await boost('Boost from me.example.com')
    expect(feedsApi.boostPost).toHaveBeenCalledWith(
      'feed-1',
      'post-1',
      'account-2',
      true
    )
    expect(screen.queryByText('Boost from @me@example.com')).toBeNull()
    // The copies the boost left change the post wherever it is shown, its
    // own page included, so its menu then offers to take the boost back.
    expect(changePost).toHaveBeenCalledWith(expect.anything(), 'post-1', {
      copies: [expect.objectContaining({ network: 'bluesky' })],
    })
  })

  it('boosts a post from the fediverse from the hosted fediverse account', async () => {
    renderPosts([from('https://there.example/notes/1')])
    await boost('Boost from @me@example.com')
    expect(feedsApi.boostPost).toHaveBeenCalledWith(
      'feed-1',
      'post-1',
      'account-1',
      true
    )
  })

  it("takes a boost back by its copy on the post's own network", async () => {
    renderPosts([
      from('at://did:plc:alice/app.bsky.feed.post/1', [
        {
          address: 'me.example.com',
          network: 'bluesky',
          remote: 'at://did:plc:me/app.bsky.feed.repost/1',
          url: '',
        },
      ]),
    ])
    await boost('Take the boost back')
    expect(feedsApi.boostPost).toHaveBeenCalledWith(
      'feed-1',
      'post-1',
      'account-2',
      false
    )
  })
})

// Delete asks first: the menu closes as the question opens, rather than
// staying open behind it.
describe('FeedPosts deleting a post', () => {
  it('closes the menu when the confirmation opens', async () => {
    const user = userEvent.setup()
    renderPosts()
    await user.click(
      within(card()).getByRole('button', { name: 'More options' })
    )
    // A prevented click skips the select that closes a Radix menu. The test
    // DOM closes it anyway when the dialog takes focus, a browser does not,
    // so the click itself is what is checked.
    const item = await screen.findByRole('menuitem', { name: 'Delete post' })
    expect(fireEvent.click(item)).toBe(true)
    expect(
      await screen.findByText(/Are you sure you want to delete this post/)
    ).toBeInTheDocument()
    await waitFor(() => expect(screen.queryByRole('menu')).toBeNull())
  })
})

// Pinning is done where the menu was opened: the menu closes on it, as on
// every item that does its work in place.
describe('FeedPosts pinning a post', () => {
  it('pins the post and closes the menu', async () => {
    const user = userEvent.setup()
    renderPosts()
    await user.click(
      within(card()).getByRole('button', { name: 'More options' })
    )
    await user.click(await screen.findByText('Pin post'))
    expect(feedsApi.pinPost).toHaveBeenCalledWith('feed-1', 'post-1', true)
    expect(changePost).toHaveBeenCalledWith(expect.anything(), 'post-1', {
      pinned: 1,
    })
    await waitFor(() => expect(screen.queryByRole('menu')).toBeNull())
  })
})

// A commenter's avatar route names one of their comments, so a page that
// built each comment's own address fetched the same picture once per comment.
describe('FeedPosts commenter avatars', () => {
  function commented(id: string, feedId: string, by: string[]): FeedPost {
    return {
      ...post(id),
      feedId,
      comments: by.map((subscriberId, n) => ({
        id: `${id}-comment-${n}`,
        subscriberId,
        author: subscriberId,
        created: 1,
        body: 'Nice',
        reactions: createReactionCounts(),
        userReaction: null,
        replies: [],
      })),
    }
  }

  it('builds every comment by one person from their first comment on the page', () => {
    renderPosts([
      commented('post-1', 'feed-1', ['ann', 'bob']),
      commented('post-2', 'feed-2', ['bob', 'ann']),
    ])
    expect(
      screen.getAllByTestId('avatar-source').map((span) => span.textContent)
    ).toEqual([
      '/feed-1/-/post-1/post-1-comment-0/asset',
      '/feed-1/-/post-1/post-1-comment-1/asset',
      '/feed-1/-/post-1/post-1-comment-1/asset',
      '/feed-1/-/post-1/post-1-comment-0/asset',
    ])
  })
})

// A timeline of articles from other servers fetches each one's image as it
// nears the screen, not every image on the page at load; and a post's map is
// built, and its tiles asked for, only once its box nears the screen. The
// test setup's observer never reports an intersection, so a lazy map stays an
// empty box here.
describe('FeedPosts remote images and maps', () => {
  const place = {
    name: 'Tallinn',
    lat: 59.437,
    lon: 24.7536,
    category: 'place',
  }

  beforeEach(() => {
    vi.clearAllMocks()
  })

  it("loads an article's stored image lazily", () => {
    renderPosts([
      {
        ...post(),
        data: {
          rss: {
            title: 'An article',
            link: 'https://lemmy.example/post/1',
            html: '',
            image: 'https://lemmy.example/pictrs/image/one.jpeg',
          },
        },
      },
    ])
    const image = document.querySelector<HTMLImageElement>(
      'img[src="https://lemmy.example/pictrs/image/one.jpeg"]'
    )
    expect(image).not.toBeNull()
    expect(image!.getAttribute('loading')).toBe('lazy')
    expect(image!.getAttribute('decoding')).toBe('async')
  })

  it('loads the image looked up for an article that stored none lazily', async () => {
    vi.mocked(feedsApi.getPostImage).mockResolvedValue(
      'https://lemmy.example/pictrs/image/two.jpeg'
    )
    renderPosts([
      {
        ...post(),
        data: {
          rss: {
            title: 'An article',
            link: 'https://lemmy.example/post/2',
            html: '',
          },
        },
      },
    ])
    await waitFor(() =>
      expect(
        document.querySelector(
          'img[src="https://lemmy.example/pictrs/image/two.jpeg"]'
        )
      ).not.toBeNull()
    )
    const image = document.querySelector<HTMLImageElement>(
      'img[src="https://lemmy.example/pictrs/image/two.jpeg"]'
    )!
    expect(image.getAttribute('loading')).toBe('lazy')
    expect(image.getAttribute('decoding')).toBe('async')
  })

  it('builds no check-in or travel map below the fold', () => {
    renderPosts([
      { ...post('post-1'), data: { checkin: place } },
      {
        ...post('post-2', 'Second post'),
        data: { travelling: { origin: place, destination: place } },
      },
    ])
    const boxes = document.querySelectorAll<HTMLElement>(
      '[data-post-id] .isolate'
    )
    // Two boxes standing at the map's size, neither one a map yet. The row
    // sizes a tile to its content and a map has none, so the height is what
    // gives the box a size at all: without it the thumbnail was drawn 0x0.
    expect(boxes).toHaveLength(2)
    for (const box of boxes) {
      expect(box.style.aspectRatio).toBe('16/9')
      expect(box.classList.contains('h-[140px]')).toBe(true)
      expect(box.classList.contains('leaflet-container')).toBe(false)
    }
  })

  it('names the place alone on a post whose author turned its map off', () => {
    renderPosts([
      { ...post('post-1'), data: { checkin: { ...place, map: false } } },
      {
        ...post('post-2', 'Second post'),
        data: {
          travelling: { origin: place, destination: place, map: false },
        },
      },
    ])
    expect(card('post-1')).toHaveTextContent('Tallinn')
    expect(card('post-2')).toHaveTextContent('Tallinn – Tallinn')
    expect(document.querySelectorAll('[data-post-id] .isolate')).toHaveLength(0)
  })

  it("keeps a post's map as its author left it when it is edited, whatever it holds", async () => {
    const edited = vi.fn().mockResolvedValue(true)
    renderPosts(
      [
        {
          ...post(),
          data: { checkin: place },
          attachments: [
            { id: 'a1', name: 'photo.jpg', size: 1, type: 'image/jpeg' },
          ],
        } as FeedPost,
      ],
      undefined,
      true,
      edited
    )
    await openEdit()
    const tile = screen.getByRole('group', { name: 'Map' })
    expect(screen.getByRole('button', { name: 'Save' })).toBeDisabled()
    fireEvent.click(within(tile).getByRole('button', { name: 'Remove' }))
    expect(screen.queryByRole('group', { name: 'Map' })).toBeNull()
    expect(screen.getByRole('button', { name: 'Map' })).toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await waitFor(() => expect(edited).toHaveBeenCalledTimes(1))
    expect(edited.mock.calls[0][4]).toEqual({
      checkin: { ...place, map: false },
    })
  })

  it('builds no map in the edit form until it nears the screen', async () => {
    renderPosts([
      {
        ...post(),
        data: {
          checkin: place,
          travelling: { origin: place, destination: place },
        },
      },
    ])
    await openEdit()
    const boxes = document.querySelectorAll<HTMLElement>('.isolate')
    expect(boxes.length).toBeGreaterThanOrEqual(2)
    for (const box of boxes) {
      expect(box.classList.contains('leaflet-container')).toBe(false)
    }
  })
})
