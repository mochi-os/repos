// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import {
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
} from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { CloneDialog } from './clone-dialog'

const state = vi.hoisted(() => ({
  post: vi.fn(),
  tokens: vi.fn(),
  signed: true,
}))

vi.mock('@/api/request', () => ({
  reposRequest: {
    post: (url: string, body: unknown) => state.post(url, body),
    get: () => state.tokens(),
  },
}))
vi.mock('@mochi/web', async (original) => ({
  ...(await original<typeof import('@mochi/web')>()),
  useAuthStore: (select: (s: { isAuthenticated: boolean }) => unknown) =>
    select({ isAuthenticated: state.signed }),
  isDomainEntityRouting: () => false,
}))

function show(allowRead?: boolean) {
  render(
    <QueryClientProvider
      client={
        new QueryClient({ defaultOptions: { queries: { retry: false } } })
      }
    >
      <I18nProvider i18n={i18n}>
        <CloneDialog
          repoPath='chat'
          fingerprint='yUVSR7upX'
          allowRead={allowRead}
        />
      </I18nProvider>
    </QueryClientProvider>
  )
  fireEvent.click(screen.getByRole('button', { name: 'Clone' }))
}

// The command the dialog shows.
async function command() {
  return (await screen.findByText(/^git clone /)).textContent ?? ''
}

beforeEach(() => {
  i18n.load('en', {})
  i18n.activate('en')
  state.signed = true
  state.post.mockReset().mockResolvedValue({ token: 'secret' })
  state.tokens.mockReset().mockResolvedValue({ tokens: [] })
  window.history.replaceState(null, '', '/repositories/yUVSR7upX')
})

afterEach(() => {
  cleanup()
})

describe('The Clone dialog', () => {
  it('shows a repository anyone may read by its plain address, minting nothing', async () => {
    show(true)
    expect(await command()).toBe(
      'git clone http://localhost:3000/repositories/yUVSR7upX/git chat'
    )
    expect(state.post).not.toHaveBeenCalled()
  })

  it('mints a token for one only when asked', async () => {
    show(true)
    await command()
    fireEvent.click(screen.getByRole('button', { name: 'Clone with a token' }))
    await waitFor(() => expect(state.post).toHaveBeenCalledTimes(1))
    expect(state.post).toHaveBeenCalledWith('token/ensure', { name: 'chat' })
    await waitFor(async () => expect(await command()).toContain('none:secret@'))
    expect(
      screen.queryByRole('button', { name: 'Clone with a token' })
    ).toBeNull()
  })

  it('mints one on opening a repository not everyone may read', async () => {
    show(false)
    await waitFor(() => expect(state.post).toHaveBeenCalledTimes(1))
    expect(await command()).toContain('none:secret@')
  })

  it('says how long the token it minted works', async () => {
    state.post.mockResolvedValue({ token: 'secret', expires: 1893456000 })
    show(false)
    expect(await command()).toContain('none:secret@')
    expect(
      await screen.findByText(/It works for this repository until/)
    ).toBeTruthy()
  })

  it('says nothing of an expiry the answer does not name', async () => {
    show(false)
    await command()
    expect(screen.queryByText(/It works for this repository until/)).toBeNull()
  })

  it('mints one where the page does not say who may read', async () => {
    show(undefined)
    await waitFor(() => expect(state.post).toHaveBeenCalledTimes(1))
  })

  it('falls back to the plain address when minting fails on a readable repository', async () => {
    state.post.mockRejectedValue(new Error('refused'))
    show(true)
    await command()
    fireEvent.click(screen.getByRole('button', { name: 'Clone with a token' }))
    await waitFor(() => expect(state.post).toHaveBeenCalledTimes(1))
    await waitFor(async () => expect(await command()).not.toContain('@'))
    expect(
      screen.getByRole('button', { name: 'Clone with a token' })
    ).toBeTruthy()
  })

  it('gives a signed-out visitor the plain address', async () => {
    state.signed = false
    show(false)
    expect(await command()).not.toContain('@')
    expect(state.post).not.toHaveBeenCalled()
    expect(
      screen.queryByRole('button', { name: 'Clone with a token' })
    ).toBeNull()
  })

  it('says the tokens failed to load and offers to try again, rather than that there are none', async () => {
    state.tokens.mockRejectedValueOnce(new Error('tokens are down'))
    show(true)
    await command()
    fireEvent.click(screen.getByRole('button', { name: 'Manage tokens' }))
    expect(await screen.findByText('tokens are down')).toBeTruthy()
    expect(screen.queryByText('No tokens yet.')).toBeNull()

    fireEvent.click(screen.getByRole('button', { name: 'Try again' }))
    expect(await screen.findByText('No tokens yet.')).toBeTruthy()
  })
})
