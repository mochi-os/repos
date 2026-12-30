// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { notFound } from '@tanstack/react-router'
import {
  createAppClient,
  getApiBasepath,
  getAppPath,
  getDomainEntity,
  getEntityFingerprint,
  isDomainEntityRouting,
  requestHelpers,
  shellSaveBlob,
  type HttpMethodConfig,
  type HttpRequestConfig,
} from '@mochi/web'
import endpoints from './endpoints'

const CLASS_ROUTES = ['new', 'settings']

function isEntityIdentifier(s: string): boolean {
  return (
    /^[1-9A-HJ-NP-Za-km-z]{9}$/.test(s) ||
    /^[1-9A-HJ-NP-Za-km-z]{50,51}$/.test(s)
  )
}

// The class-level action prefix. A domain serves the app at its root
// (git.mochi-os.org/ is the repositories app), so the domain check comes first:
// core publishes mochi:app on an entity domain route too, and that path may be
// another route on the domain - on git.mochi-os.org /repositories is a
// repository, whose info then stood in for every page's own.
export function appBasePath(): string {
  return isDomainEntityRouting() ? '/' : `${getAppPath()}/`
}

// The info the index page shows: on a page routed to one repository - an entity
// domain route such as git.mochi-os.org/chat, or a direct entity URL - that
// repository's own, at the page's action prefix; on the app's page, the list.
export function infoRequest(): { url: string; baseURL: string } {
  return getEntityFingerprint()
    ? { url: 'info', baseURL: getApiBasepath() }
    : { url: endpoints.repo.info, baseURL: appBasePath() }
}

// anonymousRefusal reports whether a failed class-level request is the server
// turning away a visitor with no account on the app's own path: nobody's
// repositories can be listed for them, so they belong on the sign-in landing
// page, where core sends anonymous visitors of every other app. On a
// domain-routed host the route owner's repositories answer anonymously, so a
// 401 there is an error to show.
export function anonymousRefusal(error: unknown): boolean {
  return requestHelpers.isAuthError(error) && !isDomainEntityRouting()
}

// What names a repository in a request path: its fingerprint, its entity id,
// or the path a domain route gives it.
const repository = /^(?!-$)[0-9A-Za-z_-]{1,100}$/

// The action prefix of the routed repository. The id is the route parameter,
// which the router has percent-decoded, so a link could make it hold a `/`,
// `?` or `#` and aim the page's own requests, with its token, at another
// action of the repository (`<fp>%2F-%2Fdelete%23`): anything that does not
// name a repository is not found, and nothing is requested.
export function repoBasePath(repoId: string): string {
  if (!repository.test(repoId)) throw notFound()
  const firstSegment = window.location.pathname.match(/^\/([^/]+)/)?.[1] || ''
  const isEntityContext = /^[1-9A-HJ-NP-Za-km-z]{9}$/.test(firstSegment)
  return isEntityContext || isDomainEntityRouting()
    ? `/${repoId}/-/`
    : `/${firstSegment}/${repoId}/-/`
}

// Where a request goes when the caller names no base: the routed repository's
// action prefix when the page is inside one, else the app root. On a domain
// route to a repository that is the route's own, whatever the page's path: a
// whole domain routed to one has its home page at "/", where the path names
// nothing.
function computeApiBasepath(
  pathname: string = window.location.pathname
): string {
  if (isDomainEntityRouting() && getDomainEntity()) {
    return getApiBasepath()
  }
  const directMatch = pathname.match(/^\/([^/]+)/)
  if (directMatch && isEntityIdentifier(directMatch[1])) {
    return `/${directMatch[1]}/-/`
  }

  const match = pathname.match(/^(\/[^/]+)\/([^/]+)/)
  if (
    match &&
    !CLASS_ROUTES.includes(match[2]) &&
    isEntityIdentifier(match[2])
  ) {
    return `${match[1]}/${match[2]}/-/`
  }

  if (directMatch && isDomainEntityRouting()) {
    return `/${directMatch[1]}/-/`
  }

  if (directMatch) {
    return `/${directMatch[1]}/`
  }

  return '/'
}

// The address of an action at the base a request naming none goes to: where a
// link the browser follows itself, such as a download, points.
export function actionAddress(url: string): string {
  return computeApiBasepath() + url
}

// The shared client supplies what every app needs: the bearer token gated on
// the request origin, cookie handling inside the shell, multipart boundaries,
// and the response interceptors that catch an HTML page where data was
// expected. Only the URL rules above and the envelope unwrap are this app's.
const client = createAppClient({ appName: 'repositories' })

function withBase<T extends { baseURL?: string }>(config?: T): T {
  return {
    ...(config ?? ({} as T)),
    baseURL: config?.baseURL ?? computeApiBasepath(),
  }
}

// Unwrap the data envelope ({"data": {...}}), and raise an application error
// the server put in a 200 body.
function unwrapData<T>(responseData: unknown): T {
  if (responseData && typeof responseData === 'object') {
    if ('error' in responseData) {
      const errorData = responseData as { error: string; status?: number }
      const error = new Error(errorData.error)
      ;(error as Error & { status?: number }).status = errorData.status || 400
      throw error
    }
    if ('data' in responseData) {
      return (responseData as { data: T }).data
    }
  }
  return responseData as T
}

export const reposRequest = {
  get: async <TResponse>(
    url: string,
    config?: Omit<HttpRequestConfig, 'url' | 'method'>
  ): Promise<TResponse> => {
    return unwrapData<TResponse>(
      await client.get<unknown>(url, withBase(config)) // method-ok: reposRequest.get itself; the gate scans its callers
    )
  },

  post: async <TResponse, TBody = unknown>(
    url: string,
    data?: TBody,
    config?: HttpMethodConfig<TBody>
  ): Promise<TResponse> => {
    return unwrapData<TResponse>(
      await client.post<unknown, TBody>(url, data, withBase(config))
    )
  },

  // Download a binary response and trigger a browser save. Falls back to a
  // generic filename if the server omits Content-Disposition.
  download: async (
    url: string,
    fallbackFilename: string,
    config?: Omit<HttpRequestConfig, 'url' | 'method' | 'responseType'>
  ): Promise<void> => {
    const response = await client.request<Blob>( // method-ok: reposRequest.download itself; the gate scans its callers
      // No timeout unless the caller sets one: a large archive takes longer
      // than the client's own 30 seconds.
      withBase({
        timeout: 0,
        ...config,
        method: 'GET',
        url,
        responseType: 'blob' as const,
      })
    )
    const cd = response.headers['content-disposition'] as string | undefined
    const match = cd?.match(/filename="?([^";]+)"?/)
    const filename = match?.[1] || fallbackFilename
    // A bare anchor-click save silently no-ops in the shell's sandboxed
    // iframe; shellSaveBlob hands the blob to the parent shell to save. The
    // empty Error message makes normalizeError fall through to the caller's
    // translated fallback.
    if (!(await shellSaveBlob(response.data, filename))) {
      throw new Error('')
    }
  },
}
