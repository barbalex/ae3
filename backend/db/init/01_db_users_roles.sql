--CREATE DATABASE ae encoding 'UTF8';
CREATE DATABASE ae WITH TEMPLATE = template0 ENCODING = 'UTF8' LC_COLLATE = 'C.UTF-8' LC_CTYPE = 'C.UTF-8';
\c ae
-- No passwords in this file. Sql init scripts get no env substitution, so a
-- password written here becomes a literal - that is how
-- '${AUTHENTICATOR_PASSWORD}' and 'secret' were real passwords on production.
-- 01b_role_passwords.sh sets them from the environment.
create role anon;
create role authenticator with login noinherit;
create role org_admin;
create role org_writer;
create user fdw_user with login;

-- use an sql file instead of .sh script
-- using pg_restore in an .sh. script resultet in schema ae being already created and the restore then failing
-- to use a .backup file run: pg_restore ae.backup > ae.sql
