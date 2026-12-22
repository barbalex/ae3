import { useState, Suspense, useMemo } from 'react'
import type { ChangeEvent, SyntheticEvent } from 'react'
import TextField from '@mui/material/TextField'
import FormHelperText from '@mui/material/FormHelperText'
import FormControl from '@mui/material/FormControl'
import Button from '@mui/material/Button'
import Paper from '@mui/material/Paper'
import Tabs from '@mui/material/Tabs'
import Tab from '@mui/material/Tab'
import { useParams } from 'react-router'
import { useQueryClient, useQuery, keepPreviousData } from '@tanstack/react-query'
import { useSetAtom, useAtomValue } from 'jotai'

import { Roles } from './Roles'
import { PCs } from './PCs'
import { TCs } from './TCs'
import { apiFetch } from '../../modules/api'
import { Spinner } from '../shared/Spinner'
import { ErrorBoundary } from '../shared/ErrorBoundary'
import { useUserIsWriter } from '../shared/useUserIsWriter'
import {
  scrollIntoViewAtom,
  loginUsernameAtom,
} from '../../store'

import styles from './index.module.css'

const User = () => {
  const { userId } = useParams()

  const queryClient = useQueryClient()

  const loginUsername = useAtomValue(loginUsernameAtom)
  const scrollIntoView = useSetAtom(scrollIntoViewAtom)

  const { data, error, refetch } = useQuery({
    queryKey: ['user', userId],
    placeholderData: keepPreviousData,
    queryFn: () =>
      apiFetch(
        `/user?id=eq.${userId}&select=id,name,email,organizationUsers:organization_user(id,organizationByOrganizationId:organization_id(id,name),role),propertyCollectionsByImportedBy:property_collection!property_collection_imported_by_fkey(id,name),taxonomiesByImportedBy:taxonomy!taxonomy_imported_by_fkey(id,name)`,
      ),
  })
  // stable identity: only changes when the query data changes.
  // load-bearing for the prevUser comparison below — without it
  // (and without the react compiler, which vitest deliberately does
  // not run), the render-time sync would loop on a fresh `{}` per
  // render
  const user = useMemo(() => data?.[0] ?? {}, [data])

  const [name, setName] = useState(user?.name)
  const [nameErrorText, setNameErrorText] = useState('')
  const [email, setEmail] = useState(user?.email)
  const [emailErrorText, setEmailErrorText] = useState('')
  const [passNew, setPassNew] = useState('')
  const [tab, setTab] = useState(0)

  const id = user?.id
  const orgUsers = user?.organizationUsers ?? []
  const pcs = user?.propertyCollectionsByImportedBy ?? []
  const tcs = user?.taxonomiesByImportedBy ?? []
  const saveEnabled =
    passNew ||
    (!!name && !!data && !!user && name !== user?.name) ||
    (!!email && !!data && !!user && email !== user?.email)
  const userIsLoggedIn =
    !!user && !!loginUsername && user?.name === loginUsername
  // the user changes the own password; an organisation admin sets it for
  // somebody else. New users get a random password and cannot log in until
  // an admin sets one
  const { userIsWriter: userIsOrganisationAdmin } = useUserIsWriter(
    ['orgAdmin'],
    null,
  )
  const passwordField =
    userIsLoggedIn ? 'change'
    : !userIsOrganisationAdmin ? null
    : user?.name ? 'set'
    : 'new'
  const passwordLabel =
    passwordField === 'change' ? 'Passwort ändern' : 'Passwort setzen'

  // sync the form fields when the fetched user changes — during
  // render instead of in an effect
  // (https://react.dev/learn/you-might-not-need-an-effect)
  const [prevUser, setPrevUser] = useState(user)
  if (user !== prevUser) {
    setPrevUser(user)
    setName(user?.name)
    setEmail(user?.email)
  }
  const onChangeTab = (event: SyntheticEvent, value: number) => setTab(value)
  const onChangeName = (e: ChangeEvent<HTMLInputElement | HTMLTextAreaElement>) =>
    setName(e.target.value)
  const onChangeEmail = (e: ChangeEvent<HTMLInputElement | HTMLTextAreaElement>) =>
    setEmail(e.target.value)
  const onChangePassNew = (e: ChangeEvent<HTMLInputElement | HTMLTextAreaElement>) =>
    setPassNew(e.target.value)

  const onSave = async () => {
    try {
      await apiFetch(`/user?id=eq.${id}`, {
        method: 'PATCH',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(
          passNew ?
            { name, email, pass: passNew }
          : { name, email },
        ),
      })
    } catch (error) {
      const isProperEmailError = error.message?.includes('proper_email')
      if (isProperEmailError) {
        const message = 'Email ist nicht gültig'
        return setEmailErrorText(message)
      }
      return console.error(error)
    }
    refetch()
    // refetch to update
    await queryClient.invalidateQueries({
      queryKey: ['tree'],
    })
    await queryClient.invalidateQueries({
      queryKey: [`user`],
    })
    scrollIntoView()
    setNameErrorText('')
    setEmailErrorText('')
    setPassNew('')
  }

  if (error) {
    return (
      <div className={styles.leContainer}>
        `Fehler beim Laden der Daten: ${error.message}`
      </div>
    )
  }

  if (!user?.id) return null

  return (
    <ErrorBoundary>
      <Suspense fallback={<Spinner />}>
        <div>
          <div className={styles.orgContainer}>
            <FormControl
              fullWidth
              error={!!nameErrorText}
              aria-describedby="name-error-text"
              variant="standard"
            >
              <TextField
                name="name"
                label="Name"
                value={name || ''}
                onChange={onChangeName}
                fullWidth
                autoComplete="username"
                variant="standard"
              />
              <FormHelperText id="name-error-text">
                {nameErrorText}
              </FormHelperText>
            </FormControl>
            <FormControl
              fullWidth
              error={!!emailErrorText}
              aria-describedby="email-error-text"
              variant="standard"
            >
              <TextField
                name="email"
                label="Email"
                value={email || ''}
                onChange={onChangeEmail}
                fullWidth
                autoComplete="email"
                variant="standard"
              />
              <FormHelperText id="email-error-text">
                {emailErrorText}
              </FormHelperText>
            </FormControl>
            {passwordField && (
              <FormControl
                fullWidth
                variant="standard"
                aria-describedby={
                  passwordField === 'new' ? 'pass-new-help-text' : undefined
                }
              >
                <TextField
                  name="passNew"
                  label={passwordLabel}
                  type="password"
                  value={passNew || ''}
                  onChange={onChangePassNew}
                  fullWidth
                  autoComplete="new-password"
                  variant="standard"
                />
                {passwordField === 'new' && (
                  <FormHelperText id="pass-new-help-text">
                    Ohne Passwort kann sich die Person nicht anmelden.
                  </FormHelperText>
                )}
              </FormControl>
            )}
            <Button
              onClick={onSave}
              disabled={!saveEnabled}
              color="inherit"
              className={styles.saveButton}
            >
              Änderungen speichern
            </Button>
          </div>
          <Paper className={styles.paper}>
            <Tabs
              variant="fullWidth"
              value={tab}
              onChange={onChangeTab}
              indicatorColor="primary"
            >
              <Tab label={`Rollen (${orgUsers.length})`} />
              <Tab label={`importierte Taxonomien (${tcs.length})`} />
              <Tab
                label={`importierte Eigenschaften-Sammlungen (${pcs.length})`}
              />
            </Tabs>
          </Paper>
          {tab === 0 && <Roles orgUsers={orgUsers} />}
          {tab === 1 && <TCs tcs={tcs} />}
          {tab === 2 && <PCs pcs={pcs} />}
        </div>
      </Suspense>
    </ErrorBoundary>
  )
}

export default User
