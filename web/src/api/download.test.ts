// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { reposRequest } from './request'

const { saved } = vi.hoisted(() => ({ saved: vi.fn() }))

vi.mock('@mochi/web', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@mochi/web')>()),
  shellSaveBlob: saved,
}))

// A body that takes this many seconds to arrive, and ends as the request does.
function slowly(seconds: number) {
  return async (_url: unknown, init?: RequestInit) => {
    let sent = 0
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        const timer = setInterval(() => {
          controller.enqueue(new Uint8Array(10))
          if (++sent < seconds) return
          clearInterval(timer)
          controller.close()
        }, 1000)
        init?.signal?.addEventListener('abort', () => {
          clearInterval(timer)
          controller.error(new DOMException('aborted', 'AbortError'))
        })
      },
    })
    return new Response(body)
  }
}

// A download goes through the shared client as a blob and is saved under the
// name the server gives in Content-Disposition.
describe('reposRequest.download', () => {
  const fetched = vi.fn()

  beforeEach(() => {
    saved.mockReset().mockResolvedValue(true)
    fetched.mockReset()
    vi.stubGlobal('fetch', fetched)
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.unstubAllGlobals()
  })

  it('saves the bytes under the name the server gives', async () => {
    fetched.mockResolvedValue(
      new Response('zip bytes', {
        headers: { 'Content-Disposition': 'attachment; filename="repo.zip"' },
      })
    )
    await reposRequest.download('archive/zip', 'archive.zip')
    const [blob, name] = saved.mock.calls[0] as [Blob, string]
    expect(name).toBe('repo.zip')
    // Size, not .text(): jsdom's Blob has no .text(), and which Blob class
    // arrives depends on the Response the test environment supplies.
    expect(blob.size).toBe('zip bytes'.length)
    expect(fetched.mock.calls[0][1].method).toBe('GET')
  })

  it('falls back to the given name without Content-Disposition', async () => {
    fetched.mockResolvedValue(new Response('zip bytes'))
    await reposRequest.download('archive/zip', 'archive.zip')
    expect(saved.mock.calls[0][1]).toBe('archive.zip')
  })

  it('saves an archive that takes longer than 30 seconds to arrive', async () => {
    vi.useFakeTimers()
    fetched.mockImplementation(slowly(90))
    const done = reposRequest.download('archive/zip', 'archive.zip')
    done.catch(() => {})
    await vi.advanceTimersByTimeAsync(95_000)
    await done
    expect((saved.mock.calls[0][0] as Blob).size).toBe(900)
  })

  it('fails when the server refuses, with the response attached', async () => {
    fetched.mockResolvedValue(
      new Response('{"error":"not_found"}', { status: 404 })
    )
    const error = (await reposRequest
      .download('archive/zip', 'archive.zip')
      .catch((e: unknown) => e)) as { response?: { status: number } }
    expect(error.response?.status).toBe(404)
    expect(saved).not.toHaveBeenCalled()
  })
})
