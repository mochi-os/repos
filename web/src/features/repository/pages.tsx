// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useEffect, type ReactNode } from 'react'
import { useNavigate } from '@tanstack/react-router'
import { Trans, useLingui } from '@lingui/react/macro'
import { Header, Main, useAuthStore, usePageTitle } from '@mochi/web'
import { FolderGit2 } from 'lucide-react'
import {
  compareRange,
  type CommitSearch,
  type CompareSearch,
} from '@/lib/diff-options'
import { useBranches } from '@/hooks/use-repository'
import { setLastRepo } from '@/hooks/use-repos-storage'
import { useRepositoryWebsocket } from '@/hooks/use-repository-websocket'
import { BlobViewer } from './blob-viewer'
import { useCommitChanges } from './commit-changes'
import { CommitDetails } from './commit-details'
import { useCompare } from './compare-view'
import { FileTree } from './file-browser'
import { FileHistory } from './file-history'
import { held, type RepositoryPageData } from './loaders'
import { RepositoryActions } from './repository-actions'
import { RepositoryHeader } from './repository-header'
import { RepositoryTabs, type RepositoryTabId } from './repository-tabs'

// Each view's one page, drawn for an address under the repository and for its
// own domain alike; its loader is in loaders.ts.

// A domain whose info names no repository has none of these pages.
function NoRepository() {
  return (
    <Main>
      <div className='text-muted-foreground p-4'>
        <Trans>This page requires a repository context.</Trans>
      </div>
    </Main>
  )
}

// The header every view draws above its own part.
function ViewHeader({
  data,
  activeTab,
  currentRef,
  showDownload,
  children,
}: {
  data: RepositoryPageData
  activeTab: RepositoryTabId
  currentRef?: string
  showDownload?: boolean
  children?: ReactNode
}) {
  const { t } = useLingui()
  return (
    <RepositoryHeader
      fingerprint={data.fingerprint || data.repoId}
      repoId={data.id || data.repoId}
      name={data.name || t`Repository`}
      path={data.path || ''}
      description={data.description}
      activeTab={activeTab}
      isOwner={data.isAdmin}
      isRemote={data.remote}
      allowRead={data.allow_read}
      server={data.server}
      currentRef={currentRef}
      showDownload={showDownload}
    >
      {children}
    </RepositoryHeader>
  )
}

export function BlobPage({
  data,
  gitRef,
  path,
}: {
  data: RepositoryPageData
  gitRef: string
  path: string
}) {
  const { t } = useLingui()
  const fileName = path.split('/').pop() || t`file`
  usePageTitle(`${fileName} - ${data.name}`)
  if (!held(data)) return <NoRepository />
  return (
    <Main>
      <div className='space-y-4 p-4'>
        <ViewHeader data={data} activeTab='files' />
        <BlobViewer
          repoId={held(data)}
          fingerprint={data.repoId}
          gitRef={gitRef}
          path={path}
          name={data.name || t`Repository`}
        />
      </div>
    </Main>
  )
}

export function TreePage({
  data,
  gitRef,
  path,
}: {
  data: RepositoryPageData
  gitRef: string
  path: string
}) {
  const { t } = useLingui()
  usePageTitle(`${path || data.name || t`Files`} - ${data.name}`)
  if (!held(data)) return <NoRepository />
  return (
    <Main>
      <div className='space-y-4 p-4'>
        <ViewHeader data={data} activeTab='files' currentRef={gitRef} />
        <FileTree
          repoId={held(data)}
          fingerprint={data.repoId}
          name={data.name || t`Repository`}
          defaultBranch={data.default_branch || 'main'}
          currentRef={gitRef}
          currentPath={path}
        />
      </div>
    </Main>
  )
}

export function HistoryPage({
  data,
  gitRef,
  path,
}: {
  data: RepositoryPageData
  gitRef: string
  path: string
}) {
  const { t } = useLingui()
  const fileName = path.split('/').pop() || t`file`
  usePageTitle(t`History of ${fileName} - ${data.name}`)
  if (!held(data)) return <NoRepository />
  return (
    <Main>
      <div className='space-y-4 p-4'>
        <ViewHeader data={data} activeTab='files' />
        <FileHistory
          repoId={held(data)}
          fingerprint={data.repoId}
          gitRef={gitRef}
          path={path}
        />
      </div>
    </Main>
  )
}

export function ComparePage({
  data,
  splat,
  search,
}: {
  data: RepositoryPageData
  splat?: string
  search: CompareSearch
}) {
  const { t } = useLingui()
  const navigate = useNavigate()
  const repoId = held(data)
  const fallback =
    useBranches(repoId).data?.default || data.default_branch || 'main'
  const { base, head } = compareRange(splat, fallback)
  const compare = useCompare({
    repoId,
    fingerprint: data.repoId,
    base,
    head,
    search,
    onSearch: (next) =>
      void navigate({
        to: '.',
        search: (previous: CompareSearch) => ({ ...previous, ...next }),
        replace: true,
      }),
    onRange: (from, to) =>
      void navigate({
        to: '.',
        params: (previous: Record<string, string>) => ({
          ...previous,
          _splat: `${from}...${to}`,
        }),
        search: (previous: CompareSearch) => previous,
      }),
  })
  usePageTitle(t`Compare - ${data.name}`)
  if (!repoId) return <NoRepository />
  return (
    <Main>
      <div className='space-y-4 p-4'>
        <ViewHeader data={data} activeTab='commits' showDownload={false}>
          {compare.bar}
        </ViewHeader>
        {compare.body}
      </div>
    </Main>
  )
}

export function CommitPage({
  data,
  sha,
  search,
}: {
  data: RepositoryPageData
  sha: string
  search: CommitSearch
}) {
  const { t } = useLingui()
  const navigate = useNavigate()
  const repoId = held(data)
  const changes = useCommitChanges({
    repoId,
    fingerprint: data.repoId,
    sha,
    search,
    onSearch: (next) =>
      void navigate({
        to: '.',
        search: (previous: CommitSearch) => ({ ...previous, ...next }),
        replace: true,
      }),
  })
  usePageTitle(t`Commit ${sha.substring(0, 7)} - ${data.name}`)
  if (!repoId) return <NoRepository />
  return (
    <Main>
      <div className='space-y-4 p-4'>
        <ViewHeader data={data} activeTab='commits' currentRef={sha}>
          {changes.bar}
        </ViewHeader>
        <CommitDetails repoId={repoId} fingerprint={data.repoId} sha={sha} />
        {changes.body}
      </div>
    </Main>
  )
}

// A repository's own page, with its tabs. remember: the address names the
// repository, so the app opens on it again next time; on its own domain it is
// the app's front page already.
export function RepositoryHome({
  data,
  tab,
  onTabChange,
  remember,
}: {
  data: RepositoryPageData
  tab?: RepositoryTabId
  onTabChange: (tab: RepositoryTabId) => void
  remember?: boolean
}) {
  const { t } = useLingui()
  const name = data.name || t`Repository`
  usePageTitle(name)

  // Refresh a subscribed repository the moment the owner's metadata edit or
  // push activity lands locally, instead of waiting for a manual reload.
  // notify_websocket writes to the fingerprint, and data.repoId is only the URL
  // segment - which is the entity id whenever the user arrived from search or
  // from find, exactly the case this exists for. Use the resolved fingerprint.
  const fingerprint = data.fingerprint || data.repoId
  useRepositoryWebsocket(fingerprint)

  // Store last visited repository for restoration on next entry (authenticated users only)
  const isLoggedIn = useAuthStore((s) => s.isAuthenticated)
  useEffect(() => {
    if (remember && isLoggedIn) setLastRepo(data.repoId)
  }, [remember, isLoggedIn, data.repoId])

  const repoId = data.id || data.repoId
  return (
    <>
      <Header className='border-b-0'>
        <div className='flex w-full items-center justify-between gap-2'>
          <div className='flex min-w-0 items-center gap-2'>
            <FolderGit2 className='h-5 w-5 shrink-0' />
            <h1 className='truncate text-lg font-semibold'>{name}</h1>
          </div>
          <RepositoryActions
            fingerprint={fingerprint}
            name={name}
            path={data.path || ''}
            downloadRef={data.default_branch || 'HEAD'}
            isOwner={data.isAdmin}
            allowRead={data.allow_read}
            subscription={data.remote ? { repoId, name } : undefined}
          />
        </div>
      </Header>
      <Main spacingY='xs'>
        <RepositoryTabs
          key={data.repoId}
          repoId={repoId}
          fingerprint={fingerprint}
          name={name}
          path={data.path || ''}
          defaultBranch={data.default_branch || 'main'}
          description={data.description}
          allowRead={data.allow_read}
          privacy={data.privacy}
          writers={data.writers}
          isOwner={data.isAdmin}
          activeTab={tab ?? 'files'}
          onTabChange={onTabChange}
        />
      </Main>
    </>
  )
}
