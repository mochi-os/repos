// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useMemo } from 'react'
import { useLingui } from '@lingui/react/macro'
import {
  EmptyState,
  GeneralError,
  LoadMoreTrigger,
  Skeleton,
} from '@mochi/web'
import { GitCommit } from 'lucide-react'
import { usePicked } from '@/hooks/use-picked'
import { useCommits } from '@/hooks/use-repository'
import { DownloadDropdown } from '@/components/download-dropdown'
import { PickedBar } from './commit-picker'
import { CommitRows } from './commit-rows'

interface CommitsListProps {
  repoId: string
  fingerprint: string
  currentRef: string
}

// The history of one ref. Shared by the Commits tab and the /commits page so
// the two cannot drift apart.
export function CommitsList({
  repoId,
  fingerprint,
  currentRef,
}: CommitsListProps) {
  const { t } = useLingui()
  const {
    data,
    isLoading,
    error,
    refetch,
    fetchNextPage,
    hasNextPage,
    isFetchingNextPage,
    isFetchNextPageError,
  } = useCommits(repoId, currentRef)
  // Offset paging: a push between two page loads adds commits at the top and
  // pushes the rest down, so the next page can repeat commits already shown.
  // Keep the first of each sha.
  const commits = useMemo(() => {
    const seen = new Set<string>()
    return (data?.pages ?? []).flat().filter((commit) => {
      if (seen.has(commit.sha)) return false
      seen.add(commit.sha)
      return true
    })
  }, [data])
  const loadMore = useCallback(() => {
    void fetchNextPage()
  }, [fetchNextPage])
  const { picked, toggle, clear } = usePicked()

  if (isLoading) {
    return (
      <div className='space-y-2'>
        {[...Array(10)].map((_, i) => (
          <Skeleton key={i} className='h-16 w-full' />
        ))}
      </div>
    )
  }

  if (error && !data) {
    return (
      <GeneralError
        error={error}
        minimal
        mode='inline'
        reset={() => void refetch()}
      />
    )
  }

  if (commits.length === 0) {
    return <EmptyState icon={GitCommit} title={t`No commits yet`} />
  }

  return (
    <>
      <PickedBar
        picked={picked}
        commits={commits}
        fingerprint={fingerprint}
        onClear={clear}
      />
      <CommitRows
        commits={commits}
        fingerprint={fingerprint}
        picker={{ picked, toggle }}
        trailing={(commit) => (
          <DownloadDropdown gitRef={commit.sha} variant='icon' />
        )}
      />
      {isFetchNextPageError && error && (
        <GeneralError error={error} minimal mode='inline' reset={loadMore} />
      )}
      {/* Stops after a failed page: the observer re-arms whenever loading
        ends, so leaving it live would retry the failing request in a loop. */}
      <LoadMoreTrigger
        onLoadMore={loadMore}
        hasMore={!!hasNextPage && !isFetchNextPageError}
        isLoading={isFetchingNextPage}
      />
    </>
  )
}
