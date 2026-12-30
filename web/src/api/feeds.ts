// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
/* eslint-disable lingui/no-unlocalized-strings -- internal API context strings, not user-facing */
import type {
  CreateCommentRequest,
  CreateCommentResponse,
  CreateFeedRequest,
  CreateFeedResponse,
  CreatePostRequest,
  CreatePostResponse,
  DeleteCommentResponse,
  DeleteFeedResponse,
  DeletePostResponse,
  EditCommentResponse,
  EditPostRequest,
  EditPostResponse,
  FindFeedsResponse,
  ProbeFeedParams,
  ProbeFeedResponse,
  ReactToCommentResponse,
  ReactToPostResponse,
  SearchFeedsParams,
  SearchFeedsResponse,
  SubscribeFeedResponse,
  UnsubscribeFeedResponse,
  ViewFeedParams,
  ViewFeedResponse,
  Source,
} from '@/types'
import type {
  BackupsResponse,
  Filter,
  ImportFollowsResponse,
  ImportResponse,
  Lookup,
  Person,
  PublishAccount,
  PublishResponse,
  PublishSetResponse,
  SourceState,
  WaitingServer,
} from '@/types/feeds'
import type { PostCopy, PostFeatures } from '@/types/posts'
import {
  requestHelpers,
  createAppClient,
  getAppPath,
  shellSaveBlob,
  STALL,
  toast,
  type PostPoll,
  type TransferProgress,
} from '@mochi/web'
import endpoints from '@/api/endpoints'

const client = createAppClient({ appName: 'feeds' })

// What an edit's copies on other networks went without, a line each, worded
// by the server in the user's language. The edit is made either way.
function sayUnsent(unsent?: string[]) {
  for (const line of unsent ?? []) {
    toast.warning(line)
  }
}

type DataEnvelope<T> = { data: T }
type MaybeWrapped<T> = T | DataEnvelope<T>

// A vote's answer: the poll as it now stands, and the options voted for.
interface PollVoteResponse {
  post: string
  poll?: PostPoll
  voted: number[]
}

const devConsole = globalThis.console

const isRecord = (value: unknown): value is Record<string, unknown> =>
  Boolean(value) && typeof value === 'object'

const hasDataProperty = <T>(value: unknown): value is DataEnvelope<T> =>
  isRecord(value) && 'data' in value

const logUnexpectedStructure = (context: string, payload: unknown) => {
  if (import.meta.env.DEV) {
    devConsole?.warn?.(`[API] ${context} response shape unexpected`, payload)
  }
}

export const toDataResponse = <T>(
  payload: MaybeWrapped<T>,
  context: string
): DataEnvelope<T> => {
  if (hasDataProperty<T>(payload)) {
    return { data: payload.data }
  }

  logUnexpectedStructure(context, payload)
  return { data: payload as T }
}

const omitUndefined = (
  params?: Record<string, string | undefined>
): Record<string, string> | undefined => {
  if (!params) {
    return undefined
  }

  const entries = Object.entries(params).filter(
    ([, value]) => value !== undefined
  ) as Array<[string, string]>

  if (entries.length === 0) {
    return undefined
  }

  return Object.fromEntries(entries)
}

const getAppRootEndpoint = (path: string): string => {
  const normalizedPath = path.startsWith('/') ? path : `/${path}`
  const appPath = getAppPath()
  return `${appPath}${normalizedPath}` || normalizedPath
}

const viewFeed = async (params?: ViewFeedParams): Promise<ViewFeedResponse> => {
  // Get posts for a specific feed or all posts
  const endpoint = params?.feed
    ? endpoints.feeds.posts(params.feed)
    : endpoints.feeds.info

  const response = await client.get<
    ViewFeedResponse | ViewFeedResponse['data']
  >(endpoint, {
    params: omitUndefined({
      post: params?.post,
      before: params?.before?.toString(),
      limit: params?.limit?.toString(),
      sort: params?.sort,
      tag: params?.tag,
    }),
  })

  return toDataResponse<ViewFeedResponse['data']>(response, 'view feeds')
}

interface GetFeedParams {
  limit?: number
  before?: number
  cursor?: string // Where the page resumes, as the server's last page gave it
  server?: string // For remote feeds not stored locally
  sort?: string
  tag?: string
  unread?: string
  local?: string // '1': only a feed held here; one held elsewhere is not found
}

const getFeed = async (
  feedId: string,
  params?: GetFeedParams
): Promise<ViewFeedResponse> => {
  const response = await client.get<
    ViewFeedResponse | ViewFeedResponse['data']
  >(endpoints.feeds.posts(feedId), {
    params: omitUndefined({
      limit: params?.limit?.toString(),
      before: params?.before?.toString(),
      cursor: params?.cursor,
      server: params?.server,
      sort: params?.sort,
      tag: params?.tag,
      unread: params?.unread,
      local: params?.local,
    }),
  })

  return toDataResponse<ViewFeedResponse['data']>(response, 'view feed')
}

// "All feeds" aggregate — posts merged across every subscribed feed in one
// server query, paginated by the same cursors as a single feed.
const getAllFeeds = async (
  params?: GetFeedParams
): Promise<ViewFeedResponse> => {
  const response = await client.get<
    ViewFeedResponse | ViewFeedResponse['data']
  >(endpoints.feeds.allPosts, {
    params: omitUndefined({
      limit: params?.limit?.toString(),
      before: params?.before?.toString(),
      cursor: params?.cursor,
      sort: params?.sort,
      tag: params?.tag,
      unread: params?.unread,
    }),
  })

  return toDataResponse<ViewFeedResponse['data']>(response, 'view all feeds')
}

const getFeedInfo = async (feedId: string): Promise<ViewFeedResponse> => {
  const response = await client.get<
    ViewFeedResponse | ViewFeedResponse['data']
  >(endpoints.feeds.entityInfo(feedId))

  return toDataResponse<ViewFeedResponse['data']>(response, 'get feed info')
}

const createFeed = async (
  payload: CreateFeedRequest
): Promise<CreateFeedResponse> => {
  const body: Record<string, string> = {
    name: payload.name,
    privacy: payload.privacy,
  }
  if (payload.memories === false) {
    body.memories = 'false'
  }

  const response = await client.post<
    CreateFeedResponse | CreateFeedResponse['data'],
    Record<string, string>
  >(endpoints.feeds.create, body)

  return toDataResponse<CreateFeedResponse['data']>(response, 'create feed')
}

const getFindFeeds = async (): Promise<FindFeedsResponse> => {
  const response = await client.get<
    FindFeedsResponse | FindFeedsResponse['data']
  >(endpoints.feeds.info)

  return toDataResponse<FindFeedsResponse['data']>(response, 'find feeds')
}

const searchFeeds = async (
  params: SearchFeedsParams
): Promise<SearchFeedsResponse> => {
  const response = await client.get<
    SearchFeedsResponse | SearchFeedsResponse['data']
  >(endpoints.feeds.search, {
    params: { search: params.search },
  })

  return toDataResponse<SearchFeedsResponse['data']>(response, 'search feeds')
}

const probeFeed = async (
  params: ProbeFeedParams
): Promise<ProbeFeedResponse> => {
  const response = await client.get<
    ProbeFeedResponse | ProbeFeedResponse['data']
  >(endpoints.feeds.probe, {
    params: { url: params.url },
  })

  return toDataResponse<ProbeFeedResponse['data']>(response, 'probe feed')
}

// Recommended feed from recommendations service
export interface RecommendedFeed {
  id: string
  name: string
  blurb: string
  fingerprint: string
  server: string
}

interface RecommendationsResponse {
  data: {
    feeds: RecommendedFeed[]
  }
}

const getRecommendations = async (): Promise<RecommendationsResponse> => {
  const response = await client.get<
    RecommendationsResponse | RecommendationsResponse['data']
  >(endpoints.feeds.recommendations)

  return toDataResponse<RecommendationsResponse['data']>(
    response,
    'get recommendations'
  )
}

// Produce a mochi://<peer>/<feed> invite link for a feed the caller owns.
type ShareData = { link: string; peer: string; feed: string }
const shareFeed = async (feedId: string): Promise<{ data: ShareData }> => {
  const response = await client.post<
    ShareData | { data: ShareData },
    Record<string, never>
  >(endpoints.feeds.share(feedId), {})
  return toDataResponse<ShareData>(response, 'share feed')
}

const subscribeToFeed = async (
  feedId: string,
  server?: string,
  peer?: string
): Promise<SubscribeFeedResponse> => {
  const response = await client.post<
    SubscribeFeedResponse | SubscribeFeedResponse['data'],
    { feed: string; server?: string; peer?: string }
  >(endpoints.feeds.subscribe, { feed: feedId, server, peer })

  return toDataResponse<SubscribeFeedResponse['data']>(
    response,
    'subscribe to feed'
  )
}

const unsubscribeFromFeed = async (
  feedId: string
): Promise<UnsubscribeFeedResponse> => {
  const response = await client.post<
    UnsubscribeFeedResponse | UnsubscribeFeedResponse['data'],
    { feed: string }
  >(endpoints.feeds.unsubscribe, { feed: feedId })

  return toDataResponse<UnsubscribeFeedResponse['data']>(
    response,
    'unsubscribe from feed'
  )
}

const deleteFeed = async (feedId: string): Promise<DeleteFeedResponse> => {
  const response = await client.post<
    DeleteFeedResponse | DeleteFeedResponse['data'],
    { feed: string }
  >(endpoints.feeds.delete(feedId), { feed: feedId })

  return toDataResponse<DeleteFeedResponse['data']>(response, 'delete feed')
}

interface RenameFeedResponse {
  data: { success: boolean }
}

const renameFeed = async (
  feedId: string,
  name: string
): Promise<RenameFeedResponse> => {
  const response = await client.post<
    RenameFeedResponse | RenameFeedResponse['data'],
    { feed: string; name: string }
  >(endpoints.feeds.rename(feedId), { feed: feedId, name })

  return toDataResponse<RenameFeedResponse['data']>(response, 'rename feed')
}

// A feed made public or private after it is made: only a public feed is
// listed in the directory, viewed by anyone, and published to other networks.
const setFeedPrivacy = async (
  feedId: string,
  privacy: 'public' | 'private'
): Promise<{ privacy: string }> => {
  const response = await client.post<
    { data: { privacy: string } } | { privacy: string },
    { feed: string; privacy: string }
  >(endpoints.feeds.privacy(feedId), { feed: feedId, privacy })
  return toDataResponse<{ privacy: string }>(response, 'set feed privacy').data
}

// A post's features as the form carries them (phase 17): each only when the
// composer set it, so an edit that says nothing leaves the post's own.
function appendFeatures(formData: FormData, features?: PostFeatures) {
  if (!features) return
  if (features.visibility) formData.append('visibility', features.visibility)
  if (features.warning !== undefined)
    formData.append('warning', features.warning)
  if (features.sensitive !== undefined)
    formData.append('sensitive', features.sensitive ? 'true' : 'false')
  if (features.language) formData.append('language', features.language)
}

// Pin a post of a feed the user owns, or unpin it.
const pinPost = async (
  feedId: string,
  postId: string,
  pinned: boolean
): Promise<{ post: string; pinned: number }> => {
  const response = await client.post<
    MaybeWrapped<{ post: string; pinned: number }>,
    { feed: string; post: string }
  >(
    pinned
      ? endpoints.feeds.post.pin(feedId, postId)
      : endpoints.feeds.post.unpin(feedId, postId),
    { feed: feedId, post: postId }
  )
  return toDataResponse<{ post: string; pinned: number }>(response, 'pin post')
    .data
}

// Vote in a post's poll: the chosen options, by index.
const votePoll = async (
  feedId: string,
  postId: string,
  options: number[]
): Promise<PollVoteResponse> => {
  const formData = new FormData()
  formData.append('feed', feedId)
  formData.append('post', postId)
  for (const option of options) formData.append('option', String(option))
  const response = await client.post<MaybeWrapped<PollVoteResponse>, FormData>(
    endpoints.feeds.post.vote(feedId, postId),
    formData,
    { headers: { 'Content-Type': undefined } }
  )
  return toDataResponse<PollVoteResponse>(response, 'vote').data
}

// Boost a post from another network from one of the owner's hosted accounts,
// or take the boost back.
const boostPost = async (
  feedId: string,
  postId: string,
  account: string,
  boosted: boolean
): Promise<{ copies: PostCopy[] }> => {
  const response = await client.post<
    MaybeWrapped<{ copies: PostCopy[] }>,
    { feed: string; post: string; account: string }
  >(
    boosted
      ? endpoints.feeds.post.boost(feedId, postId)
      : endpoints.feeds.post.unboost(feedId, postId),
    { feed: feedId, post: postId, account }
  )
  return toDataResponse<{ copies: PostCopy[] }>(response, 'boost post').data
}

// Keyword filters on a feed.
const getFilters = async (feedId: string): Promise<{ filters: Filter[] }> => {
  const response = await client.get<MaybeWrapped<{ filters: Filter[] }>>(
    endpoints.feeds.filters(feedId),
    { params: { feed: feedId } }
  )
  return toDataResponse<{ filters: Filter[] }>(response, 'filters').data
}

const addFilter = async (
  feedId: string,
  phrase: string
): Promise<{ filters: Filter[] }> => {
  const response = await client.post<
    MaybeWrapped<{ filters: Filter[] }>,
    { feed: string; phrase: string }
  >(endpoints.feeds.filtersAdd(feedId), { feed: feedId, phrase })
  return toDataResponse<{ filters: Filter[] }>(response, 'add filter').data
}

const removeFilter = async (
  feedId: string,
  filter: string
): Promise<{ filters: Filter[] }> => {
  const response = await client.post<
    MaybeWrapped<{ filters: Filter[] }>,
    { feed: string; filter: string }
  >(endpoints.feeds.filtersRemove(feedId), { feed: feedId, filter })
  return toDataResponse<{ filters: Filter[] }>(response, 'remove filter').data
}

// Follow everyone in a Mastodon export of follows (following_accounts.csv)
// into the feed, as sources.
const importFollows = async (
  feedId: string,
  addresses: string,
  account?: string
): Promise<ImportFollowsResponse> => {
  // No limit of the client's own: the server works within its budget, books
  // the rest and always answers, and a limit shorter than its budget reported
  // a failure for an import that went on to finish.
  const response = await client.post<
    MaybeWrapped<ImportFollowsResponse>,
    Record<string, string>
  >(
    endpoints.feeds.sourcesImport(feedId),
    { feed: feedId, addresses, ...(account ? { account } : {}) },
    { timeout: 0 }
  )
  return toDataResponse<ImportFollowsResponse>(response, 'import follows').data
}

// The user's contacts with a handle on another network, to follow.
const people = async (): Promise<{ people: Person[] }> => {
  const response = await client.get<MaybeWrapped<{ people: Person[] }>>(
    endpoints.feeds.people
  )
  return toDataResponse<{ people: Person[] }>(response, 'people').data
}

const createPost = async (
  payload: CreatePostRequest,
  onProgress?: (event: TransferProgress) => void
): Promise<CreatePostResponse> => {
  const formData = new FormData()
  formData.append('feed', payload.feed)
  formData.append('body', payload.body)

  // Add optional data as JSON
  if (payload.data && Object.keys(payload.data).length > 0) {
    formData.append('data', JSON.stringify(payload.data))
  }

  // Spec uses 'files' as array field name
  if (payload.files && payload.files.length > 0) {
    for (const file of payload.files) {
      formData.append('files', file)
    }
    // Per-file captions, aligned with the files' order
    if (payload.captions?.some((caption) => caption)) {
      formData.append('captions', JSON.stringify(payload.captions))
    }
  }
  if (payload.accounts) {
    formData.append('accounts', JSON.stringify(payload.accounts))
  }
  appendFeatures(formData, payload.features)
  if (payload.poll) {
    formData.append('poll', JSON.stringify(payload.poll))
  }
  // The people picked in the body, by id (as a comment sends them).
  if (payload.mentions) {
    formData.append('mentions', JSON.stringify(payload.mentions))
  }
  if (payload.id) {
    formData.append('id', payload.id)
  }

  // Safe to send again under its id, so its answer is waited for no longer
  // than a connection gone silent deserves.
  const response = await client.post<
    CreatePostResponse | CreatePostResponse['data'],
    FormData
  >(endpoints.feeds.post.create(payload.feed), formData, {
    headers: {
      'Content-Type': undefined,
    },
    timeout: 0,
    idle: STALL,
    answer: payload.id ? STALL : undefined,
    onUploadProgress: onProgress,
  })

  // The post's copies on other networks are made after this answer; what
  // they went without is on the post (publishing) and in a notification.
  return toDataResponse<CreatePostResponse['data']>(response, 'create post')
}

const reactToPost = async (
  feedId: string,
  postId: string,
  reaction: string
): Promise<ReactToPostResponse> => {
  const response = await client.post<
    ReactToPostResponse | ReactToPostResponse['data'],
    { feed: string; post: string; reaction: string }
  >(endpoints.feeds.post.react(feedId, postId), {
    feed: feedId,
    post: postId,
    reaction: reaction || 'none', // Send "none" to remove reaction
  })

  return toDataResponse<ReactToPostResponse['data']>(response, 'react to post')
}

const editPost = async (
  payload: EditPostRequest,
  onProgress?: (event: TransferProgress) => void
): Promise<EditPostResponse> => {
  const formData = new FormData()
  formData.append('feed', payload.feed)
  formData.append('post', payload.post)
  formData.append('body', payload.body)

  // Add optional data as JSON (checkin, travelling)
  if (payload.data && Object.keys(payload.data).length > 0) {
    formData.append('data', JSON.stringify(payload.data))
  }

  // Order list (existing IDs and "new:N" placeholders for new files), sent as
  // one JSON array so that an empty list - every attachment removed - still
  // reaches the server
  if (payload.order) {
    formData.append('order', JSON.stringify(payload.order))
  }

  // New files to add
  if (payload.files && payload.files.length > 0) {
    for (const file of payload.files) {
      formData.append('files', file)
    }
  }

  // Caption edits, keyed by attachment id or "new:N" placeholder
  if (payload.captions && Object.keys(payload.captions).length > 0) {
    formData.append('captions', JSON.stringify(payload.captions))
  }
  appendFeatures(formData, payload.features)

  const response = await client.post<
    EditPostResponse | EditPostResponse['data'],
    FormData
  >(endpoints.feeds.post.edit(payload.feed, payload.post), formData, {
    headers: {
      'Content-Type': undefined,
    },
    timeout: 0,
    idle: STALL,
    // An edit is the same however often it is sent: one with no new files,
    // whose answer does not come, is given up on and can be sent again.
    answer: payload.files?.length ? undefined : STALL,
    onUploadProgress: onProgress,
  })

  const edited = toDataResponse<EditPostResponse['data']>(response, 'edit post')
  sayUnsent(edited.data?.unsent)
  return edited
}

const deletePost = async (
  feedId: string,
  postId: string
): Promise<DeletePostResponse> => {
  const response = await client.post<
    DeletePostResponse | DeletePostResponse['data'],
    { feed: string; post: string }
  >(endpoints.feeds.post.delete(feedId, postId), {
    feed: feedId,
    post: postId,
  })

  return toDataResponse<DeletePostResponse['data']>(response, 'delete post')
}

const createComment = async (
  payload: CreateCommentRequest,
  onProgress?: (event: TransferProgress) => void
): Promise<CreateCommentResponse> => {
  // Spec requires multipart/form-data
  const formData = new FormData()
  formData.append('feed', payload.feed)
  formData.append('post', payload.post)
  formData.append('body', payload.body)
  if (payload.parent) {
    formData.append('parent', payload.parent)
  }
  if (payload.id) {
    formData.append('id', payload.id)
  }
  if (payload.attachment) {
    formData.append('attachment', payload.attachment)
  }
  if (payload.files) {
    for (const file of payload.files) {
      formData.append('files', file)
    }
  }
  // The people picked in the composer, by id: the server tells them, not
  // whoever shares their name. An empty list is sent too: it names no one.
  if (payload.mentions) {
    formData.append('mentions', JSON.stringify(payload.mentions))
  }

  const response = await client.post<
    CreateCommentResponse | CreateCommentResponse['data'],
    FormData
  >(endpoints.feeds.comment.create(payload.feed, payload.post), formData, {
    timeout: 0,
    idle: STALL,
    // Safe to send again under its id (see createPost).
    answer: payload.id ? STALL : undefined,
    onUploadProgress: onProgress,
  })

  return toDataResponse<CreateCommentResponse['data']>(
    response,
    'create comment'
  )
}

const reactToComment = async (
  feedId: string,
  postId: string,
  commentId: string,
  reaction: string
): Promise<ReactToCommentResponse> => {
  const response = await client.post<
    ReactToCommentResponse | ReactToCommentResponse['data'],
    { feed: string; comment: string; reaction: string }
  >(endpoints.feeds.comment.react(feedId, postId), {
    feed: feedId,
    comment: commentId,
    reaction: reaction || 'none', // Send "none" to remove reaction
  })

  return toDataResponse<ReactToCommentResponse['data']>(
    response,
    'react to comment'
  )
}

const editComment = async (
  feedId: string,
  postId: string,
  commentId: string,
  body: string,
  mentions?: string[]
): Promise<EditCommentResponse> => {
  const response = await client.post<
    EditCommentResponse | EditCommentResponse['data'],
    {
      feed: string
      post: string
      comment: string
      body: string
      mentions?: string
    }
  >(endpoints.feeds.comment.edit(feedId, postId, commentId), {
    feed: feedId,
    post: postId,
    comment: commentId,
    body,
    // The people the edit picked, by id: the server tells those it newly
    // mentions.
    ...(mentions ? { mentions: JSON.stringify(mentions) } : {}),
  })

  return toDataResponse<EditCommentResponse['data']>(response, 'edit comment')
}

const deleteComment = async (
  feedId: string,
  postId: string,
  commentId: string
): Promise<DeleteCommentResponse> => {
  const response = await client.post<
    DeleteCommentResponse | DeleteCommentResponse['data'],
    { feed: string; post: string; comment: string }
  >(endpoints.feeds.comment.delete(feedId, postId, commentId), {
    feed: feedId,
    post: postId,
    comment: commentId,
  })

  return toDataResponse<DeleteCommentResponse['data']>(
    response,
    'delete comment'
  )
}

// Access control types
export interface AccessRule {
  id: number
  subject: string
  name?: string // Resolved name for entity subjects
  resource: string
  operation: string
  grant: number // 1 = allow, 0 = deny
  granter: string
  created: number
  owner?: boolean // True if this rule is for the resource owner
}

interface AccessListResponse {
  data: { rules: AccessRule[] }
}

interface AccessModifyResponse {
  data: { success: boolean }
}

const getAccessRules = async (feedId: string): Promise<AccessListResponse> => {
  const response = await client.get<
    AccessListResponse | AccessListResponse['data']
  >(endpoints.feeds.access(feedId))

  return toDataResponse<AccessListResponse['data']>(
    response,
    'list access rules'
  )
}

// Set access level for a subject
// Levels: comment (can comment, react, view), react (can react, view),
//         view (can view only), none (explicitly blocked)
const setAccessLevel = async (
  feedId: string,
  subject: string,
  level: string
): Promise<AccessModifyResponse> => {
  const response = await client.post<
    AccessModifyResponse | AccessModifyResponse['data'],
    { feed: string; subject: string; level: string }
  >(endpoints.feeds.accessSet(feedId), { feed: feedId, subject, level })

  return toDataResponse<AccessModifyResponse['data']>(
    response,
    'set access level'
  )
}

// Revoke all access for a subject (removes them from the access list)
const revokeAccess = async (
  feedId: string,
  subject: string
): Promise<AccessModifyResponse> => {
  const response = await client.post<
    AccessModifyResponse | AccessModifyResponse['data'],
    { feed: string; subject: string }
  >(endpoints.feeds.accessRevoke(feedId), { feed: feedId, subject })

  return toDataResponse<AccessModifyResponse['data']>(response, 'revoke access')
}

// Subscribers of a feed the caller manages
interface FeedSubscriber {
  id: string
  name: string
}

interface SubscriberListResponse {
  data: { members: FeedSubscriber[] }
}

const listMembers = async (feedId: string): Promise<SubscriberListResponse> => {
  const response = await client.get<
    SubscriberListResponse | SubscriberListResponse['data']
  >(endpoints.feeds.members(feedId))

  return toDataResponse<SubscriberListResponse['data']>(
    response,
    'list subscribers'
  )
}

// Remove a subscriber: drops their row, reactions and replay record, revokes
// their access, and tells their server. Not the same as revokeAccess.
const removeMember = async (
  feedId: string,
  member: string
): Promise<AccessModifyResponse> => {
  const response = await client.post<
    AccessModifyResponse | AccessModifyResponse['data'],
    { feed: string; member: string }
  >(endpoints.feeds.membersRemove(feedId), { feed: feedId, member })

  return toDataResponse<AccessModifyResponse['data']>(
    response,
    'remove subscriber'
  )
}

// User search result from People app
interface UserSearchResult {
  id: string
  name: string
}

interface UserSearchResponse {
  results: UserSearchResult[]
}

// Group from People app
interface Group {
  id: string
  name: string
  description?: string
}

interface GroupListResponse {
  groups: Group[]
}

// Search local users: the feeds app's own action, which asks people.
const searchUsers = async (query: string): Promise<UserSearchResponse> => {
  const formData = new URLSearchParams()
  formData.append('search', query)

  return requestHelpers.post<UserSearchResponse>(
    getAppRootEndpoint(endpoints.users.search),
    formData.toString(),
    {
      headers: {
        'Content-Type': 'application/x-www-form-urlencoded',
      },
    }
  )
}

// Search subscribers of a specific feed (for @mention autocomplete)
const searchMembers = async (
  feedId: string,
  query: string
): Promise<Array<{ id: string; name: string }>> => {
  const formData = new URLSearchParams()
  formData.append('q', query)
  const result = await client.post<{
    data: { members: Array<{ id: string; name: string }> }
  }>(endpoints.feeds.memberSearch(feedId), formData.toString(), {
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  })
  return result.data.members
}

// List groups: the feeds app's own action, which asks people.
const listGroups = async (): Promise<GroupListResponse> => {
  return requestHelpers.get<GroupListResponse>(
    getAppRootEndpoint(endpoints.groups.list)
  )
}

// Source management types
interface SourcesListResponse {
  data: { sources: Source[]; waiting?: WaitingServer[] }
}

interface SourceAddResponse {
  data: { source: Source; ingested: number; suggested_credibility?: number }
}

interface SourceEditResponse {
  data: { ok: boolean }
}

interface SourceRemoveResponse {
  data: { success: boolean }
}

interface SourceFollowResponse {
  data: { state: SourceState }
}

interface SourcePollResponse {
  data: { fetched: number }
}

// The accounts on other networks a feed publishes to, and the copies there.
const getPublish = async (feedId: string): Promise<PublishResponse> =>
  client.get<PublishResponse>(endpoints.feeds.publish(feedId))

// Puts one account on the feed's publish list or takes it off, leaving the
// rest as the server holds it: two changes made at once cannot overwrite
// each other.
const setPublish = async (
  feedId: string,
  account: string,
  on: boolean
): Promise<PublishSetResponse> =>
  client.post<PublishSetResponse, { account: string; on: string }>(
    endpoints.feeds.publishSet(feedId),
    { account, on: on ? 'true' : 'false' }
  )

const forgetCopies = async (
  feedId: string,
  account: string
): Promise<{ deleted: number }> =>
  client.post<{ deleted: number }, { account: string }>(
    endpoints.feeds.publishForget(feedId),
    { account }
  )

// Publish the feed as a Bluesky custom feed from a hosted Bluesky account, or
// stop; answers the custom feeds the feed is published as, by account.
const setGenerator = async (
  feedId: string,
  account: string,
  on: boolean
): Promise<{ generators: Record<string, string> }> =>
  client.post<
    { generators: Record<string, string> },
    { account: string; on: string }
  >(endpoints.feeds.generatorSet(feedId), {
    account,
    on: on ? 'true' : 'false',
  })

// The networks the server hosts accounts on, which a search looks people up on.
const getNetworks = async (): Promise<{ networks: string[] }> =>
  client.get<{ networks: string[] }>(endpoints.feeds.networks)

// A handle or link looked up from search: a person, a community or a post on
// another network.
const lookup = async (query: string): Promise<Lookup> =>
  client.get<Lookup>(endpoints.feeds.lookup, { params: { query } })

// Where a visitor's own server follows one of the feed's hosted accounts: the
// page to send them to, from the handle they gave.
const follow = async (
  feedId: string,
  handle: string,
  account: string
): Promise<{ url: string }> =>
  client.post<{ url: string }, { handle: string; account: string }>(
    endpoints.feeds.follow(feedId),
    { handle, account }
  )

// The reply control of a public post: the visitor's own server's page for
// the post's copy on the fediverse.
const reply = async (
  feedId: string,
  postId: string,
  handle: string
): Promise<{ url: string }> =>
  client.post<{ url: string }, { post: string; handle: string }>(
    endpoints.feeds.reply(feedId),
    { post: postId, handle }
  )

// The owner blocks, mutes or reports the person behind a comment from
// another network.
const moderateComment = async (
  feedId: string,
  postId: string,
  commentId: string,
  action: 'block' | 'mute' | 'report',
  reason?: string
): Promise<void> => {
  await client.post(
    endpoints.feeds.comment[action](feedId, postId, commentId),
    reason === undefined ? {} : { reason }
  )
}

// The user's hosted fediverse accounts, which a person is followed and a post
// boosted through.
const hostedAccounts = async (): Promise<PublishAccount[]> => {
  const accounts = await client.post<PublishAccount[], { capability: string }>(
    endpoints.feeds.accounts,
    { capability: 'network' }
  )
  return (accounts ?? []).filter((a) => a.hosted && a.type === 'fediverse')
}

// The user's hosted accounts a post from another network is boosted from:
// the fediverse's and Bluesky's, one on the post's own network.
const boostAccounts = async (): Promise<PublishAccount[]> => {
  const accounts = await client.post<PublishAccount[], { capability: string }>(
    endpoints.feeds.accounts,
    { capability: 'network' }
  )
  return (accounts ?? []).filter(
    (a) => a.hosted && (a.type === 'fediverse' || a.type === 'bluesky')
  )
}

// The owner's accounts on Bluesky, hosted or linked, one of which reads a
// Bluesky custom feed or list for a feed (phase 19).
const blueskyAccounts = async (): Promise<PublishAccount[]> => {
  const accounts = await client.post<PublishAccount[], { capability: string }>(
    endpoints.feeds.accounts,
    { capability: 'network' }
  )
  return (accounts ?? []).filter((a) => a.type === 'bluesky')
}

const importAccount = async (
  feedId: string,
  account: string,
  kind: 'posts' | 'bookmarks' | 'follows'
): Promise<ImportResponse> =>
  // No limit of the client's own: the server works within its budget, books
  // the rest and always answers, and a limit shorter than its budget reported
  // a failure for an import that went on to finish.
  client.post<ImportResponse, { account: string; kind: string }>(
    endpoints.feeds.importAccount(feedId),
    { account, kind },
    { timeout: 0 }
  )

const getBackups = async (
  feedId: string,
  account: string
): Promise<BackupsResponse> =>
  client.get<BackupsResponse>(endpoints.feeds.backups(feedId), {
    params: { account },
  })

// Save one archive file: fetched through the app's own client, which sends
// its token to the action's own address, and handed to the shell to save,
// since a plain link carries no token and a sandboxed page cannot save a
// file itself. False when it could not be saved.
const downloadBackup = async (
  feedId: string,
  account: string,
  name: string
): Promise<boolean> => {
  const blob = await client.get<Blob>(endpoints.feeds.backupFile(feedId), {
    params: { account, name },
    responseType: 'blob',
    // A large archive takes longer than the client's own 30 seconds.
    timeout: 0,
  })
  return shellSaveBlob(blob, name)
}

// Add the people of the feed's imports who waited on a server, once the
// user has let the app read it.
const allowWaiting = async (
  feedId: string,
  server: string
): Promise<ImportResponse> => {
  // No limit of the client's own: the server works within its budget, books
  // the rest and always answers, and a limit shorter than its budget reported
  // a failure for an import that went on to finish.
  const response = await client.post<
    MaybeWrapped<ImportResponse>,
    { feed: string; server: string }
  >(
    endpoints.feeds.sourcesAllow(feedId),
    { feed: feedId, server },
    { timeout: 0 }
  )
  return toDataResponse<ImportResponse>(response, 'allow server').data
}

const getSources = async (feedId: string): Promise<SourcesListResponse> => {
  const response = await client.get<
    SourcesListResponse | SourcesListResponse['data']
  >(endpoints.feeds.sources(feedId))

  return toDataResponse<SourcesListResponse['data']>(response, 'list sources')
}

const addSource = async (
  feedId: string,
  type: string,
  url: string,
  name?: string,
  server?: string,
  account?: string
): Promise<SourceAddResponse> => {
  const payload: Record<string, string> = { feed: feedId, type, url }
  if (name) payload.name = name
  if (server) payload.server = server
  // The hosted account a person on the fediverse is followed through.
  if (account) payload.account = account

  // No limit of the client's own: adding fetches the source, which the server
  // bounds and always answers, and a limit shorter than its slowest fetch
  // reported a failure for a source that was added.
  const response = await client.post<
    SourceAddResponse | SourceAddResponse['data'],
    Record<string, string>
  >(endpoints.feeds.sourcesAdd(feedId), payload, { timeout: 0 })

  return toDataResponse<SourceAddResponse['data']>(response, 'add source')
}

const editSource = async (
  feedId: string,
  sourceId: string,
  fields: { name?: string; credibility?: number; transform?: string }
): Promise<SourceEditResponse> => {
  const payload: Record<string, string> = { feed: feedId, source: sourceId }
  if (fields.name !== undefined) payload.name = fields.name
  if (fields.credibility !== undefined)
    payload.credibility = String(fields.credibility)
  if (fields.transform !== undefined) payload.transform = fields.transform

  const response = await client.post<
    SourceEditResponse | SourceEditResponse['data'],
    Record<string, string>
  >(endpoints.feeds.sourcesEdit(feedId), payload)

  return toDataResponse<SourceEditResponse['data']>(response, 'edit source')
}

const removeSource = async (
  feedId: string,
  sourceId: string,
  deletePosts?: boolean
): Promise<SourceRemoveResponse> => {
  const payload: Record<string, string> = { feed: feedId, source: sourceId }
  if (deletePosts) payload.delete_posts = 'true'

  const response = await client.post<
    SourceRemoveResponse | SourceRemoveResponse['data'],
    Record<string, string>
  >(endpoints.feeds.sourcesRemove(feedId), payload)

  return toDataResponse<SourceRemoveResponse['data']>(response, 'remove source')
}

const pollSource = async (
  feedId: string,
  sourceId?: string
): Promise<SourcePollResponse> => {
  const payload: Record<string, string> = { feed: feedId }
  if (sourceId) payload.source = sourceId

  const response = await client.post<
    SourcePollResponse | SourcePollResponse['data'],
    Record<string, string>
  >(endpoints.feeds.sourcesPoll(feedId), payload)

  return toDataResponse<SourcePollResponse['data']>(response, 'poll source')
}

// Follow a followed source's person again where the follow is gone.
const followSource = async (
  feedId: string,
  sourceId: string
): Promise<SourceFollowResponse> => {
  const response = await client.post<
    SourceFollowResponse | SourceFollowResponse['data'],
    Record<string, string>
  >(endpoints.feeds.sourcesFollow(feedId), { feed: feedId, source: sourceId })

  return toDataResponse<SourceFollowResponse['data']>(response, 'follow source')
}

const getPostImage = async (
  feedId: string,
  postId: string
): Promise<string> => {
  const response = await client.get<{ data: { image: string } }>(
    endpoints.feeds.post.image(feedId, postId)
  )
  return toDataResponse<{ image: string }>(response, 'get post image').data
    .image
}

const postsRead = async (feedId: string, postIds: string[]): Promise<void> => {
  const formData = new URLSearchParams()
  for (const id of postIds) {
    formData.append('post', id)
  }
  await client.post(endpoints.feeds.postsRead(feedId), formData.toString(), {
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  })
}

const readAll = async (feedId: string): Promise<{ read: number }> => {
  const response = await client.post<{ data: { ok: boolean; read: number } }>(
    endpoints.feeds.readAll(feedId),
    { feed: feedId }
  )
  return toDataResponse<{ ok: boolean; read: number }>(response, 'read all')
    .data
}

// Mark every subscribed/owned feed read in a single class-level request, rather
// than one entity-scoped read-all per feed.
const readAllAggregate = async (): Promise<{ read: number }> => {
  const response = await client.post<{ data: { ok: boolean; read: number } }>(
    endpoints.feeds.readAllAggregate,
    {}
  )
  return toDataResponse<{ ok: boolean; read: number }>(
    response,
    'read all feeds'
  ).data
}

const getRssToken = async (
  entity: string,
  mode: 'posts' | 'all'
): Promise<{ token: string }> => {
  const response = await client.post<{ data: { token: string } }>(
    endpoints.feeds.rssToken,
    { entity, mode }
  )
  return toDataResponse<{ token: string }>(response, 'get rss token').data
}

const revokeRssToken = async (entity: string): Promise<{ ok: boolean }> => {
  const response = await client.post<{ data: { ok: boolean } }>(
    endpoints.feeds.rssTokenRevoke,
    { entity }
  )
  return toDataResponse<{ ok: boolean }>(response, 'revoke rss token').data
}

// Tag management

const addPostTag = async (
  feedId: string,
  postId: string,
  label: string
): Promise<{ id: string; label: string; qid?: string }> => {
  const response = await client.post<{
    data: { id: string; label: string; qid?: string }
  }>(endpoints.feeds.postTagsAdd(feedId, postId), { label })
  return toDataResponse<{ id: string; label: string; qid?: string }>(
    response,
    'add tag'
  ).data
}

const setAiSettings = async (
  feedId: string,
  mode: string,
  account: string
): Promise<void> => {
  const formData = new URLSearchParams()
  formData.append('mode', mode)
  formData.append('account', account)
  await client.post(endpoints.feeds.aiSettings(feedId), formData.toString(), {
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  })
}

const getAiPrompts = async (
  feedId: string
): Promise<{
  prompts: Record<string, string>
  defaults: Record<string, string>
}> => {
  const response = await client.get<{
    data: { prompts: Record<string, string>; defaults: Record<string, string> }
  }>(endpoints.feeds.aiPromptsGet(feedId))
  return toDataResponse<{
    prompts: Record<string, string>
    defaults: Record<string, string>
  }>(response, 'get AI prompts').data
}

const setAiPrompt = async (
  feedId: string,
  type: string,
  prompt: string
): Promise<void> => {
  const formData = new URLSearchParams()
  formData.append('type', type)
  formData.append('prompt', prompt)
  await client.post(endpoints.feeds.aiPromptsSet(feedId), formData.toString(), {
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  })
}

const adjustTagInterest = async (
  feedId: string,
  qidOrLabel: string,
  direction: 'up' | 'down' | 'remove',
  isLabel?: boolean
): Promise<void> => {
  const payload: Record<string, string> = { direction }
  if (isLabel) {
    payload.label = qidOrLabel
  } else {
    payload.qid = qidOrLabel
  }
  await client.post(endpoints.feeds.tagInterest(feedId), payload)
}

// Feed notification settings (local DB only)
const clearNotifications = async (feedId: string): Promise<void> => {
  await client.post(endpoints.notifications.feedClear(feedId))
}

// Every feed All feeds lists, as it is opened.
const clearAllNotifications = async (): Promise<void> => {
  await client.post(endpoints.notifications.clear)
}

// The user's notification switches for a feed they hold.
type NotificationSettings = { post: boolean }

const getNotifications = async (
  feedId: string
): Promise<{ data: NotificationSettings }> =>
  client.get<{ data: NotificationSettings }>(
    endpoints.notifications.feed(feedId)
  )

const setNotification = async (
  feedId: string,
  kind: keyof NotificationSettings,
  enabled: boolean
): Promise<{ data: NotificationSettings }> =>
  client.post<{ data: NotificationSettings }>(
    endpoints.notifications.feedSet(feedId),
    { kind, enabled: enabled ? 'true' : 'false' }
  )

// Follow or unfollow a post: every reply and reaction in a followed one
// notifies.
const followPost = async (
  feedId: string,
  postId: string,
  following: boolean
): Promise<void> => {
  await client.post(
    following
      ? endpoints.feeds.post.follow(feedId, postId)
      : endpoints.feeds.post.unfollow(feedId, postId)
  )
}

const getBanner = async (
  feedId: string
): Promise<{ data: { banner: string } }> => {
  const response = await client.get<
    { data: { banner: string } } | { banner: string }
  >(endpoints.feeds.bannerGet(feedId))
  return toDataResponse<{ banner: string }>(response, 'get banner')
}

const setBanner = async (
  feedId: string,
  banner: string
): Promise<{ data: { success: boolean } }> => {
  const response = await client.post<
    { data: { success: boolean } } | { success: boolean },
    { feed: string; banner: string }
  >(endpoints.feeds.bannerSet(feedId), { feed: feedId, banner })
  return toDataResponse<{ success: boolean }>(response, 'set banner')
}

const setDefaultSort = async (sort: string): Promise<void> => {
  const formData = new URLSearchParams()
  formData.append('sort', sort)
  await client.post(endpoints.feeds.sortSet, formData.toString(), {
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  })
}

const setFeedSort = async (feedId: string, sort: string): Promise<void> => {
  const formData = new URLSearchParams()
  formData.append('sort', sort)
  await client.post(endpoints.feeds.feedSortSet(feedId), formData.toString(), {
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  })
}

export const feedsApi = {
  share: shareFeed,
  view: viewFeed,
  get: getFeed,
  getAll: getAllFeeds,
  getInfo: getFeedInfo,
  getPostImage,
  create: createFeed,
  delete: deleteFeed,
  rename: renameFeed,
  setPrivacy: setFeedPrivacy,
  find: getFindFeeds,
  search: searchFeeds,
  probe: probeFeed,
  recommendations: getRecommendations,
  subscribe: subscribeToFeed,
  unsubscribe: unsubscribeFromFeed,
  createPost,
  editPost,
  deletePost,
  reactToPost,
  createComment,
  reply,
  moderateComment,
  hostedAccounts,
  boostAccounts,
  editComment,
  deleteComment,
  reactToComment,
  getAccessRules,
  setAccessLevel,
  revokeAccess,
  listMembers,
  removeMember,
  searchUsers,
  searchMembers,
  listGroups,
  postsRead,
  readAll,
  readAllAggregate,
  getRssToken,
  revokeRssToken,
  follow,
  getPublish,
  getNetworks,
  lookup,
  setPublish,
  forgetCopies,
  setGenerator,
  blueskyAccounts,
  importAccount,
  getBackups,
  downloadBackup,
  getSources,
  allowWaiting,
  addSource,
  editSource,
  removeSource,
  pollSource,
  followSource,
  importFollows,
  pinPost,
  votePoll,
  boostPost,
  getFilters,
  addFilter,
  removeFilter,
  people,
  addPostTag,
  setAiSettings,
  getAiPrompts,
  setAiPrompt,
  adjustTagInterest,
  clearNotifications,
  clearAllNotifications,
  getNotifications,
  setNotification,
  followPost,
  getBanner,
  setBanner,
  setDefaultSort,
  setFeedSort,
}
