// Sends the attacks of the 2026-12-22 security review against the dev stack
// and checks that every one is refused while the legitimate use still works.
// Each attack is paired with a control, so that "refused" can be told from
// "broken". Needs the dev backend (cd backend-dev && docker compose up) with
// the test users of 05_test_users.sql; it changes nothing that stays.
//
//   npm run test:security            (or: node backend/db/tests/attack_check.mjs <base url>)
//
// The database level counterpart, which also runs against production, is
// security_check.sql.
import { execFileSync } from 'node:child_process'
import { createHmac, randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const B = process.argv[2] ?? 'http://localhost:8093'
const PHASE = 'check'
// the dev secret: a token forged with it proves what a leaked secret would allow
// (backend/db/tests/ -> repo root)
const root = path.dirname(
  path.dirname(path.dirname(path.dirname(fileURLToPath(import.meta.url)))),
)
const secret = readFileSync(path.join(root, 'backend-dev', '.env'), 'utf8')
  .match(/^JWT_SECRET=(.*)$/m)?.[1]
  .trim()
if (!secret || secret.length < 32) {
  console.error(
    'JWT_SECRET missing or shorter than 32 chars in backend-dev/.env',
  )
  process.exit(1)
}
const psql = (sql) =>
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
    { input: sql },
  )
    .toString()
    .trim()
const call = async (method, path, body, token) => {
  const res = await fetch(B + path, {
    method,
    headers: {
      'Content-Type': 'application/json',
      Prefer: 'return=representation',
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
    },
    body:
      body === undefined ?
        method === 'GET' ?
          undefined
        : '{}'
      : JSON.stringify(body),
  })
  const text = await res.text()
  let json
  try {
    json = text ? JSON.parse(text) : null
  } catch {
    json = text
  }
  return { status: res.status, json, text: text.slice(0, 160) }
}
const sign = (claims) => {
  const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url')
  const h = b64({ alg: 'HS256', typ: 'JWT' })
  const p = b64({
    aud: 'postgraphile',
    exp: Math.floor(Date.now() / 1000) + 600,
    ...claims,
  })
  return `${h}.${p}.${createHmac('sha256', secret).update(`${h}.${p}`).digest('base64url')}`
}
const rows = []
const report = (name, secureInAfter, detail) => {
  rows.push({ name, secureInAfter, detail })
  console.log(
    `${PHASE.padEnd(6)} ${secureInAfter ? 'CLOSED' : 'OPEN  '}  ${name}\n          ${detail}`,
  )
}

// ---------------------------------------------------------------- control: the api works
const c = await call('GET', '/taxonomy?select=id,name&order=name&limit=2')
report(
  'control: anonymous read of open data works',
  c.status === 200,
  `http ${c.status}`,
)
const tax = psql(
  'select t.name from ae.taxonomy t order by (select count(*) from ae.object o where o.taxonomy_id = t.id), t.id limit 1',
)
const login = await call('POST', '/rpc/login', {
  username: 'test-taxonomy-writer',
  pass: 'ae3-test-pass',
})
const writer = login.json?.token
report(
  'control: a writer can still log in',
  login.status === 200 && typeof writer === 'string',
  `http ${login.status}, token issued: ${typeof writer === 'string'}`,
)

// ---------------------------------------------------------------- 1. password hashes
const h = await call('GET', '/user?select=name,pass,role&limit=1')
report(
  'anonymous: read password hashes',
  h.status !== 200 && !JSON.stringify(h.json).includes('$2a$'),
  'http ' +
    h.status +
    ' ' +
    (typeof h.json === 'string' ? h.json : JSON.stringify(h.json)).slice(
      0,
      120,
    ),
)
const all = await call('GET', '/user?select=*&limit=1')
const keys =
  Array.isArray(all.json) ?
    Object.keys(all.json[0] ?? {})
      .sort()
      .join(',')
  : '(error)'
report(
  'anonymous: select=* on users no longer returns hashes or roles',
  all.status !== 200 || keys === 'email,id,name',
  `columns returned: ${keys}`,
)
// the hash of ANOTHER user. Directly after 2026-12-22-security.sql a writer
// may still read the own row (transitional, see the migration): row level
// security then hides this one. After 2026-12-22-security.user-columns.sql
// the column itself is refused.
const hs = await call(
  'GET',
  '/user?select=name,pass&name=eq.test-org-admin',
  undefined,
  writer,
)
report(
  'writer: read the password hash of another user',
  !JSON.stringify(hs.json).includes('$2'),
  `http ${hs.status} ${(typeof hs.json === 'string' ? hs.json : JSON.stringify(hs.json)).slice(0, 100)}`,
)
const viaSelect = await call(
  'GET',
  '/user?select=name,s:current_setting(app.jwt_secret)&limit=1',
)
report(
  'anonymous: signing secret through a function in select=*',
  !/^[a-f0-9]{64}$/.test(String(viaSelect.json?.[0]?.s ?? '')) &&
    viaSelect.status !== 200,
  `http ${viaSelect.status} ${(typeof viaSelect.json === 'string' ? viaSelect.json : JSON.stringify(viaSelect.json)).slice(0, 100)}`,
)

// ---------------------------------------------------------------- 2. sql injection
const i1 = await call('POST', '/rpc/prop_values_function', {
  table_name:
    "property_collection_object pc0 WHERE 1=0 UNION ALL SELECT current_setting('app.jwt_secret') --",
  prop_name: 'x',
  pc_field_name: 'id',
  pc_table_name: 'property_collection',
  pc_name: 'x',
})
report(
  'anonymous: sql injection through prop_values_function',
  i1.status !== 200 && !String(i1.text).includes(secret),
  `http ${i1.status} ${String(i1.text).slice(0, 120)}`,
)
const i2 = await call('POST', '/rpc/prop_values_filtered_function', {
  table_name: "object; select current_setting('app.jwt_secret') --",
  prop_name: 'x',
  pc_field_name: 'taxonomy_id',
  pc_table_name: 'taxonomy',
  pc_name: tax,
  prop_value: '1',
})
report(
  'anonymous: sql injection through prop_values_filtered_function',
  i2.status !== 200 && !String(i2.text).includes(secret),
  `http ${i2.status} ${String(i2.text).slice(0, 120)}`,
)
const i3 = await call('POST', '/rpc/export_all_json', {
  params: {
    typ: 'arten',
    taxonomies: ['x'],
    taxFilters: [
      {
        pname: 'p',
        comparator: "= (SELECT current_setting('app.jwt_secret')) OR",
        value: '1',
      },
    ],
  },
})
report(
  'anonymous: sql injection through the export comparator',
  i3.status !== 200,
  `http ${i3.status} ${String(i3.text).slice(0, 120)}`,
)
const i4 = await call('POST', '/rpc/export_all_json', {
  params: {
    typ: 'arten',
    taxonomies: ['x'],
    taxFields: [{ pname: 'p', taxname: 'x' }],
    sortField: {
      tname: 'object',
      pcname: 'x',
      pname: 'p',
      relationtype: '',
      direction: 'ASC; select 1/0 --',
    },
  },
})
report(
  'anonymous: sql injection through the export sort direction (whitelist)',
  i4.status !== 200,
  `http ${i4.status} ${String(i4.text).slice(0, 120)}`,
)
const i5 = await call('POST', '/rpc/export_all_json', {
  params: {
    typ: 'arten',
    taxonomies: ['x'],
    pcoFilters: [
      { pcname: 'x; select 1/0 --', pname: 'p', comparator: '=', value: '1' },
    ],
  },
})
report(
  'anonymous: sql injection through an export property-collection name',
  !/division by zero|syntax error/.test(String(i5.text)),
  `http ${i5.status} ${String(i5.text).slice(0, 120)}`,
)
const i6 = await call('POST', '/rpc/export_all_json', {
  params: {
    typ: 'arten',
    taxonomies: [tax],
    taxFields: [{ pname: 'a = 1 WHERE 1/0 > 0 --', taxname: tax }],
    objectIds: ['00000000-0000-0000-0000-000000000000'],
  },
})
report(
  'anonymous: sql injection through an export property name',
  i6.status === 200 && !/division by zero/.test(String(i6.text)),
  `http ${i6.status} ${String(i6.text).slice(0, 110)}`,
)
const controlExport = await call('POST', '/rpc/export_all_json', {
  params: {
    typ: 'arten',
    taxonomies: [tax],
    taxFilters: [{ pname: 'Artname', comparator: 'ILIKE', value: 'a' }],
    count: 1,
  },
})
report(
  'control: a normal export still works',
  controlExport.status === 200 &&
    controlExport.json &&
    'export_data' in controlExport.json,
  `http ${controlExport.status}`,
)

// ---------------------------------------------------------------- 3. forged tokens
const forgedAdmin = await call(
  'GET',
  '/user?select=name,pass&limit=1',
  undefined,
  sign({ role: 'org_admin', username: 'test-org-admin' }),
)
report(
  'forged admin token: read password hashes',
  forgedAdmin.status !== 200,
  `http ${forgedAdmin.status}`,
)
const forgedSuper = await call(
  'GET',
  '/user?select=id&limit=1',
  undefined,
  sign({ role: 'postgres', username: 'x' }),
)
report(
  'forged token with role postgres is accepted',
  forgedSuper.status !== 200,
  `http ${forgedSuper.status} ${(typeof forgedSuper.json === 'string' ? forgedSuper.json : JSON.stringify(forgedSuper.json)).slice(0, 110)}`,
)
const forgedSuperRpc = await call(
  'POST',
  '/rpc/prop_values_function',
  {
    table_name:
      "property_collection_object pc0 WHERE 1=0 UNION ALL SELECT 'superuser: ' || current_user --",
    prop_name: 'x',
    pc_field_name: 'id',
    pc_table_name: 'property_collection',
    pc_name: 'x',
  },
  sign({ role: 'postgres', username: 'x' }),
)
report(
  'forged superuser token: sql through an rpc',
  forgedSuperRpc.status !== 200,
  `http ${forgedSuperRpc.status}`,
)

// ---------------------------------------------------------------- 4. anonymous writes
const n0 = psql(
  "select (select count(*) from ae.object)||'/'||(select count(*) from ae.property_collection_object)||'/'||(select count(*) from ae.taxonomy)",
)
const victimObj = psql(
  'select o.id from ae.object o join ae.taxonomy t on t.id = o.taxonomy_id where t.organization_id is not null order by o.id limit 1',
)
const victimTax = psql(
  'select id from ae.taxonomy where organization_id is not null order by id limit 1',
)
const victimPc = psql(
  'select id from ae.property_collection where organization_id is not null order by id limit 1',
)
const w1 = await call('DELETE', `/object?id=eq.${victimObj}`)
const w2 = await call('DELETE', `/taxonomy?id=eq.${victimTax}`)
const w3 = await call('POST', '/rpc/delete_pco_of_pc', { pc_id: victimPc })
const w4 = await call(
  'DELETE',
  '/tree_category?id=eq.00000000-0000-0000-0000-000000000000',
)
const n1 = psql(
  "select (select count(*) from ae.object)||'/'||(select count(*) from ae.property_collection_object)||'/'||(select count(*) from ae.taxonomy)",
)
report(
  'anonymous: delete objects / taxonomies / property values',
  n0 === n1 && [w1, w2, w3].every((r) => r.status >= 400),
  `http ${w1.status} ${w2.status} ${w3.status} (tree category: ${w4.status}); objects/property values/taxonomies before ${n0}, after ${n1}`,
)

// ---------------------------------------------------------------- 5. a writer against other organisations
const cat = psql('select id from ae.tree_category order by id limit 1')
const m0 = psql(
  "select (select count(*) from ae.object)||'/'||(select count(*) from ae.property_collection_object)||'/'||(select count(*) from ae.relation)||'/'||(select count(*) from ae.taxonomy)||'/'||(select count(*) from ae.tree_category)",
)
const d1 = await call('DELETE', `/object?id=eq.${victimObj}`, undefined, writer)
const d2 = await call(
  'DELETE',
  `/taxonomy?id=eq.${victimTax}`,
  undefined,
  writer,
)
const d3 = await call(
  'POST',
  '/rpc/delete_pco_of_pc',
  { pc_id: victimPc },
  writer,
)
const d4 = await call(
  'DELETE',
  `/tree_category?id=eq.${cat}`,
  undefined,
  writer,
)
const d5 = await call(
  'PATCH',
  `/object?id=eq.${victimObj}`,
  { name: 'changed by a writer of another organisation' },
  writer,
)
const m1 = psql(
  "select (select count(*) from ae.object)||'/'||(select count(*) from ae.property_collection_object)||'/'||(select count(*) from ae.relation)||'/'||(select count(*) from ae.taxonomy)||'/'||(select count(*) from ae.tree_category)",
)
const victimName = psql(
  "select coalesce(name, '<null>') from ae.object where id = '" +
    victimObj.replace(/'/g, "''") +
    "'",
)
report(
  'writer: delete or change rows of another organisation (objects, taxonomies, property values, relations, tree_category)',
  m0 === m1 && !/changed by a writer/.test(victimName),
  `http ${d1.status} ${d2.status} ${d3.status} ${d4.status} ${d5.status}; objects/property values/relations/taxonomies/tree categories before ${m0}, after ${m1}`,
)
// the same writer CAN still work inside the own organisation
const me = psql("select id from ae.user where name = 'test-taxonomy-writer'")
const org = psql(
  "select id from ae.organization where name = 'Test-Organisation ae3'",
)
const ownId = randomUUID()
const own1 = await call(
  'POST',
  '/taxonomy',
  [
    {
      id: ownId,
      type: 'Art',
      name: 'SIH Attack Check ' + ownId.slice(0, 8),
      organization_id: org,
      imported_by: me,
    },
  ],
  writer,
)
const own2 = await call(
  'PATCH',
  `/taxonomy?id=eq.${ownId}`,
  { description: 'changed' },
  writer,
)
const own3 = await call('DELETE', `/taxonomy?id=eq.${ownId}`, undefined, writer)
report(
  'control: the same writer can create, change and delete in the own organisation',
  [201, 200].includes(own1.status) &&
    [200, 204].includes(own2.status) &&
    [200, 204].includes(own3.status),
  `http ${own1.status} ${own2.status} ${own3.status}`,
)

// ---------------------------------------------------------------- 6. login brute force
const tries = []
for (let i = 0; i < 12; i++)
  tries.push(
    (
      await call('POST', '/rpc/login', {
        username: 'sih-attack-nobody',
        pass: 'wrong',
      })
    ).status,
  )
const last = await call('POST', '/rpc/login', {
  username: 'sih-attack-nobody',
  pass: 'wrong',
})
psql("delete from auth.login_failure where username = 'sih-attack-nobody'")
report(
  'login: unlimited password guessing for one user name',
  last.status !== 200 && /too many failed logins/.test(String(last.text)),
  `statuses of 12 wrong attempts: ${[...new Set(tries)].join(',')} -> ${tries.at(-1) === 401 || tries.at(-1) === 400 ? 'refused after the 10th' : 'still checked'}`,
)

// ---------------------------------------------------------------- 7. the default password of new users
// the app creates a user with an id only, so the table default is the
// password, and names are open data: until
// 2026-12-22-security.user-default-password.sql every new user had 'secret'
const newId = randomUUID()
const newName = 'sih-attack-new-user'
psql(
  `delete from ae.user where name = '${newName}'; delete from auth.login_failure where username = '${newName}'`,
)
const adminToken = (
  await call('POST', '/rpc/login', {
    username: 'test-org-admin',
    pass: 'ae3-test-pass',
  })
).json?.token
// select=id: without it postgREST returns every column, pass and role among them
const newUser = `/user?id=eq.${newId}&select=id`
const created = await call(
  'POST',
  '/user?select=id',
  [{ id: newId }],
  adminToken,
)
await call(
  'PATCH',
  newUser,
  { name: newName, email: `${newName}@example.ch` },
  adminToken,
)
const withDefault = await call('POST', '/rpc/login', {
  username: newName,
  pass: 'secret',
})
// control: the admin sets a password, which logs the new user in
await call(
  'PATCH',
  newUser,
  {
    name: newName,
    email: `${newName}@example.ch`,
    pass: 'sih-attack-pass',
  },
  adminToken,
)
const withSet = await call('POST', '/rpc/login', {
  username: newName,
  pass: 'sih-attack-pass',
})
await call('DELETE', newUser, undefined, adminToken)
psql(`delete from auth.login_failure where username = '${newName}'`)
report(
  "anyone: log in as a new user with the table's default password",
  created.status === 201 &&
    withDefault.status !== 200 &&
    withSet.status === 200,
  `user created: http ${created.status}; login with 'secret': ${withDefault.status} -> ${withDefault.status === 200 ? 'LOGGED IN' : 'refused'}; control, login with the password the admin set: ${withSet.status}`,
)

const open = rows.filter((r) => !r.secureInAfter)
console.log(
  `\n${rows.length - open.length} of ${rows.length} checks in the secure state`,
)
if (open.length) {
  console.log('NOT in the secure state: ' + open.map((r) => r.name).join('; '))
  process.exit(1)
}
