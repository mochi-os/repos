// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { useAuthStore } from '@mochi/web'
import { fireEvent, render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { RepositoriesLayout } from './repositories-layout'

const state = vi.hoisted(() => ({
  /** The repository saved as the one the app opens on, null for All. */
  last: vi.fn(),
}))

vi.mock('@/hooks/use-repos-storage', () => ({ setLastRepo: state.last }))
vi.mock('@/hooks/use-repository', () => ({
  repoKeys: { info: () => ['repositories', 'info'] },
  useRepoInfo: () => ({
    data: {
      repositories: [
        { id: '1EntityId', fingerprint: 'fp', name: 'Mine', path: 'mine' },
      ],
    },
  }),
}))
vi.mock('@/features/repository/create-repository-dialog', () => ({
  CreateRepositoryDialog: () => null,
}))
vi.mock('@tanstack/react-router', () => ({
  useLocation: () => ({ pathname: '/' }),
  useNavigate: () => vi.fn(),
}))
vi.mock('@mochi/web', async (original) => ({
  ...(await original<typeof import('@mochi/web')>()),
  // The sidebar's entries, each a button.
  AuthenticatedLayout: ({
    sidebarData,
  }: {
    sidebarData: {
      navGroups: {
        items: { title: string; onClick?: () => void; onSelect?: () => void }[]
      }[]
    }
  }) => (
    <ul>
      {sidebarData.navGroups
        .flatMap((group) => group.items)
        .map((item) => (
          <li key={item.title}>
            <button type='button' onClick={item.onClick ?? item.onSelect}>
              {item.title}
            </button>
          </li>
        ))}
    </ul>
  ),
  isDomainEntityRouting: () => false,
}))

function show() {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <I18nProvider i18n={i18n}>
        <RepositoriesLayout />
      </I18nProvider>
    </QueryClientProvider>
  )
}

describe('repositories layout picks', () => {
  beforeEach(() => {
    i18n.loadAndActivate({ locale: 'en', messages: {} })
    state.last.mockClear()
    useAuthStore.setState({ isAuthenticated: true })
  })

  it('keeps the repository picked in the sidebar, or All repositories, as what the app opens on', () => {
    show()
    fireEvent.click(screen.getByRole('button', { name: 'Mine' }))
    expect(state.last).toHaveBeenLastCalledWith('fp')
    fireEvent.click(screen.getByRole('button', { name: 'All repositories' }))
    expect(state.last).toHaveBeenLastCalledWith(null)
    fireEvent.click(screen.getByRole('button', { name: 'Find repositories' }))
    expect(state.last).toHaveBeenCalledTimes(2)
  })

  it('keeps nothing for a visitor who is not signed in', () => {
    useAuthStore.setState({ isAuthenticated: false })
    show()
    fireEvent.click(screen.getByRole('button', { name: 'Mine' }))
    fireEvent.click(screen.getByRole('button', { name: 'All repositories' }))
    expect(state.last).not.toHaveBeenCalled()
  })
})
