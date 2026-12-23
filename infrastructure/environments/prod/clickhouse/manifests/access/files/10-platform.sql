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
-- s3_allow_server_credentials_in_user_queries: on EKS the servers' own identity
-- may write the backup bucket. Without CONST, any user could switch it on and use
-- that identity in a query.
CREATE SETTINGS PROFILE IF NOT EXISTS reader;
ALTER SETTINGS PROFILE reader SETTINGS
    max_memory_usage = 4294967296 MIN 1 MAX 4294967296,
    max_memory_usage_for_user = 8589934592 CONST,
    max_execution_time = 60 MIN 1 MAX 60,
    s3_allow_server_credentials_in_user_queries = 0 CONST;

-- Small, frequent inserts are batched on the server, and an insert returns only
-- after its batch is written.
CREATE SETTINGS PROFILE IF NOT EXISTS application;
ALTER SETTINGS PROFILE application SETTINGS
    max_memory_usage = 4294967296 MIN 1 MAX 4294967296,
    max_memory_usage_for_user = 8589934592 CONST,
    max_execution_time = 120 MIN 1 MAX 600,
    async_insert = 1,
    wait_for_async_insert = 1,
    s3_allow_server_credentials_in_user_queries = 0 CONST;

CREATE SETTINGS PROFILE IF NOT EXISTS admin;
ALTER SETTINGS PROFILE admin SETTINGS
    max_memory_usage = 8589934592,
    max_execution_time = 600;

-- clickhouse_reader: people and dashboards. Name each database it may read.
-- system.* isn't included: query_log shows other users' queries.
CREATE ROLE IF NOT EXISTS clickhouse_reader;
ALTER ROLE clickhouse_reader SETTINGS PROFILE 'reader';
GRANT SELECT ON platform_smoke.*,
      -- The data lake (manifests/lake/). Iceberg: name each namespace, with the dot.
      SELECT ON lakehouse.`platform_smoke.`*,
      -- s3() on delta/ of the lakehouse bucket. Every table function
      -- needs CREATE TEMPORARY TABLE. The last two let people look up the rest of the
      -- collection's name, but no other collection and no key.
      READ ON S3, CREATE TEMPORARY TABLE ON *.*, NAMED COLLECTION ON lake_*,
      SHOW NAMED COLLECTIONS ON lake_*, SELECT ON system.named_collections
    TO clickhouse_reader WITH REPLACE OPTION;

-- clickhouse_admin: operators. All data and DDL, but no users or grants (those
-- come from Git), no external source except reading the lake, and never
-- displaySecretsInShowAndSelect.
CREATE ROLE IF NOT EXISTS clickhouse_admin;
ALTER ROLE clickhouse_admin SETTINGS PROFILE 'admin';
GRANT SHOW, SELECT, INSERT, ALTER, CREATE, DROP, UNDROP TABLE, TRUNCATE, OPTIMIZE,
      BACKUP, KILL QUERY, SYSTEM, dictGet, INTROSPECTION, CLUSTER ON *.*,
      READ ON S3, NAMED COLLECTION ON lake_*, SHOW NAMED COLLECTIONS ON lake_*
    TO clickhouse_admin WITH REPLACE OPTION;

-- Quotas, per user and hour, so that one user can't take the server.
CREATE QUOTA IF NOT EXISTS reader;
ALTER QUOTA reader KEYED BY user_name
    FOR INTERVAL 1 hour MAX queries = 10000, execution_time = 1800
    TO clickhouse_reader;

-- clickhouse_backup: the CronJob clickhouse-backup. It can write a backup, but it
-- can't read a table or restore (that is platform_admin's, through restore.sh).
-- The rest of the collection's name is secret (manifests/backups/).
CREATE ROLE IF NOT EXISTS clickhouse_backup;
GRANT SHOW DATABASES, SHOW TABLES, SHOW COLUMNS, BACKUP, CLUSTER, S3 ON *.*,
      NAMED COLLECTION ON backups_*
    TO clickhouse_backup WITH REPLACE OPTION;

CREATE USER IF NOT EXISTS platform_backup IDENTIFIED WITH sha256_password BY '${secret:platform-backup}';
ALTER USER platform_backup IDENTIFIED WITH sha256_password BY '${secret:platform-backup}';
GRANT clickhouse_backup TO platform_backup WITH REPLACE OPTION;
ALTER USER platform_backup DEFAULT ROLE clickhouse_backup;

-- grafana: the one SQL user behind Grafana's data source. Everyone in Grafana's
-- organization `ClickHouse` queries as this user, so they share its quota.
CREATE USER IF NOT EXISTS grafana IDENTIFIED WITH sha256_password BY '${secret:grafana}';
ALTER USER grafana IDENTIFIED WITH sha256_password BY '${secret:grafana}';
GRANT clickhouse_reader TO grafana WITH REPLACE OPTION;
ALTER USER grafana DEFAULT ROLE clickhouse_reader;
