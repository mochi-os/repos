// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useEffect, useMemo, useState } from 'react'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import {
  createFileRoute,
  redirect,
  Link,
  useRouter,
} from '@tanstack/react-router'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Button,
  ConfirmDialog,
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
  Header,
  Main,
  PageHeader,
  usePageTitle,
  useAuthStore,
  GeneralError,
  toastAction,
  getErrorMessage,
  naturalCompare,
  isDomainEntityRouting,
  shellNavigateTop,
} from '@mochi/web'
import {
  Plus,
  FolderGit2,
  Loader2,
  MoreHorizontal,
  UserMinus,
} from 'lucide-react'
import endpoints from '@/api/endpoints'
import {
  reposRequest,
  appBasePath,
  anonymousRefusal,
  infoRequest,
} from '@/api/request'
import type {
  InfoResponse,
  Repository,
  RecommendationsResponse,
  RecommendedRepository,
} from '@/api/types'
import { serverHost } from '@/lib/validation'
import { useSidebarContext } from '@/context/sidebar-context'
import {
  getLastRepo,
  clearLastRepo,
  setLastRepo,
} from '@/hooks/use-repos-storage'
import {
  repoInfoQuery,
  useSubscribe,
  useUnsubscribe,
} from '@/hooks/use-repository'
import { InlineRepoSearch } from '@/features/repository/inline-repo-search'
import { RepositoryActions } from '@/features/repository/repository-actions'
import {
  RepositoryTabs,
  type RepositoryTabId,
} from '@/features/repository/repository-tabs'

const validTabs: RepositoryTabId[] = [
  'files',
  'commits',
  'branches',
  'tags',
  'settings',
  'access',
]

type IndexSearch = {
  tab?: RepositoryTabId
}

// Module-level flag to track if we've already done initial redirect check (resets on page refresh)
let hasCheckedRedirect = false

export const Route = createFileRoute('/_authenticated/')({
  validateSearch: (search: Record<string, unknown>): IndexSearch => ({
    tab: validTabs.includes(search.tab as RepositoryTabId)
      ? (search.tab as RepositoryTabId)
      : undefined,
  }),
  loader: async ({ context }) => {
    let info: InfoResponse
    try {
      // The class-level list is the one the layout's loader has already asked
      // for, so it joins that request rather than sending its own.
      const { url, baseURL } = infoRequest()
      info =
        url === endpoints.repo.info
          ? await context.queryClient.fetchQuery(repoInfoQuery())
          : await reposRequest.get<InfoResponse>(url, { baseURL })
    } catch (error) {
      // A visitor with no account on the app's own path: send them where core
      // sends anonymous visitors of every other app, rather than rendering a
      // refusal they cannot act on.
      if (anonymousRefusal(error)) {
        shellNavigateTop('/')
        return { entity: false, repositories: [] }
      }
      throw error
    }

    // Only redirect on first load, not on subsequent navigations
    if (hasCheckedRedirect) {
      return info
    }
    hasCheckedRedirect = true

    // In class context, check for last visited repository and redirect if it still exists
    // Skip redirect on domain-routed pages (e.g. git.mochi-os.org/) where the listing is the main view
    // Only for authenticated users — unauthenticated users should always see the listing
    if (
      !info.entity &&
      !isDomainEntityRouting() &&
      useAuthStore.getState().isAuthenticated
    ) {
      const lastRepoId = await getLastRepo()
      if (lastRepoId) {
        const repos = info.repositories || []
        const repoExists = repos.some(
          (r) => r.id === lastRepoId || r.fingerprint === lastRepoId
        )
        if (repoExists) {
          throw redirect({ to: '/$repoId', params: { repoId: lastRepoId } })
        } else {
          clearLastRepo()
        }
      }
    }

    return info
  },
  component: IndexPage,
  errorComponent: ({ error }) => <GeneralError error={error} />,
})

function IndexPage() {
  const data = Route.useLoaderData()

  // If we're in entity context, show the repository file browser
  if (data.entity && data.id) {
    return <RepositoryHomePage data={data} />
  }

  // Class context - show repository list
  return <RepositoryListPage repositories={data.repositories} />
}

function RepositoryHomePage({ data }: { data: InfoResponse }) {
  const { t } = useLingui()
  const { tab } = Route.useSearch()
  const navigate = Route.useNavigate()

  const setActiveTab = (newTab: RepositoryTabId) => {
    void navigate({ search: { tab: newTab }, replace: true })
  }

  const name = data.name || t`Repository`
  const fingerprint = data.fingerprint || data.id!
  usePageTitle(name)

  return (
    <>
      <Header className='border-b-0'>
        <div className='flex w-full items-center justify-between gap-2'>
          <div className='flex min-w-0 items-center gap-2'>
            <FolderGit2 className='h-5 w-5 shrink-0' />
            <h1 className='truncate text-lg font-semibold'>{name}</h1>
          </div>
          <RepositoryActions
            fingerprint={fingerprint}
            name={name}
            path={data.path || ''}
            downloadRef={
              (tab ?? 'files') === 'files'
                ? data.default_branch || 'HEAD'
                : undefined
            }
            allowRead={data.allow_read}
            subscription={data.remote ? { repoId: data.id!, name } : undefined}
          />
        </div>
      </Header>
      <Main spacingY='xs'>
        <RepositoryTabs
          repoId={data.id!}
          fingerprint={fingerprint}
          name={name}
          path={data.path || ''}
          defaultBranch={data.default_branch || 'main'}
          description={data.description}
          allowRead={data.allow_read}
          privacy={data.privacy}
          writers={data.writers}
          isOwner={data.isAdmin}
          activeTab={tab ?? 'files'}
          onTabChange={setActiveTab}
        />
      </Main>
    </>
  )
}

interface RepositoryListPageProps {
  repositories?: Repository[]
}

function RepositoryListPage({ repositories }: RepositoryListPageProps) {
  const { t } = useLingui()
  usePageTitle(t`Repositories`)
  const { openCreateDialog } = useSidebarContext()
  const queryClient = useQueryClient()
  const router = useRouter()
  const subscribe = useSubscribe()
  const unsubscribe = useUnsubscribe()
  const [pendingRepoId, setPendingRepoId] = useState<string | null>(null)
  const [unsubscribeId, setUnsubscribeId] = useState<string | null>(null)
  const isLoggedIn = useAuthStore((s) => s.isAuthenticated)
  const domainRouted = useMemo(() => isDomainEntityRouting(), [])

  // Store "all repositories" as the last location (authenticated users only)
  useEffect(() => {
    if (isLoggedIn) setLastRepo(null)
  }, [isLoggedIn])

  const sortedRepositories = useMemo(
    () =>
      [...(repositories ?? [])].sort((a, b) => naturalCompare(a.name, b.name)),
    [repositories]
  )
  const hasRepos = sortedRepositories.length > 0

  // Set of subscribed repository IDs for inline search
  const subscribedRepoIds = useMemo(
    () =>
      new Set(
        sortedRepositories.flatMap((r) =>
          [r.id, r.fingerprint].filter((x): x is string => !!x)
        )
      ),
    [sortedRepositories]
  )

  // Recommendations query (only for logged-in users)
  const { data: recommendationsData, isError: isRecommendationsError } =
    useQuery({
      queryKey: ['repositories', 'recommendations'],
      queryFn: () =>
        reposRequest.get<RecommendationsResponse>(
          endpoints.repo.recommendations,
          { baseURL: appBasePath() }
        ),
      retry: false,
      refetchOnWindowFocus: false,
      enabled: isLoggedIn,
    })
  const recommendations = recommendationsData?.repositories ?? []

  const handleSubscribeRecommendation = async (repo: RecommendedRepository) => {
    setPendingRepoId(repo.id)
    try {
      await toastAction(
        subscribe.mutateAsync({
          repository: repo.id,
          server: repo.server || undefined,
        }),
        {
          loading: t`Subscribing...`,
          success: t`Subscribed`,
          error: (e) => getErrorMessage(e, t`Failed to subscribe`),
        }
      )
      await queryClient.invalidateQueries({
        queryKey: ['repositories', 'recommendations'],
      })
      await router.invalidate()
    } catch {
      // toast already shown
    } finally {
      setPendingRepoId(null)
    }
  }

  const refreshRepos = () => {
    void router.invalidate()
  }

  // In domain-routed context, use /<path>; otherwise use fingerprint.
  // Both resolve through the $repoId route via its info loader.
  const repoParam = (repo: Repository): string => {
    if (domainRouted && repo.path) return repo.path
    return repo.fingerprint ?? repo.id
  }

  return (
    <>
      <PageHeader
        title={t`Repositories`}
        icon={<FolderGit2 className='size-4 md:size-5' />}
      />
      <Main>
        <div className='container mx-auto p-0 sm:p-6'>
          {!hasRepos ? (
            <div className='flex flex-col items-center justify-center p-8 text-center'>
              <FolderGit2 className='text-muted-foreground mx-auto mb-3 h-10 w-10 opacity-50' />
              <p className='text-muted-foreground mb-1 text-sm font-medium'>
                <Trans>Repositories</Trans>
              </p>
              <p className='text-muted-foreground mb-4 max-w-sm text-xs'>
                {isLoggedIn
                  ? t`You have no repositories yet.`
                  : t`No public repositories.`}
              </p>
              {isLoggedIn && (
                <>
                  <InlineRepoSearch
                    subscribedIds={subscribedRepoIds}
                    onRefresh={refreshRepos}
                  />
                  <Button
                    variant='outline'
                    onClick={openCreateDialog}
                    className='mt-4'
                  >
                    <Plus className='me-2 h-4 w-4' />
                    <Trans>Create a new repository</Trans>
                  </Button>
                </>
              )}

              {/* Recommendations Section (logged-in only) */}
              {isLoggedIn &&
                !isRecommendationsError &&
                recommendations.filter((rec) => !subscribedRepoIds.has(rec.id))
                  .length > 0 && (
                  <>
                    <hr className='my-6 w-full max-w-md border-t' />
                    <div className='w-full max-w-md'>
                      <p className='text-muted-foreground mb-3 text-xs font-medium tracking-wide uppercase'>
                        <Trans>Recommended repositories</Trans>
                      </p>
                      <div className='divide-border divide-y rounded-lg border text-start'>
                        {recommendations
                          .filter((rec) => !subscribedRepoIds.has(rec.id))
                          .map((rec) => {
                            const isPending = pendingRepoId === rec.id

                            return (
                              <div
                                key={rec.id}
                                className='hover:bg-hover flex items-center justify-between gap-3 px-4 py-3 transition-colors'
                              >
                                <div className='flex min-w-0 flex-1 items-center gap-3'>
                                  <div className='bg-primary/10 flex h-8 w-8 shrink-0 items-center justify-center rounded-md'>
                                    <FolderGit2 className='text-primary h-4 w-4' />
                                  </div>
                                  <div className='flex min-w-0 flex-1 flex-col'>
                                    <span className='truncate text-sm font-medium'>
                                      {rec.name}
                                    </span>
                                    {rec.blurb && (
                                      <span className='text-muted-foreground truncate text-xs'>
                                        {rec.blurb}
                                      </span>
                                    )}
                                  </div>
                                </div>
                                <Button
                                  size='sm'
                                  onClick={() =>
                                    handleSubscribeRecommendation(rec)
                                  }
                                  disabled={isPending}
                                >
                                  {/* button-icon-ok: Subscribe has no conventional glyph; every sibling app ships it text-only */}
                                  {isPending ? (
                                    <Loader2 className='h-4 w-4 animate-spin' />
                                  ) : (
                                    <Trans>Subscribe</Trans>
                                  )}
                                </Button>
                              </div>
                            )
                          })}
                      </div>
                    </div>
                  </>
                )}
            </div>
          ) : (
            <div className='divide-y rounded-lg border'>
              {sortedRepositories.map((repo) => (
                <Link
                  preload={false}
                  key={repo.id}
                  to='/$repoId'
                  params={{ repoId: repoParam(repo) }}
                  className='hover:bg-hover flex items-center gap-3 px-4 py-3 transition-colors'
                >
                  <FolderGit2 className='text-muted-foreground h-5 w-5 shrink-0' />
                  <div className='min-w-0 flex-1'>
                    <div className='font-medium'>{repo.name}</div>
                    {repo.description && (
                      <div className='text-muted-foreground truncate text-sm'>
                        {repo.description}
                      </div>
                    )}
                  </div>
                  {isLoggedIn && repo.owner === 0 && (
                    <DropdownMenu>
                      <DropdownMenuTrigger asChild>
                        <button
                          type='button'
                          aria-label={t`More actions`}
                          className='hover:bg-hover shrink-0 rounded-md p-1 transition-colors'
                          onClick={(e) => e.preventDefault()}
                        >
                          <MoreHorizontal className='text-muted-foreground size-4' />
                        </button>
                      </DropdownMenuTrigger>
                      <DropdownMenuContent align='end'>
                        <DropdownMenuItem
                          onClick={(e) => {
                            e.preventDefault()
                            setUnsubscribeId(repo.id)
                          }}
                        >
                          <Trans>Unsubscribe</Trans>
                        </DropdownMenuItem>
                      </DropdownMenuContent>
                    </DropdownMenu>
                  )}
                  {repo.owner === 0 && serverHost(repo.server) && (
                    <span className='text-muted-foreground shrink-0 text-xs'>
                      {serverHost(repo.server)}
                    </span>
                  )}
                </Link>
              ))}
            </div>
          )}
        </div>
      </Main>

      <ConfirmDialog
        open={!!unsubscribeId}
        onOpenChange={(open) => {
          if (!open) setUnsubscribeId(null)
        }}
        title={t`Unsubscribe`}
        desc={t`Are you sure you want to unsubscribe from this repository?`}
        confirmText={t`Unsubscribe`}
        icon={<UserMinus className='size-4' />}
        destructive
        isLoading={unsubscribe.isPending}
        handleConfirm={async () => {
          if (!unsubscribeId) return
          try {
            await toastAction(unsubscribe.mutateAsync(unsubscribeId), {
              loading: t`Unsubscribing...`,
              success: t`Unsubscribed`,
              error: (e) => getErrorMessage(e, t`Failed to unsubscribe`),
            })
            setUnsubscribeId(null)
            void router.invalidate()
          } catch {
            // toast already shown
          }
        }}
      />
    </>
  )
}
