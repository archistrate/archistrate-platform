#!/usr/bin/env python3
"""Offline tests for clickhouse_access.py and for the SQL of every environment.

  python3 -m unittest discover -s infrastructure/products/clickhouse/access-job/tests
"""
import io
import pathlib
import re
import sys
import tempfile
import unittest
import urllib.parse
import urllib.error

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[1]))
import clickhouse_access as ca  # noqa: E402

ENVIRONMENTS = HERE.parents[4] / "environments"
PAYLOADS = sorted(ENVIRONMENTS.glob("*/clickhouse/manifests/access/files"))


class FakeServer:
    """Records statements; answers the two catalog queries; fails on `fail`."""

    def __init__(self, users=(), roles=(), fail=None):
        self.users, self.roles, self.fail, self.sql = users, roles, fail, []

    def __call__(self, req, timeout):
        sql = req.data.decode()
        self.sql.append(sql)
        if self.fail and self.fail in sql:
            raise urllib.error.HTTPError(req.full_url, 400, "Bad Request", {},
                                         io.BytesIO(f"Code: 62. Syntax error near: {sql}".encode()))
        for table, names in (("system.users", self.users), ("system.roles", self.roles)):
            if table in sql:
                return io.BytesIO("".join(f"{n}\n" for n in names).encode())
        return io.BytesIO(b"")


def client(fake):
    return ca.ClickHouse("https://ch:8443", "platform_admin", "pw", opener=fake)


class Splitting(unittest.TestCase):
    def test_quotes_and_comments(self):
        text = """-- a; comment
        CREATE USER a IDENTIFIED BY 'x;--y\\';z'; /* b; */
        GRANT SELECT ON `d;b`.* TO a;
        ;"""
        self.assertEqual(ca.split_statements(text), [
            "CREATE USER a IDENTIFIED BY 'x;--y\\';z'", "GRANT SELECT ON `d;b`.* TO a"])

    def test_unterminated_quote_is_an_error(self):
        with self.assertRaises(ca.AccessError):
            ca.split_statements("ALTER USER a IDENTIFIED BY 'oops;")


class Applying(unittest.TestCase):
    STATEMENTS = [("20.sql", "CREATE USER IF NOT EXISTS app IDENTIFIED BY '${secret:app}'"),
                  ("20.sql", "CREATE ROLE IF NOT EXISTS app_owner")]

    def test_secret_is_escaped_and_sent(self):
        fake = FakeServer(users=["app"], roles=["app_owner"])
        ca.apply(client(fake), self.STATEMENTS, {"app": "it's\\"})
        self.assertEqual(fake.sql[0], "CREATE USER IF NOT EXISTS app IDENTIFIED BY 'it\\'s\\\\'")

    def test_failure_stops_and_never_shows_the_secret(self):
        fake = FakeServer(fail="CREATE USER")
        with self.assertRaises(ca.AccessError) as ctx:
            ca.apply(client(fake), self.STATEMENTS, {"app": "s3cr'et"})
        self.assertEqual(len(fake.sql), 1)
        self.assertIn("${secret:app}", str(ctx.exception))
        self.assertNotIn("s3cr", str(ctx.exception))

    def test_waits_for_a_user_that_the_other_server_does_not_know_yet(self):
        class Lagging(FakeServer):
            def __init__(self, lag):
                super().__init__()
                self.lag = lag

            def __call__(self, req, timeout):
                sql = req.data.decode()
                if sql.startswith("ALTER USER") and self.sql.count(sql) < self.lag:
                    self.sql.append(sql)
                    raise urllib.error.HTTPError(req.full_url, 404, "Not Found", {}, io.BytesIO(
                        b"Code: 192. DB::Exception: There is no user `app` in `user directories`. (UNKNOWN_USER)"))
                return super().__call__(req, timeout)
        statements = [("20.sql", "ALTER USER app IDENTIFIED BY 'x'")]
        fake = Lagging(3)
        ca.apply(client(fake), statements, {}, delay=0)
        self.assertEqual(fake.sql.count(statements[0][1]), 4)
        with self.assertRaisesRegex(ca.AccessError, "UNKNOWN_USER"):
            ca.apply(client(Lagging(1000)), statements, {}, delay=0)

    def test_reports_users_and_roles_that_git_does_not_have(self):
        fake = FakeServer(users=["app", "bob"], roles=["app_owner", "old_role"])
        self.assertEqual(ca.unmanaged(client(fake), self.STATEMENTS), [("USER", "bob"), ("ROLE", "old_role")])

    def test_missing_secret_fails_before_any_statement(self):
        with tempfile.TemporaryDirectory() as d, self.assertRaisesRegex(ca.AccessError, "'app'"):
            ca.load_secrets(self.STATEMENTS, d)


class Payloads(unittest.TestCase):
    """Every environment's SQL follows the rules that make a re-run safe."""

    def each(self):
        self.assertEqual({p.parents[3].name for p in PAYLOADS}, {"kind", "dev", "prod"})
        for payload in PAYLOADS:
            for name, stmt in ca.load_statements(payload):
                yield f"{payload.parents[3].name}/{name}: {ca.summary(stmt)}", stmt

    def test_create_is_repeatable(self):
        for where, stmt in self.each():
            if stmt.upper().startswith("CREATE"):
                self.assertRegex(stmt, r"(?i)^CREATE\s+[A-Z ]+?\s+IF\s+NOT\s+EXISTS\s", where)

    def test_grants_replace_and_are_one_per_grantee(self):
        seen = set()
        for where, stmt in self.each():
            if not stmt.upper().startswith("GRANT"):
                continue
            self.assertRegex(stmt, r"(?i)\sWITH\s+REPLACE\s+OPTION$", where)
            key = (where.split("/")[0], re.search(r"(?i)\sTO\s+(\S+)", stmt).group(1))
            self.assertNotIn(key, seen, f"{where}: a second REPLACE would revoke the first grant")
            seen.add(key)

    def test_no_secret_in_git_and_no_secret_display(self):
        for where, stmt in self.each():
            self.assertNotRegex(stmt, r"(?i)displaySecretsInShowAndSelect", where)
            for literal in re.findall(r"(?i)\bBY\s+'([^']*)'", stmt):
                self.assertRegex(literal, r"^\$\{secret:[\w.-]+\}$", where)

    def test_databases_are_replicated_without_arguments(self):
        for where, stmt in self.each():
            if stmt.upper().startswith("CREATE DATABASE"):
                self.assertRegex(stmt, r"(?i)ON CLUSTER default ENGINE = Replicated$", where)

    def test_every_secret_has_an_external_secret_key(self):
        for payload in PAYLOADS:
            used = {k for _, s in ca.load_statements(payload) for k in ca.PLACEHOLDER.findall(s)}
            manifest = (payload.parents[1] / "external-secrets.yaml").read_text()
            block = manifest.split("name: clickhouse-access-passwords", 1)[1].split("\n---", 1)[0]
            self.assertEqual(used, set(re.findall(r"secretKey: (\S+)", block)), payload)


class KafkaGrants(unittest.TestCase):
    """A Kafka grant is spread over three files; a mismatch shows up only at run time."""

    GRANT = re.compile(r'\(dict "collection" "(\w+)" "topics" "([^"]+)" "group" "([^"]+)"\)')

    def each(self):
        for payload in PAYLOADS:
            env = payload.parents[3]
            text = (payload.parents[1] / "kafka-integration.yaml").read_text()
            grants = self.GRANT.findall(text)
            self.assertTrue(grants, env.name)
            yield env, payload, text, grants

    def test_collections_and_sql_grants_match(self):
        for env, payload, _, grants in self.each():
            sql = {name for _, s in ca.load_statements(payload)
                   for name in re.findall(r"NAMED COLLECTION ON (kafka_\w+)_\*", s)}
            self.assertEqual(sql, {collection for collection, _, _ in grants}, env.name)

    def test_topics_and_groups_are_in_the_kafka_user(self):
        for env, _, _, grants in self.each():
            users = (env / "kafka/manifests/cluster/kafka-user.yaml").read_text().split("\n---")
            user = next(u for u in users if re.search(r"^  name: clickhouse$", u, re.M))
            acls = re.findall(r"type: (topic|group)\s+name: (\S+)\s+patternType: (literal|prefix)", user)

            def allowed(kind, name):
                return any(k == kind and (name == n if pattern == "literal" else name.startswith(n))
                           for k, n, pattern in acls)
            for _, topics, group in grants:
                self.assertTrue(allowed("group", group), f"{env.name}: group {group}")
                for topic in topics.split(","):
                    self.assertTrue(allowed("topic", topic), f"{env.name}: topic {topic}")

    def test_no_collection_key_can_be_overridden(self):
        for env, _, text, _ in self.each():
            keys = re.findall(r"^ +((?:kafka|sasl|ssl)_\w+): (.*)$", text, re.M)
            self.assertGreater(len(keys), 5, env.name)
            for key, value in keys:
                self.assertTrue(value.startswith('{ "@overridable": false, "#text": '), f"{env.name}: {key}")


class Lake(unittest.TestCase):
    """Lake access (manifests/lake/), and the allow list that every address has to be in."""

    def each(self):
        for payload in PAYLOADS:
            yield payload.parents[3].name, payload.parents[1]

    def test_the_job_has_its_secret_and_runs_on_each_server(self):
        for env, manifests in self.each():
            statements = ca.load_statements(manifests / "lake/job/files")
            used = {k for _, s in statements for k in ca.PLACEHOLDER.findall(s)}
            block = (manifests / "lake/external-secrets.yaml").read_text().split("name: clickhouse-lake-job", 1)[1]
            self.assertEqual(used, set(re.findall(r"secretKey: (\S+)", block)), env)
            for _, stmt in statements:
                self.assertNotRegex(stmt, r"(?i)ON CLUSTER", f"{env}: leaves the client secret in Keeper")
                self.assertRegex(stmt, r"catalog_credential = '\w+:\$\{secret:[\w.-]+\}'", env)

    def test_no_collection_key_can_be_overridden(self):
        for env, manifests in self.each():
            text = (manifests / "lake/external-secrets.yaml").read_text()
            keys = re.findall(r"^ {14}(\w+): (.*)$", text, re.M)
            self.assertGreater(len(keys), 2, env)
            for key, value in keys:
                self.assertTrue(value.startswith('{ "@overridable": false, "#text": '), f"{env}: {key}")

    def test_every_collection_has_a_secret_name_that_the_servers_mask(self):
        for env, manifests in self.each():
            values = (manifests.parent / "cluster-values.yaml").read_text()
            mask = re.compile(re.search(r"regexp: '(.+)'", values).group(1))
            for name in ("lake", "backups", "kafka_platform_smoke"):
                self.assertTrue(mask.search(f"s3({name}_{'0a' * 16}, 'x')"), f"{env}: {name}")
            text = (manifests / "lake/external-secrets.yaml").read_text()
            self.assertIn('lake_{{ printf "%s/lake" .salt | sha256sum | trunc 32 }}:', text, env)

    def test_every_address_is_in_the_allow_list(self):
        for env, manifests in self.each():
            values = (manifests.parent / "cluster-values.yaml").read_text().split("remote_url_allow_hosts:", 1)[1]
            hosts = set(re.findall(r"^ {12}- (\S+)", values, re.M))
            urls = [u for f in ("lake/external-secrets.yaml", "backups/external-secrets.yaml", "lake/job/files/lakehouse.sql",
                                "kafka-integration.yaml") for u in
                    re.findall(r"""(?:"#text": "|')(https?://[^'"]+)['"]""", (manifests / f).read_text())]
            self.assertEqual(len(urls), 5, urls)
            for url in urls:
                u = urllib.parse.urlsplit(url)
                port = u.port or {"http": 80, "https": 443}[u.scheme]
                ok = {f"{u.hostname}:{port}", f"{u.netloc}/{u.path.strip('/')}"}
                self.assertTrue(ok & hosts, f"{env}: {url} isn't in remote_url_allow_hosts")
            broker = re.search(r'kafka_broker_list: .*"#text": "([^"]+)"', (manifests / "kafka-integration.yaml").read_text())
            self.assertIn(broker.group(1), hosts, env)


if __name__ == "__main__":
    unittest.main()
