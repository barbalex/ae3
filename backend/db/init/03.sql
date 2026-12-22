-- TODO: seems that shema ae does not yet exist
\c ae
grant select on table ae.v_vermehrung_arten to fdw_user;
grant select on table ae.v_apflora_lr_delarze to fdw_user;
grant select on table ae.v_apflora_taxonomies to fdw_user;
-- log every database login (docker logs ae_db). Applied when the server
-- restarts at the end of the initialisation; see 2026-12-22-security.sql.
ALTER SYSTEM SET log_connections = on;
-- app.jwt_secret is set by 04_jwt_secret.sh: a value in this file would be
-- stored literally ('${JWT_SECRET}' was, once)
--ALTER DATABASE ae SET search_path = public, utility;
