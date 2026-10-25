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

Payload file shape (one object per file):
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
"""

import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request

OS_URL = os.environ.get("OS_URL", "https://opensearch.opensearch.svc.cluster.local:9200").rstrip("/")
CONFIG_DIR = os.environ.get("CONFIG_DIR", "/config")
CERT_DIR = os.environ.get("CERT_DIR", "/certs")
WAIT_SECONDS = int(os.environ.get("WAIT_SECONDS", "900"))

# Server-managed fields that never appear in a desired payload.
VOLATILE = {"last_updated_time", "schema_version", "policy_id", "enabled_time",
            "schedule_time", "error_notification", "user"}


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


def must(result, what: str) -> None:
    status, body = result
    if status not in (200, 201):
        raise RuntimeError(f"{what} failed: HTTP {status}: {json.dumps(body)[:2000]}")
    print(f"  ok: {what}", flush=True)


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
            spec = json.load(fh)
        kind, name, body = spec["kind"], spec.get("name", ""), spec["body"]
        print(f"[{fname}] {kind} {name}", flush=True)
        if kind in SIMPLE:
            must(call("PUT", SIMPLE[kind](name), body), f"{kind} {name}")
        elif kind == "ism_policy":
            apply_ism(name, body)
        elif kind == "snapshot_policy":
            apply_versioned("_plugins/_sm/policies", "sm_policy", name, body, "POST", "snapshot policy")
        else:
            raise RuntimeError(f"unsupported kind {kind!r} in {fname}")
    print("OpenSearch platform configuration applied.")


if __name__ == "__main__":
    main()
