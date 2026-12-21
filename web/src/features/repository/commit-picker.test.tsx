// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { i18n } from '@lingui/core'
import { I18nProvider } from '@lingui/react'
import { render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { PickedBar } from './commit-picker'

vi.mock('@tanstack/react-router', () => ({
  Link: ({ children }: { children: ReactNode }) => <a>{children}</a>,
}))

const older = 'a'.repeat(40)
const newer = 'b'.repeat(40)

// The two picked commits and the arrow between them are one message, so a
// right-to-left catalogue can write the arrow pointing the way its text reads.
describe('PickedBar', () => {
  beforeEach(() => {
    i18n.loadAndActivate({ locale: 'en', messages: {} })
  })

  it('asks for the picked range as one message', () => {
    const original = i18n._.bind(i18n)
    const asked: string[] = []
    const spy = vi.spyOn(i18n, '_').mockImplementation((...args: unknown[]) => {
      const [id, values, options] = args as [
        string,
        Record<string, unknown>,
        { message?: string } | undefined,
      ]
      const message = options?.message
      if (typeof id === 'string' && message?.includes('→')) {
        asked.push(message)
        return original(id, values, {
          ...options,
          message: message.replace('→', '←'),
        })
      }
      return original(...(args as [string]))
    })
    try {
      render(
        <I18nProvider i18n={i18n}>
          <PickedBar
            picked={[newer, older]}
            commits={[
              { sha: newer, date: 2 },
              { sha: older, date: 1 },
            ]}
            fingerprint='repo'
            onClear={() => {}}
          />
        </I18nProvider>
      )
      expect(screen.getByText('aaaaaaa ← bbbbbbb')).toBeTruthy()
      expect(asked).toEqual(['{base} → {head}'])
    } finally {
      spy.mockRestore()
    }
  })
})
