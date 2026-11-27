import type { Page } from '@playwright/test'

/**
 * The dashboard home page is the lists overview (OT-013 D14), so every spec
 * that opens `/dashboard` must answer `GET /api/v1/lists`. Unmocked, preview
 * forwards it to whatever backend is on the API port. This answers with no
 * lists; a spec's own later route for the same URL takes precedence.
 */
export async function mockNoLists(page: Page): Promise<void> {
  await page.route('**/api/v1/lists', (route) =>
    route.request().method() === 'GET' ? route.fulfill({ json: [] }) : route.fallback()
  )
}
