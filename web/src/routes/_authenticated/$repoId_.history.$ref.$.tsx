// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { GeneralError } from '@mochi/web'
import { loadHistory } from '@/features/repository/loaders'
import { HistoryPage } from '@/features/repository/pages'

export const Route = createFileRoute('/_authenticated/$repoId_/history/$ref/$')(
  {
    loader: ({ params, context }) =>
      loadHistory({
        repoId: params.repoId,
        queryClient: context.queryClient,
        ref: params.ref,
        path: params._splat || '',
      }),
    component: Page,
    errorComponent: ({ error }) => <GeneralError error={error} />,
  }
)

function Page() {
  const { ref, _splat } = Route.useParams()
  return (
    <HistoryPage
      data={Route.useLoaderData()}
      gitRef={ref}
      path={_splat || ''}
    />
  )
}
