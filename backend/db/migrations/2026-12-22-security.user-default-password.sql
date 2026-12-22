-- New users were created with the password 'secret': it was the default of
-- ae.user.pass, and the app creates a user with an id only (POST /user). User
-- names and email addresses are open data, so anybody could log in as such a
-- user until the person changed the password.
--
-- The default is random now. Nobody can log in as a new user until an
-- organisation admin sets a password on the user page, which offers the field
-- to admins (an installed app from before that change does not - there set it
-- through the api: PATCH /user?id=eq.<id> with {"pass": "..."} as the admin).
--
-- Apply manually, as postgres, on every stack, then run the regression check
-- (backend/db/tests/security_check.sql):
--   docker exec -i ae_db psql -U postgres -d ae -v ON_ERROR_STOP=1 < backend/db/migrations/2026-12-22-security.user-default-password.sql
BEGIN;

-- not queue behind a longer transaction and hold every request to ae.user
SET LOCAL lock_timeout = '5s';

-- pgcrypto, in whichever schema it was installed. The BEFORE INSERT trigger
-- auth.encrypt_pass hashes whatever lands in the column, so the random value
-- never leaves the database.
DO $$
DECLARE fn text;
BEGIN
  SELECT format('%I.gen_random_bytes', n.nspname) INTO fn
    FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'pgcrypto';
  IF fn IS NULL THEN RAISE EXCEPTION 'pgcrypto is not installed'; END IF;
  EXECUTE format('ALTER TABLE ae.user ALTER COLUMN pass SET DEFAULT encode(%s(24), %L)', fn, 'hex');
END $$;

-- postgREST keeps column defaults in its schema cache and writes them into
-- payloads of some requests: make sure it has this one
NOTIFY pgrst, 'reload schema';

COMMIT;
