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
import { GeneralSettingsTab } from './repository-tabs'

const state = vi.hoisted(() => ({ post: vi.fn(), invalidate: vi.fn() }))

vi.mock('@/api/request', async (original) => ({
  ...(await original<typeof import('@/api/request')>()),
  reposRequest: {
    post: (url: string, body: unknown) => state.post(url, body),
    get: () => Promise.resolve({ branches: [] }),
  },
}))
vi.mock('@tanstack/react-router', async (original) => ({
  ...(await original<typeof import('@tanstack/react-router')>()),
  useNavigate: () => vi.fn(),
  useRouter: () => ({ invalidate: state.invalidate }),
}))

const repository = '1TestEntityAbcdefghijkmnopqrstuvwxyz23456789ABCDEF'

function show(writers?: string) {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <I18nProvider i18n={i18n}>
        <GeneralSettingsTab
          repoId={repository}
          fingerprint='yUVSR7upX'
          name='Writers'
          path='writers'
          defaultBranch='trunk'
          writers={writers}
        />
      </I18nProvider>
    </QueryClientProvider>
  )
  return screen.getByRole('switch', {
    name: 'Only the creator of a branch or tag may write to it',
  })
}

beforeEach(() => {
  i18n.load('en', {})
  i18n.activate('en')
  state.post.mockReset().mockResolvedValue({ success: true })
  state.invalidate.mockReset().mockResolvedValue(undefined)
})

afterEach(cleanup)

describe('GeneralSettingsTab writers switch', () => {
  it('shows the stored setting', () => {
    expect(show('creator').getAttribute('aria-checked')).toBe('true')
    cleanup()
    expect(show('access').getAttribute('aria-checked')).toBe('false')
    cleanup()
    expect(show(undefined).getAttribute('aria-checked')).toBe('false')
  })

  it('sends creator when switched on and access when switched off', async () => {
    const control = show('access')
    fireEvent.click(control)
    await waitFor(() =>
      expect(state.post).toHaveBeenCalledWith(expect.any(String), {
        writers: 'creator',
      })
    )
    await waitFor(() =>
      expect(control.getAttribute('aria-checked')).toBe('true')
    )
    fireEvent.click(control)
    await waitFor(() =>
      expect(state.post).toHaveBeenLastCalledWith(expect.any(String), {
        writers: 'access',
      })
    )
  })

  it('puts the switch back when the server refuses', async () => {
    state.post.mockRejectedValue(new Error('refused'))
    const control = show('access')
    fireEvent.click(control)
    await waitFor(() => expect(state.post).toHaveBeenCalled())
    await waitFor(() =>
      expect(control.getAttribute('aria-checked')).toBe('false')
    )
    expect(state.invalidate).not.toHaveBeenCalled()
  })
})

// The page draws the route loader's info, so a saved change runs the loader
// again: the header, the browser title and the description above the tabs
// kept the old values until the user left the page.
describe('GeneralSettingsTab after a change', () => {
  it('reads the repository again once a setting is saved', async () => {
    fireEvent.click(show('access'))
    await waitFor(() => expect(state.invalidate).toHaveBeenCalled())
  })

  it('reads the repository again once it is renamed', async () => {
    show()
    fireEvent.click(screen.getByRole('button', { name: 'Edit name' }))
    const input = screen.getByDisplayValue('Writers')
    fireEvent.change(input, { target: { value: 'Renamed' } })
    fireEvent.keyDown(input, { key: 'Enter' })
    await waitFor(() =>
      expect(state.post).toHaveBeenCalledWith('rename', { name: 'Renamed' })
    )
    await waitFor(() => expect(state.invalidate).toHaveBeenCalled())
  })
})
