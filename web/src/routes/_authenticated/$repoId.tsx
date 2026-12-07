// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { t } from '@lingui/core/macro'
import { GeneralError } from '@mochi/web'
import { reposRequest, repoBasePath } from '@/api/request'
import type { InfoResponse } from '@/api/types'
import {
  getBranches,
  getCommits,
  getTags,
  getTree,
  primeCommits,
  primeQuery,
  repoKeys,
  startRequest,
} from '@/hooks/use-repository'
import { RepositoryHome } from '@/features/repository/pages'
import type { RepositoryTabId } from '@/features/repository/repository-tabs'

const validTabs: RepositoryTabId[] = [
  'files',
  'commits',
  'branches',
  'tags',
  'settings',
  'access',
]

type RepoSearch = {
  tab?: RepositoryTabId
}

const repoSearch = (search: Record<string, unknown>): RepoSearch => ({
  tab: validTabs.includes(search.tab as RepositoryTabId)
    ? (search.tab as RepositoryTabId)
    : undefined,
})

export const Route = createFileRoute('/_authenticated/$repoId')({
  validateSearch: repoSearch,
  // The branches every tab shows, and the open tab's list, are asked for
  // alongside the repository's info, not after it, and handed to the page's
  // queries once the info names the repository. The files and commits tabs
  // ask with no ref, which the server reads as the default branch the info
  // names.
  loader: async ({ params, location, context }) => {
    const repoId = params.repoId
    if (!repoId) {
      throw new Error(t`Repository ID is required`)
    }
    const baseURL = repoBasePath(repoId)
    const tab = repoSearch(location.search).tab ?? 'files'
    const branches = startRequest(getBranches(baseURL))
    const tree = tab === 'files' && startRequest(getTree('', '', baseURL))
    const commits =
      tab === 'commits' && startRequest(getCommits(undefined, 0, baseURL))
    const tags = tab === 'tags' && startRequest(getTags(baseURL))
    const info = await reposRequest.get<InfoResponse>('info', { baseURL })
    const id = info.id || repoId
    const ref = info.default_branch
    primeQuery(context.queryClient, repoKeys.branches(id), branches)
    if (tree && ref) {
      primeQuery(context.queryClient, repoKeys.tree(id, ref, ''), tree)
    }
    if (commits && ref) {
      primeCommits(context.queryClient, id, ref, commits, baseURL)
    }
    if (tags) {
      primeQuery(context.queryClient, repoKeys.tags(id), tags)
    }
    return { ...info, repoId }
  },
  component: RepositoryPage,
  errorComponent: ({ error }) => <GeneralError error={error} />,
})

function RepositoryPage() {
  const { tab } = Route.useSearch()
  const navigate = Route.useNavigate()
  return (
    <RepositoryHome
      data={Route.useLoaderData()}
      tab={tab}
      onTabChange={(next) =>
        void navigate({ search: { tab: next }, replace: true })
      }
      remember
    />
  )
}
