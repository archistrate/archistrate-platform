-- ---------------------------------------------------------------------------
-- 002-add-users.sql
-- Grant privileges to the application roles. Runs as superuser on appdb at
-- bootstrap (postInitApplicationSQLRefs), which executes DURING initdb —
-- BEFORE CloudNativePG creates its managed roles (cluster.roles). So the
-- grantee roles must be ensured here first, otherwise the grants fail with
-- `role "appdbadmin" does not exist`. CNPG later ADOPTS these roles and syncs
-- their password + attributes from the referenced Secret. IDEMPOTENT.
-- ---------------------------------------------------------------------------

-- Ensure the managed roles exist before granting. CNPG reconciles them
-- (login, connectionLimit, password from ESO) after the cluster boots.
-- `appuser` already exists (it is the initdb owner), but guard it too so this
-- script is safe to run standalone.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'appuser') THEN
    CREATE ROLE appuser LOGIN;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'appdbadmin') THEN
    CREATE ROLE appdbadmin LOGIN;
  END IF;
END
$$;

-- appdbadmin: schema-level DDL without superuser rights.
GRANT USAGE, CREATE ON SCHEMA app TO appdbadmin;
GRANT ALL PRIVILEGES ON ALL TABLES    IN SCHEMA app TO appdbadmin;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA app TO appdbadmin;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT ALL ON TABLES    TO appdbadmin;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT ALL ON SEQUENCES TO appdbadmin;

-- appuser: application read/write.
GRANT USAGE ON SCHEMA app TO appuser;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA app TO appuser;
ALTER DEFAULT PRIVILEGES IN SCHEMA app
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO appuser;
