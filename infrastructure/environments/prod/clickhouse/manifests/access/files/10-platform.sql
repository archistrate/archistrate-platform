-- Limits and platform roles (prod). Applied by the clickhouse-access Job, as
-- platform_admin. Users, roles and limits are stored in Keeper, so both replicas
-- have them and no statement here needs ON CLUSTER.
--
-- Repeatable by rule: CREATE ... IF NOT EXISTS, then ALTER. A role's privileges
-- are ONE GRANT with REPLACE OPTION: it swaps the whole set at once, so a
-- privilege removed here is revoked, and no query sees a half-applied role.

-- Limits. MIN 1: 0 means "unlimited" and would pass a MAX. A role's limits apply
-- to each of its users; the server itself stops at 80 % of its
-- memory limit.
CREATE SETTINGS PROFILE IF NOT EXISTS reader;
ALTER SETTINGS PROFILE reader SETTINGS
    max_memory_usage = 4294967296 MIN 1 MAX 4294967296,
    max_memory_usage_for_user = 8589934592 CONST,
    max_execution_time = 60 MIN 1 MAX 60;

-- Small, frequent inserts are batched on the server, and an insert returns only
-- after its batch is written.
CREATE SETTINGS PROFILE IF NOT EXISTS application;
ALTER SETTINGS PROFILE application SETTINGS
    max_memory_usage = 4294967296 MIN 1 MAX 4294967296,
    max_memory_usage_for_user = 8589934592 CONST,
    max_execution_time = 120 MIN 1 MAX 600,
    async_insert = 1,
    wait_for_async_insert = 1;

CREATE SETTINGS PROFILE IF NOT EXISTS admin;
ALTER SETTINGS PROFILE admin SETTINGS
    max_memory_usage = 8589934592,
    max_execution_time = 600;

-- clickhouse_reader: people and dashboards. Name each database it may read.
-- system.* isn't included: query_log shows other users' queries.
CREATE ROLE IF NOT EXISTS clickhouse_reader;
ALTER ROLE clickhouse_reader SETTINGS PROFILE 'reader';
GRANT SELECT ON platform_smoke.*
    TO clickhouse_reader WITH REPLACE OPTION;

-- clickhouse_admin: operators. All data and DDL, but no users or grants (those
-- come from Git), no named collections, no external sources, and never
-- displaySecretsInShowAndSelect.
CREATE ROLE IF NOT EXISTS clickhouse_admin;
ALTER ROLE clickhouse_admin SETTINGS PROFILE 'admin';
GRANT SHOW, SELECT, INSERT, ALTER, CREATE, DROP, UNDROP TABLE, TRUNCATE, OPTIMIZE,
      BACKUP, KILL QUERY, SYSTEM, dictGet, INTROSPECTION, CLUSTER ON *.*
    TO clickhouse_admin WITH REPLACE OPTION;

-- Quotas, per user and hour, so that one user can't take the server.
CREATE QUOTA IF NOT EXISTS reader;
ALTER QUOTA reader KEYED BY user_name
    FOR INTERVAL 1 hour MAX queries = 10000, execution_time = 1800
    TO clickhouse_reader;
