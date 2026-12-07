// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { GeneralError } from '@mochi/web'
import { compareSearch } from '@/lib/diff-options'
import { loadCompare } from '@/features/repository/loaders'
import { ComparePage } from '@/features/repository/pages'

export const Route = createFileRoute('/_authenticated/$repoId_/compare/$')({
  validateSearch: compareSearch,
  loader: ({ params, location, context }) =>
    loadCompare({
      repoId: params.repoId,
      queryClient: context.queryClient,
      splat: params._splat,
      search: compareSearch(location.search),
    }),
  component: Page,
  errorComponent: ({ error }) => <GeneralError error={error} />,
})

function Page() {
  return (
    <ComparePage
      data={Route.useLoaderData()}
      splat={Route.useParams()._splat}
      search={Route.useSearch()}
    />
  )
}
