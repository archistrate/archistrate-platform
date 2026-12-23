"""Offline tests: python3 -m unittest discover -s infrastructure/products/clickhouse/grafana-job/tests"""
import contextlib
import io
import json
import pathlib
import re
import sys
import unittest
import urllib.error

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[1]))
import grafana_org as go  # noqa: E402

ENVS = [HERE.parents[4] / "environments" / e for e in ("kind", "dev", "prod")]


class FakeGrafana:
    """Answers by "METHOD path"; records (method, path, organization header)."""

    def __init__(self, answers):
        self.answers, self.calls = answers, []

    def __call__(self, req, timeout=0):
        key = f"{req.get_method()} {req.full_url.removeprefix('http://g')}"
        self.calls.append((key, req.get_header("X-grafana-org-id")))
        status, body = self.answers.get(key, (200, {}))
        if status >= 400:
            raise urllib.error.HTTPError(req.full_url, status, "", {}, io.BytesIO(b"no"))
        return contextlib.closing(io.BytesIO(json.dumps(body).encode()))


class Organization(unittest.TestCase):
    def run_all(self, answers):
        fake = FakeGrafana(answers)
        g = go.Grafana("http://g", "admin", "pw", opener=fake)
        with contextlib.redirect_stdout(io.StringIO()):
            go.ensure_org(g, "ClickHouse", "admin")
            go.ensure_datasource(g, go.datasource("h", "grafana", "pw", "CA"))
        return fake.calls

    def test_first_run_creates_and_never_touches_the_main_organization(self):
        calls = self.run_all({"GET /api/orgs/name/ClickHouse": (404, {}), "POST /api/orgs": (200, {"orgId": 7}),
                              "GET /api/datasources/uid/clickhouse": (404, {})})
        self.assertIn(("POST /api/datasources", "7"), calls)
        self.assertTrue(all(org == "7" for call, org in calls if "datasources" in call))

    def test_second_run_updates(self):
        calls = self.run_all({"GET /api/orgs/name/ClickHouse": (200, {"id": 7}), "POST /api/orgs/7/users": (409, {}),
                              "GET /api/datasources/uid/clickhouse": (200, {"id": 1})})
        self.assertIn(("PUT /api/datasources/uid/clickhouse", "7"), calls)
        self.assertNotIn("POST /api/orgs", [c for c, _ in calls])

    def test_a_failed_query_fails_the_job(self):
        g = go.Grafana("http://g", "a", "b", opener=FakeGrafana({"POST /api/ds/query": (200, {"results": {"A": {"error": "x"}}})}))
        with self.assertRaises(go.GrafanaError):
            go.check_query(g)


class SignOn(unittest.TestCase):
    def test_every_mapped_role_is_a_realm_role_with_a_group_and_in_the_token(self):
        for env in ENVS:
            values = (env / "monitoring/stack-values.yaml").read_text()
            mapping = re.search(r"org_mapping: >-\n((?: {8}\S.*\n)+)", values).group(1).split()
            roles = {m.split(":")[0] for m in mapping}
            self.assertEqual(roles, {"grafana-admin", "grafana-editor", "grafana-viewer", "clickhouse-admin", "clickhouse-user"})
            realm = (env / "keycloak/manifests/realm-import.yaml").read_text()
            for role in roles:
                self.assertIn(f"- name: {role}\n", realm, env.name)
                self.assertGreaterEqual(len(re.findall(rf"^ +- {role}$", realm, re.M)), 2, f"{env.name}: {role}")

    def test_only_clickhouse_roles_reach_the_clickhouse_organization(self):
        for env in ENVS:
            values = (env / "monitoring/stack-values.yaml").read_text()
            for m in re.findall(r"(\S+):ClickHouse:\w+", values):
                self.assertTrue(m.startswith("clickhouse-"), f"{env.name}: {m}")


if __name__ == "__main__":
    unittest.main()
