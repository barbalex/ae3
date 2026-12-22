import { test, expect } from '@playwright/test'

import type { Page } from '@playwright/test'

import { login } from './login'

// role tests: login via ae.login and the taxonomy-writer gating of the
// tree context menu. Uses the dev-only seeded users from
// backend-dev/db/init/05_test_users.sql (see CLAUDE.md "Testing user
// roles"). Requires the local backend (cd backend-dev && docker compose up)
// with the seed applied.

const TEST_PASS = 'ae3-test-pass'

// opens Arten and right-clicks the first taxonomy row, whose menu
// (CmTaxonomy) is taxWriterOnly. The userRole response is awaited so the
// menu gating has settled before the click.
const rightClickFirstTaxonomy = async (page: Page) => {
  const userRoleLoaded = page.waitForResponse((r) =>
    r.url().includes('/user?select=id,organizationUsers'),
  )
  await page.goto('/')
  await userRoleLoaded

  await page.locator('[data-url="Arten"]').click()
  await page.waitForURL(/\/Arten$/)
  const taxRow = page.locator('[data-url^="Arten,"]').first()
  await expect(taxRow).toBeVisible({ timeout: 15_000 })
  await taxRow.click({ button: 'right' })
}

test('taxonomy writer logs in and gets the writer context menu', async ({
  page,
}) => {
  await login(page, 'test-taxonomy-writer', TEST_PASS)
  await rightClickFirstTaxonomy(page)

  const menu = page.getByRole('menu')
  await expect(menu).toBeVisible()
  await expect(menu.getByRole('menuitem').first()).toHaveText(
    'erstelle neues Objekt (eine Ebene tiefer)',
  )
})

test('collection writer logs in but gets no taxonomy writer menu', async ({
  page,
}) => {
  await login(page, 'test-collection-writer', TEST_PASS)
  await rightClickFirstTaxonomy(page)

  // orgCollectionWriter is no taxonomy writer: the taxWriterOnly menu
  // must not render at all
  await expect(page.getByRole('menu')).toHaveCount(0)
})

test('anonymous users get no writer context menu', async ({ page }) => {
  await rightClickFirstTaxonomy(page)

  await expect(page.getByRole('menu')).toHaveCount(0)
})
