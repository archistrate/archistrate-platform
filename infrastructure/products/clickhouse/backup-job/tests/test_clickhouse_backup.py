"""Offline tests: python3 -m unittest discover -s infrastructure/products/clickhouse/backup-job/tests"""
import contextlib
import datetime as dt
import io
import pathlib
import re
import sys
import unittest

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[1]))
import clickhouse_backup as cb  # noqa: E402

ENVS = [HERE.parents[4] / "environments" / e for e in ("kind", "dev", "prod")]
T0 = dt.datetime(2026, 1, 1, 2, 30, tzinfo=dt.timezone.utc)
SECRET = "backups_" + "0123456789abcdef" * 2


def at(days):
    return T0 + dt.timedelta(days=days)


def stamp(days):
    return at(days).strftime(cb.STAMP)


class FakeS3:
    def __init__(self):
        self.objects = {}

    def list(self, prefix, delimiter=""):
        keys = sorted(k for k in self.objects if k.startswith(prefix))
        if not delimiter:
            return keys, []
        direct = [k for k in keys if delimiter not in k[len(prefix):]]
        return direct, sorted({prefix + k[len(prefix):].split(delimiter)[0] + delimiter for k in keys if k not in direct})

    def get(self, key):
        return self.objects[key]

    def put(self, key, body):
        self.objects[key] = body

    def delete(self, keys):
        for k in keys:
            del self.objects[k]


class FakeServer:
    """Knows the databases, and writes what BACKUP would write."""

    def __init__(self, s3, databases):
        self.s3, self.dbs, self.log, self.broken = s3, databases, [], ()

    def run(self, sql, timeout=0):
        self.log.append(sql)
        return ""

    def rows(self, sql, timeout=0):
        self.log.append(sql)
        if "FROM system.databases" in sql:
            return [{"name": n} for n in self.dbs]
        if "FROM system.tables" in sql:
            name = re.search(r"database = '(\w+)'", sql).group(1)
            return self.dbs.get(name, [])
        if any(b in sql for b in self.broken):
            raise cb.BackupError(f"cannot use {SECRET}")
        if sql.startswith("BACKUP"):
            self.s3.put(re.search(r"TO S3\(`\w+`, '([^']+)'\)", sql).group(1) + "/.backup", b"x")
            return [{"status": "BACKUP_CREATED"}]
        return [{"status": "RESTORED"}]


def table(name, engine="ReplicatedMergeTree", rows=1, views=()):
    return {"name": name, "engine": engine, "rows": rows, "views": list(views)}


class Case(unittest.TestCase):
    def setUp(self):
        self.s3 = FakeS3()
        self.server = FakeServer(self.s3, {"app": [table("t")]})
        self.day = 0
        self.b = cb.Backups(self.server, self.s3, SECRET, 7, 2, clock=lambda: at(self.day))
        self.out = io.StringIO()
        redirect = contextlib.redirect_stdout(self.out)
        redirect.__enter__()
        self.addCleanup(redirect.__exit__, None, None, None)

    def names(self, db="app"):
        return sorted(b for backups in self.b.chains(db).values() for b in backups)


class Schedule(Case):
    def test_weekly_full_daily_differential_and_expiry_by_chain(self):
        for self.day in range(22):
            self.assertEqual(self.b.backup_all([]), 0)
        full = sorted(n for n in self.names() if n.startswith("full-"))
        self.assertEqual(full, [f"full-{stamp(14)}", f"full-{stamp(21)}"])
        self.assertEqual(len(self.names()), 8)  # days 14-20, and 21

    def test_a_differential_backup_is_based_on_the_full_one(self):
        for self.day in range(3):
            self.b.backup("app")
        last = [s for s in self.server.log if s.startswith("BACKUP")][-1]
        self.assertIn(f"base_backup = S3(`{SECRET}`, 'app/{stamp(0)}/full-{stamp(0)}')", last)

    def test_a_backup_without_a_manifest_is_never_a_base_or_a_source(self):
        self.s3.put(f"app/{stamp(0)}/full-{stamp(0)}/.backup", b"x")
        self.day = 0.5
        self.b.backup("app")
        self.assertEqual(self.b.newest("app")[1], f"full-{stamp(0.5)}")

    def test_a_broken_base_falls_back_to_a_full_backup(self):
        self.b.backup("app")
        self.day, self.server.broken = 1, ("base_backup",)
        self.assertEqual(self.b.backup_all([]), 0)
        self.assertEqual(self.b.newest("app")[1], f"full-{stamp(1)}")

    def test_one_failure_doesnt_stop_the_others_and_fails_the_job(self):
        self.server.dbs["bad"] = []
        self.server.dbs["zoo"] = []
        self.server.broken = ("`bad`",)
        self.assertEqual(self.b.backup_all([]), 1)
        self.assertTrue(self.names("zoo"))
        self.assertNotIn(SECRET, self.out.getvalue())


class Expiry(unittest.TestCase):
    M = {"tables": []}

    def test_failed_backups(self):
        chains = {stamp(0): {f"full-{stamp(0)}": self.M, f"diff-{stamp(1)}": None, f"diff-{stamp(9)}": None},
                  stamp(3): {f"full-{stamp(3)}": None}}
        # The failed ones of day 1 and 3 go; the one of day 9 may still be running.
        self.assertEqual(cb.expired(chains, 2, at(9.5)), [(stamp(0), f"diff-{stamp(1)}"), (stamp(3), None)])

    def test_a_running_full_backup_doesnt_push_out_a_good_chain(self):
        chains = {stamp(0): {f"full-{stamp(0)}": self.M}, stamp(7): {f"full-{stamp(7)}": None}}
        self.assertEqual(cb.expired(chains, 1, at(7.1)), [])


class Restore(Case):
    def setUp(self):
        super().setUp()
        self.server.dbs["app"] = [table("events"), table("mv", "MaterializedView", None), table("other_mv", "MaterializedView", None),
                                  table("queue", "Kafka", None, ["mv"])]
        self.b.backup("app")
        self.server.log.clear()

    def restores(self):
        return [s for s in self.server.log if s.startswith("RESTORE")]

    def test_a_copy_leaves_streaming_tables_out(self):
        self.b.restore("app", target="copy")
        self.assertEqual(len(self.restores()), 1)
        self.assertIn("DATABASE `app` AS `copy` EXCEPT TABLES `app`.`mv`, `app`.`queue` ON CLUSTER default", self.restores()[0])

    def test_a_copy_leaves_keepermap_tables_out_and_in_place_keeps_them(self):
        self.server.dbs["app"] = [table("events"), table("offsets", "KeeperMap")]
        self.day = 1
        self.b.backup("app")
        self.b.restore("app", target="copy")
        self.server.dbs["app"] = []
        self.b.restore("app")
        copy, in_place = self.restores()
        self.assertIn("AS `copy` EXCEPT TABLES `app`.`offsets` ON CLUSTER", copy)
        self.assertNotIn("EXCEPT", in_place)

    def test_in_place_creates_the_consuming_view_last(self):
        self.server.dbs["app"] = []
        self.b.restore("app")
        self.assertEqual([re.search(r"(DATABASE `\w+`|TABLE `app`.`\w+`)", s).group(1) for s in self.restores()],
                         ["DATABASE `app`", "TABLE `app`.`queue`", "TABLE `app`.`mv`"])

    def test_never_over_existing_tables(self):
        for target in (None, "app"):
            with self.assertRaises(cb.BackupError):
                self.b.restore("app", target=target)
        self.assertEqual(self.restores(), [])

    def test_backups_of_a_live_database_cant_be_deleted(self):
        with self.assertRaises(cb.BackupError):
            self.b.forget("app")
        del self.server.dbs["app"]
        self.b.forget("app")
        self.assertEqual(self.s3.objects, {})


class Arguments(unittest.TestCase):
    def test_names_and_combinations(self):
        for bad in (["restore"], ["restore", "--all", "app"], ["restore", "--all", "--as", "x"]):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                cb.arguments(bad)
        for bad in (["drill", "a`b"], ["restore", "app", "--as", "x/y"], ["delete", "../x"]):
            with self.assertRaises(cb.BackupError):
                cb.arguments(bad)
        self.assertEqual(cb.arguments(["restore", "app", "--as", "x"]).target, "x")


class Signature(unittest.TestCase):
    def test_aws_example(self):
        """"GET Bucket (List Objects)" of the S3 documentation, "Signature Calculations"."""
        s3 = cb.S3("https://examplebucket.s3.amazonaws.com", "us-east-1",
                   lambda: ("AKIAIOSFODNN7EXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", ""))
        path, headers = s3.sign("GET", "", {"max-keys": "2", "prefix": "J"}, b"", {},
                                dt.datetime(2013, 5, 24, tzinfo=dt.timezone.utc))
        self.assertTrue(headers["authorization"].endswith(
            "Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"), headers["authorization"])


class Environments(unittest.TestCase):
    """What keeps applications away from the backups, in every environment."""

    def test_both_secrets_use_the_same_secret_name(self):
        name = r'backups_\{\{ printf "%s/backups" \.salt \| sha256sum \| trunc 32 \}\}'
        for env in ENVS:
            text = (env / "clickhouse/manifests/backups/external-secrets.yaml").read_text()
            self.assertEqual(len(re.findall(name, text)), 2, env.name)

    def test_every_key_of_the_collection_is_locked(self):
        for env in ENVS:
            text = (env / "clickhouse/manifests/backups/external-secrets.yaml").read_text()
            block = re.search(r'"@hide_in_preprocessed": true\n((?: {14}.*\n)+)', text).group(1)
            self.assertIn("url:", block)
            for line in block.splitlines():
                self.assertIn('{ "@overridable": false, "#text": ', line, env.name)

    def test_applications_cant_use_the_servers_identity(self):
        for env in ENVS:
            sql = (env / "clickhouse/manifests/access/files/10-platform.sql").read_text()
            for profile in ("reader", "application"):
                body = re.search(rf"ALTER SETTINGS PROFILE {profile} SETTINGS(.*?);", sql, re.S).group(1)
                self.assertIn("s3_allow_server_credentials_in_user_queries = 0 CONST", body, f"{env.name}/{profile}")

    def test_the_servers_mask_the_names_in_their_logs(self):
        for env in ENVS:
            text = (env / "clickhouse/cluster-values.yaml").read_text()
            rule = re.search(r"regexp: '([^']+)'\n +replace: '([^']+)'", text)
            for name in (SECRET, "kafka_platform_smoke_" + "ab" * 16):
                masked = re.sub(rule.group(1), rule.group(2), f"TO S3(`{name}`, 'x')")
                self.assertNotIn(name[-32:], masked, env.name)


if __name__ == "__main__":
    unittest.main()
