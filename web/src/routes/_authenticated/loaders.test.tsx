// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
// The layout's loader asks for the sidebar's repositories beside the layout's
// code, rather than once the layout has mounted. The list page's loader and
// the sidebar's hook share its options, so the list arrives once. Each case
// holds every answer back, so a request seen at all was sent before any answer
// arrived; then it lets them through, mounts the sidebar's hook, and counts
// again.
import type { ReactNode } from 'react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { renderHook } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { useRepoInfo } from '@/hooks/use-repository'
import { Route as index } from './index'
import { Route as layout } from './route'

const state = vi.hoisted(() => ({
  asked: [] as string[],
  held: [] as (() => void)[],
  holding: true,
}))

// Records a request and holds its answer until release().
function ask(name: string, answer: unknown) {
  state.asked.push(name)
  return new Promise((resolve) => {
    if (state.holding) state.held.push(() => resolve(answer))
    else resolve(answer)
  })
}

vi.mock('@/api/request', async (original) => ({
  ...(await original<typeof import('@/api/request')>()),
  reposRequest: {
    get: (url: string) => ask(url, { entity: false, repositories: [] }),
    post: vi.fn(),
    download: vi.fn(),
  },
}))

beforeEach(() => {
  state.asked = []
  state.held = []
  state.holding = true
})

// As the app's own client: nothing is fresh unless its query says so.
function client() {
  return new QueryClient({
    defaultOptions: { queries: { retry: false, staleTime: 0 } },
  })
}

// Call a route's loader as the router does, with what each reads.
function load(route: { options: object }, queryClient: QueryClient) {
  const { loader } = route.options as { loader: (match: object) => unknown }
  return loader({ context: { queryClient }, params: {} })
}

function release() {
  state.holding = false
  for (const answer of state.held) answer()
  state.held = []
}

async function settled(queryClient: QueryClient) {
  await vi.waitFor(() =>
    expect(
      queryClient
        .getQueryCache()
        .getAll()
        .every((query) => query.state.status === 'success')
    ).toBe(true)
  )
}

// Mount the sidebar's own hook on the loader's answer, and give any request
// it would send the time to go.
async function mount(queryClient: QueryClient) {
  const wrapper = ({ children }: { children: ReactNode }) => (
    <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>
  )
  renderHook(() => useRepoInfo(), { wrapper })
  await new Promise((resolve) => setTimeout(resolve, 20))
}

describe('repositories route loaders', () => {
  it('the layout asks for the repositories before it mounts', async () => {
    const queryClient = client()
    load(layout, queryClient)
    expect(state.asked).toEqual(['-/info'])
    expect(state.held).toHaveLength(1)

    release()
    await settled(queryClient)
    await mount(queryClient)
    expect(state.asked).toEqual(['-/info'])
  })

  it('the list page asks for the repositories once', async () => {
    const queryClient = client()
    load(layout, queryClient)
    const page = load(index, queryClient)
    expect(state.asked).toEqual(['-/info'])

    release()
    await page
    await settled(queryClient)
    await mount(queryClient)
    expect(state.asked).toEqual(['-/info'])
  })
})
