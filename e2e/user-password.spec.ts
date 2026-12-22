import { test, expect } from '@playwright/test'

import { login } from './login'

// New users get a random password (2026-12-22-security.user-default-password
// .sql): an organisation admin creates the user and sets a password on the
// user page, then the person logs in with it. Requires the dev-only seeded
// users (CLAUDE.md "Testing user roles") and the backend on localhost:8093.

const ADMIN = 'test-org-admin'
const ADMIN_PASS = 'ae3-test-pass'
const API = 'http://localhost:8093'
const HINT = 'Ohne Passwort kann sich die Person nicht anmelden.'

test('an organisation admin creates a user and sets a password', async ({
  page,
  request,
}) => {
  await login(page, ADMIN, ADMIN_PASS)

  // the context menu of the users folder creates the user with an id only
  // and opens the new user's page
  const menu = page.getByRole('menu')
  await page.locator('[data-url="Benutzer"]').click({ button: 'right' })
  await expect(menu).toBeVisible()
  await menu.getByRole('menuitem', { name: 'erstelle neuen' }).click()
  await page.waitForURL(/\/Benutzer\/[0-9a-f-]{36}$/)
  const id = page.url().split('/').pop() as string

  try {
    // a new user cannot log in until the admin sets a password
    await expect(page.getByText(HINT)).toBeVisible()

    const name = `e2e-user-${Date.now().toString(36)}`
    const pass = 'e2e-pass-word-1'
    await page.getByLabel('Name').fill(name)
    await page.getByLabel('Email').fill(`${name}@example.ch`)
    await page.getByLabel('Passwort setzen').fill(pass)
    await page.getByRole('button', { name: 'Änderungen speichern' }).click()
    // saved: the page shows the user with a name, the hint is gone
    await expect(page.getByText(HINT)).toHaveCount(0)

    // the person logs in with the password the admin set
    await login(page, name, pass)
  } finally {
    // nothing stays behind
    const res = await request.post(`${API}/rpc/login`, {
      data: { username: ADMIN, pass: ADMIN_PASS },
    })
    await request.delete(`${API}/user?id=eq.${id}`, {
      headers: { Authorization: `Bearer ${(await res.json()).token}` },
    })
  }
})
