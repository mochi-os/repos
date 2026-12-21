// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { useState, useCallback, useEffect } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useNavigate, useRouter } from '@tanstack/react-router'
import { Trans, useLingui } from '@lingui/react/macro'
import {
  CardDescription,
  Button,
  Label,
  Textarea,
  Select,
  Switch,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
  Input,
  ConfirmDialog,
  StickyBar,
  Tabs,
  TabsList,
  TabsTrigger,
  toastAction,
  getErrorMessage,
  AccessDialog,
  AccessList,
  DataChip,
  type AccessLevel,
  type AccessRule,
} from '@mochi/web'
import { Check, Loader2, Pencil, Plus, Trash2, X } from 'lucide-react'
import endpoints from '@/api/endpoints'
import { reposRequest, repoBasePath } from '@/api/request'
import { DISALLOWED_NAME_CHARS, isValidPath } from '@/lib/validation'
import { useTreeListing, useBranches, repoKeys } from '@/hooks/use-repository'
import { RefSelector } from '@/components/ref-selector'
import { BranchesList } from './branches-list'
import { CommitsList } from './commits-list'
import { CompareButton } from './compare-button'
import { FileListing } from './file-browser'
import { stickyBarClass, useRepositoryTabs, type RepositoryTabId } from './tabs'
import { TagsList } from './tags-list'

export type { RepositoryTabId }

interface RepositoryTabsProps {
  repoId: string
  fingerprint: string
  name: string
  path: string
  defaultBranch: string
  description?: string
  allowRead?: boolean
  privacy?: string
  writers?: string
  isOwner?: boolean
  activeTab: RepositoryTabId
  onTabChange: (tab: RepositoryTabId) => void
}

const tabsWithBranchSelector = new Set<RepositoryTabId>(['files', 'commits'])

export function RepositoryTabs({
  repoId,
  fingerprint,
  name,
  path,
  defaultBranch,
  description,
  allowRead,
  privacy,
  writers,
  isOwner,
  activeTab,
  onTabChange,
}: RepositoryTabsProps) {
  const [currentRef, setCurrentRef] = useState(defaultBranch)
  const { data: branchesData } = useBranches(repoId)
  const branches = branchesData?.branches || []

  // Filter tabs based on ownership
  const tabs = useRepositoryTabs()
  const visibleTabs = tabs.filter((tab) => !tab.ownerOnly || isOwner)

  return (
    <div className='space-y-4'>
      {description && (
        <CardDescription className='text-base'>{description}</CardDescription>
      )}

      {/* Tab bar and branch selector, pinned while the list scrolls */}
      <StickyBar className={stickyBarClass}>
        <Tabs
          variant='underline'
          value={activeTab}
          onValueChange={(value) => onTabChange(value as typeof activeTab)}
        >
          <TabsList>
            {visibleTabs.map((tab) => (
              <TabsTrigger
                key={tab.id}
                value={tab.id}
                className='gap-2'
                aria-label={tab.label}
              >
                {tab.icon}
                <span className='hidden sm:inline'>{tab.label}</span>
              </TabsTrigger>
            ))}
          </TabsList>
        </Tabs>

        {/* Branch selector - shared across files/commits tabs */}
        {tabsWithBranchSelector.has(activeTab) && branches.length > 0 && (
          <div className='flex flex-wrap items-center gap-2'>
            <RefSelector
              branches={branches}
              value={currentRef}
              onValueChange={setCurrentRef}
            />
            {activeTab === 'commits' && (
              <CompareButton
                fingerprint={fingerprint}
                base={defaultBranch}
                head={currentRef}
              />
            )}
          </div>
        )}
      </StickyBar>

      {/* Tab content */}
      <div className='pt-2'>
        {activeTab === 'files' && (
          <FilesTab
            repoId={repoId}
            fingerprint={fingerprint}
            currentRef={currentRef}
          />
        )}
        {activeTab === 'commits' && (
          <CommitsList
            repoId={repoId}
            fingerprint={fingerprint}
            currentRef={currentRef}
          />
        )}
        {activeTab === 'branches' && (
          <BranchesList
            repoId={repoId}
            fingerprint={fingerprint}
            defaultBranch={defaultBranch}
            canManage={isOwner}
          />
        )}
        {activeTab === 'tags' && (
          <TagsList repoId={repoId} fingerprint={fingerprint} />
        )}
        {activeTab === 'settings' && isOwner && (
          <GeneralSettingsTab
            repoId={repoId}
            fingerprint={fingerprint}
            name={name}
            path={path}
            description={description}
            defaultBranch={defaultBranch}
            allowRead={allowRead}
            privacy={privacy}
            writers={writers}
          />
        )}
        {activeTab === 'access' && isOwner && (
          <AccessSettingsTab repoId={repoId} />
        )}
      </div>
    </div>
  )
}

// ============================================================================
// Files Tab
// ============================================================================

function FilesTab({
  repoId,
  fingerprint,
  currentRef,
}: {
  repoId: string
  fingerprint: string
  currentRef: string
}) {
  const listing = useTreeListing(repoId, currentRef, '')
  return (
    <FileListing
      fingerprint={fingerprint}
      currentRef={currentRef}
      currentPath=''
      entries={listing.entries}
      isLoading={listing.isLoading}
      error={listing.error}
      more={listing.more}
      onLoadMore={() => void listing.loadMore()}
      loadingMore={listing.loadingMore}
      moreError={listing.moreError}
    />
  )
}

// ============================================================================
// Settings Tab
// ============================================================================

function useRepoAccessLevels(): AccessLevel[] {
  const { t } = useLingui()
  return [
    { value: 'write', label: t`Read and write` },
    { value: 'read', label: t`Read only` },
    { value: 'none', label: t`No access` },
  ]
}

interface GeneralSettingsTabProps {
  repoId: string
  fingerprint: string
  name: string
  path: string
  description?: string
  defaultBranch: string
  allowRead?: boolean
  privacy?: string
  writers?: string
}

export function GeneralSettingsTab({
  repoId,
  fingerprint,
  name: initialName,
  path: initialPath,
  description: initialDescription,
  defaultBranch: initialDefaultBranch,
  allowRead: initialAllowRead,
  privacy: initialPrivacy,
  writers: initialWriters,
}: GeneralSettingsTabProps) {
  const { t } = useLingui()
  const navigate = useNavigate()
  const router = useRouter()
  const queryClient = useQueryClient()
  // The page draws the route loader's info - the header, the browser title,
  // the description above the tabs - so a change runs the loader again, not
  // only the list's query.
  const refresh = () => {
    void queryClient.invalidateQueries({ queryKey: repoKeys.info() })
    void router.invalidate()
  }
  const [currentName, setCurrentName] = useState(initialName || '')
  const [currentPath, setCurrentPath] = useState(initialPath || '')
  const [description, setDescription] = useState(initialDescription || '')
  const [selectedBranch, setSelectedBranch] = useState(
    initialDefaultBranch || 'main'
  )
  const [allowRead, setAllowRead] = useState(initialAllowRead !== false)
  const [privacy, setPrivacy] = useState(initialPrivacy !== 'private')
  const [creator, setCreator] = useState(initialWriters === 'creator')
  const [showDeleteDialog, setShowDeleteDialog] = useState(false)

  // Inline edit state for name
  const [isEditingName, setIsEditingName] = useState(false)
  const [editName, setEditName] = useState(initialName || '')
  const [isRenaming, setIsRenaming] = useState(false)
  const [nameError, setNameError] = useState<string | null>(null)

  // Inline edit state for path
  const [isEditingPath, setIsEditingPath] = useState(false)
  const [editPath, setEditPath] = useState(initialPath || '')
  const [isSavingPath, setIsSavingPath] = useState(false)
  const [pathError, setPathError] = useState<string | null>(null)

  const { data: branchesData } = useBranches(repoId)
  const branches = branchesData?.branches || []

  const updateSetting = useMutation({
    mutationFn: (settings: Record<string, string>) =>
      reposRequest.post<{ success: boolean }>(
        endpoints.repo.settingsSet,
        settings,
        { baseURL: repoBasePath(repoId) }
      ),
    onSuccess: refresh,
  })

  const deleteRepo = useMutation({
    mutationFn: () =>
      reposRequest.post<{ success: boolean }>(
        endpoints.repo.delete,
        undefined,
        { baseURL: repoBasePath(repoId) }
      ),
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: repoKeys.info() })
    },
  })

  const validateName = (n: string): string | null => {
    if (!n.trim()) return t`Repository name is required`
    if (n.length > 100) return t`Name must be 100 characters or less`
    if (DISALLOWED_NAME_CHARS.test(n))
      return t`Name cannot contain < or > characters`
    return null
  }

  const handleStartEditName = () => {
    setEditName(currentName || '')
    setNameError(null)
    setIsEditingName(true)
  }

  const handleCancelEditName = () => {
    setIsEditingName(false)
    setEditName(currentName || '')
    setNameError(null)
  }

  const handleSaveEditName = async () => {
    const trimmedName = editName.trim()
    const error = validateName(trimmedName)
    if (error) {
      setNameError(error)
      return
    }
    if (trimmedName === currentName) {
      setIsEditingName(false)
      return
    }
    setIsRenaming(true)
    try {
      await toastAction(
        reposRequest.post<{ success: boolean }>(
          endpoints.repo.rename,
          { name: trimmedName },
          { baseURL: repoBasePath(repoId) }
        ),
        {
          loading: t`Renaming repository...`,
          success: t`Repository renamed`,
          error: (e) => getErrorMessage(e, t`Failed to rename repository`),
        }
      )
      setCurrentName(trimmedName)
      refresh()
      setIsEditingName(false)
    } catch {
      // toast already shown
    } finally {
      setIsRenaming(false)
    }
  }

  const handleStartEditPath = () => {
    setEditPath(currentPath || '')
    setPathError(null)
    setIsEditingPath(true)
  }

  const handleCancelEditPath = () => {
    setIsEditingPath(false)
    setEditPath(currentPath || '')
    setPathError(null)
  }

  const handleSaveEditPath = async () => {
    const trimmedPath = editPath.trim()
    if (!trimmedPath) {
      setPathError(t`Path is required`)
      return
    }
    if (!isValidPath(trimmedPath)) {
      setPathError(t`Lowercase letters, numbers, and hyphens only`)
      return
    }
    if (trimmedPath === currentPath) {
      setIsEditingPath(false)
      return
    }
    setIsSavingPath(true)
    try {
      await toastAction(
        reposRequest.post<{ success: boolean }>(
          endpoints.repo.settingsSet,
          { path: trimmedPath },
          { baseURL: repoBasePath(repoId) }
        ),
        {
          loading: t`Updating path...`,
          success: t`Path updated`,
          error: (e) => getErrorMessage(e, t`Failed to update path`),
        }
      )
      setCurrentPath(trimmedPath)
      refresh()
      setIsEditingPath(false)
    } catch {
      // toast already shown
    } finally {
      setIsSavingPath(false)
    }
  }

  const handleBranchChange = async (value: string) => {
    const previous = selectedBranch
    setSelectedBranch(value)
    try {
      await toastAction(updateSetting.mutateAsync({ default_branch: value }), {
        loading: t`Saving settings...`,
        success: t`Settings saved`,
        error: (e) => getErrorMessage(e, t`Failed to save setting`),
      })
    } catch {
      setSelectedBranch(previous)
    }
  }

  // Both are access-control settings the server reserves for admins, and both
  // were previously settable only at creation: a repository created public
  // could not be made private afterwards.
  const handleAllowReadChange = async (value: boolean) => {
    setAllowRead(value)
    try {
      await toastAction(
        updateSetting.mutateAsync({ allow_read: value ? 'true' : 'false' }),
        {
          loading: t`Saving settings...`,
          success: t`Settings saved`,
          error: (e) => getErrorMessage(e, t`Failed to save setting`),
        }
      )
    } catch {
      setAllowRead(!value)
    }
  }

  const handlePrivacyChange = async (value: boolean) => {
    setPrivacy(value)
    try {
      await toastAction(
        updateSetting.mutateAsync({ privacy: value ? 'public' : 'private' }),
        {
          loading: t`Saving settings...`,
          success: t`Settings saved`,
          error: (e) => getErrorMessage(e, t`Failed to save setting`),
        }
      )
    } catch {
      setPrivacy(!value)
    }
  }

  const handleCreatorChange = async (value: boolean) => {
    setCreator(value)
    try {
      await toastAction(
        updateSetting.mutateAsync({ writers: value ? 'creator' : 'access' }),
        {
          loading: t`Saving settings...`,
          success: t`Settings saved`,
          error: (e) => getErrorMessage(e, t`Failed to save setting`),
        }
      )
    } catch {
      setCreator(!value)
    }
  }

  const handleSaveDescription = async () => {
    try {
      await toastAction(updateSetting.mutateAsync({ description }), {
        loading: t`Saving settings...`,
        success: t`Settings saved`,
        error: (e) => getErrorMessage(e, t`Failed to save setting`),
      })
    } catch {
      // toast already shown
    }
  }

  const handleDelete = async () => {
    try {
      await toastAction(deleteRepo.mutateAsync(), {
        loading: t`Deleting repository...`,
        success: t`Repository deleted`,
        error: (e) => getErrorMessage(e, t`Failed to delete repository`),
      })
      void navigate({ to: '/' })
    } catch {
      // toast already shown
    }
  }

  return (
    <div className='max-w-2xl divide-y'>
      <div className='pb-4'>
        <h3 className='mb-4 text-lg font-semibold'>
          <Trans>Identity</Trans>
        </h3>
        <div className='grid grid-cols-[auto_1fr] items-center gap-x-3 gap-y-2'>
          <span className='text-muted-foreground'>
            <Trans>Name:</Trans>
          </span>
          {isEditingName ? (
            <div className='flex flex-col gap-1'>
              <div className='flex items-center gap-2'>
                <Input
                  value={editName}
                  onChange={(e) => {
                    setEditName(e.target.value)
                    setNameError(null)
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter') void handleSaveEditName()
                    if (e.key === 'Escape') handleCancelEditName()
                  }}
                  className='h-8'
                  disabled={isRenaming}
                  autoFocus
                />
                <Button
                  size='sm'
                  variant='ghost'
                  onClick={() => void handleSaveEditName()}
                  disabled={isRenaming}
                  className='h-8 w-8 p-0'
                >
                  {isRenaming ? (
                    <Loader2 className='size-4 animate-spin' />
                  ) : (
                    <Check className='size-4' />
                  )}
                </Button>
                <Button
                  size='sm'
                  variant='ghost'
                  onClick={handleCancelEditName}
                  disabled={isRenaming}
                  className='h-8 w-8 p-0'
                  aria-label={t`Cancel edit`}
                >
                  <X className='size-4' />
                </Button>
              </div>
              {nameError && (
                <span className='text-destructive text-sm'>{nameError}</span>
              )}
            </div>
          ) : (
            <div className='flex items-center gap-2'>
              <span>{currentName}</span>
              <Button
                size='sm'
                variant='ghost'
                onClick={handleStartEditName}
                className='h-6 w-6 p-0'
                aria-label={t`Edit name`}
              >
                <Pencil className='size-3' />
              </Button>
            </div>
          )}
          <span className='text-muted-foreground'>
            <Trans>Path:</Trans>
          </span>
          {isEditingPath ? (
            <div className='flex flex-col gap-1'>
              <div className='flex items-center gap-2'>
                <Input
                  value={editPath}
                  onChange={(e) => {
                    setEditPath(e.target.value)
                    setPathError(null)
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter') void handleSaveEditPath()
                    if (e.key === 'Escape') handleCancelEditPath()
                  }}
                  className='h-8'
                  disabled={isSavingPath}
                  autoFocus
                />
                <Button
                  size='sm'
                  variant='ghost'
                  onClick={() => void handleSaveEditPath()}
                  disabled={isSavingPath}
                  className='h-8 w-8 p-0'
                >
                  {isSavingPath ? (
                    <Loader2 className='size-4 animate-spin' />
                  ) : (
                    <Check className='size-4' />
                  )}
                </Button>
                <Button
                  size='sm'
                  variant='ghost'
                  onClick={handleCancelEditPath}
                  disabled={isSavingPath}
                  className='h-8 w-8 p-0'
                  aria-label={t`Cancel edit`}
                >
                  <X className='size-4' />
                </Button>
              </div>
              {pathError && (
                <span className='text-destructive text-sm'>{pathError}</span>
              )}
            </div>
          ) : (
            <div className='flex items-center gap-2'>
              <span>{currentPath}</span>
              <Button
                size='sm'
                variant='ghost'
                onClick={handleStartEditPath}
                className='h-6 w-6 p-0'
                aria-label={t`Edit path`}
              >
                <Pencil className='size-3' />
              </Button>
            </div>
          )}
          <span className='text-muted-foreground'>
            <Trans>Entity:</Trans>
          </span>
          <DataChip value={repoId} truncate='none' />
          <span className='text-muted-foreground'>
            <Trans>Fingerprint:</Trans>
          </span>
          <DataChip value={fingerprint} truncate='middle' />
        </div>
      </div>

      <div className='space-y-2 py-4'>
        <Label className='text-base'>
          <Trans>Description</Trans>
        </Label>
        <Textarea
          id='description'
          value={description}
          onChange={(e) => setDescription(e.target.value)}
          rows={3}
          maxLength={2000}
        />
        <Button
          size='sm'
          onClick={() => void handleSaveDescription()}
          disabled={
            updateSetting.isPending ||
            description === (initialDescription || '')
          }
        >
          <Check className='h-4 w-4' />
          <Trans>Save</Trans>
        </Button>
      </div>

      {branches.length > 0 && (
        <div className='flex flex-col gap-4 py-4 sm:flex-row sm:items-center sm:justify-between'>
          <div className='space-y-0.5'>
            <Label className='text-base'>
              <Trans>Default branch</Trans>
            </Label>
            <p className='text-muted-foreground text-sm'>
              <Trans>The branch shown when viewing the repository</Trans>
            </p>
          </div>
          <div className='w-full sm:w-48'>
            <Select
              value={selectedBranch}
              onValueChange={handleBranchChange}
              disabled={updateSetting.isPending}
            >
              <SelectTrigger>
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                {branches.map((branch) => (
                  <SelectItem key={branch.name} value={branch.name}>
                    {branch.name}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          </div>
        </div>
      )}

      <div className='flex items-center justify-between py-4'>
        <Label htmlFor='settings-privacy' className='text-base'>
          <Trans>Allow anyone to search for repository</Trans>
        </Label>
        <Switch
          id='settings-privacy'
          checked={privacy}
          onCheckedChange={(value) => void handlePrivacyChange(value)}
          loading={updateSetting.isPending}
        />
      </div>

      <div className='flex items-center justify-between py-4'>
        <Label htmlFor='settings-allow-read' className='text-base'>
          <Trans>Allow anyone to read repository</Trans>
        </Label>
        <Switch
          id='settings-allow-read'
          checked={allowRead}
          onCheckedChange={(value) => void handleAllowReadChange(value)}
          loading={updateSetting.isPending}
        />
      </div>

      <div className='flex items-center justify-between py-4'>
        <Label htmlFor='settings-creator' className='text-base'>
          <Trans>Only the creator of a branch or tag may write to it</Trans>
        </Label>
        <Switch
          id='settings-creator'
          checked={creator}
          onCheckedChange={(value) => void handleCreatorChange(value)}
          loading={updateSetting.isPending}
        />
      </div>

      <div className='flex flex-col gap-4 py-4 sm:flex-row sm:items-center sm:justify-between'>
        <div className='space-y-0.5'>
          <Label className='text-base'>
            <Trans>Delete repository</Trans>
          </Label>
          <p className='text-muted-foreground text-sm'>
            <Trans>Permanently delete this repository and all its data</Trans>
          </p>
        </div>
        <Button
          variant='outline'
          onClick={() => setShowDeleteDialog(true)}
          disabled={deleteRepo.isPending}
        >
          <Trash2 className='h-4 w-4' />
          <Trans>Delete repository</Trans>
        </Button>
      </div>

      <ConfirmDialog
        open={showDeleteDialog}
        onOpenChange={setShowDeleteDialog}
        title={t`Delete repository?`}
        desc={t`This will permanently delete "${currentName}" and all its commits, branches, and tags. This action cannot be undone.`}
        confirmText={t`Delete`}
        icon={<Trash2 className='size-4' />}
        destructive
        isLoading={deleteRepo.isPending}
        handleConfirm={handleDelete}
      />
    </div>
  )
}

export function AccessSettingsTab({ repoId }: { repoId: string }) {
  const { t } = useLingui()
  const REPO_ACCESS_LEVELS = useRepoAccessLevels()
  const [rules, setRules] = useState<AccessRule[]>([])
  const [isLoading, setIsLoading] = useState(true)
  const [error, setError] = useState<Error | null>(null)
  const [dialogOpen, setDialogOpen] = useState(false)
  const [userSearchQuery, setUserSearchQuery] = useState('')

  // People and groups to grant to, asked of the repository, which answers
  // them on its own domain as on the app's path.
  const { data: userSearchData, isLoading: userSearchLoading } = useQuery({
    queryKey: ['users', 'search', repoId, userSearchQuery],
    queryFn: () =>
      reposRequest.get<{ results: Array<{ id: string; name: string }> }>(
        endpoints.repo.users,
        { baseURL: repoBasePath(repoId), params: { q: userSearchQuery } }
      ),
    enabled: userSearchQuery.length >= 1,
  })

  const { data: groupsData } = useQuery({
    queryKey: ['groups', 'list', repoId],
    queryFn: () =>
      reposRequest.get<{ groups: Array<{ id: string; name: string }> }>(
        endpoints.repo.groups,
        { baseURL: repoBasePath(repoId) }
      ),
  })

  const loadRules = useCallback(async () => {
    setIsLoading(true)
    setError(null)
    try {
      const response = await reposRequest.get<{ rules: AccessRule[] }>(
        endpoints.repo.access,
        { baseURL: repoBasePath(repoId) }
      )
      setRules(response.rules ?? [])
    } catch (err) {
      setError(new Error(getErrorMessage(err, t`Failed to load access rules`)))
    } finally {
      setIsLoading(false)
    }
  }, [repoId, t])

  useEffect(() => {
    void loadRules()
  }, [loadRules])

  const handleAdd = async (
    subject: string,
    subjectName: string,
    operation: string
  ) => {
    // try/catch to match handleRevoke: toastAction surfaces the message but
    // still rejects, and AccessDialog does not catch, so the bare await left an
    // unhandled rejection on every failed grant.
    try {
      await toastAction(
        reposRequest.post(
          endpoints.repo.accessSet,
          { subject, permission: operation },
          { baseURL: repoBasePath(repoId) }
        ),
        {
          loading: t`Setting access...`,
          success: t`Access set for ${subjectName}`,
          error: (e) => getErrorMessage(e, t`Failed to set access level`),
        }
      )
      void loadRules()
    } catch {
      // toast already shown
    }
  }

  const handleRevoke = async (subject: string) => {
    try {
      await toastAction(
        reposRequest.post(
          endpoints.repo.accessRevoke,
          { subject },
          { baseURL: repoBasePath(repoId) }
        ),
        {
          loading: t`Removing access...`,
          success: t`Access removed`,
          error: (e) => getErrorMessage(e, t`Failed to remove access`),
        }
      )
      void loadRules()
    } catch {
      // toast already shown
    }
  }

  const handleLevelChange = async (subject: string, operation: string) => {
    try {
      await toastAction(
        reposRequest.post(
          endpoints.repo.accessSet,
          { subject, permission: operation },
          { baseURL: repoBasePath(repoId) }
        ),
        {
          loading: t`Updating access...`,
          success: t`Access level updated`,
          error: (e) => getErrorMessage(e, t`Failed to update access level`),
        }
      )
      void loadRules()
    } catch {
      // toast already shown
    }
  }

  return (
    <div className='space-y-4'>
      <div className='flex justify-end'>
        <Button onClick={() => setDialogOpen(true)}>
          <Plus className='h-4 w-4' />
          <Trans>Add</Trans>
        </Button>
      </div>

      <AccessDialog
        open={dialogOpen}
        onOpenChange={setDialogOpen}
        onAdd={handleAdd}
        levels={REPO_ACCESS_LEVELS}
        defaultLevel='read'
        userSearchResults={userSearchData?.results ?? []}
        userSearchLoading={userSearchLoading}
        onUserSearch={setUserSearchQuery}
        groups={groupsData?.groups ?? []}
      />

      <AccessList
        rules={rules}
        levels={REPO_ACCESS_LEVELS}
        onLevelChange={handleLevelChange}
        onRevoke={handleRevoke}
        isLoading={isLoading}
        error={error}
        bordered
      />
    </div>
  )
}
