// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { Trans } from '@lingui/react/macro'
import {
  Button,
  ShareMenu,
  getRouterBasepath,
  isDomainEntityRouting,
  path,
} from '@mochi/web'
import { Share2 } from 'lucide-react'
import endpoints from '@/api/endpoints'
import { reposRequest, appBasePath } from '@/api/request'
import { useShareLabels } from '@/lib/share-labels'

// The repository's page here: the route's own root on a domain routed to it,
// else /<app>/<fingerprint>, or /<fingerprint> under direct entity routing,
// as its clone address is built.
function repositoryAddress(fingerprint: string): string {
  let address: string
  if (isDomainEntityRouting()) {
    address = getRouterBasepath()
  } else {
    const first = window.location.pathname.match(/^\/([^/]+)/)?.[1] || ''
    const direct = /^[1-9A-HJ-NP-Za-km-z]{9}$/.test(first)
    address =
      '/' + (direct ? path`${fingerprint}` : path`${first}/${fingerprint}`)
  }
  return new URL(address, window.location.href).href
}

interface RepositoryShareButtonProps {
  fingerprint: string
  name: string
  isOwner?: boolean
}

// Owner-only Share: a post of the repository in one of the user's feeds, a
// message of it in one of their chats, or its mochi:// link, which another
// server subscribes by. Used by every repository header, so it is the same
// everywhere.
export function RepositoryShareButton({
  fingerprint,
  name,
  isOwner,
}: RepositoryShareButtonProps) {
  const labels = useShareLabels()

  if (!isOwner) return null

  const link = async () => {
    const response = await reposRequest.post<{ link: string }>(
      endpoints.repo.share(fingerprint),
      {},
      { baseURL: appBasePath() }
    )
    return response.link
  }

  return (
    <ShareMenu
      share={() => ({ text: name, url: repositoryAddress(fingerprint) })}
      link={link}
      labels={labels}
    >
      <Button variant='outline' size='sm'>
        <Share2 className='h-4 w-4' />
        <span className='sr-only sm:not-sr-only'>
          <Trans>Share</Trans>
        </span>
      </Button>
    </ShareMenu>
  )
}
