// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// The place of a post being written or edited: where it checks in, or the
// journey it tells of, with a button that takes it away; and its map, which
// stands among the post's attachments as the post will show it, until taken
// away in turn.
import type { ReactNode } from 'react'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  AttachmentAddTile,
  AttachmentWideTile,
  Button,
  MapView,
  Tooltip,
  TooltipContent,
  TooltipTrigger,
  type MapViewProps,
  type PostData,
} from '@mochi/web'
import { MapPin, Plane, X } from 'lucide-react'
import { mapped, withMaps } from '../post-map'

export function PostPlace({
  data,
  onChange,
}: {
  data: PostData
  onChange: (data: PostData) => void
}) {
  const { t } = useLingui()
  const { checkin, travelling } = data
  if (!checkin && !travelling) return null
  return (
    <div className='space-y-2'>
      {checkin && (
        <PlaceCard
          icon={<MapPin className='text-primary size-4 shrink-0' />}
          remove={t`Remove check-in`}
          onRemove={() => {
            const { checkin, ...rest } = data
            onChange(rest)
          }}
        >
          <Trans>at {checkin.name}</Trans>
        </PlaceCard>
      )}
      {travelling && (
        <PlaceCard
          icon={<Plane className='text-primary size-4 shrink-0' />}
          remove={t`Remove travel route`}
          onRemove={() => {
            const { travelling, ...rest } = data
            onChange(rest)
          }}
        >
          {travelling.origin.name} – {travelling.destination.name}
        </PlaceCard>
      )}
    </div>
  )
}

function PlaceCard({
  icon,
  remove,
  onRemove,
  children,
}: {
  icon: ReactNode
  remove: string
  onRemove: () => void
  children: ReactNode
}) {
  return (
    <div className='flex items-center gap-2 rounded-[8px] border p-3 text-sm'>
      {icon}
      <span className='min-w-0 flex-1 break-words'>{children}</span>
      <Tooltip>
        <TooltipTrigger asChild>
          <Button
            type='button'
            variant='ghost'
            size='icon'
            className='size-6'
            onClick={onRemove}
            aria-label={remove}
          >
            <X className='size-4' />
          </Button>
        </TooltipTrigger>
        <TooltipContent>{remove}</TooltipContent>
      </Tooltip>
    </div>
  )
}

/**
 * The post's map, a tile before its attachments as the post shows it, until
 * its button takes it away.
 */
export function PostMapTile({
  data,
  onChange,
  lazy,
}: {
  data: PostData
  /** Left out, the map cannot be taken away. */
  onChange?: (data: PostData) => void
  /** Builds the map once it nears the screen. */
  lazy?: boolean
}) {
  const { t } = useLingui()
  const { checkin, travelling } = data
  const tile = (map: MapViewProps, without: PostData) => (
    <AttachmentWideTile
      label={t`Map`}
      onRemove={onChange && (() => onChange({ ...data, ...without }))}
      removeLabel={t`Remove`}
    >
      <MapView {...map} aspectRatio='auto' className='size-full' lazy={lazy} />
    </AttachmentWideTile>
  )
  return (
    <>
      {checkin &&
        mapped(checkin) &&
        tile(
          { lat: checkin.lat, lon: checkin.lon, category: checkin.category },
          { checkin: { ...checkin, map: false } }
        )}
      {travelling &&
        mapped(travelling) &&
        tile(
          {
            lat: travelling.destination.lat,
            lon: travelling.destination.lon,
            name: travelling.destination.name,
            origin: travelling.origin,
          },
          { travelling: { ...travelling, map: false } }
        )}
    </>
  )
}

/** Puts back a map taken from the post's attachments; nothing where none was. */
export function PostMapAdd({
  data,
  onChange,
  disabled,
}: {
  data: PostData
  onChange: (data: PostData) => void
  disabled?: boolean
}) {
  const { checkin, travelling } = data
  if (checkin?.map !== false && travelling?.map !== false) return null
  return (
    <AttachmentAddTile
      label={<Trans>Map</Trans>}
      onClick={() => onChange(withMaps(data))}
      disabled={disabled}
    />
  )
}
