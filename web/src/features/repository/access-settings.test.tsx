// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useEffect } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { cleanup, render, waitFor } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { AccessSettingsTab } from './repository-tabs'

// Every GET the tab makes, as the address it reaches: its base and its path.
const state = vi.hoisted(() => ({
  domain: false,
  asked: [] as string[],
}))

vi.mock('@mochi/web', async (original) => {
  const web = await original<typeof import('@mochi/web')>()
  return {
    ...web,
    isDomainEntityRouting: () => state.domain,
    // The dialog asks for people as soon as it is shown, as typing a name
    // into it would.
    AccessDialog: ({
      onUserSearch,
    }: {
      onUserSearch: (query: string) => void
    }) => {
      useEffect(() => onUserSearch('alice'), [onUserSearch])
      return null
    },
    AccessList: () => null,
  }
})

vi.mock('@/api/request', async (original) => ({
  ...(await original<typeof import('@/api/request')>()),
  reposRequest: {
    get: (url: string, config: { baseURL: string }) => {
      state.asked.push(config.baseURL + url)
      return Promise.resolve({ rules: [], results: [], groups: [] })
    },
    post: () => Promise.resolve({}),
  },
}))

const repository = '1TestEntityAbcdefghijkmnopqrstuvwxyz23456789ABCDEF'

function show() {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <I18nProvider i18n={i18n}>
        <AccessSettingsTab repoId={repository} />
      </I18nProvider>
    </QueryClientProvider>
  )
}

beforeEach(() => {
  i18n.load('en', {})
  i18n.activate('en')
  state.domain = false
  state.asked = []
})

afterEach(() => {
  cleanup()
  window.history.replaceState(null, '', '/')
})

// The Access tab finds people and groups through the repository's own
// actions: a domain routed to the repository answers no class-level action,
// so asked at the app's base the search and the group list failed there.
describe('AccessSettingsTab', () => {
  it("asks the repository's own people search and group list on the app's path", async () => {
    window.history.replaceState(null, '', '/repositories/abcdefghi/settings')
    show()
    await waitFor(() => {
      expect(state.asked).toContain(
        `/repositories/${repository}/-/users/search`
      )
      expect(state.asked).toContain(`/repositories/${repository}/-/groups`)
    })
  })

  it('asks them of the repository on a domain routed to it', async () => {
    state.domain = true
    window.history.replaceState(null, '', '/settings')
    show()
    await waitFor(() => {
      expect(state.asked).toContain(`/${repository}/-/users/search`)
      expect(state.asked).toContain(`/${repository}/-/groups`)
    })
    expect(
      state.asked.filter((address) => !address.startsWith(`/${repository}/-/`))
    ).toEqual([])
  })
})
