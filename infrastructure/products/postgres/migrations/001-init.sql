-- ---------------------------------------------------------------------------
-- 001-init.sql
-- Runs as superuser on the application database (appdb) at bootstrap via
-- CNPG postInitApplicationSQLRefs. Keep every migration IDEMPOTENT.
-- ---------------------------------------------------------------------------

-- Application schema owned by the application user.
CREATE SCHEMA IF NOT EXISTS app AUTHORIZATION appuser;

-- Extensions. pgvector (`vector`) is bundled in the CloudNativePG postgresql image.
CREATE EXTENSION IF NOT EXISTS vector;
-- CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
