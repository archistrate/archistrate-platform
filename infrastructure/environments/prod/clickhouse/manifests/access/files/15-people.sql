-- Personal SQL users (prod), for DBeaver and clickhouse-client through kgateway
-- (manifests/routes.yaml; platforms/clickhouse/README.md §14). This isn't single
-- sign-on: that is Grafana. The owner reads the generated password once.
--
-- Everyone signs in as a reader. Someone who also has clickhouse_admin switches it
-- on for a session: SET ROLE clickhouse_admin.
--
-- The setting lists the tables of `lakehouse` in the navigator of DBeaver. ClickHouse
-- hides them by default.
CREATE USER IF NOT EXISTS steve IDENTIFIED WITH sha256_password BY '${secret:user-steve}';
ALTER USER steve IDENTIFIED WITH sha256_password BY '${secret:user-steve}'
    SETTINGS show_data_lake_catalogs_in_system_tables = 1;
GRANT clickhouse_reader, clickhouse_admin TO steve WITH REPLACE OPTION;
ALTER USER steve DEFAULT ROLE clickhouse_reader;
