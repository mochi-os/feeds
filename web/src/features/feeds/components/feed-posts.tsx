// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { Link, useNavigate, useRouter } from '@tanstack/react-router'
import type {
  Attachment as AttachmentData,
  FeedComment,
  FeedPermissions,
  FeedPost,
  PostCopy,
  PostFeatures,
  PublishAccount,
  ReactionId,
} from '@/types'
import { t } from '@lingui/core/macro'
import { Plural, Trans } from '@lingui/react/macro'
import {
  Button,
  Card,
  ConfirmDialog,
  MapView,
  PlacePicker,
  TravellingPicker,
  Tooltip,
  TooltipContent,
  TooltipTrigger,
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
  authenticatedUrl,
  useImageObjectUrls,
  normalizeEntityUrl,
  cn,
  type PlaceData,
  type PostData,
  AttachmentComposer,
  AttachmentAddTile,
  type ComposerItem,
  getErrorMessage,
  useFormat,
  toast,
  useListAutoAnimate,
  moveItem,
  findCommentTextInTree,
  countCommentTree,
  absoluteRouteUrl,
  CommentShareButton,
  CommentThreadBack,
  CommentThreadProvider,
  findCommentInTree,
  type MentionUser,
  newPendingFiles,
  isMedia,
  isVideo,
  pendingFileKey,
  ActionPill,
  ActionPillSticky,
  ActionPillActions,
  CommentBox,
  Textarea,
  dropActiveClass,
  useComposerDrop,
  useDiscardGuard,
  UploadProgress,
  PostTagsTooltip,
  type Upload,
  providerName,
  QuoteCard,
} from '@mochi/web'
import {
  Bell,
  BellRing,
  Check,
  MapPin,
  MessageSquare,
  MoreHorizontal,
  Pencil,
  Pin,
  PinOff,
  Plane,
  Repeat2,
  ExternalLink,
  Trash2,
  TriangleAlert,
  X,
} from 'lucide-react'
import { feedsApi } from '@/api/feeds'
import { changePost } from '@/lib/patch'
import { savedOffered } from '@/lib/saved'
import { usePinPost } from '@/hooks/use-pin-post'
import { attachmentAddress } from '../attachment-url'
import { authorAssets } from '../author-assets'
import {
  buildFeedPostEditDraft,
  feedPostEditOriginalFromPost,
  isFeedPostEditUnchanged,
  type FeedPostEditOriginal,
} from '../edit-compare'
import {
  sanitizeHtml,
  linkifyText,
  extractImgAttrs,
  stripHtml,
  safeHref,
} from '../utils'
import { AttachmentComments } from './attachment-comments'
import { CommentThread } from './comment-thread'
import { PostAttachments } from './post-attachments'
import { PostFeaturesFields } from './post-features'
import { PostHeadline } from './post-headline'
import { PostMedia } from './post-media'
import { PostPoll } from './post-poll'
import { ReactionBar } from './reaction-bar'
import { ReplyButton } from './reply-button'
import { SavedButton } from './saved-button'

// Unified attachment type for editing - can be existing or new
type EditingAttachment =
  | { kind: 'existing'; attachment: AttachmentData }
  | { kind: 'new'; file: File; previewUrl?: string }

// A draft with no picks, one array so the box's held picks keep their identity.
const NO_PICKS: MentionUser[] = []

type FeedPostsProps = {
  posts: FeedPost[]
  commentDrafts: Record<string, string>
  onDraftChange: (postId: string, value: string) => void
  /**
   * The people picked in each post's comment draft, held with the draft so a
   * draft left and come back to keeps them, and its mentions name them when
   * it is sent. Absent: each box holds its own while it is open.
   */
  commentPicks?: Record<string, MentionUser[]>
  onPicksChange?: (postId: string, picked: MentionUser[]) => void
  onAddComment: (
    feedId: string,
    postId: string,
    body?: string,
    files?: File[],
    attachment?: string,
    mentions?: string[]
  ) => void | Promise<void>
  onReplyToComment: (
    feedId: string,
    postId: string,
    parentCommentId: string,
    body: string,
    files?: File[],
    mentions?: string[]
  ) => void | Promise<void>
  onPostReaction: (
    feedId: string,
    postId: string,
    reaction: ReactionId | ''
  ) => void
  onCommentReaction: (
    feedId: string,
    postId: string,
    commentId: string,
    reaction: ReactionId | ''
  ) => void
  onEditPost?: (
    feedId: string,
    postId: string,
    body: string,
    original: FeedPostEditOriginal,
    data?: PostData,
    order?: string[],
    files?: File[],
    captions?: Record<string, string>,
    features?: PostFeatures
  ) => boolean | Promise<boolean>
  /** Byte progress of an in-flight post-edit upload */
  editProgress?: Upload | null
  /** Byte progress of an in-flight comment or reply upload */
  commentProgress?: Upload | null
  onDeletePost?: (feedId: string, postId: string) => void
  /** Follow or unfollow a post; shown where the post says whether it is followed. */
  onFollowChange?: (feedId: string, postId: string, following: boolean) => void
  onEditComment?: (
    feedId: string,
    postId: string,
    commentId: string,
    body: string,
    originalBody: string,
    mentions?: string[]
  ) => void
  onDeleteComment?: (feedId: string, postId: string, commentId: string) => void
  /** Sends again the reader's own comment their server kept unsent. */
  onRetryComment?: (
    feedId: string,
    postId: string,
    comment: FeedComment
  ) => void | Promise<void>
  onTagAdded?: (feedId: string, postId: string, label: string) => Promise<void>
  onTagFilter?: (label: string) => void
  onInterestUp?: (qidOrLabel: string, isLabel?: boolean) => void
  onInterestDown?: (qidOrLabel: string, isLabel?: boolean) => void
  onInterestRemove?: (qid: string) => void
  showFeedName?: boolean
  currentUserId?: string
  isFeedOwner?: boolean
  isLoggedIn?: boolean
  permissions?: FeedPermissions
  onPostClick?: (postId: string, feedId?: string) => void
  observePost?: (el: HTMLElement | null) => void
  /** When true, disables click-to-navigate and hover styling (single post page) */
  singlePost?: boolean
  /** A comment the single post is opened on, shown alone with its replies. */
  focusedComment?: string
  /** Read-only render (e.g. Saved page): shows tags/reaction counts + bookmark
   * but hides interactive reactions/comment/edit/delete controls. */
  readOnly?: boolean
  isFetchingNextPage?: boolean
}

// Ask the server for the image of an RSS post whose data names none
function LazyRssImage({
  feedId,
  postId,
  link,
  rssHtml,
  rssTitle,
}: {
  feedId: string
  postId: string
  link: string
  rssHtml?: string
  rssTitle?: string
}) {
  // The server looks up the article's og:image when it stores the post, and
  // the route only reads back what it kept, so the answer for a post does not
  // change: cache it by post id and never ask again.
  const { data: image } = useQuery({
    queryKey: ['post-image', feedId, postId],
    queryFn: () => feedsApi.getPostImage(feedId, postId),
    staleTime: Infinity,
    gcTime: Infinity,
    retry: false,
  })

  if (!image) return null

  const imgAttrs = extractImgAttrs(rssHtml)
  return (
    <a href={safeHref(link)} target='_blank' rel='noopener noreferrer'>
      <img
        src={image}
        alt={imgAttrs.alt || rssTitle || ''}
        title={imgAttrs.title || undefined}
        className='max-h-[250px] max-w-[600px] rounded-lg object-cover'
        loading='lazy'
        decoding='async'
      />
    </a>
  )
}

function getRssTitle(post: FeedPost): string {
  return stripHtml(post.data?.rss?.title ?? '').trim()
}

const INITIAL_COMMENT_COUNT = 3

// A post's action row reveals in separate pieces on hover, with the bookmark
// between the actions and the ⋯ menu. A menu renders outside the card, so
// opening one ends the card's hover and focus; this keeps every piece open
// while any menu in the row is, rather than collapsing the pieces before the
// ⋯ and sliding it out from under its own menu.
const HOLD_OPEN =
  'md:group-has-[[data-state=open]]/actions:pointer-events-auto md:group-has-[[data-state=open]]/actions:max-w-[300px] md:group-has-[[data-state=open]]/actions:opacity-100'

export type PostCommentsListProps = {
  post: FeedPost
  isExpanded: boolean
  onExpand: () => void
  replyingTo: { postId: string; commentId: string } | null
  replyDraft: string
  onStartReply: (commentId: string) => void
  onCancelReply: () => void
  onReplyDraftChange: (value: string) => void
  onReplyFilesChange?: (count: number) => void
  onSubmitReply: (
    commentId: string,
    files: File[] | undefined,
    mentions: string[]
  ) => void | Promise<void>
  /** Byte progress of an in-flight reply upload */
  progress?: Upload | null
  onReact: (commentId: string, reaction: ReactionId | '') => void
  onEdit?: (commentId: string, body: string, mentions?: string[]) => void
  onDelete?: (commentId: string) => void
  onRetry?: (comment: FeedComment) => void | Promise<void>
  onModerate?: (
    commentId: string,
    action: 'block' | 'mute' | 'report',
    reason?: string
  ) => void | Promise<void | boolean>
  onSearchPeople: (query: string) => Promise<MentionUser[]>
  currentUserId?: string
  canReact: boolean
  canComment: boolean
  canManageComments: boolean
  onOpenAttachment?: (attachmentId: string) => void
  /**
   * Show only the top-level comments this returns true for; replies and actions
   * are unchanged.
   */
  filter?: (comment: FeedComment) => boolean
  /** Rendered in place of the list when the filter leaves nothing. */
  emptyState?: React.ReactNode
  /** A comment the post is opened on, shown alone with its replies. */
  focusedComment?: string
  /**
   * Cut replies past the depth limit with "Continue this thread". Off in the
   * image viewer's panel: the viewer keeps its open state to itself and does
   * not follow a navigation, so the thread would change behind it.
   */
  continueThread?: boolean
  /** One asset address per commenter across the list (`authorAssets`). */
  avatars?: ReadonlyMap<string, string>
}

export function PostCommentsList({
  post,
  isExpanded,
  onExpand,
  replyingTo,
  replyDraft,
  onStartReply,
  onCancelReply,
  onReplyDraftChange,
  onReplyFilesChange,
  onSubmitReply,
  progress,
  onReact,
  onEdit,
  onDelete,
  onRetry,
  onModerate,
  onSearchPeople,
  currentUserId,
  canReact,
  canComment,
  canManageComments,
  onOpenAttachment,
  filter,
  emptyState,
  focusedComment,
  continueThread = true,
  avatars,
}: PostCommentsListProps) {
  const navigate = useNavigate()
  const router = useRouter()
  const postParams = {
    feedId: post.feedFingerprint ?? post.feedId,
    postId: post.id,
  }
  // Opening one comment is a navigation to the post's page, so Back returns
  // to the whole thread, or to the feed the thread was continued from.
  const openComment = (commentId?: string) =>
    void navigate({
      to: '/$feedId/$postId',
      params: postParams,
      search: { comment: commentId },
    })
  const shareUrl = (commentId: string) =>
    absoluteRouteUrl(router, {
      to: '/$feedId/$postId',
      params: postParams,
      search: { comment: commentId },
    })
  const focused = focusedComment
    ? findCommentInTree(
        post.comments,
        focusedComment,
        (comment) => comment.id,
        (comment) => comment.replies
      )
    : undefined
  const [suppressBatchReveal, setSuppressBatchReveal] = useState(false)
  const source = filter ? post.comments.filter(filter) : post.comments
  const visibleComments = isExpanded
    ? source
    : source.slice(0, INITIAL_COMMENT_COUNT)
  const [commentsListRef] = useListAutoAnimate<HTMLDivElement>({
    disabled: suppressBatchReveal,
    count: focused ? 1 : visibleComments.length,
  })
  const remaining = source.length - INITIAL_COMMENT_COUNT

  useLayoutEffect(() => {
    if (!suppressBatchReveal) return
    const id = requestAnimationFrame(() => setSuppressBatchReveal(false))
    return () => cancelAnimationFrame(id)
  }, [suppressBatchReveal])

  // After every hook: the panel flips between empty and not as comments land.
  if (filter && source.length === 0 && emptyState) {
    return <>{emptyState}</>
  }

  return (
    <CommentThreadProvider
      value={{
        onContinue: continueThread ? openComment : undefined,
        focusedId: focused?.id,
      }}
    >
      {focused && <CommentThreadBack onClick={() => openComment()} />}
      <div ref={commentsListRef}>
        {(focused ? [focused] : visibleComments).map((comment) => (
          <CommentThread
            key={comment.id}
            comment={comment}
            shareUrl={shareUrl}
            feedId={post.feedId}
            postId={post.id}
            replyingTo={replyingTo}
            replyDraft={replyDraft}
            onStartReply={onStartReply}
            onCancelReply={onCancelReply}
            onReplyDraftChange={onReplyDraftChange}
            onReplyFilesChange={onReplyFilesChange}
            onSubmitReply={onSubmitReply}
            progress={progress}
            onReact={onReact}
            onEdit={onEdit}
            onDelete={onDelete}
            onRetry={onRetry}
            onModerate={onModerate}
            onSearchPeople={onSearchPeople}
            currentUserId={currentUserId}
            canReact={canReact}
            canComment={canComment}
            canManageComments={canManageComments}
            onOpenAttachment={onOpenAttachment}
            avatars={avatars}
          />
        ))}
      </div>
      {!focused && !isExpanded && remaining > 0 && (
        <button
          type='button'
          className='text-muted-foreground hover:text-foreground mt-2 text-xs font-medium transition-colors'
          onClick={(e) => {
            e.preventDefault()
            e.stopPropagation()
            setSuppressBatchReveal(true)
            onExpand()
          }}
        >
          <Plural
            value={remaining}
            one='View # more comment'
            other='View # more comments'
          />
        </button>
      )}
    </CommentThreadProvider>
  )
}

// Whether a copy of a post can be opened somewhere else. A hosted account's
// copy is this post on the user's own server, and its link leads back here.
function openable(copy: PostCopy): boolean {
  return !!copy.url && copy.network !== 'fediverse'
}

// How many times a post was boosted on other networks, beside its reactions.
function PostBoosts({ boosts }: { boosts: number }) {
  const { formatNumber } = useFormat()
  return (
    <span className='text-muted-foreground inline-flex items-center gap-1 px-1 text-xs'>
      <Repeat2 className='size-3.5' aria-hidden='true' />
      <span aria-hidden='true'>{formatNumber(boosts)}</span>
      <span className='sr-only'>
        <Plural value={boosts} _1='Boosted once' other='Boosted # times' />
      </span>
    </span>
  )
}

export function FeedPosts({
  posts,
  commentDrafts,
  onDraftChange,
  commentPicks,
  onPicksChange,
  onAddComment,
  onReplyToComment,
  onPostReaction,
  onCommentReaction,
  onEditPost,
  editProgress,
  commentProgress,
  onDeletePost,
  onFollowChange,
  onEditComment,
  onDeleteComment,
  onRetryComment,
  onTagAdded,
  onTagFilter,
  onInterestUp,
  onInterestDown,
  onInterestRemove,
  showFeedName = false,
  currentUserId,
  isFeedOwner = false,
  isLoggedIn = true,
  permissions,
  onPostClick,
  observePost,
  singlePost = false,
  focusedComment,
  readOnly = false,
  isFetchingNextPage = false,
}: FeedPostsProps) {
  const { formatTimestamp } = useFormat()
  const [listRef] = useListAutoAnimate<HTMLDivElement>({
    disabled: isFetchingNextPage,
    count: posts.length,
  })
  // Determine what actions are allowed based on permissions
  // For single feed view, use component-level permissions from API
  // For aggregate view (showFeedName), use per-post permissions
  const canReact = permissions?.react || permissions?.comment || isFeedOwner
  const canComment = permissions?.comment || isFeedOwner
  // One avatar address per commenter across every post on the page.
  const avatars = useMemo(() => authorAssets(posts), [posts])

  // One lightbox opener per post: a comment's image chip reaches into that
  // post's gallery to open the lightbox on its attachment, comments showing.
  const lightboxOpeners = useRef(
    new Map<string, { current: ((id: string) => void) | null }>()
  )
  const openerFor = useCallback((postId: string) => {
    let ref = lightboxOpeners.current.get(postId)
    if (!ref) {
      ref = { current: null }
      lightboxOpeners.current.set(postId, ref)
    }
    return ref
  }, [])
  // When showing multiple feeds, check per-post permissions instead
  const usePerPostPermissions = showFeedName && !permissions
  const [replyingTo, setReplyingTo] = useState<{
    postId: string
    commentId: string
  } | null>(null)
  const [replyDraft, setReplyDraft] = useState('')
  const [commentingOn, setCommentingOn] = useState<string | null>(null)
  // The open comment box owns its files and reports their count, and it sends
  // through submitComment; both are read here only by the discard guards.
  const [commentFileCount, setCommentFileCount] = useState(0)
  const [isSubmittingComment, setIsSubmittingComment] = useState(false)

  const [replyFileCount, setReplyFileCount] = useState(0)
  const pendingReplyTarget = useRef<{
    postId: string
    commentId: string
  } | null>(null)
  const pendingCommentSwitch = useRef<string | null>(null)

  /** Opens a post's comment box; a fresh mount starts it on a clean slate. */
  const openCommentBox = useCallback((postId: string) => {
    setCommentFileCount(0)
    setCommentingOn(postId)
  }, [])

  /** Closes the comment box and drops everything staged in it. */
  const discardComment = useCallback(
    (postId: string) => {
      setCommentingOn(null)
      setCommentFileCount(0)
      onDraftChange(postId, '')
      onPicksChange?.(postId, [])
    },
    [onDraftChange, onPicksChange]
  )

  // The user's hosted accounts on the fediverse and Bluesky, for boosting a
  // post from there (phases 17 and 19): read once a post from another
  // network is shown.
  const [hostedAccounts, setHostedAccounts] = useState<PublishAccount[]>([])
  const anyFediverseCopy = posts.some(
    (p) =>
      p.copies?.some((copy) => copy.network === 'fediverse') ||
      (!!p.remote && !!p.authorId)
  )
  useEffect(() => {
    if (!isLoggedIn || readOnly || !anyFediverseCopy) return
    let cancelled = false
    feedsApi
      .boostAccounts()
      .then((accounts) => {
        if (!cancelled) setHostedAccounts(accounts)
      })
      .catch(() => {})
    return () => {
      cancelled = true
    }
  }, [isLoggedIn, readOnly, anyFediverseCopy])

  // Rejects on failure so the box keeps its draft and files for Retry: the
  // comment was rolled back and the draft restored upstream.
  const submitComment = useCallback(
    async (
      feedId: string,
      postId: string,
      body: string,
      files: File[] | undefined,
      mentions: string[]
    ) => {
      setIsSubmittingComment(true)
      try {
        await onAddComment(feedId, postId, body, files, undefined, mentions)
        setCommentingOn(null)
      } finally {
        setIsSubmittingComment(false)
      }
    },
    [onAddComment]
  )

  // Pinning a post of the owner's feed, and boosting a post from another
  // network from the owner's hosted account (phase 17); the list re-reads
  // the feed's posts once the server has them.
  const queryClient = useQueryClient()
  const reloadPosts = useCallback(
    (feedId: string) =>
      queryClient.invalidateQueries({ queryKey: ['posts', feedId] }),
    [queryClient]
  )
  // Shows on the click; the hook re-reads the list before this resolves.
  const { mutateAsync: pin } = usePinPost()
  const pinPost = useCallback(
    async (post: FeedPost) => {
      try {
        await pin({ post, pinned: !post.pinned })
        toast.success(post.pinned ? t`Post unpinned` : t`Post pinned`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Could not change the pin`))
      }
    },
    [pin]
  )
  // A post is boosted from the user's first hosted account on its own
  // network: Bluesky for one whose id there is an at:// URI, else the
  // fediverse.
  const boostAccountFor = useCallback(
    (post: FeedPost) => {
      const network = post.remote?.startsWith('at://') ? 'bluesky' : 'fediverse'
      return hostedAccounts.find((account) => account.type === network)
    },
    [hostedAccounts]
  )
  const isBoosted = useCallback(
    (post: FeedPost) => {
      const account = boostAccountFor(post)
      return (
        !!account &&
        !!post.copies?.some(
          (copy) =>
            copy.network === account.type && copy.address === account.identifier
        )
      )
    },
    [boostAccountFor]
  )
  const boostPost = useCallback(
    async (post: FeedPost) => {
      const account = boostAccountFor(post)
      if (!account) return
      const boosted = isBoosted(post)
      try {
        const { copies } = await feedsApi.boostPost(
          post.feedId,
          post.id,
          account.id,
          !boosted
        )
        changePost(queryClient, post.id, { copies })
        await reloadPosts(post.feedId)
        toast.success(boosted ? t`Boost taken back` : t`Boosted`)
      } catch (error) {
        toast.error(getErrorMessage(error, t`Could not boost`))
      }
    },
    [boostAccountFor, isBoosted, queryClient, reloadPosts]
  )
  // A post behind a content warning shows its warning until the reader asks
  // for the rest.
  const [revealed, setRevealed] = useState<Record<string, boolean>>({})

  // The owner's moderation of a comment by a person on another network.
  const moderateComment = useCallback(
    async (
      feedId: string,
      postId: string,
      commentId: string,
      action: 'block' | 'mute' | 'report',
      reason?: string
    ) => {
      try {
        await feedsApi.moderateComment(
          feedId,
          postId,
          commentId,
          action,
          reason
        )
        toast.success(
          action === 'block'
            ? t`Blocked`
            : action === 'mute'
              ? t`Muted`
              : t`Reported`
        )
        return true
      } catch (error) {
        toast.error(getErrorMessage(error, t`Could not do that`))
        return false
      }
    },
    []
  )

  // Only one comment box is open at a time, so the guard can live up here and
  // read whichever post that is.
  const openCommentDraft = commentingOn
    ? (commentDrafts[commentingOn] ?? '')
    : ''
  const {
    requestClose: requestCloseComment,
    discardDialog: commentDiscardDialog,
  } = useDiscardGuard({
    hasText: openCommentDraft.trim().length > 0,
    hasFiles: commentFileCount > 0,
    onDiscard: () => {
      if (commentingOn) discardComment(commentingOn)
      // A switch armed the target before asking; honour it once the
      // draft it would have overwritten is actually gone.
      const next = pendingCommentSwitch.current
      pendingCommentSwitch.current = null
      if (next) openCommentBox(next)
    },
    locked: isSubmittingComment,
  })

  // Plain closes (Escape, Cancel, toggling the same post) must not inherit
  // a switch target that a cancelled dialog left armed, or confirming a later
  // discard would jump to that stale post's box.
  const requestCloseCommentBox = useCallback(() => {
    pendingCommentSwitch.current = null
    requestCloseComment()
  }, [requestCloseComment])

  const startReply = useCallback((postId: string, commentId: string) => {
    setReplyingTo({ postId, commentId })
    setReplyFileCount(0)
    const selected = window.getSelection()?.toString().trim()
    if (selected) {
      const quoted =
        selected
          .split('\n')
          .map((line) => `> ${line}`)
          .join('\n') + '\n\n'
      setReplyDraft(quoted)
    } else {
      setReplyDraft('')
    }
  }, [])

  const cancelReply = useCallback(() => {
    setReplyingTo(null)
    setReplyDraft('')
    setReplyFileCount(0)
  }, [])

  // Opening another comment's reply box throws the current draft away, so it
  // asks first, exactly like closing the box does. The guard lives here rather
  // than in the thread because the comment being replied to is not the one
  // whose Reply button was clicked.
  const { requestClose: requestReplySwitch, discardDialog: replySwitchDialog } =
    useDiscardGuard({
      hasText: replyDraft.trim().length > 0,
      hasFiles: replyFileCount > 0,
      onDiscard: () => {
        const next = pendingReplyTarget.current
        pendingReplyTarget.current = null
        if (next) startReply(next.postId, next.commentId)
        else cancelReply()
      },
    })

  const handleStartReply = useCallback(
    (postId: string, commentId: string) => {
      if (
        replyingTo &&
        (replyingTo.commentId !== commentId || replyingTo.postId !== postId)
      ) {
        pendingReplyTarget.current = { postId, commentId }
        requestReplySwitch()
        return
      }
      startReply(postId, commentId)
    },
    [replyingTo, requestReplySwitch, startReply]
  )
  const [editingPost, setEditingPost] = useState<{
    id: string
    feedId: string
    feedFingerprint?: string
    body: string
    data: PostData
    items: EditingAttachment[]
    // Keyed by attachment id (existing) or pendingFileKey (new), so neither
    // removal nor reorder can re-attach a caption to the wrong item.
    captions: Record<string, string>
    // Visibility, content warning and sensitive flag (phase 17).
    features: PostFeatures
  } | null>(null)
  // What to run once a dirty edit has actually been given up: open another
  // post's editor, or follow the navigation that was held back.
  const pendingAfterEdit = useRef<(() => void) | null>(null)

  /** Opens a post in the inline editor, seeded from what is on screen. */
  const startEdit = useCallback((post: FeedPost) => {
    setEditingPost({
      id: post.id,
      feedId: post.feedId,
      feedFingerprint: post.feedFingerprint,
      body: post.body,
      data: post.data ?? {},
      items: (post.attachments ?? []).map((att) => ({
        kind: 'existing' as const,
        attachment: att,
      })),
      captions: Object.fromEntries(
        (post.attachments ?? []).flatMap((att) =>
          att.caption ? [[att.id, att.caption]] : []
        )
      ),
      features: {
        visibility: post.visibility ?? 'public',
        warning: post.warning ?? '',
        sensitive: !!post.sensitive,
      },
    })
  }, [])

  const [editSaving, setEditSaving] = useState(false)
  // A rejected save used to leave the edit form looking untouched. The draft
  // and its staged files are still here, so the composer offers a retry.
  const [editFailed, setEditFailed] = useState(false)
  const editingNewFiles = useMemo(
    () =>
      (editingPost?.items ?? []).flatMap((item): File[] =>
        item.kind === 'new' ? [item.file] : []
      ),
    [editingPost?.items]
  )
  const editingNewPreviewUrls = useImageObjectUrls(editingNewFiles)
  const editingItemUrls = useMemo(() => {
    let ni = 0
    return (editingPost?.items ?? []).map((item) =>
      item.kind === 'new'
        ? (editingNewPreviewUrls[ni++] ?? undefined)
        : undefined
    )
  }, [editingPost?.items, editingNewPreviewUrls])
  const [deletingPost, setDeletingPost] = useState<{
    id: string
    feedId: string
  } | null>(null)
  const [editPlacePickerOpen, setEditPlacePickerOpen] = useState(false)
  const [editTravellingPickerOpen, setEditTravellingPickerOpen] =
    useState(false)
  const [expandedComments, setExpandedComments] = useState<
    Record<string, boolean>
  >({})
  const fileInputRef = useRef<HTMLInputElement>(null)
  // The edit list mixes attachments already on the post with files not yet
  // uploaded, which is why it maps onto ComposerItem by hand rather than going
  // through the File[] wrapper.
  const editingItems = useMemo<ComposerItem[]>(() => {
    if (!editingPost) return []
    const container = editingPost.feedFingerprint ?? editingPost.feedId
    // Only the new files are in the body, so a new item's slice is keyed on its
    // rank among the new items, not on its position in this mixed list.
    let newIndex = 0
    return editingPost.items.map((item, index) => {
      if (item.kind === 'existing') {
        const att = item.attachment
        const thumbnail = att.type?.startsWith('image/')
          ? (att.thumbnail_url ??
            attachmentAddress(container, att.id, 'thumbnail'))
          : undefined
        return {
          key: att.id,
          name: att.name,
          size: att.size,
          type: att.type ?? '',
          previewUrl: thumbnail
            ? authenticatedUrl(normalizeEntityUrl(thumbnail))
            : null,
          caption: editingPost.captions[att.id],
          // Saved attachments are not part of the save's upload, so they keep
          // the still state while the new files pulse.
          state: 'idle' as const,
        }
      }
      const { file } = item
      return {
        key: pendingFileKey(file),
        name: file.name,
        size: file.size,
        type: file.type,
        previewUrl: isMedia(file.type) ? editingItemUrls[index] : null,
        previewKind: isVideo(file.type)
          ? ('video' as const)
          : ('image' as const),
        caption: editingPost.captions[pendingFileKey(file)],
        badge: (
          <span className='bg-primary/85 text-primary-foreground rounded px-1.5 py-0.5 text-[10px] font-bold uppercase'>
            <Trans context='new attachment'>New</Trans>
          </span>
        ),
        progress: editProgress?.slices?.[newIndex++],
      }
    })
  }, [editingPost, editingItemUrls, editProgress])

  // One staging path for the picker and for a drop. The list mixes saved
  // attachments with new files, so the pick is filtered against the new ones
  // already in it rather than merged into a File[].
  const addEditFiles = useCallback((picked: File[]) => {
    if (picked.length === 0) return
    setEditingPost((current) => {
      if (!current) return current
      const staged = current.items.flatMap((item) =>
        item.kind === 'new' ? [item.file] : []
      )
      const newItems: EditingAttachment[] = newPendingFiles(staged, picked).map(
        (file) => ({ kind: 'new' as const, file })
      )
      if (newItems.length === 0) return current
      return { ...current, items: [...current.items, ...newItems] }
    })
  }, [])

  // Claims the drop for the post being edited. Without this the browser takes
  // it, navigates to the dropped file, and the edit draft goes with it.
  const { isDragActive: isEditDragActive, dropzoneProps: editDropzoneProps } =
    useComposerDrop({ onFiles: addEditFiles, disabled: editSaving })

  // Lifted out of the button so the composer's retry runs the same save.
  const saveEdit = useCallback(
    async (post: FeedPost) => {
      if (!editingPost || editSaving) return
      const original = feedPostEditOriginalFromPost(post)
      const draft = buildFeedPostEditDraft({
        ...editingPost,
        fileKey: pendingFileKey,
      })
      if (isFeedPostEditUnchanged(original, draft) || !onEditPost) {
        setEditingPost(null)
        return
      }
      // Keep the form open until the server confirms the save; a failed
      // upload leaves the draft (and its staged files) in place for another
      // attempt.
      setEditSaving(true)
      setEditFailed(false)
      try {
        const saved = await onEditPost(
          editingPost.feedId,
          editingPost.id,
          draft.body,
          original,
          draft.data,
          draft.order,
          draft.newFiles,
          draft.captions,
          draft.features
        )
        if (saved) setEditingPost(null)
        else setEditFailed(true)
      } catch {
        setEditFailed(true)
      } finally {
        setEditSaving(false)
      }
    },
    [editingPost, editSaving, onEditPost]
  )

  // Everything the comment thread needs to reply, react, edit and delete,
  // built once per post: the inline thread and the lightbox's comments panel
  // both render the SAME PostCommentsList with these, so the panel is the
  // post's thread scoped to an image, not a second thread with fewer powers.
  const threadPropsFor = (post: FeedPost) => ({
    post,
    avatars,
    focusedComment,
    onOpenAttachment: (attachmentId: string) =>
      openerFor(post.id).current?.(attachmentId),
    isExpanded: !!expandedComments[post.id],
    onExpand: () =>
      setExpandedComments((prev) => ({
        ...prev,
        [post.id]: true,
      })),
    replyingTo,
    replyDraft,
    onStartReply: (commentId: string) => handleStartReply(post.id, commentId),
    onCancelReply: cancelReply,
    onReplyDraftChange: setReplyDraft,
    onReplyFilesChange: setReplyFileCount,
    progress: commentProgress,
    onSubmitReply: async (
      commentId: string,
      files: File[] | undefined,
      mentions: string[]
    ) => {
      if (replyDraft.trim()) {
        await onReplyToComment(
          post.feedId,
          post.id,
          commentId,
          replyDraft.trim(),
          files,
          mentions
        )
        setReplyingTo(null)
        setReplyDraft('')
      }
    },
    onReact: (commentId: string, reaction: ReactionId | '') =>
      onCommentReaction(post.feedId, post.id, commentId, reaction),
    onEdit: onEditComment
      ? (commentId: string, body: string, mentions?: string[]) =>
          onEditComment(
            post.feedId,
            post.id,
            commentId,
            body,
            findCommentTextInTree(post.comments ?? [], commentId, {
              getId: (c) => c.id,
              getText: (c) => c.body,
              getChildren: (c) => c.replies,
            }) ?? '',
            mentions
          )
      : undefined,
    onDelete: onDeleteComment
      ? (commentId: string) => onDeleteComment(post.feedId, post.id, commentId)
      : undefined,
    onRetry: onRetryComment
      ? (comment: FeedComment) =>
          onRetryComment(post.feedId, post.id, comment)
      : undefined,
    onSearchPeople: (q: string) => feedsApi.searchMembers(post.feedId, q),
    currentUserId,
    canReact: usePerPostPermissions
      ? post.isOwner ||
        post.permissions?.react ||
        post.permissions?.comment ||
        !post.permissions
      : canReact,
    canComment: usePerPostPermissions
      ? post.isOwner || post.permissions?.comment || !post.permissions
      : canComment,
    canManageComments: usePerPostPermissions
      ? post.isOwner || post.permissions?.manage || false
      : isFeedOwner || permissions?.manage || false,
    onModerate: (
      commentId: string,
      action: 'block' | 'mute' | 'report',
      reason?: string
    ) => moderateComment(post.feedId, post.id, commentId, action, reason),
  })

  const navigate = useNavigate()
  const router = useRouter()

  // Only one post is edited at a time, so this guard lives up here too and
  // reads whichever post that is. An edit guards a change to a post that
  // already exists, so it asks only once the draft differs from it.
  const editHasChanges = useMemo(() => {
    if (!editingPost) return false
    const edited = posts.find((p) => p.id === editingPost.id)
    if (!edited) return false
    const original = feedPostEditOriginalFromPost(edited)
    const draft = buildFeedPostEditDraft({
      ...editingPost,
      fileKey: pendingFileKey,
    })
    return !isFeedPostEditUnchanged(original, draft)
  }, [editingPost, posts])

  const { requestClose: requestEditDiscard, discardDialog: editDiscardDialog } =
    useDiscardGuard({
      hasText: editHasChanges,
      hasFiles: false,
      onDiscard: () => {
        setEditingPost(null)
        // A switch or a navigation armed itself before asking; honour it once
        // the draft it would have destroyed is actually gone.
        const next = pendingAfterEdit.current
        pendingAfterEdit.current = null
        next?.()
      },
      locked: editSaving,
      desc: t`Your changes will be lost.`,
    })

  // Plain closes (Escape, Cancel) must not inherit an action that a cancelled
  // dialog left armed, or confirming a later discard would jump somewhere the
  // reader has long since moved past.
  const requestCloseEdit = useCallback(() => {
    pendingAfterEdit.current = null
    requestEditDiscard()
  }, [requestEditDiscard])

  /**
   * Opening another post's editor, or leaving the page, throws the open draft
   * away just as surely as Cancel does, so both ask first. The guard decides
   * whether there is anything worth asking about.
   */
  const handleStartEdit = useCallback(
    (post: FeedPost) => {
      if (editingPost && editingPost.id !== post.id) {
        pendingAfterEdit.current = () => startEdit(post)
        requestEditDiscard()
        return
      }
      startEdit(post)
    },
    [editingPost, requestEditDiscard, startEdit]
  )

  const handleLeaveForPost = useCallback(
    (post: FeedPost, go: () => void) => {
      if (editingPost && editingPost.id !== post.id) {
        pendingAfterEdit.current = go
        requestEditDiscard()
        return
      }
      go()
    },
    [editingPost, requestEditDiscard]
  )

  if (posts.length === 0) {
    return null
  }

  return (
    <div className='space-y-4' ref={listRef}>
      {posts.map((post) => {
        const hasRssTitle = Boolean(post.data?.rss?.title)
        const rssTitle = hasRssTitle ? getRssTitle(post) : ''
        const showPostActions =
          readOnly ||
          canReact ||
          canComment ||
          isFeedOwner ||
          post.isOwner ||
          usePerPostPermissions ||
          Boolean(post.boosts) ||
          post.copies?.some(openable)
        const sharePost = (
          <CommentShareButton
            getUrl={() =>
              absoluteRouteUrl(router, {
                to: '/$feedId/$postId',
                params: {
                  feedId: post.feedFingerprint ?? post.feedId,
                  postId: post.id,
                },
              })
            }
            className='text-muted-foreground hover:text-foreground hover:bg-foreground/10 inline-flex size-7 items-center justify-center rounded-full transition-colors [&>svg]:size-4'
          />
        )
        // Built once per post: the lightbox comments panel and the inline
        // comment list share the same thread props, so allocate them once
        // instead of rebuilding ~15 closures per call, three times per post.
        const thread = threadPropsFor(post)
        const cardContent = (
          <Card
            data-post-id={post.id}
            className={
              singlePost
                ? 'group/card relative gap-0 overflow-hidden py-0 md:py-0'
                : 'group/card hover:border-primary/30 relative cursor-pointer gap-0 overflow-hidden py-0 transition-all hover:shadow-md md:py-0'
            }
            onClick={(e) => {
              if (singlePost) return
              // The edit form is full of non-interactive targets - attachment
              // tiles, the check-in map, whitespace, a drag's release - and a
              // navigation from any of them would unmount the form and destroy
              // the draft.
              if (editingPost?.id === post.id) return
              // If propagation was stopped or default was prevented (by a button/link), don't navigate
              if (e.defaultPrevented) return

              // Allow default behavior for text selection
              if (window.getSelection()?.toString().length) return

              // Final check: don't navigate if clicking an interactive element
              if (
                // eslint-disable-next-line lingui/no-unlocalized-strings -- CSS selector
                (e.target as HTMLElement).closest('button, a, input, textarea')
              ) {
                return
              }

              // Leaving unmounts the list, and an open edit on another card
              // goes with it, so this asks before following the click.
              handleLeaveForPost(post, () => {
                onPostClick?.(post.id, post.feedFingerprint ?? post.feedId)
                navigate({
                  to: '/$feedId/$postId',
                  params: {
                    feedId: post.feedFingerprint ?? post.feedId,
                    postId: post.id,
                  },
                })
              })
            }}
          >
            <div className='relative p-4'>
              {/* Timestamp and source - inline end, visible on hover */}
              <span className='text-muted-foreground bg-card absolute end-4 top-4 z-10 inline-flex items-center gap-1.5 rounded px-1 text-xs opacity-100 transition-opacity md:opacity-0 md:group-focus-within/card:opacity-100 md:group-hover/card:opacity-100'>
                {showFeedName && post.feedName && <>{post.feedName} · </>}
                {/* The card's onClick is mouse-only, so the timestamp doubles as
                    the permalink - the keyboard route to the post's own page.
                    The focus-within class above brings it back into view while
                    it holds focus. */}
                {singlePost ? (
                  formatTimestamp(post.created)
                ) : (
                  <Link
                    to='/$feedId/$postId'
                    params={{
                      feedId: post.feedFingerprint ?? post.feedId,
                      postId: post.id,
                    }}
                    className='focus-visible:ring-ring/50 rounded-sm outline-none focus-visible:ring-[3px]'
                    onClick={(e) => {
                      e.stopPropagation()
                      // The permalink leaves the page like the card does, so a
                      // dirty edit elsewhere gets the same question. Taken over
                      // from the Link only when there is something to lose.
                      if (editingPost && editingPost.id !== post.id) {
                        e.preventDefault()
                        handleLeaveForPost(post, () => {
                          onPostClick?.(
                            post.id,
                            post.feedFingerprint ?? post.feedId
                          )
                          navigate({
                            to: '/$feedId/$postId',
                            params: {
                              feedId: post.feedFingerprint ?? post.feedId,
                              postId: post.id,
                            },
                          })
                        })
                        return
                      }
                      onPostClick?.(
                        post.id,
                        post.feedFingerprint ?? post.feedId
                      )
                    }}
                  >
                    {formatTimestamp(post.created)}
                  </Link>
                )}
              </span>

              <div className='space-y-3'>
                {/* Post body - show edit form if editing */}
                {editingPost?.id === post.id ? (
                  <div
                    className={cn(
                      'space-y-3',
                      isEditDragActive && dropActiveClass
                    )}
                    {...editDropzoneProps}
                  >
                    <Textarea
                      value={editingPost.body}
                      onChange={(e) =>
                        setEditingPost({
                          ...editingPost,
                          body: e.target.value,
                        })
                      }
                      onKeyDown={(e) => {
                        if (e.key === 'Escape') {
                          requestCloseEdit()
                        }
                      }}
                      className='min-h-24 rounded-[8px] md:text-base'
                      rows={4}
                      autoFocus
                    />
                    <PostFeaturesFields
                      value={editingPost.features}
                      onChange={(features) =>
                        setEditingPost({ ...editingPost, features })
                      }
                      idPrefix={`edit-${post.id}`}
                    />

                    {/* Location display */}
                    {(editingPost.data.checkin ||
                      editingPost.data.travelling) && (
                      <div className='space-y-2'>
                        {editingPost.data.checkin && (
                          <div className='space-y-2 rounded-[8px] border p-3'>
                            <div className='flex items-center justify-between'>
                              <div className='flex items-center gap-2 text-sm'>
                                <MapPin className='text-primary size-4' />
                                <span>
                                  <Trans>
                                    at {editingPost.data.checkin.name}
                                  </Trans>
                                </span>
                              </div>
                              <Tooltip>
                                <TooltipTrigger asChild>
                                  <Button
                                    type='button'
                                    variant='ghost'
                                    size='icon'
                                    className='size-6'
                                    onClick={() => {
                                      const { checkin, ...rest } =
                                        editingPost.data
                                      setEditingPost({
                                        ...editingPost,
                                        data: rest,
                                      })
                                    }}
                                    aria-label={t`Remove check-in`}
                                  >
                                    <X className='size-4' />
                                  </Button>
                                </TooltipTrigger>
                                <TooltipContent>{t`Remove check-in`}</TooltipContent>
                              </Tooltip>
                            </div>
                            <MapView
                              lat={editingPost.data.checkin.lat}
                              lon={editingPost.data.checkin.lon}
                              category={editingPost.data.checkin.category}
                              lazy
                            />
                          </div>
                        )}
                        {editingPost.data.travelling && (
                          <div className='space-y-2 rounded-[8px] border p-3'>
                            <div className='flex items-center justify-between'>
                              <div className='flex items-center gap-2 text-sm'>
                                <Plane className='text-primary size-4' />
                                <span>
                                  {editingPost.data.travelling.origin.name} –{' '}
                                  {editingPost.data.travelling.destination.name}
                                </span>
                              </div>
                              <Tooltip>
                                <TooltipTrigger asChild>
                                  <Button
                                    type='button'
                                    variant='ghost'
                                    size='icon'
                                    className='size-6'
                                    onClick={() => {
                                      const { travelling, ...rest } =
                                        editingPost.data
                                      setEditingPost({
                                        ...editingPost,
                                        data: rest,
                                      })
                                    }}
                                    aria-label={t`Remove travel route`}
                                  >
                                    <X className='size-4' />
                                  </Button>
                                </TooltipTrigger>
                                <TooltipContent>{t`Remove travel route`}</TooltipContent>
                              </Tooltip>
                            </div>
                            <MapView
                              lat={editingPost.data.travelling.destination.lat}
                              lon={editingPost.data.travelling.destination.lon}
                              name={
                                editingPost.data.travelling.destination.name
                              }
                              origin={{
                                lat: editingPost.data.travelling.origin.lat,
                                lon: editingPost.data.travelling.origin.lon,
                                name: editingPost.data.travelling.origin.name,
                              }}
                              lazy
                            />
                          </div>
                        )}
                      </div>
                    )}

                    {/* Location buttons - mutually exclusive, so no disabled state */}
                    <div className='flex gap-2'>
                      <Button
                        type='button'
                        variant='outline'
                        size='sm'
                        onClick={() => setEditPlacePickerOpen(true)}
                      >
                        <MapPin className='size-4' />
                        <Trans>Check-in</Trans>
                      </Button>
                      <Button
                        type='button'
                        variant='outline'
                        size='sm'
                        onClick={() => setEditTravellingPickerOpen(true)}
                      >
                        <Plane className='size-4' />
                        <Trans>Travelling</Trans>
                      </Button>
                    </div>

                    {/* Attachments grid - existing and new in one list; the add tile is its last cell. */}
                    <div className='space-y-2'>
                      <AttachmentComposer
                        items={editingItems}
                        layout='grid'
                        preview='tile'
                        groupMedia
                        blockLabels={{
                          media: <Trans>Photos and videos</Trans>,
                          files: <Trans>Files</Trans>,
                        }}
                        addSlot={
                          <AttachmentAddTile
                            label={<Trans>Add files</Trans>}
                            onClick={() => fileInputRef.current?.click()}
                            disabled={editSaving}
                          />
                        }
                        state={
                          editSaving
                            ? 'uploading'
                            : editFailed
                              ? 'error'
                              : 'idle'
                        }
                        onRetry={() => void saveEdit(post)}
                        onRemove={(index) =>
                          setEditingPost((prev) =>
                            prev
                              ? {
                                  ...prev,
                                  items: prev.items.filter(
                                    (_, i) => i !== index
                                  ),
                                }
                              : prev
                          )
                        }
                        onReorder={(from, to) =>
                          setEditingPost((prev) =>
                            prev
                              ? {
                                  ...prev,
                                  items: moveItem(prev.items, from, to),
                                }
                              : prev
                          )
                        }
                        onCaption={(index, caption) =>
                          setEditingPost((prev) => {
                            const item = prev?.items[index]
                            if (!prev || !item) return prev
                            const key =
                              item.kind === 'existing'
                                ? item.attachment.id
                                : pendingFileKey(item.file)
                            const captions = { ...prev.captions }
                            if (caption) captions[key] = caption
                            else delete captions[key]
                            return { ...prev, captions }
                          })
                        }
                      />
                    </div>

                    {/* Hidden file input */}
                    <input
                      ref={fileInputRef}
                      type='file'
                      multiple
                      className='hidden'
                      onChange={(e) => {
                        // Copy the FileList before resetting the input: it is
                        // live, so clearing the value empties it.
                        const picked = Array.from(e.target.files ?? [])
                        e.target.value = ''
                        addEditFiles(picked)
                      }}
                    />

                    <UploadProgress progress={editProgress ?? null} />

                    <div className='flex justify-end'>
                      <div className='flex gap-2'>
                        <Button
                          variant='outline'
                          size='sm'
                          disabled={editSaving}
                          onClick={() => requestCloseEdit()}
                        >
                          <Trans>Cancel</Trans>
                        </Button>
                        <Button
                          size='sm'
                          loading={editSaving}
                          icon={<Check className='size-4' />}
                          disabled={(() => {
                            if (!editingPost) return true
                            const original = feedPostEditOriginalFromPost(post)
                            const draft = buildFeedPostEditDraft({
                              ...editingPost,
                              fileKey: pendingFileKey,
                            })
                            const empty =
                              !draft.body &&
                              !draft.data?.checkin &&
                              !draft.data?.travelling &&
                              editingPost.items.length === 0
                            if (empty) return true
                            return isFeedPostEditUnchanged(original, draft)
                          })()}
                          onClick={() => void saveEdit(post)}
                        >
                          <Trans>Save</Trans>
                        </Button>
                      </div>
                    </div>
                  </div>
                ) : (
                  // Everything a post says of itself shows whether or not it
                  // has text: a photo posted behind a warning and with no
                  // caption is opened from the warning strip alone.
                  <>
                    <PostHeadline post={post} />
                    {post.warning && (
                      // The warning is a quiet strip, opened or closed by a
                      // click anywhere on it; being a button, the card's own
                      // click leaves it alone rather than opening the post.
                      <button
                        type='button'
                        aria-expanded={!!revealed[post.id]}
                        className='bg-muted hover:bg-hover flex w-full items-center gap-2 rounded-lg px-3 py-2 text-start text-sm'
                        onClick={() => {
                          setRevealed((current) => ({
                            ...current,
                            [post.id]: !current[post.id],
                          }))
                        }}
                      >
                        <TriangleAlert className='text-muted-foreground size-4 shrink-0' />
                        <span className='min-w-0 flex-1 font-medium break-words'>
                          {post.warning}
                        </span>
                        <span className='text-primary shrink-0'>
                          {revealed[post.id] ? (
                            <Trans>Hide post</Trans>
                          ) : (
                            <Trans>Show post</Trans>
                          )}
                        </span>
                      </button>
                    )}
                    {(!post.warning || revealed[post.id]) && (
                      <>
                        {hasRssTitle && (
                          <div>
                            <a
                              href={safeHref(post.data?.rss?.link)}
                              target='_blank'
                              rel='noopener noreferrer'
                              className='text-lg font-semibold hover:underline'
                            >
                              {rssTitle}
                            </a>
                            {post.source && (
                              <span className='text-muted-foreground text-xs'>
                                {' '}
                                · {post.source.name}
                              </span>
                            )}
                          </div>
                        )}
                        {!isLoggedIn &&
                          post.copies?.some(
                            (copy) => copy.network === 'fediverse'
                          ) && (
                            <ReplyButton
                              feedId={post.feedId}
                              postId={post.id}
                            />
                          )}
                        {post.data?.quote && (
                          <QuoteCard quote={post.data.quote} className='my-2' />
                        )}
                        {/* RSS image: show cached image, or lazy-fetch if missing */}
                        {post.data?.rss?.image &&
                          (!singlePost ||
                            !(
                              post.bodyHtml &&
                              post.bodyHtml.includes(post.data.rss.image)
                            )) &&
                          (() => {
                            const imgAttrs = extractImgAttrs(
                              post.data?.rss?.html
                            )
                            const href = safeHref(post.data.rss.link)
                            const image = (
                              <img
                                src={post.data.rss.image}
                                alt={imgAttrs.alt || post.data.rss.title || ''}
                                title={imgAttrs.title || undefined}
                                className='max-h-[250px] max-w-[600px] rounded-lg object-cover'
                                // A remote article's image is fetched as it nears
                                // the screen, not with every other post's on load.
                                loading='lazy'
                                decoding='async'
                              />
                            )
                            return href ? (
                              <a
                                href={href}
                                target='_blank'
                                rel='noopener noreferrer'
                              >
                                {image}
                              </a>
                            ) : (
                              image
                            )
                          })()}
                        {!post.data?.rss?.image && post.data?.rss?.link && (
                          <LazyRssImage
                            feedId={post.feedId}
                            postId={post.id}
                            link={post.data.rss.link}
                            rssHtml={post.data.rss.html}
                            rssTitle={post.data.rss.title}
                          />
                        )}
                        {(() => {
                          // A list shows an article's excerpt: no images, which
                          // the lead image stands for, and no ellipses once long.
                          // Its links and images resolve against the article.
                          const html = sanitizeHtml(
                            post.bodyHtml || linkifyText(post.body),
                            {
                              link: post.data?.rss?.link,
                              emoji: post.data?.emoji,
                              excerpt: !singlePost && !!post.data?.rss,
                              videos: true,
                            }
                          )
                          const hasText =
                            html.replace(/<[^>]+>/g, '').trim().length > 0
                          const hasMedia = /<(img|iframe)\b/i.test(html)
                          // Alt text is not rendered as a caption: the feed's AI
                          // transform moves an image-only item's title/alt into the
                          // body (ingest_rss_items), and a caption duplicated it.
                          return (
                            <>
                              {(hasText || hasMedia) && (
                                <div
                                  className={`prose prose-sm dark:prose-invert text-foreground prose-a:text-primary prose-p:my-3 prose-p:leading-relaxed prose-ul:my-3 prose-ul:list-disc prose-ul:ps-6 prose-ul:marker:text-foreground prose-ol:my-3 prose-ol:list-decimal prose-ol:ps-6 prose-ol:marker:text-foreground prose-li:my-1 [&_th]:border-border [&_td]:border-border max-w-none [&_table]:my-3 [&_table]:w-full [&_table]:border-collapse [&_td]:border [&_td]:px-3 [&_td]:py-2 [&_th]:border [&_th]:px-3 [&_th]:py-2 [&_th]:text-start [&_th]:font-semibold [&>*:first-child]:mt-0 [&>*:last-child]:mb-0 ${!post.bodyHtml && !post.data?.rss ? 'whitespace-pre-wrap' : ''} ${!singlePost && post.data?.rss ? 'line-clamp-6' : ''}`}
                                  dangerouslySetInnerHTML={{ __html: html }}
                                />
                              )}
                            </>
                          )
                        })()}
                        {post.data?.media && post.data.media.length > 0 && (
                          <PostMedia
                            media={post.data.media}
                            sensitive={post.sensitive}
                          />
                        )}
                        {post.data?.poll && (
                          <PostPoll
                            feedId={post.feedId}
                            postId={post.id}
                            poll={post.data.poll}
                            voted={post.voted}
                            canVote={
                              isLoggedIn &&
                              !readOnly &&
                              (usePerPostPermissions
                                ? post.isOwner ||
                                  post.permissions?.react ||
                                  post.permissions?.comment ||
                                  !post.permissions
                                : !!canReact)
                            }
                            // The answer is the poll as it now stands and the
                            // reader's vote, shown wherever the post is: All
                            // feeds and the post's own page included.
                            onVoted={(poll, voted) =>
                              changePost(queryClient, post.id, {
                                voted,
                                data: { ...post.data, poll },
                              })
                            }
                          />
                        )}
                      </>
                    )}
                  </>
                )}

                {/* Location labels row */}
                {editingPost?.id !== post.id &&
                  (post.data?.checkin || post.data?.travelling) && (
                    <div className='text-muted-foreground flex flex-wrap gap-x-4 gap-y-1 text-sm'>
                      {post.data?.checkin && (
                        <div className='flex items-center gap-1.5'>
                          <MapPin className='text-primary size-4' />
                          <span>{post.data.checkin.name}</span>
                        </div>
                      )}
                      {post.data?.travelling && (
                        <div className='flex items-center gap-1.5'>
                          <Plane className='text-success size-4' />
                          <span>
                            {post.data.travelling.origin.name} –{' '}
                            {post.data.travelling.destination.name}
                          </span>
                        </div>
                      )}
                    </div>
                  )}

                {/* Maps and attachments row */}
                {editingPost?.id !== post.id &&
                  (!post.warning || revealed[post.id]) &&
                  (post.data?.checkin ||
                    post.data?.travelling ||
                    (post.attachments && post.attachments.length > 0)) && (
                    <div className='flex flex-wrap items-start gap-2'>
                      {/* Checkin map thumbnail. The row sizes each tile to its
                          content and a map has none, so the height gives the
                          box its width through the ratio; without it the map
                          is drawn at no size at all. */}
                      {post.data?.checkin && (
                        <div className='overflow-hidden rounded-[8px] border'>
                          <MapView
                            lat={post.data.checkin.lat}
                            lon={post.data.checkin.lon}
                            category={post.data.checkin.category}
                            aspectRatio='16/9'
                            className='h-[140px]'
                            lazy
                          />
                        </div>
                      )}
                      {/* Travelling map thumbnail */}
                      {post.data?.travelling && (
                        <div className='overflow-hidden rounded-[8px] border'>
                          <MapView
                            lat={post.data.travelling.destination.lat}
                            lon={post.data.travelling.destination.lon}
                            name={post.data.travelling.destination.name}
                            origin={{
                              lat: post.data.travelling.origin.lat,
                              lon: post.data.travelling.origin.lon,
                              name: post.data.travelling.origin.name,
                            }}
                            aspectRatio='16/9'
                            className='h-[140px]'
                            lazy
                          />
                        </div>
                      )}
                      {/* Attachments — maps count toward the cap so we show at most 8 tiles total. */}
                      {post.attachments && post.attachments.length > 0 && (
                        <PostAttachments
                          attachments={post.attachments}
                          feedId={post.feedFingerprint ?? post.feedId}
                          inline
                          mediaCap={
                            8 -
                            (post.data?.checkin ? 1 : 0) -
                            (post.data?.travelling ? 1 : 0)
                          }
                          commentCount={(attachmentId) =>
                            countCommentTree(
                              post.comments.filter(
                                (comment) => comment.attachment === attachmentId
                              ),
                              (comment) => comment.replies
                            )
                          }
                          renderComments={(attachmentId) => (
                            <AttachmentComments
                              attachmentId={attachmentId}
                              thread={thread}
                              canComment={!readOnly && thread.canComment}
                              onAddComment={
                                readOnly
                                  ? undefined
                                  : (body, files, attachment, mentions) =>
                                      onAddComment(
                                        post.feedId,
                                        post.id,
                                        body,
                                        files,
                                        attachment,
                                        mentions
                                      )
                              }
                            />
                          )}
                          openerRef={openerFor(post.id)}
                        />
                      )}
                    </div>
                  )}

                {editingPost?.id !== post.id && !showPostActions && (
                  <div className='mt-4 flex'>{sharePost}</div>
                )}
                {editingPost?.id !== post.id &&
                  showPostActions &&
                  (() => {
                    // A post's copies on other networks, each opened from its
                    // menu, below the owner's own items.
                    const links = (post.copies ?? []).filter(openable)
                    const manage =
                      !readOnly &&
                      (isFeedOwner || post.isOwner) &&
                      !!onEditPost &&
                      !!onDeletePost
                    const boosts = post.boosts ?? 0
                    const hasReactions = !!(
                      (post.reactions &&
                        Object.values(post.reactions).some(
                          (v) => (v ?? 0) > 0
                        )) ||
                      post.userReaction
                    )
                    return (
                      <div
                        className='mt-4 flex items-center justify-start gap-1 text-sm'
                        onClick={(e) => e.stopPropagation()}
                      >
                        <div className='flex items-center gap-2 overflow-hidden'>
                          {/* Tags */}
                          {isLoggedIn && (
                            <PostTagsTooltip
                              tags={post.tags ?? []}
                              onFilter={onTagFilter}
                              onAdd={
                                onTagAdded
                                  ? (label) =>
                                      onTagAdded(
                                        post.feedFingerprint ?? post.feedId,
                                        post.id,
                                        label
                                      )
                                  : undefined
                              }
                              onInterestUp={onInterestUp}
                              onInterestDown={onInterestDown}
                              onInterestRemove={onInterestRemove}
                            />
                          )}
                        </div>

                        {boosts > 0 && <PostBoosts boosts={boosts} />}

                        {/* Action pill: stored reaction chips stay visible; actions expand on hover */}
                        <div className='group/actions flex items-center gap-1'>
                          <ActionPill
                            sticky={hasReactions}
                            hoverGroup='card'
                            expandWidth={300}
                            emptyReveal='max-width'
                            className={hasReactions ? undefined : HOLD_OPEN}
                          >
                            {hasReactions && (
                              <ActionPillSticky
                                onClick={(e) => {
                                  e.preventDefault()
                                  e.stopPropagation()
                                }}
                              >
                                <ReactionBar
                                  counts={post.reactions}
                                  activeReaction={post.userReaction}
                                  onSelect={(reaction) =>
                                    onPostReaction(
                                      post.feedId,
                                      post.id,
                                      reaction
                                    )
                                  }
                                  showButton={false}
                                  showCounts={true}
                                />
                              </ActionPillSticky>
                            )}

                            <ActionPillActions
                              className={hasReactions ? HOLD_OPEN : undefined}
                            >
                              <div
                                onClick={(e) => {
                                  e.preventDefault()
                                  e.stopPropagation()
                                }}
                              >
                                <ReactionBar
                                  counts={post.reactions}
                                  activeReaction={post.userReaction}
                                  onSelect={(reaction) =>
                                    onPostReaction(
                                      post.feedId,
                                      post.id,
                                      reaction
                                    )
                                  }
                                  showButton={
                                    !readOnly &&
                                    (usePerPostPermissions
                                      ? post.isOwner ||
                                        post.permissions?.react ||
                                        post.permissions?.comment ||
                                        !post.permissions
                                      : canReact)
                                  }
                                  showCounts={false}
                                  variant='ghost'
                                  buttonClassName='size-7 justify-center rounded-full p-0 text-muted-foreground hover:text-foreground hover:bg-foreground/10'
                                />
                              </div>

                              {/* Comment/Reply Button */}
                              {!readOnly &&
                                (usePerPostPermissions
                                  ? post.isOwner ||
                                    post.permissions?.comment ||
                                    !post.permissions
                                  : canComment) && (
                                  <Tooltip>
                                    <TooltipTrigger asChild>
                                      <Button
                                        type='button'
                                        variant='ghost'
                                        size='icon'
                                        className='text-muted-foreground hover:text-foreground hover:bg-foreground/10 size-7 rounded-full'
                                        aria-label={t`Comment`}
                                        onClick={(e) => {
                                          e.preventDefault()
                                          e.stopPropagation()
                                          // Closing goes through the same guard
                                          // as Escape and Cancel, so a draft is
                                          // never dropped without asking.
                                          if (commentingOn === post.id) {
                                            requestCloseCommentBox()
                                            return
                                          }
                                          // Moving to another post's box drops
                                          // the open one, so it asks too.
                                          if (commentingOn) {
                                            pendingCommentSwitch.current =
                                              post.id
                                            requestCloseComment()
                                            return
                                          }
                                          openCommentBox(post.id)
                                        }}
                                      >
                                        <MessageSquare className='size-4' />
                                      </Button>
                                    </TooltipTrigger>
                                    <TooltipContent>{t`Comment`}</TooltipContent>
                                  </Tooltip>
                                )}

                              {/* After Comment, where each comment has its own Share. */}
                              {sharePost}
                            </ActionPillActions>
                          </ActionPill>
                          {savedOffered(isLoggedIn) && (
                            <SavedButton
                              post={post}
                              className='text-muted-foreground hover:bg-foreground/10 hover:text-foreground active:bg-interactive-active inline-flex size-7 items-center justify-center rounded-full transition-colors'
                            />
                          )}
                          {isLoggedIn &&
                            post.following !== undefined &&
                            onFollowChange && (
                              <Tooltip>
                                <TooltipTrigger asChild>
                                  <button
                                    type='button'
                                    aria-label={
                                      post.following
                                        ? t`Unfollow thread`
                                        : t`Follow thread`
                                    }
                                    aria-pressed={post.following}
                                    className='text-muted-foreground hover:bg-foreground/10 hover:text-foreground active:bg-interactive-active inline-flex size-7 items-center justify-center rounded-full transition-colors'
                                    onClick={(e) => {
                                      e.stopPropagation()
                                      onFollowChange(
                                        post.feedId,
                                        post.id,
                                        !post.following
                                      )
                                    }}
                                  >
                                    {post.following ? (
                                      <BellRing className='text-foreground size-4' />
                                    ) : (
                                      <Bell className='size-4' />
                                    )}
                                  </button>
                                </TooltipTrigger>
                                <TooltipContent>
                                  {post.following
                                    ? t`Unfollow thread`
                                    : t`Follow thread`}
                                </TooltipContent>
                              </Tooltip>
                            )}

                          {/* More options: Edit / Delete, then the post's copies */}
                          {(manage || links.length > 0) && (
                            <ActionPill
                              hoverGroup='card'
                              expandWidth={300}
                              emptyReveal='max-width'
                              className={HOLD_OPEN}
                            >
                              <DropdownMenu>
                                <DropdownMenuTrigger asChild>
                                  <Button
                                    type='button'
                                    variant='ghost'
                                    size='icon'
                                    className='text-muted-foreground hover:text-foreground hover:bg-foreground/10 size-7 rounded-full'
                                    aria-label={t`More options`}
                                    onClick={(e) => {
                                      e.preventDefault()
                                      e.stopPropagation()
                                    }}
                                  >
                                    <MoreHorizontal className='size-4' />
                                  </Button>
                                </DropdownMenuTrigger>
                                <DropdownMenuContent
                                  align='end'
                                  onClick={(e) => e.stopPropagation()}
                                >
                                  {manage && (
                                    <>
                                      <DropdownMenuItem
                                        onClick={(e) => {
                                          // Prevented, the menu stays open.
                                          e.stopPropagation()
                                          handleStartEdit(post)
                                        }}
                                      >
                                        <Pencil className='me-2 size-4' />
                                        <Trans>Edit post</Trans>
                                      </DropdownMenuItem>
                                      {isFeedOwner && (
                                        <DropdownMenuItem
                                          onClick={(e) => {
                                            // Prevented, the menu stays open.
                                            e.stopPropagation()
                                            void pinPost(post)
                                          }}
                                        >
                                          {post.pinned ? (
                                            <PinOff className='me-2 size-4' />
                                          ) : (
                                            <Pin className='me-2 size-4' />
                                          )}
                                          {post.pinned ? (
                                            <Trans>Unpin post</Trans>
                                          ) : (
                                            <Trans>Pin post</Trans>
                                          )}
                                        </DropdownMenuItem>
                                      )}
                                      {isFeedOwner &&
                                        post.remote &&
                                        post.authorId &&
                                        boostAccountFor(post) && (
                                          <DropdownMenuItem
                                            onClick={(e) => {
                                              // Prevented, the menu stays open.
                                              e.stopPropagation()
                                              void boostPost(post)
                                            }}
                                          >
                                            <Repeat2 className='me-2 size-4' />
                                            {isBoosted(post) ? (
                                              <Trans>Take the boost back</Trans>
                                            ) : (
                                              <Trans>
                                                Boost from{' '}
                                                {
                                                  boostAccountFor(post)
                                                    ?.identifier
                                                }
                                              </Trans>
                                            )}
                                          </DropdownMenuItem>
                                        )}
                                      <DropdownMenuItem
                                        onClick={(e) => {
                                          // Prevented, the menu stays open
                                          // behind the confirmation.
                                          e.stopPropagation()
                                          setDeletingPost({
                                            id: post.id,
                                            feedId: post.feedId,
                                          })
                                        }}
                                      >
                                        <Trash2 className='me-2 size-4' />
                                        <Trans>Delete post</Trans>
                                      </DropdownMenuItem>
                                    </>
                                  )}
                                  {links.map((copy) => (
                                    <DropdownMenuItem
                                      key={copy.address}
                                      asChild
                                    >
                                      <a
                                        href={safeHref(copy.url)}
                                        target='_blank'
                                        rel='noopener noreferrer'
                                      >
                                        <ExternalLink className='me-2 size-4' />
                                        <Trans>
                                          Open on {providerName(copy.network)}
                                        </Trans>
                                      </a>
                                    </DropdownMenuItem>
                                  ))}
                                </DropdownMenuContent>
                              </DropdownMenu>
                            </ActionPill>
                          )}
                        </div>
                      </div>
                    )
                  })()}

                {/* Expanded comment input */}
                {commentingOn === post.id && (
                  <div onClick={(e) => e.stopPropagation()}>
                    <CommentBox
                      value={commentDrafts[post.id] ?? ''}
                      onValueChange={(value) => onDraftChange(post.id, value)}
                      // The draft's picks, held with it: switching to another
                      // post and back keeps them, and the send names them.
                      picked={
                        onPicksChange
                          ? (commentPicks?.[post.id] ?? NO_PICKS)
                          : undefined
                      }
                      onPickedChange={
                        onPicksChange
                          ? (picked) => onPicksChange(post.id, picked)
                          : undefined
                      }
                      onSubmit={(body, files, mentions) =>
                        submitComment(
                          post.feedId,
                          post.id,
                          body,
                          files,
                          mentions
                        )
                      }
                      onClose={requestCloseCommentBox}
                      onFilesChange={setCommentFileCount}
                      onSearchPeople={(q) =>
                        feedsApi.searchMembers(post.feedId, q)
                      }
                      progress={commentProgress}
                      placeholder={t`Leave a comment`}
                      textareaClassName='rounded-[8px] text-sm'
                      autoFocus
                    />
                  </div>
                )}

                {/* Comments */}
                {post.comments.length > 0 && (
                  <div
                    className='border-t pt-3'
                    onClick={(e) => e.stopPropagation()}
                  >
                    <PostCommentsList {...thread} />
                  </div>
                )}
              </div>
            </div>
          </Card>
        )

        return (
          <div
            key={post.id}
            data-post-id={post.id}
            data-feed-id={post.feedFingerprint ?? post.feedId}
            data-read={post.read ? '1' : '0'}
            ref={(el) => {
              if (observePost && el) observePost(el)
            }}
          >
            {cardContent}
          </div>
        )
      })}

      {/* Delete post confirmation dialog */}
      <ConfirmDialog
        open={!!deletingPost}
        onOpenChange={(open) => !open && setDeletingPost(null)}
        title={t`Delete post`}
        desc={t`Are you sure you want to delete this post? This will also delete all comments on this post. This action cannot be undone.`}
        confirmText={t`Delete`}
        icon={<Trash2 className='size-4' />}
        destructive={true}
        handleConfirm={() => {
          if (deletingPost) {
            onDeletePost?.(deletingPost.feedId, deletingPost.id)
            setDeletingPost(null)
          }
        }}
      />

      {/* Place picker for editing */}
      <PlacePicker
        open={editPlacePickerOpen}
        onOpenChange={setEditPlacePickerOpen}
        onSelect={(place: PlaceData) => {
          if (editingPost) {
            // Checkin and travelling are mutually exclusive
            const { travelling, ...rest } = editingPost.data
            setEditingPost({
              ...editingPost,
              data: { ...rest, checkin: place },
            })
          }
          setEditPlacePickerOpen(false)
        }}
        title={t`Check in`}
      />

      {/* Travelling picker for editing */}
      <TravellingPicker
        open={editTravellingPickerOpen}
        onOpenChange={setEditTravellingPickerOpen}
        onSelect={(origin: PlaceData, destination: PlaceData) => {
          if (editingPost) {
            // Checkin and travelling are mutually exclusive
            const { checkin, ...rest } = editingPost.data
            setEditingPost({
              ...editingPost,
              data: { ...rest, travelling: { origin, destination } },
            })
          }
          setEditTravellingPickerOpen(false)
        }}
      />

      {commentDiscardDialog}
      {replySwitchDialog}
      {editDiscardDialog}
    </div>
  )
}
