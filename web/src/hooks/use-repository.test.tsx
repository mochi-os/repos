// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { useAuthStore } from '@mochi/web'
import { act, renderHook, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { useDiffStyle, useTreeListing } from './use-repository'

const { get, post } = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }))
vi.mock('@/api/request', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/api/request')>()),
  reposRequest: { get, post },
}))

describe('useDiffStyle', () => {
  const withQueries = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider
      client={
        new QueryClient({ defaultOptions: { queries: { retry: false } } })
      }
    >
      {children}
    </QueryClientProvider>
  )

  beforeEach(() => {
    get.mockReset()
    post.mockReset()
    get.mockResolvedValue({ style: 'unified' })
    post.mockImplementation(async (_url: string, body: unknown) => body)
  })

  const pick = async (authenticated: boolean) => {
    useAuthStore.setState({ isAuthenticated: authenticated })
    const { result } = renderHook(() => useDiffStyle(), {
      wrapper: withQueries,
    })
    await waitFor(() => expect(get).toHaveBeenCalled())
    act(() => result.current[1]('split'))
    expect(result.current[0]).toBe('split')
  }

  it("saves a signed-in reader's choice as their preference", async () => {
    await pick(true)
    await waitFor(() =>
      expect(post).toHaveBeenCalledWith('diff/preference/set', {
        style: 'split',
      })
    )
  })

  // The preference cannot be kept for a reader who is not signed in, and the
  // server refuses the write; the choice lasts as long as the page.
  it("keeps a signed-out reader's choice on the page and sends nothing", async () => {
    await pick(false)
    await new Promise((resolve) => setTimeout(resolve, 20))
    expect(post).not.toHaveBeenCalled()
  })
})

// A large folder is listed a page at a time (#461): the next page is asked for
// after the last entry the page before held, and added to it.
describe('useTreeListing', () => {
  const withQueries = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider
      client={
        new QueryClient({ defaultOptions: { queries: { retry: false } } })
      }
    >
      {children}
    </QueryClientProvider>
  )
  const entry = (name: string) => ({ name, type: 'file', sha: name })

  beforeEach(() => {
    get.mockReset()
    get.mockImplementation(
      async (_url: string, config?: { params?: { after?: string } }) =>
        config?.params?.after === 'b'
          ? { ref: 'main', path: '', entries: [entry('c')], more: false }
          : { ref: 'main', path: '', entries: [entry('a'), entry('b')], more: true }
    )
  })

  it('asks for the page after the last entry and adds it to the listing', async () => {
    const { result } = renderHook(() => useTreeListing('repo', 'main', ''), {
      wrapper: withQueries,
    })
    await waitFor(() => expect(result.current.entries).toHaveLength(2))
    expect(result.current.more).toBe(true)
    await act(() => result.current.loadMore())
    expect(get).toHaveBeenLastCalledWith(
      'tree/main',
      expect.objectContaining({ params: { after: 'b' } })
    )
    expect(result.current.entries.map((e) => e.name)).toEqual(['a', 'b', 'c'])
    expect(result.current.more).toBe(false)
  })

  it("asks for the next page at the server's cursor, unchanged", async () => {
    get.mockImplementation(
      async (_url: string, config?: { params?: { after?: string } }) =>
        config?.params?.after === 'b/'
          ? { ref: 'main', path: '', entries: [entry('b0')], more: false }
          : {
              ref: 'main',
              path: '',
              entries: [entry('a'), { ...entry('b'), type: 'tree' }],
              more: true,
              next: 'b/',
            }
    )
    const { result } = renderHook(() => useTreeListing('repo', 'main', ''), {
      wrapper: withQueries,
    })
    await waitFor(() => expect(result.current.entries).toHaveLength(2))
    await act(() => result.current.loadMore())
    // A folder's cursor ends in "/", where git orders the folder: a bare
    // name would place a page after a removed folder among the files git
    // orders between "b" and "b/".
    expect(get).toHaveBeenLastCalledWith(
      'tree/main',
      expect.objectContaining({ params: { after: 'b/' } })
    )
    expect(result.current.entries.map((e) => e.name)).toEqual(['a', 'b', 'b0'])
  })

  it('asks for nothing more of a folder listed whole', async () => {
    get.mockResolvedValue({ ref: 'main', path: '', entries: [entry('a')] })
    const { result } = renderHook(() => useTreeListing('repo', 'main', ''), {
      wrapper: withQueries,
    })
    await waitFor(() => expect(result.current.entries).toHaveLength(1))
    expect(result.current.more).toBe(false)
    await act(() => result.current.loadMore())
    expect(get).toHaveBeenCalledTimes(1)
  })
})
