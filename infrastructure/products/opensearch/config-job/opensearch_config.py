#!/usr/bin/env python3
"""Idempotent OpenSearch REST configuration (platform "config-as-code").

Applies every JSON payload in CONFIG_DIR (sorted by file name) to the cluster at
OS_URL, authenticating with an mTLS client certificate (clientcert authc;
CN=opensearch-config -> all_access in roles_mapping.yml). Standard library only,
so it runs on a plain mirrored python:*-slim image.

Why this exists: operator 3.x deprecates its auxiliary CRDs (ISM policies,
index/component templates, snapshot policies, ...) and ML Commons/AI objects
were never CRDs. Upstream recommends REST or Terraform; this Job is the GitOps
REST path (re-run by Argo CD whenever a payload changes).

Payload file shape (one object, or a JSON list of objects applied in order):
  {"kind": "<kind>", "name": "<object name>", "body": { ... REST body ... }}

Supported kinds:
  cluster_settings     PUT  _cluster/settings                (name ignored)
  component_template   PUT  _component_template/<name>
  index_template       PUT  _index_template/<name>
  ingest_pipeline      PUT  _ingest/pipeline/<name>
  search_pipeline      PUT  _search/pipeline/<name>
  ism_policy           PUT  _plugins/_ism/policies/<name> (create, or update
                       with if_seq_no/if_primary_term only when it differs),
                       then POST _plugins/_ism/add/<pattern> so EXISTING
                       matching indices are attached too.
  snapshot_policy      _plugins/_sm/policies/<name> (create, or update only
                       when it differs)
  ml_model_group       ML Commons model group, looked up by name (register,
                       or update the description when it differs)
  ml_connector         ML Commons remote connector, looked up by name (create,
                       or update when it differs — dependent deployed models
                       are undeployed, the connector updated, then redeployed).
                       The connector API never returns `credential`, so its
                       SHA-256 is kept in parameters.platform_credential_hash:
                       a rotated secret is a diff like any other.
                       Declare every parameter value as a STRING (the server
                       stores them as strings; a number would never converge).
  ml_model             ML Commons REMOTE model (function_name "remote"), looked
                       up by name (register, or update connector/group/
                       description when they differ), then kept DEPLOYED.
  mcp_tools            in-cluster MCP server tools ({"tools": [...]}, name
                       defaults to type): register missing, update changed.
                       Tools that are not declared are left alone.
  memory_container     agentic memory container whose memory_container_id is
                       the payload name: created when missing. An existing
                       container is NOT changed (its models/indices are fixed
                       at creation); a drift is reported as a warning.

Cross-references and secrets (substituted in any string of a body):
  ${ref:<kind>/<name>}   id of an ML object applied EARLIER in this run
                         (ml_model_group, ml_connector, ml_model) — payload
                         files are applied in name order, so number them.
  ${secret:<key>}        content of SECRETS_DIR/<key> (an optional Secret
                         mounted by the Job); never logged.
ML Commons' own ${parameters.x} / ${credential.x} placeholders pass through.
"""

import hashlib
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.request

OS_URL = os.environ.get("OS_URL", "https://opensearch.opensearch.svc.cluster.local:9200").rstrip("/")
CONFIG_DIR = os.environ.get("CONFIG_DIR", "/config")
CERT_DIR = os.environ.get("CERT_DIR", "/certs")
SECRETS_DIR = os.environ.get("SECRETS_DIR", "/secrets")
WAIT_SECONDS = int(os.environ.get("WAIT_SECONDS", "900"))
POLL_SECONDS = float(os.environ.get("POLL_SECONDS", "3"))

# Server-managed fields that never appear in a desired payload.
VOLATILE = {"last_updated_time", "schema_version", "policy_id", "enabled_time",
            "schedule_time", "error_notification", "user", "created_time",
            "last_updated_timestamp", "create_time", "owner"}

PLACEHOLDER = re.compile(r"\$\{(secret|ref):([^}]+)\}")
REFS: dict = {}


def ssl_context():
    # Plain http:// is only for local testing against a security-disabled node.
    if OS_URL.startswith("http://"):
        return None
    ctx = ssl.create_default_context(cafile=os.path.join(CERT_DIR, "ca.crt"))
    ctx.load_cert_chain(os.path.join(CERT_DIR, "tls.crt"), os.path.join(CERT_DIR, "tls.key"))
    return ctx


CTX = ssl_context()


def call(method: str, path: str, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(f"{OS_URL}/{path.lstrip('/')}", data=data, method=method)
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=60) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as err:
        raw = err.read()
        try:
            return err.code, (json.loads(raw) if raw else {})
        except ValueError:
            return err.code, {"raw": raw.decode(errors="replace")}


def wait_for_cluster() -> None:
    deadline = time.time() + WAIT_SECONDS
    while True:
        try:
            status, body = call("GET", "_cluster/health")
            if status == 200 and body.get("status") in ("green", "yellow"):
                print(f"cluster {body.get('cluster_name')} is {body['status']}", flush=True)
                return
            print(f"waiting for cluster (HTTP {status}: {body.get('status', body)})", flush=True)
        except (urllib.error.URLError, OSError) as exc:
            print(f"waiting for cluster ({exc})", flush=True)
        if time.time() > deadline:
            sys.exit("cluster did not become ready in time")
        time.sleep(10)


def must(result, what: str):
    status, body = result
    if status not in (200, 201):
        raise RuntimeError(f"{what} failed: HTTP {status}: {json.dumps(body)[:2000]}")
    print(f"  ok: {what}", flush=True)
    return body


def normalise(obj):
    """Drop server-managed fields recursively so live and desired compare."""
    if isinstance(obj, dict):
        return {k: normalise(v) for k, v in obj.items() if k not in VOLATILE}
    if isinstance(obj, list):
        return [normalise(v) for v in obj]
    return obj


def differs(live: dict, desired: dict) -> bool:
    subset = {k: live.get(k) for k in desired}
    return json.dumps(normalise(subset), sort_keys=True) != json.dumps(normalise(desired), sort_keys=True)


# --- placeholders ---------------------------------------------------------------
def read_secret(key: str) -> str:
    path = os.path.join(SECRETS_DIR, key)
    if os.path.sep in key or not os.path.isfile(path):
        raise RuntimeError(f"secret {key!r} not found in {SECRETS_DIR} (is the Secret mounted?)")
    with open(path, encoding="utf-8") as fh:
        return fh.read().strip()


def resolve(obj):
    if isinstance(obj, str):
        def sub(match):
            kind, key = match.group(1), match.group(2)
            if kind == "secret":
                return read_secret(key)
            if key not in REFS:
                raise RuntimeError(f"unresolved ${{ref:{key}}} (apply the referenced payload first)")
            return REFS[key]
        return PLACEHOLDER.sub(sub, obj)
    if isinstance(obj, dict):
        return {k: resolve(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [resolve(v) for v in obj]
    return obj


# --- ISM / snapshot policies ----------------------------------------------------
def apply_versioned(base: str, wrapper: str, name: str, body, create_method: str, label: str) -> None:
    status, current = call("GET", f"{base}/{name}")
    if status == 404:
        must(call(create_method, f"{base}/{name}", body), f"create {label} {name}")
        return
    if status != 200:
        raise RuntimeError(f"read {label} {name} failed: HTTP {status}: {current}")
    # ISM bodies are wrapped ({"policy": {...}}); SM bodies are not, but GET
    # returns both wrapped (policy / sm_policy).
    desired = body.get(wrapper, body)
    if not differs(current.get(wrapper, {}), desired):
        print(f"  unchanged: {label} {name}", flush=True)
        return
    q = f"if_seq_no={current['_seq_no']}&if_primary_term={current['_primary_term']}"
    must(call("PUT", f"{base}/{name}?{q}", body), f"update {label} {name}")


def apply_ism(name: str, body) -> None:
    apply_versioned("_plugins/_ism/policies", "policy", name, body, "PUT", "ISM policy")
    for tmpl in body["policy"].get("ism_template") or []:
        for pattern in tmpl.get("index_patterns", []):
            status, resp = call("POST", f"_plugins/_ism/add/{pattern}", {"policy_id": name})
            print(f"  attach {name} -> existing {pattern}: HTTP {status}, "
                  f"{resp.get('updated_indices', 0)} index(es)", flush=True)


# --- ML Commons -----------------------------------------------------------------
ML = "_plugins/_ml"


def find_by_name(search_path: str, name: str) -> list:
    """Ids of ML objects whose `name` is exactly `name` (404 = no index yet)."""
    status, body = call("POST", search_path, {"query": {"match_phrase": {"name": name}}, "size": 100})
    if status == 404:
        return []
    if status != 200:
        raise RuntimeError(f"search {search_path} for {name} failed: HTTP {status}: {body}")
    return [h["_id"] for h in body.get("hits", {}).get("hits", [])
            if h.get("_source", {}).get("name") == name and "chunk_number" not in h.get("_source", {})]


def single(ids: list, label: str, name: str):
    if len(ids) > 1:
        raise RuntimeError(f"{len(ids)} {label}s named {name!r} ({ids}); delete the duplicates by hand")
    return ids[0] if ids else None


def wait_until(what: str, check) -> dict:
    deadline = time.time() + WAIT_SECONDS
    while True:
        done, state = check()
        if done:
            return state
        if time.time() > deadline:
            raise RuntimeError(f"timed out waiting for {what}: {state}")
        time.sleep(POLL_SECONDS)


def model_state(model_id: str) -> str:
    status, body = call("GET", f"{ML}/models/{model_id}")
    if status != 200:
        raise RuntimeError(f"read model {model_id} failed: HTTP {status}: {body}")
    return body.get("model_state", "")


def deploy_model(model_id: str, name: str) -> None:
    if model_state(model_id) == "DEPLOYED":
        print(f"  deployed: ml_model {name}", flush=True)
        return
    must(call("POST", f"{ML}/models/{model_id}/_deploy"), f"deploy ml_model {name}")

    def check():
        state = model_state(model_id)
        if state in ("DEPLOY_FAILED",):
            raise RuntimeError(f"ml_model {name} deploy failed")
        return state == "DEPLOYED", state
    wait_until(f"ml_model {name} DEPLOYED", check)


def undeploy_model(model_id: str, label: str) -> None:
    if model_state(model_id) in ("DEPLOYED", "PARTIALLY_DEPLOYED", "DEPLOYING"):
        must(call("POST", f"{ML}/models/{model_id}/_undeploy"), f"undeploy ml_model {label}")
        wait_until(f"ml_model {label} undeployed",
                   lambda: (model_state(model_id) not in ("DEPLOYED", "PARTIALLY_DEPLOYED", "DEPLOYING"), None))


def apply_model_group(name: str, body) -> None:
    desired = {"name": name, **body}
    gid = single(find_by_name(f"{ML}/model_groups/_search", name), "model group", name)
    if gid is None:
        resp = must(call("POST", f"{ML}/model_groups/_register", desired), f"register ml_model_group {name}")
        gid = resp["model_group_id"]
    else:
        status, live = call("GET", f"{ML}/model_groups/{gid}")
        if status != 200:
            raise RuntimeError(f"read model group {name} failed: HTTP {status}: {live}")
        # The API takes `access_mode` but reports it back as `access`.
        if "access" in live:
            live = {**live, "access_mode": live["access"]}
        if differs(live, desired):
            must(call("PUT", f"{ML}/model_groups/{gid}", desired), f"update ml_model_group {name}")
        else:
            print(f"  unchanged: ml_model_group {name}", flush=True)
    REFS[f"ml_model_group/{name}"] = gid


def apply_connector(name: str, body) -> None:
    desired = {"name": name, **body}
    credential = desired.get("credential") or {}
    if credential:
        digest = hashlib.sha256(json.dumps(credential, sort_keys=True).encode()).hexdigest()[:16]
        desired["parameters"] = {**(desired.get("parameters") or {}), "platform_credential_hash": digest}
    compare = {k: v for k, v in desired.items() if k != "credential"}
    cid = single(find_by_name(f"{ML}/connectors/_search", name), "connector", name)
    if cid is None:
        resp = must(call("POST", f"{ML}/connectors/_create", desired), f"create ml_connector {name}")
        REFS[f"ml_connector/{name}"] = resp["connector_id"]
        return
    REFS[f"ml_connector/{name}"] = cid
    status, live = call("GET", f"{ML}/connectors/{cid}")
    if status != 200:
        raise RuntimeError(f"read connector {name} failed: HTTP {status}: {live}")
    if not differs(live, compare):
        print(f"  unchanged: ml_connector {name}", flush=True)
        return
    # A connector used by a deployed model can't be updated: undeploy first.
    # connector_id is an analyzed text field, so `term` never matches: use
    # `match` and keep only exact hits.
    status, hits = call("POST", f"{ML}/models/_search",
                        {"query": {"match": {"connector_id": cid}}, "size": 100})
    if status != 200:
        raise RuntimeError(f"find models using connector {name} failed: HTTP {status}: {hits}")
    users = [h["_id"] for h in hits.get("hits", {}).get("hits", [])
             if h.get("_source", {}).get("connector_id") == cid]
    redeploy = [m for m in users if model_state(m) in ("DEPLOYED", "PARTIALLY_DEPLOYED", "DEPLOYING")]
    for model_id in redeploy:
        undeploy_model(model_id, model_id)
    must(call("PUT", f"{ML}/connectors/{cid}", desired), f"update ml_connector {name}")
    for model_id in redeploy:
        deploy_model(model_id, model_id)


def apply_model(name: str, body) -> None:
    desired = {"name": name, "function_name": "remote", **body}
    mid = single(find_by_name(f"{ML}/models/_search", name), "model", name)
    if mid is None:
        resp = must(call("POST", f"{ML}/models/_register", desired), f"register ml_model {name}")
        mid = resp.get("model_id")
        if not mid:
            task_id = resp["task_id"]

            def check():
                status, task = call("GET", f"{ML}/tasks/{task_id}")
                if task.get("state") == "FAILED":
                    raise RuntimeError(f"register ml_model {name} failed: {task.get('error')}")
                return bool(task.get("model_id")) and task.get("state") == "COMPLETED", task
            mid = wait_until(f"ml_model {name} registration", check)["model_id"]
    else:
        status, live = call("GET", f"{ML}/models/{mid}")
        if status != 200:
            raise RuntimeError(f"read model {name} failed: HTTP {status}: {live}")
        changed = {k: v for k, v in desired.items()
                   if k in ("connector_id", "model_group_id", "description") and live.get(k) != v}
        if changed:
            undeploy_model(mid, name)
            must(call("PUT", f"{ML}/models/{mid}", changed), f"update ml_model {name} ({', '.join(changed)})")
        else:
            print(f"  unchanged: ml_model {name}", flush=True)
    REFS[f"ml_model/{name}"] = mid
    deploy_model(mid, name)


def apply_mcp_tools(body) -> None:
    status, live = call("GET", f"{ML}/mcp/tools/_list")
    if status != 200:
        raise RuntimeError(f"list MCP tools failed: HTTP {status}: {live} (plugins.ml_commons.mcp_server_enabled?)")
    live_tools = live.get("tools", live) if isinstance(live, dict) else live
    by_name = {(t.get("name") or t.get("type")): t for t in (live_tools or []) if isinstance(t, dict)}
    missing, changed = [], []
    for tool in body.get("tools", []):
        tool = {"name": tool.get("name") or tool["type"], **tool}
        current = by_name.get(tool["name"])
        if current is None:
            missing.append(tool)
        elif differs(current, tool):
            changed.append(tool)
        else:
            print(f"  unchanged: mcp tool {tool['name']}", flush=True)
    if missing:
        must(call("POST", f"{ML}/mcp/tools/_register", {"tools": missing}),
             f"register mcp tools {', '.join(t['name'] for t in missing)}")
    if changed:
        must(call("POST", f"{ML}/mcp/tools/_update", {"tools": changed}),
             f"update mcp tools {', '.join(t['name'] for t in changed)}")


def apply_memory_container(name: str, body) -> None:
    desired = {"memory_container_id": name, **body}
    status, live = call("GET", f"{ML}/memory_containers/{name}")
    if status == 404:
        must(call("POST", f"{ML}/memory_containers/_create", desired), f"create memory_container {name}")
        return
    if status != 200:
        raise RuntimeError(f"read memory container {name} failed: HTTP {status}: {live}")
    compare = {k: v for k, v in desired.items() if k != "memory_container_id"}
    # Strategies get server-generated ids; they are never declared.
    for strategy in (live.get("configuration") or {}).get("strategies") or []:
        strategy.pop("id", None)
    if differs(live, compare):
        print(f"  WARNING: memory_container {name} differs from Git; not changed (models/indices are "
              f"fixed at creation — delete + recreate it deliberately)", flush=True)
    else:
        print(f"  unchanged: memory_container {name}", flush=True)


SIMPLE = {
    "cluster_settings": lambda n: "_cluster/settings",
    "component_template": lambda n: f"_component_template/{n}",
    "index_template": lambda n: f"_index_template/{n}",
    "ingest_pipeline": lambda n: f"_ingest/pipeline/{n}",
    "search_pipeline": lambda n: f"_search/pipeline/{n}",
}


def main() -> None:
    wait_for_cluster()
    files = sorted(f for f in os.listdir(CONFIG_DIR) if f.endswith(".json"))
    if not files:
        print("no payloads; nothing to do")
        return
    for fname in files:
        with open(os.path.join(CONFIG_DIR, fname), encoding="utf-8") as fh:
            data = json.load(fh)
        for spec in data if isinstance(data, list) else [data]:
            apply_spec(fname, spec)
    print("OpenSearch platform configuration applied.")


def apply_spec(fname: str, spec: dict) -> None:
    kind, name = spec["kind"], spec.get("name", "")
    print(f"[{fname}] {kind} {name}", flush=True)
    body = resolve(spec["body"])
    if kind in SIMPLE:
        must(call("PUT", SIMPLE[kind](name), body), f"{kind} {name}")
    elif kind == "ism_policy":
        apply_ism(name, body)
    elif kind == "snapshot_policy":
        apply_versioned("_plugins/_sm/policies", "sm_policy", name, body, "POST", "snapshot policy")
    elif kind == "ml_model_group":
        apply_model_group(name, body)
    elif kind == "ml_connector":
        apply_connector(name, body)
    elif kind == "ml_model":
        apply_model(name, body)
    elif kind == "mcp_tools":
        apply_mcp_tools(body)
    elif kind == "memory_container":
        apply_memory_container(name, body)
    else:
        raise RuntimeError(f"unsupported kind {kind!r} in {fname}")


if __name__ == "__main__":
    main()
