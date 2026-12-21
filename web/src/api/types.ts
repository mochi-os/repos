// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.

// Repository types

export interface Repository {
  id: string
  fingerprint: string
  name: string
  path: string
  description: string
  default_branch: string
  owner: number // 1 = locally owned, 0 = subscribed remote
  server: string // Remote server URL (empty for local repos)
  created: string
  updated: string
}

export interface InfoResponse {
  entity: boolean
  id?: string
  fingerprint?: string
  name?: string
  path?: string
  description?: string
  default_branch?: string
  created?: string
  updated?: string
  allow_read?: boolean
  privacy?: string
  // Who may write to a branch: 'access' (anyone with write access) or
  // 'creator' (the branch's creator and the owner). Given to the owner only.
  writers?: string
  isAdmin?: boolean
  owner?: number
  server?: string
  remote?: boolean
  repositories?: Repository[]
}

// Search/subscription types
export interface SearchResult {
  id: string
  fingerprint: string
  name: string
  class?: string
  server?: string
  /** owner's peer from a mochi:// share-link probe; subscribe pins the same peer. */
  peer?: string
  remote?: boolean
  description?: string
}

export interface SearchResponse {
  results: SearchResult[]
}

export interface SubscribeResponse {
  fingerprint: string
  name: string
}

export interface UnsubscribeResponse {
  success: boolean
}

interface Branch {
  name: string
  sha: string
  ahead?: number
  behind?: number
}

export interface Tag {
  name: string
  sha: string
  message?: string
  tagger?: string
  date?: number
}

export interface BranchesResponse {
  branches: Branch[]
  default: string
}

export interface TagsResponse {
  tags: Tag[]
}

export interface Commit {
  sha: string
  message: string
  author: string
  email?: string
  date: number
  parents?: string[]
}

export interface CommitsResponse {
  commits: Commit[]
}

export interface CommitResponse {
  commit: Commit
}

// How two commits are compared: from where their histories split, so only
// what head adds shows, or as the two stand.
export type DiffMode = 'diverged' | 'direct'

export interface DiffResponse {
  // The commits the request's refs named. base is empty for a first commit,
  // which is compared with nothing.
  base: string
  head: string
  // Where the comparison starts: base, or where base and head split.
  start: string
  diff: string
  commits: Commit[]
  // The commits are the newest of a longer range. Absent where the server
  // cannot say.
  partial?: boolean
}

export interface HistoryResponse {
  ref: string
  path: string
  commits: Commit[]
  // The walk stopped before searching all of the history. Absent where the
  // server cannot say.
  partial?: boolean
}

export interface TreeEntry {
  name: string
  type: 'blob' | 'tree' | 'dir' | 'file'
  sha: string
  size?: number
  mode?: string
}

export interface TreeResponse {
  ref: string
  path: string
  entries: TreeEntry[]
  // More entries follow, asked for after the last of these. A server that
  // lists a folder whole sends false or nothing.
  more?: boolean
  // Where the next page starts, sent back unchanged as its after: a
  // folder's name ends in "/" there. A server from before it sends none, and
  // the next page is asked for after the last entry's name.
  next?: string
}

export interface BlobResponse {
  ref: string
  path: string
  sha: string
  size: number
  binary: boolean
  content?: string
  // The server serves the file's bytes for download (the raw action).
  raw?: boolean
}

export interface CreateRepoRequest {
  name: string
  path: string
  description?: string
  allow_read?: string
  privacy?: string
}

export interface CreateRepoResponse {
  id: string
  fingerprint: string
  name: string
  path: string
  url: string
}

export interface RecommendedRepository {
  id: string
  name: string
  blurb: string
  fingerprint: string
  // Sent by releases before the subscribe found the repository through its
  // own directory entry.
  server?: string
}

export interface RecommendationsResponse {
  repositories: RecommendedRepository[]
}
