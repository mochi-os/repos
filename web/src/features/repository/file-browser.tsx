// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useState, useEffect } from 'react'
import { useNavigate } from '@tanstack/react-router'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Button,
  Card,
  CardContent,
  EmptyState,
  Skeleton,
  getErrorMessage,
  naturalCompare,
} from '@mochi/web'
import { Folder } from 'lucide-react'
import type { TreeEntry } from '@/api/types'
import { useTreeListing, useBranches } from '@/hooks/use-repository'
import { FileEntry } from '@/components/file-entry'
import { PathBreadcrumb } from '@/components/path-breadcrumb'
import { RefSelector } from '@/components/ref-selector'

interface FileTreeProps {
  repoId: string
  fingerprint: string
  name: string
  defaultBranch: string
  currentRef: string
  currentPath: string
}

export function FileTree({
  repoId,
  fingerprint,
  name,
  defaultBranch,
  currentRef: initialRef,
  currentPath: initialPath,
}: FileTreeProps) {
  const navigate = useNavigate()
  const [currentRef, setCurrentRef] = useState(initialRef || defaultBranch)
  const [currentPath, setCurrentPath] = useState(initialPath)

  // Navigate rather than only setting state, as the blob viewer does: without
  // this the tree re-renders on the new branch while the URL still names the
  // old one, so a reload or a shared link shows something else.
  const handleBranchChange = (newRef: string) => {
    setCurrentRef(newRef)
    navigate({
      to: '/$repoId/tree/$ref/$',
      params: { repoId: fingerprint, ref: newRef, _splat: currentPath },
    })
  }

  // Sync from props when URL changes (useState only uses initial value on mount)
  useEffect(() => {
    setCurrentRef(initialRef || defaultBranch)
  }, [initialRef, defaultBranch])
  useEffect(() => {
    setCurrentPath(initialPath)
  }, [initialPath])

  const { data: branchesData } = useBranches(repoId)
  const listing = useTreeListing(repoId, currentRef, currentPath)
  const { data: treeData, isLoading: treeLoading, error } = listing

  // Sync ref and path from API response (handles branch names with slashes)
  useEffect(() => {
    if (treeData) {
      if (treeData.ref && treeData.ref !== currentRef)
        setCurrentRef(treeData.ref)
      if (treeData.path !== undefined && treeData.path !== currentPath)
        setCurrentPath(treeData.path)
    }
  }, [treeData, currentRef, currentPath])

  const branches = branchesData?.branches || []
  const pathParts = currentPath ? currentPath.split('/').filter(Boolean) : []

  return (
    <div className='space-y-4'>
      {/* Branch selector */}
      {branches.length > 0 && (
        <RefSelector
          branches={branches}
          value={currentRef}
          onValueChange={handleBranchChange}
        />
      )}

      {pathParts.length > 0 && (
        <PathBreadcrumb
          fingerprint={fingerprint}
          gitRef={currentRef}
          name={name}
          pathParts={pathParts}
        />
      )}

      <FileListing
        fingerprint={fingerprint}
        currentRef={currentRef}
        currentPath={currentPath}
        entries={listing.entries}
        isLoading={treeLoading}
        error={error}
        more={listing.more}
        onLoadMore={() => void listing.loadMore()}
        loadingMore={listing.loadingMore}
        moreError={listing.moreError}
      />
    </div>
  )
}

interface FileListingProps {
  fingerprint: string
  currentRef: string
  currentPath: string
  entries: TreeEntry[]
  isLoading: boolean
  error: Error | null
  // A large folder comes a page at a time: more entries follow these.
  more?: boolean
  onLoadMore?: () => void
  loadingMore?: boolean
  moreError?: unknown
}

// The entries of one tree, directories first. Shared by the Files tab and the
// /tree page so the two cannot drift apart. The order is the page's own across
// the entries loaded so far; a folder listed in pages adds each page's entries
// into it.
export function FileListing({
  fingerprint,
  currentRef,
  currentPath,
  entries,
  isLoading,
  error,
  more,
  onLoadMore,
  loadingMore,
  moreError,
}: FileListingProps) {
  const { t } = useLingui()

  // The server sends "dir"; "tree" is git's own word for the same thing and
  // appears in some responses, so both count.
  const sortedEntries = [...entries].sort((a, b) => {
    const aIsDir = a.type === 'tree' || a.type === 'dir'
    const bIsDir = b.type === 'tree' || b.type === 'dir'
    if (aIsDir !== bIsDir) return aIsDir ? -1 : 1
    return naturalCompare(a.name, b.name)
  })

  return (
    <Card>
      <CardContent className='p-0'>
        {isLoading ? (
          <div className='space-y-2 p-4'>
            {[...Array(5)].map((_, i) => (
              <Skeleton key={i} className='h-10 w-full' />
            ))}
          </div>
        ) : error ? (
          <div className='text-destructive p-4'>
            {getErrorMessage(error, t`Failed to load files`)}
          </div>
        ) : sortedEntries.length === 0 ? (
          <EmptyState
            icon={Folder}
            title={currentPath ? t`Empty directory` : t`Empty repository`}
          />
        ) : (
          <div className='divide-y'>
            {sortedEntries.map((entry) => (
              <FileEntry
                key={entry.name}
                entry={entry}
                fingerprint={fingerprint}
                currentRef={currentRef}
                basePath={currentPath}
              />
            ))}
          </div>
        )}
        {!isLoading && !error && more && onLoadMore && (
          <div className='flex flex-col items-center gap-2 border-t p-3'>
            {moreError != null && (
              <div className='text-destructive text-sm'>
                {getErrorMessage(moreError, t`Failed to load files`)}
              </div>
            )}
            <Button
              variant='outline'
              size='sm'
              onClick={onLoadMore}
              loading={loadingMore}
            >
              <Trans>Load more</Trans>
            </Button>
          </div>
        )}
      </CardContent>
    </Card>
  )
}
