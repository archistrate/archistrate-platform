"""Offline tests for polaris_config.py against an in-memory fake Polaris.

python3 -m unittest discover -s tests   (from products/polaris/config-job)
Proves: first run creates everything, a re-run is a no-op, drift is corrected
with optimistic concurrency (currentEntityVersion), nothing is ever deleted.
"""
import copy
import os
import sys
import unittest
import urllib.parse

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import polaris_config as pc  # noqa: E402

PAYLOAD = {
    "catalogs": [{
        "name": "lakehouse",
        "type": "INTERNAL",
        "properties": {"default-base-location": "file:///lakehouse/warehouse"},
        "storageConfigInfo": {"storageType": "FILE", "allowedLocations": ["file:///lakehouse/"]},
    }],
    "principalRoles": ["lakehouse-admin", "lakehouse-writer", "lakehouse-reader"],
    "principals": [{"name": "service-account-spark", "principalRoles": ["lakehouse-writer"]}],
    "catalogRoles": [
        {"catalog": "lakehouse", "name": "content-writer",
         "grants": [{"type": "catalog", "privilege": "CATALOG_MANAGE_CONTENT"}],
         "principalRoles": ["lakehouse-writer", "lakehouse-admin"]},
        {"catalog": "lakehouse", "name": "content-reader",
         "grants": [{"type": "catalog", "privilege": "TABLE_READ_DATA"},
                    {"type": "catalog", "privilege": "TABLE_LIST"}],
         "principalRoles": ["lakehouse-reader"]},
    ],
}


class FakePolaris(pc.Polaris):
    """Implements the subset of the management API the script uses."""

    def __init__(self):
        super().__init__("http://polaris:8181", "POLARIS", "root", "s3cr3t")
        self.catalogs, self.proles, self.principals = {}, set(), {}
        self.croles = {}         # (cat, role) -> list of grants
        self.assign = {}         # (prole, cat) -> set(crole)
        self.writes = []

    def login(self):
        self.token = "t"

    def _send(self, method, path, body=None, form=None, auth=True):
        parts = [urllib.parse.unquote(p) for p in path.split("/") if p][3:]  # strip api/management/v1
        if method != "GET":
            self.writes.append((method, path, copy.deepcopy(body)))
        return self.route(method, parts, body)

    def route(self, method, p, body):
        nf = pc.PolarisError(404, "not found")
        if p[0] == "catalogs" and len(p) == 1 and method == "POST":
            c = dict(body["catalog"], entityVersion=1)
            self.catalogs[c["name"]] = c
            return c
        if p[0] == "catalogs" and len(p) == 2:
            c = self.catalogs.get(p[1])
            if c is None:
                raise nf
            if method == "GET":
                return copy.deepcopy(c)
            if body["currentEntityVersion"] != c["entityVersion"]:
                raise pc.PolarisError(409, "version")
            c.update({k: v for k, v in body.items() if k != "currentEntityVersion"})
            c["entityVersion"] += 1
            return c
        if p[0] == "principal-roles" and len(p) == 1:
            self.proles.add(body["principalRole"]["name"])
            return {}
        if p[0] == "principal-roles" and len(p) == 2:
            if p[1] not in self.proles:
                raise nf
            return {"name": p[1]}
        if p[0] == "principal-roles" and len(p) == 4:  # /principal-roles/x/catalog-roles/cat
            key = (p[1], p[3])
            if method == "GET":
                return {"roles": [{"name": n} for n in sorted(self.assign.get(key, set()))]}
            self.assign.setdefault(key, set()).add(body["catalogRole"]["name"])
            return {}
        if p[0] == "principals" and len(p) == 1:
            self.principals[body["principal"]["name"]] = set()
            return {"credentials": {"clientId": "x", "clientSecret": "y"}}
        if p[0] == "principals" and len(p) == 2:
            if p[1] not in self.principals:
                raise nf
            return {"name": p[1]}
        if p[0] == "principals" and len(p) == 3:
            if method == "GET":
                return {"roles": [{"name": n} for n in sorted(self.principals[p[1]])]}
            self.principals[p[1]].add(body["principalRole"]["name"])
            return {}
        if p[0] == "catalogs" and p[2] == "catalog-roles":
            if len(p) == 3:
                self.croles[(p[1], body["catalogRole"]["name"])] = []
                return {}
            key = (p[1], p[3])
            if key not in self.croles:
                raise nf
            if len(p) == 4:
                return {"name": p[3]}
            if method == "GET":
                return {"grants": copy.deepcopy(self.croles[key])}
            self.croles[key].append(body["grant"])
            return {}
        raise AssertionError((method, p))


class PolarisConfigTest(unittest.TestCase):
    def test_first_run_creates_everything(self):
        api = FakePolaris()
        self.assertGreater(pc.apply(api, PAYLOAD), 0)
        self.assertIn("lakehouse", api.catalogs)
        self.assertEqual(api.proles, {"lakehouse-admin", "lakehouse-writer", "lakehouse-reader"})
        self.assertEqual(api.principals["service-account-spark"], {"lakehouse-writer"})
        self.assertEqual(len(api.croles[("lakehouse", "content-reader")]), 2)
        self.assertEqual(api.assign[("lakehouse-writer", "lakehouse")], {"content-writer"})
        self.assertEqual(api.assign[("lakehouse-admin", "lakehouse")], {"content-writer"})

    def test_rerun_is_a_noop(self):
        api = FakePolaris()
        pc.apply(api, PAYLOAD)
        api.writes.clear()
        self.assertEqual(pc.apply(api, PAYLOAD), 0)
        self.assertEqual(api.writes, [])

    def test_storage_and_property_drift_updates_with_entity_version(self):
        api = FakePolaris()
        pc.apply(api, PAYLOAD)
        changed = copy.deepcopy(PAYLOAD)
        changed["catalogs"][0]["storageConfigInfo"]["allowedLocations"] = ["file:///lakehouse/", "file:///extra/"]
        changed["catalogs"][0]["properties"]["owner"] = "data-platform"
        api.writes.clear()
        self.assertEqual(pc.apply(api, changed), 1)
        method, path, body = api.writes[0]
        self.assertEqual((method, body["currentEntityVersion"]), ("PUT", 1))
        cat = api.catalogs["lakehouse"]
        self.assertEqual(cat["properties"]["owner"], "data-platform")
        self.assertEqual(cat["properties"]["default-base-location"], "file:///lakehouse/warehouse")
        self.assertEqual(pc.apply(api, changed), 0)

    def test_server_derived_storage_fields_do_not_cause_drift(self):
        api = FakePolaris()
        pc.apply(api, PAYLOAD)
        api.catalogs["lakehouse"]["storageConfigInfo"]["externalId"] = "server-generated"
        api.writes.clear()
        self.assertEqual(pc.apply(api, PAYLOAD), 0)

    def test_removed_entries_are_not_revoked(self):
        api = FakePolaris()
        pc.apply(api, PAYLOAD)
        smaller = copy.deepcopy(PAYLOAD)
        smaller["principals"] = []
        api.writes.clear()
        pc.apply(api, smaller)
        self.assertEqual([w for w in api.writes if w[0] == "DELETE"], [])
        self.assertIn("service-account-spark", api.principals)


    def test_overlapping_run_already_created_entities(self):
        api = FakePolaris()
        other = FakePolaris()
        pc.apply(other, PAYLOAD)
        # Another run created each entity between our GET (404) and our POST.
        stale = {"/catalogs/lakehouse", "/principals/service-account-spark",
                 "/catalogs/lakehouse/catalog-roles/content-writer",
                 "/catalogs/lakehouse/catalog-roles/content-reader"}
        stale |= {f"/principal-roles/{r}" for r in PAYLOAD["principalRoles"]}
        api.get = lambda path: None if path in stale else pc.Polaris.get(api, path)
        orig_route = api.route

        def route(method, p, body):
            if method == "POST":
                raise pc.PolarisError(409, '{"error":{"type":"AlreadyExistsException","code":409}}')
            return orig_route(method, p, body)
        api.route = route
        api.catalogs, api.proles, api.principals = other.catalogs, other.proles, other.principals
        api.croles, api.assign = other.croles, other.assign
        pc.apply(api, PAYLOAD)  # no exception
        self.assertEqual(api.assign[("lakehouse-writer", "lakehouse")], {"content-writer"})

    def test_concurrency_exception_is_retried(self):
        api = FakePolaris()
        orig_route, failures = api.route, []

        def route(method, p, body):
            if method == "PUT" and "grants" in p and not failures:
                failures.append(p)
                raise pc.PolarisError(500, '{"error":{"type":"RetryOnConcurrencyException","code":500}}')
            return orig_route(method, p, body)
        api.route = route
        pc.time.sleep = lambda s: None
        pc.apply(api, PAYLOAD)
        self.assertEqual(len(failures), 1)
        self.assertEqual(len(api.croles[("lakehouse", "content-reader")]), 2)

    def test_other_errors_are_not_retried(self):
        api = FakePolaris()
        calls = []

        def route(method, p, body):
            calls.append(method)
            raise pc.PolarisError(500, "boom")
        api.route = route
        api.get = lambda path: None
        with self.assertRaises(pc.PolarisError):
            pc.apply(api, PAYLOAD)
        self.assertEqual(calls, ["POST"])


if __name__ == "__main__":
    unittest.main()
