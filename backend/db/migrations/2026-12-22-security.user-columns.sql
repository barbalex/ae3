-- Second step for ae.user, after a frontend that names its columns in every
-- request to /user is deployed: apiCount('/user?select=id') in
-- src/components/Tree/treeModel.ts. The releases up to 3.2.28 do not do that
-- yet. Leave the installed progressive web app a few days to update its cached
-- copy first: an old copy still sends "GET /user?limit=0", which crashes the
-- navigation tree after login once this is applied.
--
-- Apply manually, as postgres, on every stack, then run the regression check
-- (backend/db/tests/security_check.sql), which expects this final state
-- without printing the transitional notice any more:
--   docker exec -i ae_db psql -U postgres -d ae -v ON_ERROR_STOP=1 < backend/db/migrations/2026-12-22-security.user-columns.sql
BEGIN;

-- id, name and email stay readable (the ui shows them), pass and role do not.
-- Writers can only ever see their own row (row level security), so this takes
-- the hashes of all users away from organisation admins.
REVOKE SELECT ON ae.user FROM anon, org_writer, org_admin;
GRANT SELECT (id, name, email) ON ae.user TO anon, org_writer, org_admin;

NOTIFY pgrst, 'reload schema';

COMMIT;
