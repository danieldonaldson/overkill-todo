import { expect, test, type Page } from '@playwright/test'
import { seedSession, TEST_USER } from './helpers/session'
import { mockNoLists } from './helpers/lists'

test.describe('dashboard static shells', () => {
  test.beforeEach(async ({ page }) => {
    await mockNoLists(page)
    await seedSession(page)
    await page.route('**/api/v1/auth/me', async (route) => {
      await route.fulfill({
        json: {
          id: 'test-user',
          email: 'test@example.com',
          first_name: '',
          last_name: '',
          email_verified: true,
          has_password: true,
          oauth_providers: [],
        },
      })
    })
  })

  test('dashboard route serves protected shell', async ({ page }) => {
    await page.goto('/dashboard')

    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()
    await expect(page.getByRole('navigation', { name: /dashboard/i })).toBeVisible()
  })

  test('dashboard navigation does not reload the document', async ({ page }) => {
    await page.goto('/dashboard')

    await page.evaluate(() => {
      ;(window as Window & { __dashboardNavigationMarker?: string }).__dashboardNavigationMarker =
        'preserved'
    })

    await page.getByRole('link', { name: 'Settings' }).click()

    await expect(page).toHaveURL('/dashboard/settings')
    await expect(page.getByRole('heading', { name: 'Settings' })).toBeVisible()
    await expect
      .poll(() =>
        page.evaluate(
          () =>
            (window as Window & { __dashboardNavigationMarker?: string })
              .__dashboardNavigationMarker
        )
      )
      .toBe('preserved')
  })

  test('settings route serves protected shell', async ({ page }) => {
    await page.goto('/dashboard/settings')

    await expect(page.getByRole('heading', { name: 'Settings' })).toBeVisible()
    await expect(page.getByText('Manage your dashboard account.')).toBeVisible()
  })

  // The header's background check fetches the user once and the panels read
  // it from the session store: one /auth/me per page load, not one per island.
  for (const { path, heading, role } of [
    { path: '/dashboard', heading: 'Lists', role: 'user' },
    { path: '/dashboard/settings', heading: 'Settings', role: 'user' },
    { path: '/dashboard/admin', heading: 'Admin', role: 'admin' },
  ]) {
    test(`${path} calls /auth/me exactly once`, async ({ page }) => {
      let meCount = 0
      await page.route('**/api/v1/auth/me', async (route) => {
        meCount += 1
        await route.fulfill({
          json: {
            id: 'test-user',
            email: 'test@example.com',
            first_name: '',
            last_name: '',
            email_verified: true,
            has_password: true,
            oauth_providers: [],
            role,
          },
        })
      })
      await page.route('**/api/v1/admin/users*', async (route) => {
        await route.fulfill({ json: { users: [], total: 0, limit: 50, offset: 0 } })
      })

      await page.goto(path)

      await expect(page.getByRole('heading', { name: heading, exact: true })).toBeVisible()
      await page.waitForLoadState('networkidle')
      expect(meCount).toBe(1)
    })
  }
})

// Records whether a full-screen "Loading..." ever reached the DOM of the
// current document. Installed before any page script, so it sees parser-inserted
// nodes as well as island renders.
async function watchForLoadingText(page: Page): Promise<void> {
  await page.addInitScript(() => {
    const w = window as Window & { __sawLoading?: boolean }
    w.__sawLoading = false
    const check = (node: Node) => {
      if (node.textContent?.includes('Loading...')) w.__sawLoading = true
    }
    new MutationObserver((records) => {
      for (const record of records) {
        if (record.type === 'characterData') check(record.target)
        record.addedNodes.forEach(check)
      }
    }).observe(document, { childList: true, subtree: true, characterData: true })
  })
}

function sawLoading(page: Page): Promise<boolean | undefined> {
  return page.evaluate(() => (window as Window & { __sawLoading?: boolean }).__sawLoading)
}

// OT-003 hypothesis: the dashboard is optimistic. With a session hint it shows
// at once, confirms the account in the background (at most one /auth/me per
// document, none while the cache was confirmed under a still-valid token),
// and keeps its header in place across client-side moves.
test.describe('instant dashboard', () => {
  test('reloading Settings with a cached user shows the email before /auth/me answers, with no spinner', async ({
    page,
  }) => {
    // A cached user /auth/me never confirmed in this tab, as after a cache
    // written by an older build: the reload must still check, in the background.
    const user = { ...TEST_USER, role: 'user' }
    await mockNoLists(page)
    await seedSession(page, { cachedUser: user })
    await watchForLoadingText(page)

    let release!: () => void
    const released = new Promise<void>((resolve) => (release = resolve))
    let meAnswered = 0
    await page.route('**/api/v1/auth/me', async (route) => {
      await released
      await route.fulfill({ json: user })
      meAnswered += 1
    })

    await page.goto('/dashboard/settings')

    await expect(page.getByRole('main').getByText(user.email)).toBeVisible()
    expect(meAnswered, '/auth/me has not answered yet').toBe(0)
    expect(await sawLoading(page), 'no "Loading..." was ever rendered').toBe(false)

    release()
    await expect.poll(() => meAnswered).toBe(1)
  })

  test('reloading the dashboard makes no /auth/me call while the confirming token is valid', async ({
    page,
  }) => {
    await mockNoLists(page)
    await seedSession(page)
    let meCount = 0
    await page.route('**/api/v1/auth/me', async (route) => {
      meCount += 1
      await route.fulfill({ json: { ...TEST_USER, role: 'user' } })
    })

    await page.goto('/dashboard/settings')
    await expect(page.getByRole('main').getByText(TEST_USER.email)).toBeVisible()
    await page.waitForLoadState('networkidle')
    expect(meCount).toBe(1)

    await page.reload()
    await expect(page.getByRole('main').getByText(TEST_USER.email)).toBeVisible()
    await page.goto('/dashboard')
    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()
    await page.waitForLoadState('networkidle')
    expect(meCount, 'reloads trust the confirmed cache').toBe(1)
  })

  test('reloading after the confirming token expired checks the account again', async ({
    page,
  }) => {
    await mockNoLists(page)
    await seedSession(page)
    let meCount = 0
    await page.route('**/api/v1/auth/me', async (route) => {
      meCount += 1
      await route.fulfill({ json: { ...TEST_USER, role: 'user' } })
    })

    await page.goto('/dashboard')
    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()
    await page.waitForLoadState('networkidle')
    expect(meCount).toBe(1)

    // Age the confirmation past the token it was made under (the hint itself
    // stays valid, as after a refresh in another tab).
    await page.evaluate(() =>
      sessionStorage.setItem(
        'overkill-todo-auth-user-confirmed-until',
        String(Math.floor(Date.now() / 1000) - 1)
      )
    )
    await page.reload()
    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()
    await page.waitForLoadState('networkidle')
    expect(meCount).toBe(2)
  })

  test('moving Home → Settings → Home keeps the header, updates aria-current, and checks the account once', async ({
    page,
  }) => {
    await mockNoLists(page)
    await seedSession(page)
    await watchForLoadingText(page)
    let meCount = 0
    await page.route('**/api/v1/auth/me', async (route) => {
      meCount += 1
      await route.fulfill({ json: { ...TEST_USER, role: 'user' } })
    })

    await page.goto('/dashboard')
    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()

    const header = await page.evaluateHandle(() => {
      const el = document.querySelector('header') as HTMLElement & { __e2eTag?: string }
      el.__e2eTag = 'kept'
      return el
    })
    const sameHeader = () =>
      header.evaluate(
        (el: HTMLElement & { __e2eTag?: string }) =>
          el.isConnected && el === document.querySelector('header') && el.__e2eTag === 'kept'
      )

    const nav = page.getByRole('navigation', { name: /dashboard/i })
    // Home is the lists overview, so its entry is Lists (OT-013 D14).
    const homeLink = nav.getByRole('link', { name: 'Lists', exact: true })
    const settingsLink = nav.getByRole('link', { name: 'Settings', exact: true })

    await settingsLink.click()
    await expect(page).toHaveURL('/dashboard/settings')
    await expect(page.getByRole('heading', { name: 'Settings' })).toBeVisible()
    await expect(settingsLink).toHaveAttribute('aria-current', 'page')
    await expect(homeLink).not.toHaveAttribute('aria-current', 'page')
    expect(await sameHeader(), 'header survives Home → Settings').toBe(true)

    await homeLink.click()
    await expect(page).toHaveURL('/dashboard')
    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()
    await expect(homeLink).toHaveAttribute('aria-current', 'page')
    await expect(settingsLink).not.toHaveAttribute('aria-current', 'page')
    expect(await sameHeader(), 'header survives Settings → Home').toBe(true)

    // Back and forward move between the same two pages, header kept.
    await page.goBack()
    await expect(page).toHaveURL('/dashboard/settings')
    await expect(page.getByRole('heading', { name: 'Settings' })).toBeVisible()
    await expect(settingsLink).toHaveAttribute('aria-current', 'page')
    expect(await sameHeader(), 'header survives back').toBe(true)
    await page.goForward()
    await expect(page).toHaveURL('/dashboard')
    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()
    await expect(homeLink).toHaveAttribute('aria-current', 'page')
    expect(await sameHeader(), 'header survives forward').toBe(true)

    await page.waitForLoadState('networkidle')
    expect(meCount).toBe(1)
    expect(await sawLoading(page), 'no full-screen "Loading..." during the moves').toBe(false)
  })

  test('the site root opens the dashboard for a signed-in browser, never showing sign-in', async ({
    page,
  }) => {
    await mockNoLists(page)
    await seedSession(page, { cachedUser: TEST_USER })
    await page.route('**/api/v1/auth/me', (route) => route.fulfill({ json: TEST_USER }))
    // Records, in sessionStorage so it survives navigations, whether any
    // document on the way was the sign-in page.
    await page.addInitScript(() => {
      if (location.pathname.startsWith('/login')) sessionStorage.setItem('__sawLogin', '1')
    })

    await page.goto('/')

    await expect(page).toHaveURL(/\/dashboard\/?$/)
    await expect(page.getByRole('heading', { name: 'Lists', exact: true })).toBeVisible()
    expect(await page.evaluate(() => sessionStorage.getItem('__sawLogin'))).toBeNull()
  })

  test('without a session hint, /dashboard goes to /login without showing the dashboard', async ({
    page,
  }) => {
    let meCount = 0
    await page.route('**/api/v1/auth/me', async (route) => {
      meCount += 1
      await route.fulfill({ status: 401, json: { message: 'unauthenticated' } })
    })
    // Records, in sessionStorage so it survives the redirect, any dashboard
    // heading that became visible on a /dashboard document.
    await page.addInitScript(() => {
      if (!location.pathname.startsWith('/dashboard')) return
      const record = () => {
        for (const h of document.querySelectorAll('h1, h2')) {
          if (h.checkVisibility())
            sessionStorage.setItem('__sawDashboardHeading', h.textContent ?? '')
        }
      }
      new MutationObserver(record).observe(document, { childList: true, subtree: true })
    })

    await page.goto('/dashboard')

    await expect(page).toHaveURL(/\/login\/?$/)
    await expect(page.getByRole('heading').first()).toBeVisible()
    expect(
      await page.evaluate(() => sessionStorage.getItem('__sawDashboardHeading')),
      'no dashboard heading was ever visible'
    ).toBeNull()
    expect(meCount, 'no account check was made').toBe(0)
  })
})
