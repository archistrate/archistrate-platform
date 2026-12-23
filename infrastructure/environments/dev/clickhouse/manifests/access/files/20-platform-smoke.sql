-- platform_smoke: the platform's own smoke database (scripts/clickhouse/check.sh),
-- and the template for a consumer: one database, one owner role, one user per
-- workload. Copy this file, and add the database to clickhouse_reader in
-- 10-platform.sql if people may read it.

-- ENGINE = Replicated without arguments: the operator then syncs new replicas,
-- and a backup can be restored under another name.
CREATE DATABASE IF NOT EXISTS platform_smoke ON CLUSTER default ENGINE = Replicated;

-- The owner manages the objects INSIDE its database. The database itself belongs
-- to the platform, so there is no CREATE DATABASE or DROP DATABASE.
CREATE ROLE IF NOT EXISTS platform_smoke_owner;
ALTER ROLE platform_smoke_owner SETTINGS PROFILE 'application';
GRANT SELECT, INSERT, ALTER TABLE, ALTER VIEW, CREATE TABLE, CREATE VIEW, CREATE DICTIONARY,
      DROP TABLE, DROP VIEW, DROP DICTIONARY, TRUNCATE, OPTIMIZE, dictGet ON platform_smoke.*,
      -- Kafka ingestion: leave both out if the application doesn't need it. The
      -- collection holds the topic and the credentials, and the rest of its name
      -- is secret (kafka-integration.yaml).
      NAMED COLLECTION ON kafka_platform_smoke_*, TABLE ENGINE ON Kafka
    TO platform_smoke_owner WITH REPLACE OPTION;

CREATE USER IF NOT EXISTS platform_smoke IDENTIFIED WITH sha256_password BY '${secret:platform-smoke}';
ALTER USER platform_smoke IDENTIFIED WITH sha256_password BY '${secret:platform-smoke}';
GRANT platform_smoke_owner TO platform_smoke WITH REPLACE OPTION;
ALTER USER platform_smoke DEFAULT ROLE platform_smoke_owner;
