-- Security regression check for the ae database (2026-12-22).
--
-- Run as postgres after the 2026-12-22 migrations, on any stack:
--   docker exec -i ae_db psql -U postgres -d ae -v ON_ERROR_STOP=1 < backend/db/tests/security_check.sql
--
-- It passes in both phases of ae.user (see "privileges" below) and says in a
-- notice which one the stack is in. The other migrations are not optional
-- for it: a stack without them fails the check.
--
-- Prints one "ok" line per invariant and stops with a FAILED message at the
-- first one that does not hold. Everything it writes happens inside a
-- transaction that is rolled back at the end. The one exception is the login
-- throttle, whose counter is written through a connection of its own; that
-- row is deleted explicitly after the rollback. postgREST should be running:
-- one check looks at its connections.

\set ON_ERROR_STOP on
\pset pager off
\set QUIET on

-- a failed earlier run may have left the name of the throttle test locked
DELETE FROM auth.login_failure WHERE username LIKE 'sih-check-%';

BEGIN;

-- helpers, only for this session
CREATE FUNCTION pg_temp.check(p_ok boolean, p_what text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAILED: %', p_what; END IF;
  RETURN 'ok   ' || p_what;
END $$;

-- runs a statement and expects it to fail with the given sqlstate
CREATE FUNCTION pg_temp.expect_error(p_sql text, p_sqlstate text, p_what text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE state text;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS state = RETURNED_SQLSTATE;
    IF state = p_sqlstate THEN RETURN 'ok   ' || p_what; END IF;
    RAISE EXCEPTION 'FAILED: % (got %: %)', p_what, state, SQLERRM;
  END;
  RAISE EXCEPTION 'FAILED: % (no error raised)', p_what;
END $$;

SELECT '=== privileges' AS "security check";
SELECT pg_temp.check(NOT has_column_privilege('anon', 'ae.user', 'pass', 'SELECT'), 'anon cannot read ae.user.pass');
SELECT pg_temp.check(NOT has_column_privilege('anon', 'ae.user', 'role', 'SELECT'), 'anon cannot read ae.user.role');
SELECT pg_temp.check(has_column_privilege('anon', 'ae.user', 'id', 'SELECT')
                 AND has_column_privilege('anon', 'ae.user', 'name', 'SELECT')
                 AND has_column_privilege('anon', 'ae.user', 'email', 'SELECT'), 'anon can read id, name, email (the ui shows them)');
SELECT pg_temp.check(NOT has_column_privilege('org_writer', 'ae.user', 'role', 'UPDATE')
                 AND NOT has_column_privilege('org_admin', 'ae.user', 'role', 'UPDATE'), 'the database role of a user cannot be set through the api');
-- ae.user has two phases for the logged-in roles. Transitional (directly after
-- 2026-12-22-security.sql): frontends up to 3.2.28 request /user without
-- naming columns, so the logged-in roles must still be able to read the whole
-- row - row level security confines a writer to the own row. Final (after
-- 2026-12-22-security.user-columns.sql, once those frontends are gone): only
-- id, name and email.
DO $$
DECLARE whole_row_writer boolean := has_table_privilege('org_writer', 'ae.user', 'SELECT');
        whole_row_admin boolean := has_table_privilege('org_admin', 'ae.user', 'SELECT');
BEGIN
  IF whole_row_writer IS DISTINCT FROM whole_row_admin THEN
    RAISE EXCEPTION 'FAILED: writer and admin are in different phases for ae.user (one reads the whole row, the other does not)';
  END IF;
  IF whole_row_writer THEN
    RAISE NOTICE 'ok   transitional phase: logged-in roles read the whole row of ae.user. Apply 2026-12-22-security.user-columns.sql once a frontend that names its columns is deployed';
  ELSE
    IF has_column_privilege('org_writer', 'ae.user', 'pass', 'SELECT') OR has_column_privilege('org_admin', 'ae.user', 'pass', 'SELECT') THEN
      RAISE EXCEPTION 'FAILED: writers and admins cannot read password hashes';
    END IF;
    RAISE NOTICE 'ok   writers and admins cannot read password hashes';
    IF has_column_privilege('org_writer', 'ae.user', 'role', 'SELECT') OR has_column_privilege('org_admin', 'ae.user', 'role', 'SELECT') THEN
      RAISE EXCEPTION 'FAILED: writers and admins cannot read the database role of a user';
    END IF;
    RAISE NOTICE 'ok   writers and admins cannot read the database role of a user';
  END IF;
END $$;
SELECT pg_temp.check(has_column_privilege('org_writer', 'ae.user', 'pass', 'UPDATE')
                 AND has_column_privilege('org_admin', 'ae.user', 'pass', 'UPDATE'), 'users can change their password');
SELECT pg_temp.check(NOT has_table_privilege('anon', 'pg_authid', 'SELECT'), 'anon cannot read the password hashes of the database roles');
SELECT pg_temp.check(NOT has_function_privilege('anon', 'ae.delete_pco_of_pc(uuid)', 'EXECUTE')
                 AND NOT has_function_privilege('anon', 'ae.delete_rco_of_pc(uuid)', 'EXECUTE'), 'anon cannot call the delete rpcs');
SELECT pg_temp.check(has_function_privilege('anon', 'ae.login(text,text)', 'EXECUTE')
                 AND has_function_privilege('anon', 'ae.export_all_json(jsonb)', 'EXECUTE'), 'anon can log in and export');
SELECT pg_temp.check(NOT has_table_privilege('org_writer', 'ae.tree_category', 'INSERT,UPDATE,DELETE,TRUNCATE')
                 AND NOT has_table_privilege('org_admin', 'ae.tree_category', 'INSERT,UPDATE,DELETE,TRUNCATE')
                 AND NOT has_table_privilege('org_writer', 'ae.pco_of_object', 'INSERT,UPDATE,DELETE,TRUNCATE')
                 AND NOT has_table_privilege('org_writer', 'ae.rco_of_object', 'INSERT,UPDATE,DELETE,TRUNCATE'), 'the maintenance tables are read-only for the api roles');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                                  WHERE n.nspname = 'ae' AND c.relkind = 'r'
                                    AND (has_table_privilege('org_writer', c.oid, 'TRUNCATE')
                                      OR has_table_privilege('org_admin', c.oid, 'TRUNCATE'))), 'no api role may truncate a table');
SELECT pg_temp.check(NOT has_schema_privilege('anon', 'public', 'CREATE')
                 AND NOT has_schema_privilege('org_writer', 'public', 'CREATE')
                 AND NOT has_schema_privilege('org_admin', 'public', 'CREATE'), 'no api role may create objects in schema public');
SELECT pg_temp.check(NOT has_schema_privilege('anon', 'ae', 'CREATE'), 'anon cannot create objects in schema ae');

SELECT '=== functions' AS "security check";
SELECT pg_temp.check((SELECT count(*) = 1 AND bool_and(p.proname = 'login') FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                      WHERE n.nspname = 'ae' AND p.prosecdef), 'ae.login is the only security definer function in schema ae');
SELECT pg_temp.check((SELECT prosecdef AND proconfig @> array['search_path=pg_catalog, public, auth'] FROM pg_proc
                      WHERE proname = 'login' AND pronamespace = 'ae'::regnamespace), 'ae.login is security definer with a fixed search_path');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                                  LEFT JOIN aclexplode(p.proacl) a ON true
                                  WHERE n.nspname = 'ae' AND p.prokind = 'f' AND (p.proacl IS NULL OR a.grantee = 0)), 'no function in schema ae is executable by the public');
SELECT pg_temp.check((SELECT count(*) = 0 FROM pg_proc WHERE pronamespace = 'ae'::regnamespace AND prokind = 'f'
                      AND prosrc ~* '\mexecute\M'
                        AND proname NOT IN ('export_all', 'prop_values_function', 'prop_values_filtered_function', 'delete_pco_of_pc', 'delete_rco_of_pc')),
                     'dynamic sql only in the functions that were reviewed');

SELECT '=== default privileges (objects created later)' AS "security check";
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM pg_default_acl d, aclexplode(d.defaclacl) a
                                  WHERE d.defaclnamespace = 'ae'::regnamespace AND d.defaclobjtype = 'r'
                                    AND a.grantee IN ('anon'::regrole, 'org_writer'::regrole, 'org_admin'::regrole)), 'new tables are not exposed until granted');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM pg_default_acl d, aclexplode(d.defaclacl) a
                                  WHERE d.defaclnamespace = 'ae'::regnamespace AND d.defaclobjtype = 'f'
                                    AND a.grantee = 0), 'new functions are not executable by the public');

SELECT '=== row level security' AS "security check";
SELECT pg_temp.check((SELECT bool_and(relrowsecurity) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                      WHERE n.nspname = 'ae' AND c.relkind = 'r'
                        AND c.relname NOT IN ('error_report', 'tree_category', 'pco_of_object', 'rco_of_object')), 'row level security is on for every table the api writes');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'ae' AND policyname <> 'reader'
                                  AND tablename IN ('organization', 'taxonomy', 'object', 'synonym', 'property_collection',
                                                    'property_collection_object', 'relation', 'role', 'organization_user')
                                  AND regexp_replace(qual, '[\s()]', '', 'g') = 'true'), 'no write policy lets every writer change any row');
SELECT pg_temp.check((SELECT count(*) = 9 FROM pg_policies WHERE schemaname = 'ae' AND policyname = 'reader'), 'each of the 9 tables has an explicit open read policy');

SELECT '=== roles and settings' AS "security check";
SELECT pg_temp.check(pg_has_role('authenticator', 'anon', 'MEMBER')
                 AND pg_has_role('authenticator', 'org_writer', 'MEMBER')
                 AND pg_has_role('authenticator', 'org_admin', 'MEMBER'), 'authenticator can become anon, org_writer and org_admin');
SELECT pg_temp.check(NOT (SELECT rolsuper FROM pg_roles WHERE rolname = 'authenticator')
                 AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname = 'anon')
                 AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname = 'fdw_user'), 'authenticator, anon and fdw_user are not superusers');
SELECT pg_temp.check(length(current_setting('app.jwt_secret', true)) >= 32, 'app.jwt_secret is set and at least 32 characters');
SELECT pg_temp.check((SELECT setting = 'on' FROM pg_settings WHERE name = 'log_connections'), 'database logins are logged (log_connections)');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM pg_stat_activity a JOIN pg_roles r ON r.rolname = a.usename
                                  WHERE a.application_name LIKE 'PostgREST%' AND r.rolsuper), 'postgREST does not connect as a superuser');

-- what postgres sees, to compare with what the other roles see
SELECT (SELECT count(*) FROM ae.object) AS n_objects, (SELECT count(*) FROM ae.taxonomy) AS n_taxonomies,
       (SELECT count(*) FROM ae.relation) AS n_relations \gset

SELECT '=== as anon' AS "security check";
SET LOCAL ROLE anon;
SELECT pg_temp.check((SELECT count(*) FROM ae.object) = :n_objects
                 AND (SELECT count(*) FROM ae.taxonomy) = :n_taxonomies, 'anon sees all open data');
SELECT pg_temp.expect_error('select pass from ae.user limit 1', '42501', 'anon: reading password hashes is refused');
SELECT pg_temp.expect_error('select role from ae.user limit 1', '42501', 'anon: reading the database role of users is refused');
SELECT pg_temp.expect_error('select rolpassword from pg_authid', '42501', 'anon: reading database role hashes is refused');
SELECT pg_temp.expect_error($q$select * from ae.prop_values_function('object where 1=0 union all select current_setting(''app.jwt_secret'') --', 'x', 'id', 'property_collection', 'x')$q$,
                            '22023', 'anon: sql injection through prop_values_function is refused');
SELECT pg_temp.expect_error($q$select * from ae.prop_values_filtered_function('property_collection_object pc0 where 1=0 union all select current_setting(''app.jwt_secret'') --', 'x', 'property_collection_id', 'property_collection', 'x', '1')$q$,
                            '22023', 'anon: sql injection through prop_values_filtered_function is refused');
SELECT pg_temp.expect_error($q$select ae.export_all_json('{"typ":"arten","taxonomies":["x"],"taxFilters":[{"pname":"p","comparator":"= (select 1) OR","value":"1"}]}'::jsonb)$q$,
                            '22023', 'anon: sql injection through the export comparator is refused');
SELECT pg_temp.expect_error($q$select ae.export_all_json('{"typ":"arten","taxonomies":["x"],"pcoFilters":[{"pname":"p","pcname":"x","comparator":"= 1) OR (select 1 --","value":"1"}]}'::jsonb)$q$,
                            '22023', 'anon: sql injection through an export property filter is refused');
SELECT pg_temp.expect_error($q$select ae.export_all_json('{"typ":"arten","taxonomies":["x"],"taxFields":[{"pname":"p","taxname":"x"}],"sortField":{"tname":"object","pcname":"x","pname":"p","relationtype":"","direction":"ASC; select 1 --"}}'::jsonb)$q$,
                            '22023', 'anon: sql injection through the export sort direction is refused');
-- (a composite value with a null field is "null" to IS NOT NULL, hence .count)
SELECT pg_temp.check((ae.export_all_json('{"typ":"arten","taxonomies":["x"],"taxFields":[{"pname":"a = 1 WHERE 1/0 > 0 --","taxname":"x"}]}'::jsonb)).count = 0,
                     'anon: a property name containing sql is treated as a name');
SELECT pg_temp.expect_error('select ae.delete_pco_of_pc(''00000000-0000-0000-0000-000000000000''::uuid)', '42501', 'anon: cannot call delete_pco_of_pc');
SELECT pg_temp.expect_error('delete from ae.object', '42501', 'anon: cannot delete objects');
SELECT pg_temp.expect_error('update ae.taxonomy set name = name', '42501', 'anon: cannot change taxonomies');
SELECT pg_temp.expect_error('insert into ae.user (id) values (''00000000-0000-0000-0000-000000000000'')', '42501', 'anon: cannot create users');

SELECT '=== login' AS "security check";
-- a user with a known password. It exists only inside this transaction, and
-- the login below runs in the same session. (The first version of the
-- migration broke every login; only a control like this shows that.)
RESET ROLE;
INSERT INTO ae.user (name, email, role, pass)
VALUES ('sih-check-login', 'sih-check-login@example.org', 'org_writer', 'sih-check-password-1');
SET LOCAL ROLE anon;
SELECT pg_temp.check(ae.login('sih-check-login', 'sih-check-password-1') IS NOT NULL, 'a correct password logs the user in');
SELECT pg_temp.expect_error('select ae.login(''sih-check-login'', ''wrong-password'')', '28P01', 'a wrong password is refused');
SELECT pg_temp.expect_error('select ae.login(''sih-check-nobody'', ''wrong-password'')', '28P01', 'an unknown user name is refused');
DO $$
DECLARE msg text;
BEGIN
  -- nine more failures for a name that already has one: ten in this window
  FOR i IN 1..9 LOOP
    BEGIN PERFORM ae.login('sih-check-nobody', 'wrong-password'); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  BEGIN
    PERFORM ae.login('sih-check-nobody', 'wrong-password');
    RAISE EXCEPTION 'FAILED: ten failed logins did not lock the user name';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS msg = MESSAGE_TEXT;
    IF msg NOT LIKE 'too many failed logins%' THEN RAISE EXCEPTION 'FAILED: login throttle: %', msg; END IF;
  END;
  RAISE NOTICE 'ok   ten failed logins lock the user name for ten minutes';
END $$;
RESET ROLE;
WITH new_user AS (
  INSERT INTO ae.user (name, email, pass) VALUES ('sih-check-cost', 'sih-check-cost@example.org', 'sih-check-password-1')
  RETURNING left(pass, 7) AS prefix
)
SELECT pg_temp.check((SELECT prefix FROM new_user) = '$2a$12$', 'new passwords are hashed with bcrypt cost 12');
-- the app creates a user with an id only, so the table default is the
-- password. It was 'secret' until 2026-12-22-security.user-default-password.sql,
-- and names are open data: anybody could log in as a new user
WITH new_users AS (
  INSERT INTO ae.user (id, name) VALUES
    ('dddddddd-0000-4000-8000-000000000001', 'sih-check-default-1'),
    ('dddddddd-0000-4000-8000-000000000002', 'sih-check-default-2')
  RETURNING pass
)
SELECT pg_temp.check((SELECT count(DISTINCT pass) = 2 AND bool_and(pass <> crypt('secret', pass)) FROM new_users),
                     'new users get different random passwords');
SELECT pg_temp.expect_error('select ae.login(''sih-check-default-1'', ''secret'')', '28P01', 'a new user cannot log in with the old default password');

SELECT '=== as a writer without any organisation' AS "security check";
SET LOCAL ROLE org_writer;
SELECT set_config('request.jwt.claims', '{"role":"org_writer","username":"sih-check-nobody"}', true);
SELECT pg_temp.check((SELECT count(*) FROM ae.object) = :n_objects
                 AND (SELECT count(*) FROM ae.relation) = :n_relations, 'a logged-in user still sees all open data');
-- a writer may never read the hash of another user: refused in the final
-- phase (column privilege), hidden by row level security in the transitional
DO $$
DECLARE n bigint;
BEGIN
  IF has_table_privilege('org_writer', 'ae.user', 'SELECT') THEN
    SELECT count(pass) INTO n FROM ae.user;
    IF n <> 0 THEN RAISE EXCEPTION 'FAILED: writer (transitional phase): row level security hides the password hashes of other users (%)', n; END IF;
    RAISE NOTICE 'ok   writer (transitional phase): row level security hides the password hashes of other users';
  ELSE
    BEGIN
      PERFORM pass FROM ae.user LIMIT 1;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> '42501' THEN RAISE; END IF;
      RAISE NOTICE 'ok   writer: reading password hashes is refused';
      RETURN;
    END;
    RAISE EXCEPTION 'FAILED: writer: reading password hashes is refused (no error raised)';
  END IF;
END $$;
DO $$
DECLARE n integer;
BEGIN
  DELETE FROM ae.taxonomy WHERE id = (SELECT id FROM ae.taxonomy WHERE organization_id IS NOT NULL ORDER BY id LIMIT 1);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAILED: a writer without organisation deleted % taxonomies', n; END IF;
  DELETE FROM ae.object WHERE id = (SELECT o.id FROM ae.object o JOIN ae.taxonomy t ON t.id = o.taxonomy_id WHERE t.organization_id IS NOT NULL ORDER BY o.id LIMIT 1);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAILED: a writer without organisation deleted % objects', n; END IF;
  DELETE FROM ae.property_collection WHERE id = (SELECT id FROM ae.property_collection WHERE organization_id IS NOT NULL ORDER BY id LIMIT 1);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAILED: a writer without organisation deleted % property collections', n; END IF;
  DELETE FROM ae.property_collection_object WHERE id = (SELECT id FROM ae.property_collection_object ORDER BY id LIMIT 1);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAILED: a writer without organisation deleted % property values', n; END IF;
  DELETE FROM ae.relation WHERE id = (SELECT id FROM ae.relation ORDER BY id LIMIT 1);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAILED: a writer without organisation deleted % relations', n; END IF;
  UPDATE ae.object SET name = 'changed' WHERE id = (SELECT id FROM ae.object ORDER BY id LIMIT 1);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAILED: a writer without organisation changed % objects', n; END IF;
  UPDATE ae.property_collection SET name = name WHERE id = (SELECT id FROM ae.property_collection ORDER BY id LIMIT 1);
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAILED: a writer without organisation changed % property collections', n; END IF;
  RAISE NOTICE 'ok   a writer without organisation can neither change nor delete anything';
END $$;
-- the rpc runs, row level security makes it delete nothing (and it must not
-- error: the app calls it after deleting a collection of its own)
DO $$
DECLARE before bigint; after bigint;
BEGIN
  SELECT count(*) INTO before FROM ae.property_collection_object;
  PERFORM ae.delete_pco_of_pc((SELECT id FROM ae.property_collection ORDER BY id LIMIT 1));
  SELECT count(*) INTO after FROM ae.property_collection_object;
  IF after <> before THEN RAISE EXCEPTION 'FAILED: delete_pco_of_pc deleted % property values of another organisation', before - after; END IF;
  SELECT count(*) INTO before FROM ae.relation;
  PERFORM ae.delete_rco_of_pc((SELECT id FROM ae.property_collection ORDER BY id LIMIT 1));
  SELECT count(*) INTO after FROM ae.relation;
  IF after <> before THEN RAISE EXCEPTION 'FAILED: delete_rco_of_pc deleted % relations of another organisation', before - after; END IF;
  RAISE NOTICE 'ok   writer without organisation: delete_pco_of_pc and delete_rco_of_pc delete nothing';
END $$;
SELECT pg_temp.expect_error('delete from ae.tree_category', '42501', 'writer: cannot change tree_category');
SELECT pg_temp.expect_error('truncate ae.object', '42501', 'writer: cannot truncate');
SELECT pg_temp.expect_error($q$select * from ae.prop_values_function('object where 1=0 union all select current_setting(''app.jwt_secret'') --', 'x', 'id', 'property_collection', 'x')$q$,
                            '22023', 'writer: sql injection through prop_values_function is refused');

RESET ROLE;

SELECT '=== as an organisation admin' AS "security check";
DO $$
DECLARE v_admin text; v_org uuid; v_other uuid; n integer;
BEGIN
  -- needs an organisation with an admin (the dev stack seeds one, a restore
  -- of production has one); the "other organisation" part needs two
  SELECT name INTO v_admin FROM ae.organization_admins ORDER BY name LIMIT 1;
  SELECT ou.organization_id INTO v_org FROM ae.organization_user ou JOIN ae.user u ON u.id = ou.user_id
   WHERE u.name = v_admin AND ou.role = 'orgAdmin' ORDER BY ou.organization_id LIMIT 1;
  SELECT id INTO v_other FROM ae.organization WHERE id <> v_org ORDER BY id LIMIT 1;
  IF v_admin IS NULL OR v_org IS NULL THEN
    RAISE NOTICE 'skip  no organisation admin in this database - organisation checks not run';
    RETURN;
  END IF;
  SET LOCAL ROLE org_writer;
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'org_writer', 'username', v_admin)::text, true);
  -- own organisation: creating, changing and deleting still works
  INSERT INTO ae.taxonomy (id, type, name, organization_id, imported_by)
   VALUES ('cccccccc-0000-4000-8000-000000000001', 'Art', 'sih check', v_org, (SELECT id FROM ae.user WHERE name = v_admin));
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'FAILED: an organisation admin could not create a taxonomy'; END IF;
  UPDATE ae.taxonomy SET description = 'sih check' WHERE id = 'cccccccc-0000-4000-8000-000000000001';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'FAILED: an organisation admin could not change the own taxonomy'; END IF;
  DELETE FROM ae.taxonomy WHERE id = 'cccccccc-0000-4000-8000-000000000001';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'FAILED: an organisation admin could not delete the own taxonomy'; END IF;
  RAISE NOTICE 'ok   an organisation admin can create, change and delete in the own organisation';
  -- another organisation: nothing
  IF v_other IS NOT NULL THEN
    DELETE FROM ae.taxonomy WHERE organization_id = v_other;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n <> 0 THEN RAISE EXCEPTION 'FAILED: an organisation admin deleted % taxonomies of another organisation', n; END IF;
    UPDATE ae.organization SET name = name WHERE id = v_other;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n <> 0 THEN RAISE EXCEPTION 'FAILED: an organisation admin changed another organisation'; END IF;
    DELETE FROM ae.organization_user WHERE organization_id = v_other;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n <> 0 THEN RAISE EXCEPTION 'FAILED: an organisation admin deleted % memberships of another organisation', n; END IF;
    RAISE NOTICE 'ok   an organisation admin cannot touch another organisation';
  END IF;
END $$;
RESET ROLE;

ROLLBACK;

-- the throttle counter is written outside the transaction above
DELETE FROM auth.login_failure WHERE username LIKE 'sih-check-%';
\echo 'security check passed'
