-- Least privilege for the runtime role: read and write rows, never create, alter, drop or truncate.
-- Run AS the migration role (it owns the tables), once before the first deploy and once again after it:
--   psql "host=... dbname=... user=<migration role> sslmode=verify-full" -v app_role=plug_app -f tools/db-grants.sql
-- Safe to repeat. The app role must already exist and, on Neon, must be created with SQL: Console,
-- API and CLI roles join neon_superuser. See docs/runbooks/fly-neon-staging.md.
\set ON_ERROR_STOP on
\if :{?app_role}
\else
  \echo 'usage: psql ... -v app_role=<runtime role> -f db-grants.sql'
  \q
\endif

SELECT set_config('plug.app_role', :'app_role', false);
DO $$
DECLARE app name := current_setting('plug.app_role');
BEGIN
  IF app = current_user THEN
    RAISE EXCEPTION 'app_role must differ from the role running this script (the migration role)';
  END IF;
  IF EXISTS (SELECT FROM pg_roles g WHERE pg_has_role(app, g.oid, 'member')
             AND (g.rolsuper OR g.rolcreaterole OR g.rolcreatedb OR g.rolbypassrls
                  OR g.rolname IN ('neon_superuser', 'pg_write_all_data', current_user))) THEN
    RAISE EXCEPTION 'role % has admin rights; create a plain role with SQL instead', app;
  END IF;
END $$;

BEGIN;
GRANT USAGE ON SCHEMA public TO :"app_role";
REVOKE CREATE ON SCHEMA public FROM :"app_role";
-- Tables that exist now (views count as tables), then every table a later migration creates.
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO :"app_role";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO :"app_role";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"app_role";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO :"app_role";
-- Only Flyway (the migration role) may touch the migration history. It exists after the first deploy.
SELECT format('REVOKE ALL ON public.flyway_schema_history FROM %I', :'app_role')
 WHERE to_regclass('public.flyway_schema_history') IS NOT NULL \gexec
COMMIT;
