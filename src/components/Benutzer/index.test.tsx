import { describe, it, expect, vi } from 'vitest'
import { render, screen, waitFor } from '@testing-library/react'
import { MemoryRouter, Routes, Route } from 'react-router'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { Provider } from 'jotai'

import { apiFetch } from '../../modules/api'
import { store, loginUsernameAtom } from '../../store'
import User from './index'

// the page reads the user and, for the password field, which organisations
// the logged-in user administers (useUserIsWriter)
vi.mock('../../modules/api', () => ({ apiFetch: vi.fn() }))

const NEW_ID = '10000000-0000-4000-8000-000000000001'
const OTHER_ID = '10000000-0000-4000-8000-000000000002'
const HINT = 'Ohne Passwort kann sich die Person nicht anmelden.'

const renderUserPage = async (
  userId: string,
  loggedInAs: string | null,
  isAdmin = false,
) => {
  store.set(loginUsernameAtom, loggedInAs)
  vi.mocked(apiFetch).mockImplementation(async (path) => {
    if (path.includes('organizationUsersByUserId')) {
      return loggedInAs ?
          [
            {
              id: 'me',
              name: loggedInAs,
              email: 'me@example.ch',
              organizationUsersByUserId:
                isAdmin ?
                  [
                    {
                      id: 'ou',
                      organizationId: 'org',
                      role: 'orgAdmin',
                      organizationByOrganizationId: { id: 'org', name: 'Org' },
                    },
                  ]
                : [],
            },
          ]
        : []
    }
    return [
      {
        id: userId,
        // a user just created has no name yet
        name: userId === NEW_ID ? null : 'zoe',
        email: 'zoe@example.ch',
        organizationUsers: [],
        propertyCollectionsByImportedBy: [],
        taxonomiesByImportedBy: [],
      },
    ]
  })
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  })
  render(
    <Provider store={store}>
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={[`/Benutzer/${userId}`]}>
          <Routes>
            <Route
              path="/Benutzer/:userId"
              element={<User />}
            />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    </Provider>,
  )
  await screen.findByLabelText('Name')
  // the password field depends on the organisations of the logged-in user
  await waitFor(() =>
    expect(queryClient.getQueryState(['allUsers'])?.status).toBe('success'),
  )
}

// new users get a random password: they can log in once an organisation
// admin sets one on their page
describe('Benutzer (password field)', () => {
  it('offers the user to change the own password', async () => {
    await renderUserPage(OTHER_ID, 'zoe')
    expect(screen.getByLabelText('Passwort ändern')).toBeInTheDocument()
    expect(screen.queryByLabelText('Passwort setzen')).not.toBeInTheDocument()
    expect(screen.queryByText(HINT)).not.toBeInTheDocument()
  })

  it('offers an organisation admin to set the password of a new user', async () => {
    await renderUserPage(NEW_ID, 'ada', true)
    expect(screen.getByLabelText('Passwort setzen')).toBeInTheDocument()
    expect(screen.getByText(HINT)).toBeInTheDocument()
    expect(screen.queryByLabelText('Passwort ändern')).not.toBeInTheDocument()
  })

  it('offers an organisation admin to set the password of another user', async () => {
    await renderUserPage(OTHER_ID, 'ada', true)
    expect(screen.getByLabelText('Passwort setzen')).toBeInTheDocument()
    expect(screen.queryByText(HINT)).not.toBeInTheDocument()
  })

  it('offers no password field to a writer who is no organisation admin', async () => {
    await renderUserPage(OTHER_ID, 'sam')
    expect(screen.queryByLabelText('Passwort ändern')).not.toBeInTheDocument()
    expect(screen.queryByLabelText('Passwort setzen')).not.toBeInTheDocument()
  })

  it('offers no password field to an anonymous visitor', async () => {
    await renderUserPage(OTHER_ID, null)
    expect(screen.queryByLabelText('Passwort ändern')).not.toBeInTheDocument()
    expect(screen.queryByLabelText('Passwort setzen')).not.toBeInTheDocument()
  })
})
