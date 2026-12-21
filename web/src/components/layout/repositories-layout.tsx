// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useCallback, useMemo } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import { useLocation, useNavigate } from '@tanstack/react-router'
import { useLingui } from '@lingui/react/macro'
import {
  AuthenticatedLayout,
  useAuthStore,
  type SidebarData,
  type NavItem,
  naturalCompare,
  isDomainEntityRouting,
} from '@mochi/web'
import { FolderGit2, Plus, Search } from 'lucide-react'
import { SidebarProvider, useSidebarContext } from '@/context/sidebar-context'
import { useRepoInfo, repoKeys } from '@/hooks/use-repository'
import { CreateRepositoryDialog } from '@/features/repository/create-repository-dialog'
import { setLastRepo } from '@/hooks/use-repos-storage'

function RepositoriesLayoutInner() {
  const { t } = useLingui()
  const { data } = useRepoInfo()
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const location = useLocation()
  const isLoggedIn = useAuthStore((s) => s.isAuthenticated)
  const domainRouted = useMemo(() => isDomainEntityRouting(), [])

  const { createDialogOpen, openCreateDialog, closeCreateDialog } =
    useSidebarContext()

  // Get repositories from data
  const repositories = useMemo(
    () => data?.repositories ?? [],
    [data?.repositories]
  )

  // Handle "All repositories" click - navigate and refresh the list
  const handleAllReposClick = useCallback(() => {
    // Picking All repositories makes it what the app opens on.
    if (isLoggedIn) setLastRepo(null)
    queryClient.invalidateQueries({ queryKey: repoKeys.info() })
    navigate({ to: '/' })
  }, [isLoggedIn, queryClient, navigate])

  const sidebarData: SidebarData = useMemo(() => {
    // Sort repositories alphabetically by name
    const sortedRepos = [...repositories].sort((a, b) =>
      naturalCompare(a.name, b.name)
    )

    // Build repository items - use path for domain-routed URLs, fingerprint otherwise
    const repoItems: NavItem[] = sortedRepos.map((repo) => ({
      title: repo.name,
      url: domainRouted && repo.path ? '/' + repo.path : '/' + repo.fingerprint,
      // Picking a repository here makes it the one the app opens on;
      // opening it from a link does not.
      onSelect: () => {
        if (isLoggedIn) setLastRepo(repo.fingerprint || repo.id)
      },
      icon: FolderGit2,
    }))

    const allReposItem: NavItem = {
      title: t`All repositories`,
      onClick: handleAllReposClick,
      icon: FolderGit2,
      aggregate: true,
      isActive: location.pathname === '/',
    }

    // Bottom items (logged-in only)
    const bottomItems: NavItem[] = isLoggedIn
      ? [
          { title: t`Find repositories`, icon: Search, url: '/find' },
          {
            title: t`Create repository`,
            icon: Plus,
            onClick: openCreateDialog,
          },
        ]
      : []

    const groups: SidebarData['navGroups'] = [
      {
        title: '',
        items: [allReposItem, ...repoItems],
      },
    ]

    if (bottomItems.length > 0) {
      groups.push({
        title: '',
        separator: true,
        items: bottomItems,
      })
    }

    return { navGroups: groups }
  }, [
    repositories,
    handleAllReposClick,
    openCreateDialog,
    location.pathname,
    isLoggedIn,
    domainRouted,
    t,
  ])

  return (
    <>
      <AuthenticatedLayout sidebarData={sidebarData} />

      {/* Create Repository Dialog */}
      {isLoggedIn && (
        <CreateRepositoryDialog
          open={createDialogOpen}
          onOpenChange={(open) => {
            if (!open) closeCreateDialog()
          }}
          hideTrigger
        />
      )}
    </>
  )
}

export function RepositoriesLayout() {
  return (
    <SidebarProvider>
      <RepositoriesLayoutInner />
    </SidebarProvider>
  )
}
