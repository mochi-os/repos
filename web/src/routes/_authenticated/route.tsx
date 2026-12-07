// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { useAuthStore } from '@mochi/web'
import { repoInfoQuery } from '@/hooks/use-repository'
import { RepositoriesLayout } from '@/components/layout/repositories-layout'

export const Route = createFileRoute('/_authenticated')({
  beforeLoad: async () => {
    const store = useAuthStore.getState()
    if (!store.isInitialized) {
      await store.initialize()
    }
  },
  // The sidebar's repositories, asked for beside the layout's code rather than
  // once it has mounted. Not awaited: the sidebar's query joins it, and so
  // does the list page's loader.
  loader: ({ context }) => {
    void context.queryClient.prefetchQuery(repoInfoQuery())
  },
  component: RepositoriesLayout,
})
