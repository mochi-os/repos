// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { QueryClient } from '@tanstack/react-query'
import { getApiBasepath } from '@mochi/web'
import { reposRequest, repoBasePath } from '@/api/request'
import type { InfoResponse } from '@/api/types'
import {
  compareRange,
  type CommitSearch,
  type CompareSearch,
} from '@/lib/diff-options'
import {
  commitDiffRequest,
  commitFresh,
  compareDiffRequest,
  diffFresh,
  getBlob,
  getBranches,
  getCommit,
  getDiff,
  getHistory,
  getTree,
  HISTORY_PAGE,
  primeQuery,
  rememberRepository,
  repoKeys,
  startRequest,
  startUnlessFresh,
} from '@/hooks/use-repository'

// A repository's pages are reached two ways: under the repository, where the
// address's $repoId names it, and on the repository's own domain, where the
// domain does. Each view has one loader here and one page in pages.tsx; the
// route files of the two addresses only bind their parameters.

// A page's loaded info, with what names the repository in this app's links:
// the address's $repoId, or on its own domain the fingerprint the info names.
export type RepositoryPageData = InfoResponse & { repoId: string }

// Where a view's requests go. Under the repository, its action prefix. On its
// own domain the info is asked at the domain's prefix, and the view's other
// requests at the one the request module finds from the page's address, as
// the page's own queries ask.
interface Address {
  repoId: string
  baseURL?: string
}

const address = (repoId?: string): Address =>
  repoId ? { repoId, baseURL: repoBasePath(repoId) } : { repoId: '' }

async function repositoryInfo(at: Address): Promise<RepositoryPageData> {
  const info = await reposRequest.get<InfoResponse>('info', {
    baseURL: at.baseURL ?? getApiBasepath(),
  })
  return { ...info, repoId: at.repoId || info.fingerprint || info.id || '' }
}

// The repository a page's data names, or '' where the info names none (a
// domain serving something else): nothing is handed on, and the page says so.
export const held = (data: RepositoryPageData) =>
  data.entity !== false ? data.id || data.repoId : ''

// What every view's loader is given by its route.
interface ViewParameters {
  repoId?: string
  queryClient: QueryClient
}

// The file and the branches are asked for alongside the repository's info, not
// after it, and handed to the page's queries once the info names the
// repository.
export async function loadBlob({
  repoId,
  queryClient,
  ref,
  path,
}: ViewParameters & { ref: string; path: string }) {
  const at = address(repoId)
  const branches = startRequest(getBranches(at.baseURL))
  const blob = path && startRequest(getBlob(ref, path, at.baseURL))
  const data = await repositoryInfo(at)
  const id = held(data)
  if (id) {
    primeQuery(queryClient, repoKeys.branches(id), branches)
    if (blob) primeQuery(queryClient, repoKeys.blob(id, ref, path), blob)
  }
  return data
}

// The folder and the branches likewise.
export async function loadTree({
  repoId,
  queryClient,
  ref,
  path,
}: ViewParameters & { ref: string; path: string }) {
  const at = address(repoId)
  const branches = startRequest(getBranches(at.baseURL))
  const tree = startRequest(getTree(ref, path, at.baseURL))
  const data = await repositoryInfo(at)
  const id = held(data)
  if (id) {
    primeQuery(queryClient, repoKeys.branches(id), branches)
    primeQuery(queryClient, repoKeys.tree(id, ref, path), tree)
  }
  return data
}

// The file's history likewise.
export async function loadHistory({
  repoId,
  queryClient,
  ref,
  path,
}: ViewParameters & { ref: string; path: string }) {
  const at = address(repoId)
  const history =
    path && startRequest(getHistory(ref, path, HISTORY_PAGE, at.baseURL))
  const data = await repositoryInfo(at)
  const id = held(data)
  if (id && history) {
    const key = repoKeys.history(id, ref, path, HISTORY_PAGE)
    primeQuery(queryClient, key, history)
  }
  return data
}

// An address naming both sides has its diff asked for alongside the
// repository's info. One naming only a base waits for the default branch.
export async function loadCompare({
  repoId,
  queryClient,
  splat,
  search,
}: ViewParameters & { splat?: string; search: CompareSearch }) {
  const at = address(repoId)
  const { base, head } = compareRange(splat, '')
  const request =
    base && head ? compareDiffRequest(base, head, search) : undefined
  const diff =
    request &&
    startUnlessFresh(
      queryClient,
      at.repoId,
      (id) => repoKeys.diff(id, request),
      diffFresh(request),
      () => getDiff(request, at.baseURL)
    )
  const data = await repositoryInfo(at)
  const id = held(data)
  if (id) {
    rememberRepository(at.repoId, id)
    if (request && diff) {
      primeQuery(queryClient, repoKeys.diff(id, request), diff)
    }
  }
  return data
}

// The commit and its diff, which never change for a full hash, unless the
// cache holds them.
export async function loadCommit({
  repoId,
  queryClient,
  sha,
  search,
}: ViewParameters & { sha: string; search: CommitSearch }) {
  const at = address(repoId)
  const request = commitDiffRequest(sha, search)
  const commit = startUnlessFresh(
    queryClient,
    at.repoId,
    (id) => repoKeys.commit(id, sha),
    commitFresh(sha),
    () => getCommit(sha, at.baseURL)
  )
  const diff = startUnlessFresh(
    queryClient,
    at.repoId,
    (id) => repoKeys.diff(id, request),
    diffFresh(request),
    () => getDiff(request, at.baseURL)
  )
  const data = await repositoryInfo(at)
  const id = held(data)
  if (id) {
    rememberRepository(at.repoId, id)
    primeQuery(queryClient, repoKeys.commit(id, sha), commit)
    primeQuery(queryClient, repoKeys.diff(id, request), diff)
  }
  return data
}
