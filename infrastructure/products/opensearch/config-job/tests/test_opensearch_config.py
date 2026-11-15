#!/usr/bin/env python3
"""Offline tests for opensearch_config.py against an in-memory fake OpenSearch.

Runs the real script (subprocess, plain http) over the kind payloads and checks
that it converges: the first run creates every object, a second run makes NO
mutating ML/ISM/SM/MCP/memory calls, and rotating the gateway API key updates the
connectors (with the dependent models undeployed + redeployed). The dev/prod
payload sets (incl. the S3 snapshot-management policy) get the same
create-then-converge check. The fake mimics
the server behaviours the script relies on (connector GET without `credential`,
upper-case action_type, string parameters, generated ids).

  python3 -m unittest discover -s infrastructure/products/opensearch/config-job/tests -v
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "opensearch_config.py")
REPO = os.path.abspath(os.path.join(HERE, "..", "..", "..", "..", ".."))
def payloads(env):
    return os.path.join(REPO, "infrastructure", "environments", env, "opensearch", "manifests", "config", "files")


PAYLOADS = payloads("kind")

# ML Commons StringUtils.SAFE_INPUT_PATTERN: model group / connector / model
# names and descriptions are rejected with HTTP 400 otherwise.
SAFE_INPUT = re.compile(r"^[\w\s.,!?():@\-/'\"]*$")


class FakeOpenSearch:
    def __init__(self):
        self.lock = threading.Lock()
        self.calls = []
        self.simple = {}
        self.ism = {}
        self.sm = {}
        self.groups, self.connectors, self.models, self.memory = {}, {}, {}, {}
        self.tools = {}

    @staticmethod
    def _search(objs, body):
        q = body.get("query", {})
        if "match_phrase" in q:
            name = q["match_phrase"]["name"]
            hits = [(i, o) for i, o in objs.items() if o.get("name") == name]
        elif "term" in q:
            (field, value), = q["term"].items()
            hits = [(i, o) for i, o in objs.items() if o.get(field) == value]
        else:
            hits = list(objs.items())
        return 200, {"hits": {"hits": [{"_id": i, "_source": o} for i, o in hits]}}

    @staticmethod
    def _stored_group(body):
        # Like ML Commons: `access_mode` is stored and returned as `access`.
        group = dict(body)
        if "access_mode" in group:
            group["access"] = group.pop("access_mode")
        return group

    @staticmethod
    def _stored_connector(body):
        stored = json.loads(json.dumps(body))
        stored.pop("credential", None)
        stored["parameters"] = {k: str(v) for k, v in (stored.get("parameters") or {}).items()}
        for action in stored.get("actions", []):
            action["action_type"] = action["action_type"].upper()
        stored["created_time"] = 1
        return stored

    def handle(self, method, path, body):
        with self.lock:
            self.calls.append((method, path))
            return self._route(method, path.split("?")[0], body or {})

    def _route(self, m, p, b):
        if m in ("POST", "PUT") and re.search(r"/_plugins/_ml/(model_groups|connectors|models)/", p) \
                and not p.endswith(("/_search", "/_deploy", "/_undeploy")):
            for field in ("name", "description"):
                if field in b and not SAFE_INPUT.match(str(b[field])):
                    return 400, {"error": {"type": "action_request_validation_exception",
                                           "reason": f"Validation Failed: 1: {field} can only contain letters, "
                                                     "numbers, spaces, and basic punctuation"}}
        if p == "/_cluster/health":
            return 200, {"cluster_name": "fake", "status": "green"}
        for prefix in ("/_cluster/settings", "/_component_template/", "/_index_template/",
                       "/_ingest/pipeline/", "/_search/pipeline/"):
            if p.startswith(prefix) and m == "PUT":
                self.simple[p] = b
                return 200, {"acknowledged": True}
        if p.startswith("/_plugins/_ism/policies/"):
            name = p.rsplit("/", 1)[1]
            if m == "GET":
                if name not in self.ism:
                    return 404, {}
                return 200, {"policy": self.ism[name], "_seq_no": 1, "_primary_term": 1}
            self.ism[name] = {**b["policy"], "last_updated_time": 2, "schema_version": 1}
            return 200, {}
        if p.startswith("/_plugins/_ism/add/"):
            return 200, {"updated_indices": 0}
        if p.startswith("/_plugins/_sm/policies/"):
            name = p.rsplit("/", 1)[1]
            if m == "GET":
                if name not in self.sm:
                    return 404, {}
                return 200, {"_id": f"{name}-sm-policy", "_seq_no": 1, "_primary_term": 1,
                             "sm_policy": self.sm[name]}
            # Server-managed fields come back on GET (name, schema_version,
            # job-scheduler interval, timestamps).
            self.sm[name] = {**b, "name": name, "schema_version": 1, "last_updated_time": 2,
                             "enabled_time": 2, "schedule": {"interval": {"period": 1, "unit": "Minutes"}}}
            return 200, {"_id": f"{name}-sm-policy"}

        ml = "/_plugins/_ml"
        if p == f"{ml}/model_groups/_search":
            return self._search(self.groups, b)
        if p == f"{ml}/model_groups/_register":
            gid = uuid.uuid4().hex
            self.groups[gid] = self._stored_group(b)
            return 200, {"model_group_id": gid, "status": "CREATED"}
        if p.startswith(f"{ml}/model_groups/"):
            gid = p.rsplit("/", 1)[1]
            if m == "GET":
                return 200, {**self.groups[gid], "latest_version": 1}
            self.groups[gid] = self._stored_group(b)
            return 200, {}

        if p == f"{ml}/connectors/_search":
            return self._search(self.connectors, b)
        if p == f"{ml}/connectors/_create":
            cid = uuid.uuid4().hex
            self.connectors[cid] = self._stored_connector(b)
            return 200, {"connector_id": cid}
        if p.startswith(f"{ml}/connectors/"):
            cid = p.rsplit("/", 1)[1]
            if m == "GET":
                return 200, self.connectors[cid]
            if any(mo.get("connector_id") == cid and mo["model_state"] == "DEPLOYED" for mo in self.models.values()):
                return 400, {"error": "connector is used by a deployed model"}
            self.connectors[cid] = self._stored_connector(b)
            return 200, {}

        if p == f"{ml}/models/_search":
            return self._search(self.models, b)
        if p == f"{ml}/models/_register":
            mid = uuid.uuid4().hex
            self.models[mid] = {**b, "model_state": "REGISTERED"}
            return 200, {"task_id": "t-" + mid, "status": "CREATED", "model_id": mid}
        mm = re.fullmatch(rf"{ml}/models/([^/]+)(/_deploy|/_undeploy)?", p)
        if mm:
            mid, action = mm.group(1), mm.group(2)
            if action == "/_deploy":
                self.models[mid]["model_state"] = "DEPLOYED"
                return 200, {"task_id": "d", "status": "COMPLETED"}
            if action == "/_undeploy":
                self.models[mid]["model_state"] = "UNDEPLOYED"
                return 200, {}
            if m == "GET":
                return 200, self.models[mid]
            self.models[mid].update(b)
            return 200, {}

        if p == f"{ml}/mcp/tools/_list":
            return 200, {"tools": [{**t, "create_time": 1} for t in self.tools.values()]}
        if p in (f"{ml}/mcp/tools/_register", f"{ml}/mcp/tools/_update"):
            for tool in b["tools"]:
                name = tool.get("name") or tool["type"]
                if p.endswith("_register") and name in self.tools:
                    return 400, {"error": f"tool {name} exists"}
                self.tools[name] = {**self.tools.get(name, {}), **tool}
            return 200, {"node": {"created": True}}

        if p == f"{ml}/memory_containers/_create":
            self.memory[b["memory_container_id"]] = dict(b)
            return 200, {"memory_container_id": b["memory_container_id"], "status": "created"}
        if p.startswith(f"{ml}/memory_containers/"):
            mcid = p.rsplit("/", 1)[1]
            if mcid not in self.memory:
                return 404, {"error": "not found"}
            stored = json.loads(json.dumps(self.memory[mcid]))
            stored.pop("memory_container_id")
            for key, default in (("use_system_index", True), ("disable_session", False),
                                 ("disable_history", False), ("max_infer_size", 5)):
                stored.get("configuration", {}).setdefault(key, default)
            for i, strategy in enumerate(stored.get("configuration", {}).get("strategies", [])):
                strategy.setdefault("enabled", True)
                strategy["id"] = f"{strategy['type'].lower()}_{i:08x}"
            return 200, {**stored, "created_time": 1}
        return 400, {"error": f"fake: unhandled {m} {p}"}


def serve(fake):
    class Handler(BaseHTTPRequestHandler):
        def _do(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length)) if length else None
            status, resp = fake.handle(self.command, self.path, body)
            raw = json.dumps(resp).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        do_GET = do_PUT = do_POST = _do

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def is_mutation(method, path):
    path = path.split("?")[0]
    if method not in ("POST", "PUT"):
        return False
    if "/_plugins/_ism/policies/" in path:
        return method == "PUT"
    if "/_plugins/_sm/policies/" in path:
        return True
    if "/_plugins/_ml" not in path or path.endswith("/_search") or path.endswith("/_list"):
        return False
    return True


class ConfigJobTest(unittest.TestCase):
    payloads = PAYLOADS

    def setUp(self):
        self.fake = FakeOpenSearch()
        self.server = serve(self.fake)
        self.secrets = tempfile.mkdtemp()
        self.write_secret("first-key")

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def write_secret(self, value):
        with open(os.path.join(self.secrets, "llm-gateway-api-key"), "w", encoding="utf-8") as fh:
            fh.write(value + "\n")

    def run_job(self):
        self.fake.calls.clear()
        env = {**os.environ, "OS_URL": f"http://127.0.0.1:{self.server.server_port}",
               "CONFIG_DIR": self.payloads, "SECRETS_DIR": self.secrets, "POLL_SECONDS": "0", "WAIT_SECONDS": "5"}
        out = subprocess.run([sys.executable, SCRIPT], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertNotIn("-key", out.stdout + out.stderr)
        return out.stdout

    def mutations(self):
        return [c for c in self.fake.calls if is_mutation(*c)]

    def test_first_run_creates_everything(self):
        self.run_job()
        self.assertEqual(len(self.fake.groups), 1)
        self.assertEqual(next(iter(self.fake.groups.values()))["access"], "public")
        self.assertEqual(len(self.fake.connectors), 3)
        self.assertEqual({m["name"] for m in self.fake.models.values()},
                         {"platform-embedding", "platform-chat", "platform-memory-llm"})
        self.assertTrue(all(m["model_state"] == "DEPLOYED" for m in self.fake.models.values()))
        self.assertEqual(set(self.fake.tools), {"RagSemanticSearch", "RagQuerySearch"})
        self.assertIn("platform-agents", self.fake.memory)
        emb = next(i for i, m in self.fake.models.items() if m["name"] == "platform-embedding")
        pipeline = self.fake.simple["/_ingest/pipeline/platform-rag-ingest"]
        self.assertEqual(pipeline["processors"][0]["text_embedding"]["model_id"], emb)
        self.assertEqual(self.fake.tools["RagSemanticSearch"]["parameters"]["model_id"], emb)
        self.assertEqual(self.fake.memory["platform-agents"]["configuration"]["embedding_model_id"], emb)

    def test_second_run_converges(self):
        self.run_job()
        out = self.run_job()
        self.assertEqual(self.mutations(), [], out)
        self.assertNotIn("WARNING", out)
        self.assertEqual(len(self.fake.connectors), 3)
        self.assertEqual(len(self.fake.models), 3)

    def test_rotated_secret_updates_connectors(self):
        self.run_job()
        self.write_secret("second-key")
        self.run_job()
        connector_puts = [p for m, p in self.fake.calls if m == "PUT" and "/connectors/" in p]
        self.assertEqual(len(connector_puts), 3)
        self.assertEqual(sum(1 for _, p in self.fake.calls if p.endswith("/_undeploy")), 3)
        self.assertTrue(all(m["model_state"] == "DEPLOYED" for m in self.fake.models.values()))
        self.run_job()
        self.assertEqual(self.mutations(), [])

    def test_missing_secret_fails(self):
        os.remove(os.path.join(self.secrets, "llm-gateway-api-key"))
        env = {**os.environ, "OS_URL": f"http://127.0.0.1:{self.server.server_port}",
               "CONFIG_DIR": self.payloads, "SECRETS_DIR": self.secrets, "POLL_SECONDS": "0", "WAIT_SECONDS": "5"}
        out = subprocess.run([sys.executable, SCRIPT], env=env, capture_output=True, text=True, timeout=60)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("llm-gateway-api-key", out.stderr)


class EksPayloadsTest(ConfigJobTest):
    """dev/prod payloads: same AI objects as kind + the S3 snapshot policy."""

    def _check_env(self, env):
        self.payloads = payloads(env)
        self.run_job()
        policy = self.fake.sm["platform-daily-snapshots"]
        self.assertEqual(policy["snapshot_config"]["repository"], "platform-s3")
        self.assertIn("platform-audit-retention", self.fake.ism)
        self.assertEqual(len(self.fake.models), 3)
        out = self.run_job()
        self.assertEqual(self.mutations(), [], out)
        self.assertIn("unchanged: snapshot policy platform-daily-snapshots", out)

    def test_dev_converges(self):
        self._check_env("dev")

    def test_prod_converges(self):
        self._check_env("prod")

    # The kind-specific assertions of the parent class are covered there.
    test_first_run_creates_everything = None
    test_second_run_converges = None
    test_rotated_secret_updates_connectors = None
    test_missing_secret_fails = None


if __name__ == "__main__":
    unittest.main()
