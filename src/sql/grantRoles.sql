-- Privileges of the api roles. Reference for the live database: an existing
-- database was brought to this state by the migration
-- backend/db/migrations/2026-12-22-security.sql (and is verified by
-- backend/db/tests/security_check.sql).
--
-- The data is open data: every role may read everything. Writing goes
-- through row level security (createPolicies.sql), which limits every
-- writer to the rows of the own organisation.

revoke all on all tables in schema ae from public;
revoke create on schema public from public;
grant connect on database ae to anon, org_writer, org_admin;
grant usage on schema ae, auth, public to anon, org_writer, org_admin;

-- anon reads and calls the read-only rpcs
grant select on all tables in schema ae to anon;
grant select, usage on all sequences in schema ae to anon;
grant execute on all functions in schema ae to anon;
revoke execute on function ae.delete_pco_of_pc(uuid), ae.delete_rco_of_pc(uuid), ae.error_report_force_defaults() from anon;

-- writers and admins: everything, narrowed by row level security
grant all on all tables in schema ae to org_writer, org_admin;
grant all on all sequences in schema ae to org_writer, org_admin;
grant execute on all functions in schema ae to org_writer, org_admin;
revoke truncate, trigger on all tables in schema ae from org_writer, org_admin;

-- no function is executable by the public, now or later
revoke execute on all functions in schema ae from public;
alter default privileges in schema ae revoke execute on functions from public;

-- postgrest connects as authenticator and switches to the role of the jwt
grant anon, org_writer, org_admin to authenticator;

-- password hashes: neither the users' nor the database roles'
revoke all on ae.user from public, anon, org_writer, org_admin;
grant select (id, name, email) on ae.user to anon, org_writer, org_admin;
grant insert (id), update (name, email, pass), delete on ae.user to org_admin;
grant update (name, email, pass) on ae.user to org_writer;
grant references (id) on ae.user to org_writer, org_admin;
revoke select on table pg_authid from anon;

-- maintenance tables, rebuilt by scripts (setPcoOfObject.sql): read-only
revoke insert, update, delete, truncate on ae.tree_category, ae.pco_of_object, ae.rco_of_object from org_writer, org_admin;

-- objects created later are not exposed through the api until they are
-- granted here (explicitly, that is the point)
alter default privileges in schema ae revoke all on tables from anon, org_writer, org_admin;
alter default privileges in schema ae revoke all on sequences from anon;
alter default privileges in schema ae revoke truncate, trigger on tables from org_writer, org_admin;
