// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import { createFileRoute } from '@tanstack/react-router'
import { GeneralError } from '@mochi/web'
import { loadTree } from '@/features/repository/loaders'
import { TreePage } from '@/features/repository/pages'

// A folder on the repository's own domain.
export const Route = createFileRoute('/_authenticated/tree/$ref/$')({
  loader: ({ params, context }) =>
    loadTree({
      queryClient: context.queryClient,
      ref: params.ref,
      path: params._splat || '',
    }),
  component: Page,
  errorComponent: ({ error }) => <GeneralError error={error} />,
})

function Page() {
  const { ref, _splat } = Route.useParams()
  return (
    <TreePage data={Route.useLoaderData()} gitRef={ref} path={_splat || ''} />
  )
}
