// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
//
// Where a public feed publishes: the owner's accounts on other networks,
// each switched on or off for the feed. Removing an account offers to delete
// the copies already there, keeping them by default. Each account's history
// can be imported into the feed, and its archive downloaded. A network the
// server offers that the owner has no account on is listed with a way to set
// one up.
import { useState } from 'react'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import type { PublishAccount } from '@/types/feeds'
import { plural } from '@lingui/core/macro'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Button,
  ConfirmDialog,
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
  GeneralError,
  ListSkeleton,
  NetworkSetup,
  Section,
  Switch,
  getErrorMessage,
  naturalCompare,
  providerName,
  toast,
  useFormat,
} from '@mochi/web'
import { Archive, Download, MoreHorizontal, Rss, X } from 'lucide-react'
import { feedsApi } from '@/api/feeds'
import { allowServers } from '@/lib/waiting'

// The network an account publishes on: a linked Mastodon account's is the
// fediverse, as a hosted one's is.
function networkOf(account: PublishAccount): string {
  return account.type === 'mastodon' ? 'fediverse' : account.type
}

// The networks the server offers that none of the owner's accounts is on.
export function unset(offered: string[], accounts: PublishAccount[]): string[] {
  return offered.filter(
    (network) => !accounts.some((account) => networkOf(account) === network)
  )
}

// Whether a feed's Publish to tab is offered: an owner's feed with an account
// to publish to or a network to set one up on, or whose answer failed and
// shows why - a private feed's says that only a public feed publishes.
// Undefined while it is asked.
export function usePublishOffered(
  feedId: string,
  owner: boolean
): boolean | undefined {
  const enabled = owner && !!feedId
  const { data, isLoading, error } = useQuery({
    queryKey: ['feeds', 'publish', feedId],
    queryFn: () => feedsApi.getPublish(feedId),
    retry: false,
    enabled,
  })
  if (!enabled) return false
  if (isLoading) return undefined
  return (
    !!error ||
    (data?.accounts ?? []).length > 0 ||
    (data?.offered ?? []).length > 0
  )
}

export function PublishingSection({
  feedId,
  privacy,
}: {
  feedId: string
  privacy: string
}) {
  const { t } = useLingui()
  const { formatList } = useFormat()
  const queryClient = useQueryClient()
  const { data, isLoading, error, refetch } = useQuery({
    queryKey: ['feeds', 'publish', feedId],
    queryFn: () => feedsApi.getPublish(feedId),
    retry: false,
  })
  const [busy, setBusy] = useState<string | null>(null)
  // Where each account's switch was moved to while its change goes, by
  // account id: it moves when clicked, and shows what the server holds once
  // the list is read again. Another account's switch may move meanwhile.
  const [moving, setMoving] = useState<Record<string, boolean>>({})
  const [kept, setKept] = useState<{
    account: PublishAccount
    count: number
  } | null>(null)
  const [archive, setArchive] = useState<PublishAccount | null>(null)

  const accounts = [...(data?.accounts ?? [])].sort((a, b) =>
    naturalCompare(a.identifier, b.identifier)
  )
  const publish = data?.publish ?? []
  const missing = unset(data?.offered ?? [], accounts)

  if (!isLoading && !error && accounts.length === 0 && missing.length === 0) {
    return null
  }

  // Sends the one account's change, not the list as last read, so a second
  // switch moved before the first is answered keeps the first's change.
  const toggle = async (account: PublishAccount, on: boolean) => {
    setMoving((current) => ({ ...current, [account.id]: on }))
    try {
      const answer = await feedsApi.setPublish(feedId, account.id, on)
      await queryClient.invalidateQueries({
        queryKey: ['feeds', 'publish', feedId],
      })
      await queryClient.invalidateQueries({ queryKey: ['feeds'] })
      if (!on && answer.kept[account.id]) {
        setKept({ account, count: answer.kept[account.id] })
      }
    } catch (err) {
      toast.error(
        getErrorMessage(err, t`Could not change where the feed publishes`)
      )
    }
    setMoving((current) => {
      const rest = { ...current }
      delete rest[account.id]
      return rest
    })
  }

  const forget = async (account: PublishAccount) => {
    try {
      const answer = await feedsApi.forgetCopies(feedId, account.id)
      toast.success(
        plural(answer.deleted, {
          one: 'Deleted # copy',
          other: 'Deleted # copies',
        })
      )
      await refetch()
    } catch (err) {
      toast.error(getErrorMessage(err, t`Could not delete the copies`))
    }
  }

  // Whether the feed is published as a Bluesky custom feed from a hosted
  // Bluesky account: a generator record there, which Bluesky asks this server
  // for the feed's posts through (phase 19).
  const toggleGenerator = async (account: PublishAccount, on: boolean) => {
    setBusy(account.id)
    try {
      await feedsApi.setGenerator(feedId, account.id, on)
      await queryClient.invalidateQueries({
        queryKey: ['feeds', 'publish', feedId],
      })
      toast.success(
        on ? t`Published as a Bluesky feed` : t`No longer a Bluesky feed`
      )
    } catch (err) {
      toast.error(getErrorMessage(err, t`Could not change the Bluesky feed`))
    } finally {
      setBusy(null)
    }
  }

  const importFrom = async (
    account: PublishAccount,
    kind: 'posts' | 'bookmarks' | 'follows'
  ) => {
    setBusy(account.id)
    // One toast from the start, which becomes the result: the asking and
    // adding that follow an import of follows can take a while.
    const progress = toast.loading(t`Importing data...`)
    try {
      const answer = await feedsApi.importAccount(feedId, account.id, kind)
      if (kind === 'follows') {
        // People on a server the app may not read yet: the user is asked for
        // each server now, and those allowed are added. The ones declined
        // wait in Sources, named beneath what was added.
        const allowed = await allowServers(
          feedId,
          (answer.waiting ?? []).map((w) => w.server)
        )
        const result = {
          added: answer.imported + allowed.added,
          more: answer.more || allowed.more,
        }
        const added = result.more
          ? plural(result.added, {
              one: 'Added # source so far; the rest follow',
              other: 'Added # sources so far; the rest follow',
            })
          : plural(result.added, {
              one: 'Added # source',
              other: 'Added # sources',
            })
        if (allowed.waiting.length > 0) {
          toast.success(added, {
            id: progress,
            description: t`Waiting for permission: ${formatList(allowed.waiting)}`,
          })
        } else {
          toast.success(added, { id: progress })
        }
        await queryClient.invalidateQueries({
          queryKey: ['feeds', 'sources', feedId],
        })
        return
      }
      toast.success(
        // Posts and bookmarks alike come in as the feed's posts.
        answer.more
          ? plural(answer.imported, {
              one: 'Imported # post so far; the rest follow',
              other: 'Imported # posts so far; the rest follow',
            })
          : plural(answer.imported, {
              one: 'Imported # post',
              other: 'Imported # posts',
            }),
        { id: progress }
      )
      await queryClient.invalidateQueries({ queryKey: ['posts', feedId] })
    } catch (err) {
      toast.error(getErrorMessage(err, t`Could not import`), { id: progress })
    } finally {
      setBusy(null)
    }
  }

  return (
    <Section title={t`Publish to`}>
      {error && privacy !== 'public' ? (
        // Not a failure: the server's answer for a private feed says only a
        // public one publishes, which a retry would not change.
        <p className='text-muted-foreground text-sm'>
          {getErrorMessage(error, t`Failed to load`)}
        </p>
      ) : error ? (
        <GeneralError error={error} minimal mode='inline' reset={refetch} />
      ) : isLoading ? (
        <ListSkeleton variant='simple' height='h-9' count={2} />
      ) : (
        <div className='divide-y-0'>
          {accounts.map((account) => (
            <div
              key={account.id}
              className='flex items-center justify-between gap-4 py-2'
            >
              <div className='min-w-0'>
                <div className='truncate text-sm font-medium'>
                  {account.identifier}
                </div>
                <div className='text-muted-foreground text-xs'>
                  {providerName(account.type)}
                  {data?.copies[account.id]
                    ? ' · ' +
                      plural(data.copies[account.id], {
                        one: '# copy',
                        other: '# copies',
                      })
                    : ''}
                </div>
              </div>
              <div className='flex items-center gap-2'>
                <DropdownMenu>
                  <DropdownMenuTrigger asChild>
                    <Button
                      variant='ghost'
                      size='sm'
                      icon={<MoreHorizontal className='h-4 w-4' />}
                      aria-label={t`Account actions`}
                    />
                  </DropdownMenuTrigger>
                  <DropdownMenuContent align='end'>
                    <DropdownMenuItem
                      onClick={() => void importFrom(account, 'posts')}
                    >
                      <Download className='me-2 h-4 w-4' />
                      <Trans>Import posts</Trans>
                    </DropdownMenuItem>
                    <DropdownMenuItem
                      onClick={() => void importFrom(account, 'bookmarks')}
                    >
                      <Download className='me-2 h-4 w-4' />
                      <Trans>Import bookmarks</Trans>
                    </DropdownMenuItem>
                    <DropdownMenuItem
                      onClick={() => void importFrom(account, 'follows')}
                    >
                      <Download className='me-2 h-4 w-4' />
                      <Trans>Import follows as sources</Trans>
                    </DropdownMenuItem>
                    <DropdownMenuItem onClick={() => setArchive(account)}>
                      <Archive className='me-2 h-4 w-4' />
                      <Trans>Backups</Trans>
                    </DropdownMenuItem>
                    {account.hosted &&
                      account.type === 'bluesky' &&
                      (data?.generators?.[account.id] ? (
                        <DropdownMenuItem
                          onClick={() => void toggleGenerator(account, false)}
                        >
                          <Rss className='me-2 h-4 w-4' />
                          <Trans>Stop publishing as a Bluesky feed</Trans>
                        </DropdownMenuItem>
                      ) : (
                        <DropdownMenuItem
                          onClick={() => void toggleGenerator(account, true)}
                        >
                          <Rss className='me-2 h-4 w-4' />
                          <Trans>Publish as a Bluesky feed</Trans>
                        </DropdownMenuItem>
                      ))}
                  </DropdownMenuContent>
                </DropdownMenu>
                <Switch
                  checked={moving[account.id] ?? publish.includes(account.id)}
                  loading={account.id in moving || busy === account.id}
                  aria-label={t`Publish to ${account.identifier}`}
                  onCheckedChange={(on) => void toggle(account, on)}
                />
              </div>
            </div>
          ))}
          {missing.map((network) => (
            <NetworkSetup key={network} network={network} label={t`Set up`} />
          ))}
        </div>
      )}
      {kept && (
        <ConfirmDialog
          open
          onOpenChange={(open) => {
            if (!open) setKept(null)
          }}
          title={t`Delete the copies on ${kept.account.identifier}?`}
          desc={plural(kept.count, {
            one: 'The feed published # post there. It stays unless you delete it.',
            other:
              'The feed published # posts there. They stay unless you delete them.',
          })}
          confirmText={t`Delete copies`}
          cancelBtnText={t`Keep`}
          icon={<Archive className='size-4' />}
          destructive
          handleConfirm={async () => {
            const account = kept.account
            setKept(null)
            await forget(account)
          }}
        />
      )}
      {archive && (
        <BackupsDialog
          feedId={feedId}
          account={archive}
          onOpenChange={(open) => {
            if (!open) setArchive(null)
          }}
        />
      )}
    </Section>
  )
}

// The archive files kept for an account, each a download.
function BackupsDialog({
  feedId,
  account,
  onOpenChange,
}: {
  feedId: string
  account: PublishAccount
  onOpenChange: (open: boolean) => void
}) {
  const { t } = useLingui()
  const { data, isLoading, error, refetch } = useQuery({
    queryKey: ['feeds', 'backups', feedId, account.id],
    queryFn: () => feedsApi.getBackups(feedId, account.id),
  })
  const files = data?.files ?? []
  const [saving, setSaving] = useState<string | null>(null)
  const save = async (name: string) => {
    setSaving(name)
    try {
      if (!(await feedsApi.downloadBackup(feedId, account.id, name))) {
        toast.error(t`Download failed`)
      }
    } catch (err) {
      toast.error(getErrorMessage(err, t`Download failed`))
    } finally {
      setSaving(null)
    }
  }
  return (
    <ConfirmDialog
      open
      onOpenChange={onOpenChange}
      title={t`Backups of ${account.identifier}`}
      desc={
        isLoading ? (
          <ListSkeleton variant='simple' height='h-6' count={2} />
        ) : error && !data ? (
          <GeneralError
            error={error}
            minimal
            mode='inline'
            reset={() => void refetch()}
          />
        ) : (
          <div className='space-y-2'>
            {files.length === 0 ? (
              <Trans>No backup has been made yet. One is made each day.</Trans>
            ) : (
              <ul className='space-y-1'>
                {files.map((name) => (
                  <li key={name}>
                    <button
                      type='button'
                      className='text-primary underline underline-offset-4 disabled:opacity-50'
                      disabled={saving !== null}
                      onClick={() => void save(name)}
                    >
                      {name}
                    </button>
                  </li>
                ))}
              </ul>
            )}
            {data?.repository && (
              <p className='text-destructive text-sm'>{data.repository}</p>
            )}
          </div>
        )
      }
      confirmText={t`Close`}
      icon={<X className='size-4' />}
      handleConfirm={() => onOpenChange(false)}
    />
  )
}
