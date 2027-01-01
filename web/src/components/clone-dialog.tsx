// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useState } from 'react'
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  Button,
  GeneralError,
  ResponsiveDialog,
  ResponsiveDialogContent,
  ResponsiveDialogDescription,
  ResponsiveDialogFooter,
  ResponsiveDialogHeader,
  ResponsiveDialogTitle,
  Input,
  Label,
  getErrorMessage,
  toast,
  toastAction,
  Skeleton,
  ConfirmDialog,
  useFormat,
  useAuthStore,
  getRouterBasepath,
  isDomainEntityRouting,
  shellClipboardWrite,
} from '@mochi/web'
import {
  Code,
  Loader2,
  Copy,
  Check,
  Plus,
  Trash2,
  ArrowLeft,
  Key,
} from 'lucide-react'
import { reposRequest } from '@/api/request'

interface TokenGetResponse {
  // Absent when the user already holds this credential: a token's plaintext
  // exists only at creation, so there is nothing to hand back a second time.
  token?: string
  existing?: boolean
  // When the credential stops working, in Unix seconds; 0 or absent where it
  // does not.
  expires?: number
}

interface TokenCreateResponse {
  token: string
}

interface Token {
  hash: string
  name: string
  created: number
  used: number
  expires: number
}

interface TokenListResponse {
  tokens: Token[]
}

interface CloneDialogProps {
  repoPath: string
  fingerprint: string
  /** The repository's info says anyone may read it: cloning needs no token. */
  allowRead?: boolean
}

type DialogView = 'loading' | 'clone' | 'manage' | 'create'

// Last check before the clipboard: a subscribed repository's path comes from a
// remote peer. Mirrors valid_path in repositories.star; anything else is
// "repo".
function cloneTarget(path: string) {
  const safe =
    /^[a-z0-9-]{1,100}$/.test(path) &&
    !path.startsWith('-') &&
    !path.endsWith('-')
  return safe ? path : 'repo'
}

export function CloneDialog({
  repoPath,
  fingerprint,
  allowRead,
}: CloneDialogProps) {
  const { t } = useLingui()
  const { formatTimestamp } = useFormat()
  const isAuthenticated = useAuthStore((s) => s.isAuthenticated)
  const [open, setOpen] = useState(false)
  const [view, setView] = useState<DialogView>('loading')
  const [cloneCommand, setCloneCommand] = useState<string | null>(null)
  const [copied, setCopied] = useState(false)
  const [newTokenName, setNewTokenName] = useState('')
  const [newToken, setNewToken] = useState<string | null>(null)
  const [tokenExisting, setTokenExisting] = useState(false)
  const [tokenExpires, setTokenExpires] = useState(0)
  // Whether the command shown was asked for with a token. The user's token
  // reaches every repository they can, so it is minted only when they ask for
  // one or the repository cannot be cloned without.
  const [tokenAsked, setTokenAsked] = useState(false)
  const [deleteHash, setDeleteHash] = useState<string | null>(null)
  const queryClient = useQueryClient()

  const buildCloneUrl = (token: string | null) => {
    let path: string
    if (isDomainEntityRouting()) {
      // Domain-routed entities serve git at the entity root (special-cased in web_action).
      path = getRouterBasepath().replace(/\/$/, '')
    } else {
      // Path-routed: /<app>/<fingerprint>/git, or /<fingerprint>/git under direct
      // entity routing. The fingerprint is the entity route param, not part of the
      // router basepath (which resolves only to the app root), so it must be
      // spliced in explicitly here.
      const first = window.location.pathname.match(/^\/([^/]+)/)?.[1] || ''
      const direct = /^[1-9A-HJ-NP-Za-km-z]{9}$/.test(first)
      path = direct ? `/${fingerprint}/git` : `/${first}/${fingerprint}/git`
    }
    const url = new URL(`${window.location.origin}${path}`)
    if (token) {
      url.username = 'none'
      url.password = token
    }
    // git clone command — git literal, never translated.
    // eslint-disable-next-line lingui/no-unlocalized-strings
    return `git clone ${url.toString()} ${cloneTarget(repoPath)}`
  }

  const {
    data: tokensData,
    isLoading: tokensLoading,
    error: tokensError,
    refetch: refetchTokens,
  } = useQuery({
    queryKey: ['tokens'],
    queryFn: async () => {
      return await reposRequest.get<TokenListResponse>('token/list')
    },
    enabled: open && view === 'manage',
  })

  const createMutation = useMutation({
    mutationFn: async (name: string) => {
      return await reposRequest.post<TokenCreateResponse>('token/create', {
        name,
      })
    },
    onSuccess: (data) => {
      setNewToken(data.token)
      setNewTokenName('')
      queryClient.invalidateQueries({ queryKey: ['tokens'] })
    },
  })

  const deleteMutation = useMutation({
    mutationFn: async (hash: string) => {
      await reposRequest.post('token/delete', { hash })
    },
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ['tokens'] })
    },
  })

  // The clone command with the user's token for this repository, minted the
  // first time. A failure leaves the plain command where there is one to
  // fall back to, and closes the dialog where there is not.
  const requestToken = async () => {
    setTokenAsked(true)
    setView('loading')
    try {
      // ensure, not create: create mints a permanent credential on every call;
      // ensure mints once and afterwards reports it exists.
      const response = await reposRequest.post<TokenGetResponse>(
        'token/ensure',
        { name: cloneTarget(repoPath) }
      )
      setTokenExisting(response.existing === true)
      setTokenExpires(response.expires ?? 0)
      setCloneCommand(buildCloneUrl(response.token ?? null))
      setView('clone')
    } catch (error) {
      toast.error(getErrorMessage(error, t`Failed to get token`))
      if (allowRead === true) {
        setTokenAsked(false)
        setCloneCommand(buildCloneUrl(null))
        setView('clone')
      } else {
        setOpen(false)
      }
    }
  }

  const handleOpen = async (isOpen: boolean) => {
    setOpen(isOpen)
    if (!isOpen) {
      // Reset state when closing
      setView('loading')
      setCloneCommand(null)
      setCopied(false)
      setNewTokenName('')
      setNewToken(null)
      setTokenAsked(false)
      setTokenExpires(0)
      return
    }
    // Anonymous viewers, and anyone on a repository anyone may read, get the
    // credential-less clone URL.
    if (!isAuthenticated || allowRead === true) {
      setCloneCommand(buildCloneUrl(null))
      setView('clone')
      return
    }
    await requestToken()
  }

  const handleCopy = async () => {
    if (cloneCommand) {
      // Only claim success once the write actually resolved.
      if (await shellClipboardWrite(cloneCommand)) {
        setCopied(true)
        toast.success(t`Copied to clipboard`)
        setTimeout(() => setCopied(false), 2000)
      }
    }
  }

  const handleCopyNewToken = async () => {
    if (newToken) {
      if (await shellClipboardWrite(buildCloneUrl(newToken))) {
        setCopied(true)
        toast.success(t`Copied to clipboard`)
        setTimeout(() => setCopied(false), 2000)
      }
    }
  }

  const handleCreate = async () => {
    if (!newTokenName.trim()) {
      toast.error(t`Please enter a token name`)
      return
    }
    try {
      await toastAction(createMutation.mutateAsync(newTokenName.trim()), {
        loading: t`Creating token...`,
        success: false,
        error: (e) => getErrorMessage(e, t`Failed to create token`),
      })
    } catch {
      // toast already shown
    }
  }

  const handleDelete = async () => {
    if (!deleteHash) return
    try {
      await toastAction(deleteMutation.mutateAsync(deleteHash), {
        loading: t`Deleting token...`,
        success: t`Token deleted`,
        error: (e) => getErrorMessage(e, t`Failed to delete token`),
      })
      setDeleteHash(null)
    } catch {
      // toast already shown
    }
  }

  const tokens = tokensData?.tokens || []

  const getTitle = () => {
    switch (view) {
      case 'manage':
        return t`Manage tokens`
      case 'create':
        return newToken ? t`Token created` : t`Create token`
      default:
        return t`Clone repository`
    }
  }

  const getDescription = () => {
    switch (view) {
      case 'manage':
        return null
      case 'create':
        return newToken
          ? t`Save this token now. You won't be able to see it again.`
          : t`Create a new authentication token.`
      default:
        return null
    }
  }

  return (
    <>
      <ResponsiveDialog open={open} onOpenChange={handleOpen}>
        <Button variant='outline' size='sm' onClick={() => handleOpen(true)}>
          <Code className='h-4 w-4' />
          <span className='sr-only sm:not-sr-only'>
            <Trans>Clone</Trans>
          </span>
        </Button>
        <ResponsiveDialogContent className='sm:max-w-4xl'>
          <ResponsiveDialogHeader>
            <ResponsiveDialogTitle>{getTitle()}</ResponsiveDialogTitle>
            {getDescription() && (
              <ResponsiveDialogDescription>
                {getDescription()}
              </ResponsiveDialogDescription>
            )}
          </ResponsiveDialogHeader>

          {view === 'loading' && (
            <div className='flex items-center justify-center py-8'>
              <Loader2 className='h-6 w-6 animate-spin' />
            </div>
          )}

          {view === 'clone' && cloneCommand && (
            <div className='space-y-4'>
              <div className='bg-muted flex items-center gap-2 rounded-md p-3 font-mono text-sm'>
                <code className='flex-1 overflow-x-auto whitespace-nowrap select-all'>
                  {cloneCommand}
                </code>
                <Button
                  variant='ghost'
                  size='sm'
                  onClick={handleCopy}
                  className='shrink-0'
                >
                  {copied ? (
                    <Check className='h-4 w-4' />
                  ) : (
                    <Copy className='h-4 w-4' />
                  )}
                </Button>
              </div>
              {isAuthenticated && !tokenAsked && (
                <Button variant='outline' onClick={() => void requestToken()}>
                  <Key className='h-4 w-4' />
                  <Trans>Clone with a token</Trans>
                </Button>
              )}
              {isAuthenticated && tokenAsked && (
                <p className='text-muted-foreground text-sm'>
                  {tokenExisting ? (
                    <Trans>
                      A token for this repository was issued earlier and cannot
                      be shown again.
                    </Trans>
                  ) : (
                    <Trans>
                      Save this token securely. You won't be able to see it
                      again.
                    </Trans>
                  )}
                  {tokenExpires > 0 && (
                    <>
                      {' '}
                      <Trans>
                        It works for this repository until{' '}
                        {formatTimestamp(tokenExpires)}.
                      </Trans>
                    </>
                  )}
                </p>
              )}
              <ResponsiveDialogFooter className='flex-row gap-2 sm:justify-between'>
                {isAuthenticated ? (
                  <Button variant='outline' onClick={() => setView('manage')}>
                    <Key className='h-4 w-4' />
                    <Trans>Manage tokens</Trans>
                  </Button>
                ) : (
                  <span />
                )}
                <Button variant='outline' onClick={() => setOpen(false)}>
                  <Check className='h-4 w-4' />
                  <Trans>Done</Trans>
                </Button>
              </ResponsiveDialogFooter>
            </div>
          )}

          {view === 'manage' && (
            <div className='space-y-4'>
              {tokensLoading ? (
                <div className='space-y-2'>
                  <Skeleton className='h-12 w-full' />
                  <Skeleton className='h-12 w-full' />
                </div>
              ) : tokensError && !tokensData ? (
                // A failed load is not a user without tokens.
                <GeneralError
                  error={tokensError}
                  minimal
                  mode='inline'
                  reset={() => void refetchTokens()}
                />
              ) : tokens.length === 0 ? (
                <p className='text-muted-foreground py-4 text-center text-sm'>
                  <Trans>No tokens yet.</Trans>
                </p>
              ) : (
                <div className='max-h-64 space-y-2 overflow-y-auto'>
                  {tokens.map((token) => (
                    <div
                      key={token.hash}
                      className='flex items-center justify-between rounded-md border p-3'
                    >
                      <div className='min-w-0 flex-1'>
                        <p className='truncate font-medium'>{token.name}</p>
                        <p className='text-muted-foreground text-xs'>
                          <Trans>
                            Created {formatTimestamp(token.created, t`Never`)}
                          </Trans>
                          {token.used ? (
                            <>
                              {' '}
                              ·{' '}
                              <Trans>
                                Last used{' '}
                                {formatTimestamp(token.used, t`Never`)}
                              </Trans>
                            </>
                          ) : (
                            ''
                          )}
                          {token.expires ? (
                            <>
                              {' '}
                              ·{' '}
                              <Trans>
                                Expires {formatTimestamp(token.expires)}
                              </Trans>
                            </>
                          ) : (
                            ''
                          )}
                        </p>
                      </div>
                      <Button
                        variant='ghost'
                        size='sm'
                        onClick={() => setDeleteHash(token.hash)}
                        disabled={deleteMutation.isPending}
                        loading={
                          deleteMutation.isPending &&
                          deleteMutation.variables === token.hash
                        }
                        icon={<Trash2 className='h-4 w-4' />}
                        aria-label={t`Delete token`}
                      />
                    </div>
                  ))}
                </div>
              )}
              <ResponsiveDialogFooter className='flex-row gap-2 sm:justify-between'>
                <Button variant='ghost' onClick={() => setView('clone')}>
                  <ArrowLeft className='h-4 w-4 rtl:rotate-180' />
                  <Trans>Back</Trans>
                </Button>
                <Button onClick={() => setView('create')}>
                  <Plus className='h-4 w-4' />
                  <Trans>Create token</Trans>
                </Button>
              </ResponsiveDialogFooter>
            </div>
          )}

          {view === 'create' && (
            <div className='space-y-4'>
              {newToken ? (
                <>
                  <div className='bg-muted flex items-center gap-2 rounded-md p-3 font-mono text-sm'>
                    <code className='flex-1 overflow-x-auto whitespace-nowrap select-all'>
                      {buildCloneUrl(newToken)}
                    </code>
                    <Button
                      variant='ghost'
                      size='sm'
                      onClick={handleCopyNewToken}
                      className='shrink-0'
                    >
                      {copied ? (
                        <Check className='h-4 w-4' />
                      ) : (
                        <Copy className='h-4 w-4' />
                      )}
                    </Button>
                  </div>
                  <p className='text-muted-foreground text-sm'>
                    <Trans>
                      Save this token securely. You won't be able to see it
                      again.
                    </Trans>
                  </p>
                  <ResponsiveDialogFooter>
                    <Button
                      onClick={() => {
                        setNewToken(null)
                        setView('manage')
                      }}
                    >
                      <Check className='size-4' />
                      <Trans>Done</Trans>
                    </Button>
                  </ResponsiveDialogFooter>
                </>
              ) : (
                <>
                  <div className='space-y-2'>
                    <Label htmlFor='token-name'>
                      <Trans>Token name</Trans>
                    </Label>
                    <Input
                      id='token-name'
                      placeholder={t`e.g., Work laptop`}
                      value={newTokenName}
                      onChange={(e) => setNewTokenName(e.target.value)}
                      onKeyDown={(e) => {
                        if (e.key === 'Enter') void handleCreate()
                      }}
                    />
                  </div>
                  <ResponsiveDialogFooter className='flex-row gap-2 sm:justify-between'>
                    <Button variant='ghost' onClick={() => setView('manage')}>
                      <ArrowLeft className='h-4 w-4 rtl:rotate-180' />
                      <Trans>Back</Trans>
                    </Button>
                    <Button
                      onClick={() => void handleCreate()}
                      loading={createMutation.isPending}
                      icon={<Plus className='size-4' />}
                    >
                      <Trans>Create</Trans>
                    </Button>
                  </ResponsiveDialogFooter>
                </>
              )}
            </div>
          )}
        </ResponsiveDialogContent>
      </ResponsiveDialog>

      <ConfirmDialog
        open={!!deleteHash}
        onOpenChange={() => setDeleteHash(null)}
        title={t`Delete token?`}
        desc={t`This will permanently delete this token. Any git clients using it will no longer be able to authenticate.`}
        confirmText={t`Delete`}
        icon={<Trash2 className='size-4' />}
        destructive
        isLoading={deleteMutation.isPending}
        handleConfirm={() => void handleDelete()}
      />
    </>
  )
}
