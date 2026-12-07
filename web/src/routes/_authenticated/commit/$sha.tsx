// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { GeneralError } from '@mochi/web'
import { commitSearch } from '@/lib/diff-options'
import { loadCommit } from '@/features/repository/loaders'
import { CommitPage } from '@/features/repository/pages'

// A commit on the repository's own domain.
export const Route = createFileRoute('/_authenticated/commit/$sha')({
  validateSearch: commitSearch,
  loader: ({ params, location, context }) =>
    loadCommit({
      queryClient: context.queryClient,
      sha: params.sha,
      search: commitSearch(location.search),
    }),
  component: Page,
  errorComponent: ({ error }) => <GeneralError error={error} />,
})

function Page() {
  return (
    <CommitPage
      data={Route.useLoaderData()}
      sha={Route.useParams().sha}
      search={Route.useSearch()}
    />
  )
}
