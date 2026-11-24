// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { t } from '@lingui/core/macro'
import { Main, usePageTitle, GeneralError } from '@mochi/web'
import { reposRequest, repoBasePath } from '@/api/request'
import type { InfoResponse } from '@/api/types'
import {
  getBranches,
  getTree,
  primeQuery,
  repoKeys,
  startRequest,
} from '@/hooks/use-repository'
import { FileTree } from '@/features/repository/file-browser'
import { RepositoryHeader } from '@/features/repository/repository-header'

export const Route = createFileRoute('/_authenticated/$repoId_/tree/$ref/$')({
  // The folder and the branches are asked for alongside the repository's
  // info, not after it, and handed to the page's queries once the info names
  // the repository.
  loader: async ({ params, context }) => {
    if (!params.repoId) {
      throw new Error(t`Repository ID is required`)
    }
    const baseURL = repoBasePath(params.repoId)
    const path = params._splat || ''
    const branches = startRequest(getBranches(baseURL))
    const tree = startRequest(getTree(params.ref, path, baseURL))
    const info = await reposRequest.get<InfoResponse>('info', { baseURL })
    const id = info.id || params.repoId
    primeQuery(context.queryClient, repoKeys.branches(id), branches)
    primeQuery(context.queryClient, repoKeys.tree(id, params.ref, path), tree)
    return { ...info, repoId: params.repoId }
  },
  component: TreePage,
  errorComponent: ({ error }) => <GeneralError error={error} />,
})

function TreePage() {
  const data = Route.useLoaderData()
  const { ref, _splat: path } = Route.useParams()

  usePageTitle(`${path || data.name || t`Files`} - ${data.name}`)

  return (
    <Main>
      <div className='space-y-4 p-4'>
        <RepositoryHeader
          fingerprint={data.fingerprint || data.repoId}
          repoId={data.id || data.repoId}
          name={data.name || t`Repository`}
          path={data.path || ''}
          description={data.description}
          activeTab='files'
          isOwner={data.isAdmin}
          isRemote={data.remote}
          allowRead={data.allow_read}
          server={data.server}
          currentRef={ref}
        />
        <FileTree
          repoId={data.id || data.repoId}
          fingerprint={data.repoId}
          name={data.name || t`Repository`}
          defaultBranch={data.default_branch || 'main'}
          currentRef={ref}
          currentPath={path || ''}
        />
      </div>
    </Main>
  )
}
