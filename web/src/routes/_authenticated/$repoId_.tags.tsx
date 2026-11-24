// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { useLingui } from '@lingui/react/macro'
import { Main, usePageTitle, GeneralError } from '@mochi/web'
import { reposRequest, repoBasePath } from '@/api/request'
import type { InfoResponse } from '@/api/types'
import {
  getTags,
  primeQuery,
  repoKeys,
  startRequest,
} from '@/hooks/use-repository'
import { RepositoryHeader } from '@/features/repository/repository-header'
import { TagsList } from '@/features/repository/tags-list'

export const Route = createFileRoute('/_authenticated/$repoId_/tags')({
  // The tags are asked for alongside the repository's info, not after it, and
  // handed to the page's query once the info names the repository.
  loader: async ({ params, context }) => {
    const baseURL = repoBasePath(params.repoId)
    const tags = startRequest(getTags(baseURL))
    const info = await reposRequest.get<InfoResponse>('info', { baseURL })
    const id = info.id || params.repoId
    primeQuery(context.queryClient, repoKeys.tags(id), tags)
    return { ...info, repoId: params.repoId }
  },
  component: TagsPage,
  errorComponent: ({ error }) => <GeneralError error={error} />,
})

function TagsPage() {
  const { t } = useLingui()
  const data = Route.useLoaderData()

  usePageTitle(t`${data.name} tags`)

  return (
    <Main>
      <div className='space-y-4 p-4'>
        <RepositoryHeader
          fingerprint={data.fingerprint || data.repoId}
          repoId={data.id || data.repoId}
          name={data.name || t`Repository`}
          path={data.path || ''}
          description={data.description}
          activeTab='tags'
          isOwner={data.isAdmin}
          isRemote={data.remote}
          allowRead={data.allow_read}
          server={data.server}
        />
        <TagsList
          repoId={data.id || data.repoId}
          fingerprint={data.fingerprint || data.repoId}
        />
      </div>
    </Main>
  )
}
