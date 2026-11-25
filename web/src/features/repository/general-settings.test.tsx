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

const state = vi.hoisted(() => ({ post: vi.fn() }))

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
}))

const repository = '1sfEACmTnQhBVgquGhaCs8Jw4SXKF9XY2apnUwJ63duq2QSxh5'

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
  })
})
