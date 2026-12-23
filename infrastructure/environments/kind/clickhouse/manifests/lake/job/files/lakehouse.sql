-- `lakehouse`: the Iceberg tables of the Polaris catalog, as `<namespace>.<table>`.
-- It stores nothing, and Polaris hands out short-lived keys for one table at a time.
--
-- Identity: Keycloak client `clickhouse` = Polaris principal
-- service-account-clickhouse, which may only read. The scope microprofile-jwt puts
-- its role into the token.
CREATE DATABASE IF NOT EXISTS lakehouse
    ENGINE = DataLakeCatalog('http://polaris.polaris.svc.cluster.local:8181/api/catalog')
    SETTINGS catalog_type = 'rest', warehouse = 'lakehouse', vended_credentials = 1,
        oauth_server_uri = 'https://iam.kind.archistrate.dev/realms/platform/protocol/openid-connect/token',
        auth_scope = 'microprofile-jwt', catalog_credential = 'clickhouse:${secret:oidc-client-secret}';

-- The only setting that a re-run updates. After a change to another one, drop the
-- database first: DROP DATABASE lakehouse ON CLUSTER default.
ALTER DATABASE lakehouse MODIFY SETTING catalog_credential = 'clickhouse:${secret:oidc-client-secret}';
