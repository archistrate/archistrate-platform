-- ex11_markets: the Kafka lab, workloads example 11-kafka-markets (Step K.7,
-- ADR 0010). kind only, like the example. The platform owns the database and the
-- users; the example creates its tables and views, and drops them on teardown.
--
-- One user per workload:
--   ex11_markets          the owner: deploy.sh and teardown.sh, tables and views
--   ex11_markets_ch_sink  the consumer ch-sink: INSERT on its own table, no SELECT
--   ex11_markets_connect  the ClickHouse sink in Kafka Connect: INSERT on its own
--                         tables, and its own offsets in connect_state (KeeperMap)
--   ex11_markets_console  the lab console: read-only
CREATE DATABASE IF NOT EXISTS ex11_markets ON CLUSTER default ENGINE = Replicated;

CREATE ROLE IF NOT EXISTS ex11_markets_owner;
ALTER ROLE ex11_markets_owner SETTINGS PROFILE 'application';
GRANT SELECT, INSERT, ALTER TABLE, ALTER VIEW, CREATE TABLE, CREATE VIEW, CREATE DICTIONARY,
      DROP TABLE, DROP VIEW, DROP DICTIONARY, TRUNCATE, OPTIMIZE, dictGet ON ex11_markets.*,
      -- Kafka ingestion of ex11.markets.trades.v1 (kafka-integration.yaml).
      NAMED COLLECTION ON kafka_ex11_markets_*, TABLE ENGINE ON Kafka,
      -- The connector's state, table connect_state (server setting keeper_map_path_prefix).
      TABLE ENGINE ON KeeperMap
    TO ex11_markets_owner WITH REPLACE OPTION;

CREATE USER IF NOT EXISTS ex11_markets IDENTIFIED WITH sha256_password BY '${secret:ex11-markets}';
ALTER USER ex11_markets IDENTIFIED WITH sha256_password BY '${secret:ex11-markets}';
GRANT ex11_markets_owner TO ex11_markets WITH REPLACE OPTION;
ALTER USER ex11_markets DEFAULT ROLE ex11_markets_owner;

CREATE USER IF NOT EXISTS ex11_markets_ch_sink IDENTIFIED WITH sha256_password BY '${secret:ex11-markets-ch-sink}';
ALTER USER ex11_markets_ch_sink IDENTIFIED WITH sha256_password BY '${secret:ex11-markets-ch-sink}'
    SETTINGS PROFILE 'application';
GRANT INSERT ON ex11_markets.trades_consumer TO ex11_markets_ch_sink WITH REPLACE OPTION;

-- async_insert = 0: the connector sets it for its rows, but not for its state. With the
-- profile's 1, each of the two state writes per batch would wait for the server's buffer.
-- The state table is the example's: it has to go when the topic goes, or the connector
-- would take a new topic's first offsets for old ones. CREATE TABLE on it: the connector
-- runs CREATE TABLE IF NOT EXISTS at every start and fails without the privilege.
CREATE USER IF NOT EXISTS ex11_markets_connect IDENTIFIED WITH sha256_password BY '${secret:ex11-markets-connect}';
ALTER USER ex11_markets_connect IDENTIFIED WITH sha256_password BY '${secret:ex11-markets-connect}'
    SETTINGS PROFILE 'application', async_insert = 0;
GRANT INSERT ON ex11_markets.trades_connect,
      INSERT ON ex11_markets.trades_connect_at_least_once,
      SELECT, INSERT, CREATE TABLE ON ex11_markets.connect_state
    TO ex11_markets_connect WITH REPLACE OPTION;

CREATE USER IF NOT EXISTS ex11_markets_console IDENTIFIED WITH sha256_password BY '${secret:ex11-markets-console}';
ALTER USER ex11_markets_console IDENTIFIED WITH sha256_password BY '${secret:ex11-markets-console}'
    SETTINGS PROFILE 'reader';
GRANT SELECT ON ex11_markets.* TO ex11_markets_console WITH REPLACE OPTION;
