// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { cleanup, render, screen } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { RepositoryShareButton } from './repository-share-button'

const state = vi.hoisted(() => ({
  post: vi.fn(),
  // What Share was handed. The menu is lib/web's, tested there.
  props: null as null | {
    share: () => { text: string; url?: string }
    link?: () => Promise<string>
    labels: Record<string, string>
  },
}))

vi.mock('@/api/request', () => ({
  appBasePath: () => '/repositories/',
  reposRequest: {
    post: (url: string, body: unknown, config: unknown) =>
      state.post(url, body, config),
  },
}))
vi.mock('@mochi/web', async (original) => ({
  ...(await original<typeof import('@mochi/web')>()),
  ShareMenu: (
    props: NonNullable<typeof state.props> & { children: ReactNode }
  ) => {
    state.props = props
    return <>{props.children}</>
  },
}))

function show(isOwner = true) {
  render(
    <I18nProvider i18n={i18n}>
      <RepositoryShareButton
        fingerprint='yUVSR7upX'
        name='Chat'
        isOwner={isOwner}
      />
    </I18nProvider>
  )
  return state.props
}

beforeEach(() => {
  i18n.load('en', {})
  i18n.activate('en')
  state.post.mockReset().mockResolvedValue({ link: 'mochi://peer/yUVSR7upX' })
  state.props = null
  window.history.replaceState(null, '', '/repositories/yUVSR7upX')
})

afterEach(() => {
  cleanup()
})

describe('Sharing a repository', () => {
  it('is offered to its owner as Share, not Link', () => {
    const props = show()
    expect(screen.getByRole('button', { name: 'Share' })).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Link' })).toBeNull()
    expect(props?.labels).toEqual({
      feed: 'Post to a feed',
      chat: 'Send in a chat',
      copy: 'Copy link',
    })
  })

  it('is not offered to anyone else', () => {
    expect(show(false)).toBeNull()
    expect(screen.queryByRole('button', { name: 'Share' })).toBeNull()
  })

  it('shares its name and its page here', () => {
    expect(show()?.share()).toEqual({
      text: 'Chat',
      url: new URL('/repositories/yUVSR7upX', window.location.href).href,
    })
  })

  it('names its page under direct entity routing by the fingerprint alone', () => {
    window.history.replaceState(null, '', '/yUVSR7upX/tree/main')
    expect(show()?.share().url).toBe(
      new URL('/yUVSR7upX', window.location.href).href
    )
  })

  it('copies its mochi:// link, asked of the server', async () => {
    expect(await show()?.link?.()).toBe('mochi://peer/yUVSR7upX')
    expect(state.post).toHaveBeenCalledWith(
      'yUVSR7upX/-/share',
      {},
      { baseURL: '/repositories/' }
    )
  })
})
