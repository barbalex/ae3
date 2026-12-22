// Sends every request the frontend makes - read from its source - as
// anonymous visitor, taxonomy writer, collection writer and organisation
// admin, plus the user management workflow, against the dev stack. Anything
// that does not answer with 2xx is an error message in the app for a
// legitimate user, which is what a migration must never cause. The database
// is not touched beyond the test user's own organisation, and nothing stays.
//
//   npm run test:app-requests    (or: node backend/db/tests/app_requests_check.mjs <base url>)
//
// When the api changes (a new request in the frontend, a migration), extend
// the lists below: they mirror src/components and src/modules.
//
// Companions: attack_check.mjs (the attacks must stay refused) and
// security_check.sql (database level, also runs against production).
import { execFileSync } from 'node:child_process'

const B = process.argv[2] ?? 'http://localhost:8093'

const call = async (method, path, body, token, extraHeaders = {}) => {
  const headers = {
    ...(token ? { Authorization: `Bearer ${token}` } : {}),
    ...extraHeaders,
  }
  if (body !== undefined) headers['Content-Type'] = 'application/json'
  // as apiFetch: mutations answer no body by default
  if (method !== 'GET' && !path.startsWith('/rpc/'))
    headers.Prefer ??= 'return=minimal'
  const res = await fetch(B + path, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  const text = await res.text()
  let json
  try {
    json = text ? JSON.parse(text) : null
  } catch {
    json = text
  }
  return {
    status: res.status,
    json,
    text: text.slice(0, 160),
  }
}
const results = []
const note = (role, name, r, ok) =>
  results.push({
    role,
    name,
    ok,
    status: r.status,
    detail: r.json?.message ?? (typeof r.json === 'string' ? r.json : ''),
  })

// ---- sample data, read anonymously (open data) -------------------------------
const one = async (path) => (await call('GET', path)).json?.[0]
const tax = await one(
  '/taxonomy?select=id,name,type&order=name&type=eq.Art&limit=1',
)
const objects = (
  await call(
    'GET',
    `/object?taxonomy_id=eq.${tax.id}&select=id,name&order=id&limit=2`,
  )
).json
const [objA, objB] = objects
const pc = await one('/property_collection?select=id,name&order=id&limit=1')
const relation = await one(
  '/relation?select=property_collection_id&order=id&limit=1',
)
const org = await one(
  `/organization?select=id,name&name=eq.${encodeURIComponent('Test-Organisation ae3')}`,
)
if (!tax?.id || !objA?.id || !pc?.id || !relation || !org?.id) {
  console.error(
    'missing sample data: the stack needs the restored backup and the test organisation of 05_test_users.sql',
  )
  process.exit(1)
}
const S = {
  objA: objA.id,
  ids: `${objA.id},${objB.id}`,
  pc: pc.id,
  rco: relation.property_collection_id,
  org: org.id,
}
console.log(
  `samples: taxonomy "${tax.name}", collection "${pc.name}", organisation "${org.name}"`,
)

// ---- every read of the frontend, in the form the source sends it -------------
const pcFields =
  'id,name,description,links,combining,lastUpdated:last_updated,termsOfUse:terms_of_use,importedBy:imported_by,organizationByOrganizationId:organization_id(id,name),userByImportedBy:imported_by(id,name,email)'
const userById = (id) =>
  `/user?id=eq.${id}&select=id,name,email,organizationUsers:organization_user(id,organizationByOrganizationId:organization_id(id,name),role),propertyCollectionsByImportedBy:property_collection!property_collection_imported_by_fkey(id,name),taxonomiesByImportedBy:taxonomy!taxonomy_imported_by_fkey(id,name)`
const exact = { Prefer: 'count=exact' }
const reads = (me) => [
  // Tree/index.tsx, treeModel.ts
  `/user?select=id,organizationUsers:organization_user(id,role)&name=eq.${encodeURIComponent(me.name)}`,
  ['/taxonomy?type=eq.Art&limit=0', exact],
  ['/taxonomy?type=eq.Lebensraum&limit=0', exact],
  ['/property_collection?limit=0', exact],
  ...(me.token ?
    [
      ['/user?select=id&limit=0', exact],
      ['/organization?limit=0', exact],
    ]
  : []),
  '/taxonomy?select=id,name,objectCount:object(count)&type=eq.Art&object.parent_id=is.null&order=name&limit=500',
  `/object?taxonomy_id=eq.${tax.id}&parent_id=is.null&select=id,name,objectCount:object!parent_id(count)&order=name&limit=500`,
  `/object?parent_id=eq.${S.objA}&select=id,name,objectCount:object!parent_id(count)&order=name&limit=500`,
  '/property_collection?select=id,name,pcoCount:property_collection_object!property_collection_object_property_collection_id_fkey(count),relCount:relation!relation_property_collection_id_fkey(count)&order=name&limit=500',
  '/user?select=id,name&order=name&limit=500',
  '/organization?select=id,name&order=name&limit=500',
  // Objekt/index.tsx, Objekt/PC, IdParameter, AppBar, Tree/Filter
  `/property_collection?select=id,name,relation!relation_property_collection_id_fkey!inner(object_id)&relation.object_id=in.(${S.ids})`,
  `/property_collection?select=id,name,property_collection_object!property_collection_object_property_collection_id_fkey!inner(object_id)&property_collection_object.object_id=in.(${S.ids})`,
  `/object?id=eq.${S.objA}&select=id,taxonomyId:taxonomy_id,parentId:parent_id,name,properties,idOld:id_old,taxonomyByTaxonomyId:taxonomy_id(id,name,type),synonymsByObjectId:synonym!synonym_object_id_fkey(objectId:object_id,objectIdSynonym:object_id_synonym,objectByObjectIdSynonym:object!synonym_object_id_synonym_fkey(id,taxonomyId:taxonomy_id,parentId:parent_id,name,properties,idOld:id_old,taxonomyByTaxonomyId:taxonomy_id(id,name,type)))`,
  `/property_collection?id=eq.${pc.id}&select=${pcFields},pcos:property_collection_object!property_collection_object_property_collection_id_fkey(id,objectId:object_id,propertyCollectionId:property_collection_id,propertyCollectionOfOrigin:property_collection_of_origin,properties,propertyCollectionByPropertyCollectionId:property_collection_id(${pcFields})),relations:relation!relation_property_collection_id_fkey(id,propertyCollectionId:property_collection_id,objectId:object_id,objectIdRelation:object_id_relation,relationType:relation_type,properties,objectByObjectIdRelation:object!relation_object_id_relation_fkey(id,name,taxonomyByTaxonomyId:taxonomy_id(id,name,type)))`,
  `/object?id=eq.${S.objA}&select=id,parentId:parent_id,taxonomyByTaxonomyId:taxonomy_id(id,type)`,
  `/object?select=id,name&id=eq.${S.objA}`,
  `/property_collection?select=id,name&id=eq.${pc.id}`,
  `/taxonomy?select=id,name&id=eq.${tax.id}`,
  `/object?id=eq.${S.objA}&select=id,taxonomyByTaxonomyId:taxonomy_id(id,type)&limit=1`,
  '/rpc/object_by_object_name?object_name=a&select=id,name,taxonomy:taxonomy_id(id,type,name)',
  '/rpc/property_collection_by_property_name?property_name=a&select=id,name',
  // Taxonomy, PropertyCollection, Collection (PCO / RCO)
  `/taxonomy?id=eq.${tax.id}&select=id,name,description,links,lastUpdated:last_updated,organizationId:organization_id,organizationByOrganizationId:organization_id(id,name,organizationUsersByOrganizationId:organization_user(id,role,userId:user_id,userByUserId:user_id(id,name))),importedBy:imported_by,userByImportedBy:imported_by(id,name),termsOfUse:terms_of_use,habitatLabel:habitat_label,habitatComments:habitat_comments,habitatNrFnsMin:habitat_nr_fns_min,habitatNrFnsMax:habitat_nr_fns_max,type`,
  `/property_collection?id=eq.${pc.id}&select=id,name,description,links,combining,organizationId:organization_id,lastUpdated:last_updated,termsOfUse:terms_of_use,importedBy:imported_by,organizationByOrganizationId:organization_id(id,name)`,
  [
    `/property_collection_object?property_collection_id=eq.${pc.id}&limit=0`,
    exact,
  ],
  [`/relation?property_collection_id=eq.${pc.id}&limit=0`, exact],
  `/property_collection?id=eq.${pc.id}&select=id,keys:v_property_collection_keys(keys),organizationByOrganizationId:organization_id(id,name,organizationUsersByOrganizationId:organization_user(id,userId:user_id,role,userByUserId:user_id(id,name,email)))`,
  `/property_collection?id=eq.${S.rco}&select=id,keys:v_relation_collection_keys(keys),organizationByOrganizationId:organization_id(id,name,organizationUsersByOrganizationId:organization_user(id,userId:user_id,role,userByUserId:user_id(id,name,email)))`,
  `/property_collection_object?property_collection_id=eq.${pc.id}&select=id,objectId:object_id,objectByObjectId:object_id(id,name),properties&order=objectByObjectId(name).asc,id.asc&limit=15&offset=0`,
  `/relation?property_collection_id=eq.${S.rco}&select=id,objectId:object_id,objectByObjectId:object!relation_object_id_fkey(id,name),objectIdRelation:object_id_relation,objectByObjectIdRelation:object!relation_object_id_relation_fkey(id,name),relationType:relation_type,properties&order=objectByObjectId(name).asc,id.asc&limit=15&offset=0`,
  '/property_collection_object?select=id&limit=500&offset=0',
  // Benutzer, Organisation, OrgUsers, useUserIsWriter, ImportCollection
  userById(me.id),
  '/user?select=id,name,email,organizationUsersByUserId:organization_user(id,organizationId:organization_id,role,organizationByOrganizationId:organization_id(id,name))',
  `/organization?id=eq.${org.id}&select=id,name,links,userByContact:contact(id,name,email)`,
  `/organization?id=eq.${org.id}&select=id,name,organizationUsers:organization_user(id,organizationId:organization_id,userId:user_id,userByUserId:user_id(id,name),role)`,
  `/organization?select=id,name&name=eq.${encodeURIComponent(org.name)}`,
  '/role?select=name',
  '/organization_user?select=id,organizationId:organization_id,userId:user_id,role,userByUserId:user_id(id,name)',
  `/taxonomy?organization_id=eq.${org.id}&select=id,name,type`,
  `/property_collection?organization_id=eq.${org.id}&select=id,name`,
  `/object?select=id&id=in.(${S.ids})`,
  `/property_collection?select=id&id=in.(${pc.id})`,
]

// ---- every role ----------------------------------------------------------------
const TEST_PASS = 'ae3-test-pass'
for (const [role, username] of [
  ['anon', null],
  ['twriter', 'test-taxonomy-writer'],
  ['cwriter', 'test-collection-writer'],
  ['admin', 'test-org-admin'],
]) {
  let token
  if (username) {
    const r = await call('POST', '/rpc/login', { username, pass: TEST_PASS })
    note(
      role,
      'login',
      r,
      r.status === 200 && typeof r.json?.token === 'string',
    )
    token = r.json?.token
  }
  const me = {
    name: username ?? 'nobody',
    token,
    id: '00000000-0000-0000-0000-000000000000',
  }
  if (token) {
    const myself = await call(
      'GET',
      `/user?select=id&name=eq.${encodeURIComponent(username)}`,
      undefined,
      token,
    )
    me.id = myself.json?.[0]?.id ?? me.id
  }
  for (const path of reads(me)) {
    const [p, headers] = Array.isArray(path) ? path : [path, {}]
    const r = await call('GET', p, undefined, token, headers)
    note(role, p.slice(0, 110), r, r.status < 300)
  }
}

// ---- ae.user has two phases (2026-12-22-security.sql, then ...user-columns.sql).
// In the transitional one the logged-in roles read the whole row, so the
// frontend up to 3.2.28 may count users without naming columns. Both phases
// must hold for the frontend that is deployed with them.
const writer = await call('POST', '/rpc/login', {
  username: 'test-taxonomy-writer',
  pass: TEST_PASS,
}).then((r) => r.json?.token)
const wholeRow = (
  await call(
    'GET',
    '/user?select=pass&name=eq.test-taxonomy-writer&limit=1',
    undefined,
    writer,
  )
).status
const bare = await call('GET', '/user?limit=0', undefined, writer, exact)
note(
  'twriter',
  wholeRow === 200 ?
    'transitional phase: frontends up to 3.2.28 count users without naming columns'
  : 'final phase: /user without named columns is refused',
  bare,
  wholeRow === 200 ? bare.status < 300 : bare.status >= 400,
)

// ---- user management, as the app does it (row level security: only admins) --
const admin = await call('POST', '/rpc/login', {
  username: 'test-org-admin',
  pass: TEST_PASS,
}).then((r) => r.json?.token)
const NEW = 'cccccccc-0000-4000-8000-000000000001'
// different on every run: failed logins count towards the lockout of a name
const NEW_NAME = `sih-check-user-${process.pid.toString(36)}`
await call('DELETE', `/organization_user?user_id=eq.${NEW}`, undefined, admin)
await call('DELETE', `/user?id=eq.${NEW}`, undefined, admin)
const step = async (name, method, path, body, token = admin) => {
  const r = await call(method, path, body, token)
  note('admin', 'user management: ' + name, r, r.status < 300)
}
await step('create user', 'POST', '/user', [{ id: NEW }])
await step('read the new user', 'GET', userById(NEW))
await step('set name and email', 'PATCH', `/user?id=eq.${NEW}`, {
  name: NEW_NAME,
  email: `${NEW_NAME}@example.ch`,
})
await step('create organisation user', 'POST', '/organization_user?select=id', [
  { organization_id: org.id },
])
const link = (
  await call(
    'GET',
    `/organization_user?organization_id=eq.${org.id}&user_id=is.null&select=id&order=id`,
    undefined,
    admin,
  )
).json?.[0]?.id
await step(
  'assign the user a role',
  'PATCH',
  `/organization_user?id=eq.${link}`,
  { organization_id: org.id, user_id: NEW, role: 'orgTaxonomyWriter' },
)
await step(
  'list organisation users',
  'GET',
  '/organization_user?select=id,organizationId:organization_id,userId:user_id,role,userByUserId:user_id(id,name)',
)
await step(
  'read the organisation with its users',
  'GET',
  `/organization?id=eq.${org.id}&select=id,name,organizationUsers:organization_user(id,organizationId:organization_id,userId:user_id,userByUserId:user_id(id,name),role)`,
)
// a new user gets a random password (2026-12-22-security.user-default-password
// .sql): the old table default 'secret' must not log it in. The organisation
// admin sets a password instead, as the user page offers
const withDefault = await call('POST', '/rpc/login', {
  username: NEW_NAME,
  pass: 'secret',
})
note(
  'admin',
  'user management: the old default password does not log the new user in',
  withDefault,
  withDefault.status !== 200,
)
await step('the admin sets the password', 'PATCH', `/user?id=eq.${NEW}`, {
  name: NEW_NAME,
  email: `${NEW_NAME}@example.ch`,
  pass: 'sih-check-pass',
})
const firstLogin = await call('POST', '/rpc/login', {
  username: NEW_NAME,
  pass: 'sih-check-pass',
})
note(
  'admin',
  'user management: the new user logs in with the password the admin set',
  firstLogin,
  firstLogin.status === 200 && typeof firstLogin.json?.token === 'string',
)
await step(
  'the new user changes the own password',
  'PATCH',
  `/user?id=eq.${NEW}`,
  {
    name: NEW_NAME,
    email: `${NEW_NAME}@example.ch`,
    pass: 'sih-check-pass-2',
  },
  firstLogin.json?.token,
)
const secondLogin = await call('POST', '/rpc/login', {
  username: NEW_NAME,
  pass: 'sih-check-pass-2',
})
note(
  'admin',
  'user management: login with the password the user set',
  secondLogin,
  secondLogin.status === 200,
)
// a writer must not be able to take over that account
await call('PATCH', `/user?id=eq.${NEW}`, { pass: 'taken-over' }, writer)
const takeover = await call('POST', '/rpc/login', {
  username: NEW_NAME,
  pass: 'taken-over',
})
note(
  'twriter',
  "user management: a writer cannot set another user's password",
  takeover,
  takeover.status !== 200,
)
await step(
  'remove the organisation user',
  'DELETE',
  `/organization_user?id=eq.${link}`,
)
await step('delete the user', 'DELETE', `/user?id=eq.${NEW}`)
// the refused logins above left their counter for the test name
// (auth.login_failure is written outside the failed statement). Remove it,
// so that nothing stays - possible only where the database is local.
try {
  execFileSync(
    'docker',
    [
      'exec',
      '-i',
      'ae_db',
      'psql',
      '-U',
      'postgres',
      '-d',
      'ae',
      '-X',
      '-At',
      '-v',
      'ON_ERROR_STOP=1',
    ],
    {
      input: `delete from auth.login_failure where username = '${NEW_NAME}'`,
      stdio: ['pipe', 'ignore', 'ignore'],
    },
  )
} catch {
  console.log(`note: could not remove the login failure counter of ${NEW_NAME}`)
}
const gone = await call('GET', `/user?id=eq.${NEW}&select=id`, undefined, admin)
note(
  'admin',
  'user management: the user is gone',
  gone,
  gone.status === 200 && (gone.json?.length ?? 1) === 0,
)

// ---- report -------------------------------------------------------------------
const failed = results.filter((r) => !r.ok)
for (const r of results)
  console.log(
    `${r.role.padEnd(7)} ${r.ok ? 'ok  ' : 'FAIL'} ${String(r.status).padEnd(3)} ${r.name}${r.detail ? '  -> ' + r.detail : ''}`,
  )
console.log(
  `\n${results.length - failed.length} of ${results.length} checks passed${failed.length ? ', FAILED' : ''}`,
)
process.exit(failed.length ? 1 : 0)
