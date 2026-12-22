import { expect } from '@playwright/test'

import type { Page } from '@playwright/test'

// logs in through the ui and waits until the app has navigated home. On
// /Login a logged-in user sees only the abmelden button, so that state is
// left first: the helper also switches from one user to another.
// (see CLAUDE.md "Testing user roles" for the dev-only test users)
export const login = async (page: Page, username: string, pass: string) => {
  await page.goto('/Login')
  const abmelden = page.getByRole('button', { name: 'abmelden' })
  await expect(
    page.getByRole('button', { name: /^(anmelden|abmelden)$/ }),
  ).toBeVisible()
  if (await abmelden.isVisible()) {
    await abmelden.click()
    await expect(page.getByRole('button', { name: 'anmelden' })).toBeVisible()
  }

  await page.getByLabel('Name').fill(username)
  // blurring the name field stores it in state; the login fires on blur
  // of the pass field once both fields are set
  await page.getByLabel('Name').blur()
  // the pass input's label association is broken (InputLabel points to
  // the nonexistent id "password"), so target the input by its real id
  await page.locator('#adornment-password').fill(pass)
  await page.locator('#adornment-password').blur()

  // the abmelden button renders as soon as the token is set
  await expect(abmelden).toBeVisible()
  // fetchLogin navigates home after 2s
  await page.waitForURL('/', { timeout: 15_000 })
}
