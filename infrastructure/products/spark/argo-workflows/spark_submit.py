#!/usr/bin/env python3
"""Submit a SparkApplication (Apache Spark Kubernetes Operator) and wait for it.

Runs as the script step of the `spark-submit` Argo WorkflowTemplate (stdlib
only — the mirrored python:3.13-slim image, no kubectl/jq). Two modes:

  submit   build the SparkApplication from the platform defaults
           (SPARK_DEFAULTS_JSON, from the env-specific spark-platform-defaults
           ConfigMap) merged
           with the workflow parameters, create it (idempotent on retry), then
           poll its status until the operator finishes the attempt. Exit 0 iff
           the final attempt Succeeded.
  cleanup  onExit handler: delete this workflow's SparkApplications that are
           still RUNNING (a stopped/terminated workflow must not leave a
           driver behind). Finished apps are kept for debugging; the
           operator's ttlAfterStopMillis garbage-collects them.

Why poll stateTransitionHistory instead of an Argo resource successCondition:
the operator moves a finished app Succeeded/Failed -> ResourceReleased within
seconds, so `currentState` alone no longer says whether it worked. The outcome
is the last non-terminal-cleanup state of the history.

Parameters arrive as environment variables (empty string == unset):
  SPARK_APP_NAME             SparkApplication name (sanitised, <= 42 chars)
  SPARK_NAMESPACE            target namespace (default: spark)
  SPARK_MAIN_APPLICATION_FILE  *.py -> spec.pyFiles, otherwise spec.jars
  SPARK_MAIN_CLASS           JVM main class (spec.mainClass)
  SPARK_ARGUMENTS            JSON list -> spec.driverArgs
  SPARK_CONF                 JSON object -> merged into spec.sparkConf
  SPARK_IMAGE                overrides spark.kubernetes.container.image
  SPARK_DRIVER_CORES / SPARK_DRIVER_MEMORY / SPARK_EXECUTOR_CORES /
  SPARK_EXECUTOR_MEMORY / SPARK_EXECUTOR_INSTANCES   sizing shortcuts
  SPARK_SPEC_OVERRIDES       JSON object deep-merged LAST into the manifest
                             ({"spec": {...}} or {"metadata": {...}})
  SPARK_DEFAULTS_JSON        platform defaults (JSON) — preferred; else
  SPARK_DEFAULTS_FILE        default /etc/spark-platform/defaults.json
  WORKFLOW_NAME / WORKFLOW_UID   ownership labels (cleanup selector)
  POLL_SECONDS (10)  TIMEOUT_SECONDS (0 = no limit)  OUTPUT_DIR (/tmp/outputs)
"""
import hashlib
import json
import os
import re
import signal
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

GROUP, VERSION, PLURAL = "spark.apache.org", "v1", "sparkapplications"
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
WORKFLOW_LABEL = "workflows.argoproj.io/workflow"
# States the operator enters AFTER an attempt is over (cleanup bookkeeping).
FINAL_STATES = {"ResourceReleased", "TerminatedWithoutReleaseResources"}
SUCCEEDED = "Succeeded"
MAX_NAME = 42  # leaves room for the operator's -<attempt>-driver(-svc) suffixes


class KubeError(Exception):
    def __init__(self, status, body):
        super().__init__(f"HTTP {status}: {body}")
        self.status = status


class Kube:
    """Minimal Kubernetes REST client using the pod's ServiceAccount."""

    def __init__(self, base=None, token=None, ca_file=None):
        self.base = base or "https://{}:{}".format(
            os.environ.get("KUBERNETES_SERVICE_HOST", "kubernetes.default.svc"),
            os.environ.get("KUBERNETES_SERVICE_PORT", "443"))
        if token is None:
            with open(os.path.join(SA_DIR, "token")) as f:
                token = f.read().strip()
        self.token = token
        ca = ca_file if ca_file is not None else os.path.join(SA_DIR, "ca.crt")
        self.ctx = ssl.create_default_context(cafile=ca) if ca and os.path.exists(ca) else None

    def request(self, method, path, body=None, raw=False):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, context=self.ctx, timeout=30) as resp:
                payload = resp.read().decode()
        except urllib.error.HTTPError as e:
            raise KubeError(e.code, e.read().decode(errors="replace")) from None
        if raw:
            return payload
        return json.loads(payload) if payload else {}


def apps_path(namespace, name=None):
    path = f"/apis/{GROUP}/{VERSION}/namespaces/{namespace}/{PLURAL}"
    return f"{path}/{name}" if name else path


def env(name, default=None, environ=None):
    value = (environ if environ is not None else os.environ).get(name, "")
    return value if value.strip() else default


def json_env(name, default, environ=None):
    value = env(name, None, environ)
    if value is None:
        return default
    try:
        return json.loads(value)
    except json.JSONDecodeError as e:
        raise SystemExit(f"{name} is not valid JSON: {e}")


def deep_merge(base, override):
    """Recursively merge dicts; lists/scalars in `override` replace; None deletes."""
    out = dict(base)
    for key, value in override.items():
        if value is None:
            out.pop(key, None)
        elif isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = deep_merge(out[key], value)
        else:
            out[key] = value
    return out


def sanitize_name(name):
    clean = re.sub(r"[^a-z0-9-]+", "-", name.lower()).strip("-") or "spark-app"
    if len(clean) <= MAX_NAME:
        return clean
    digest = hashlib.sha1(clean.encode()).hexdigest()[:8]
    return f"{clean[:MAX_NAME - 9].rstrip('-')}-{digest}"


def build_manifest(defaults, environ=None):
    """Platform defaults + workflow parameters -> SparkApplication manifest."""
    e = environ if environ is not None else os.environ
    name = env("SPARK_APP_NAME", None, e)
    if not name:
        raise SystemExit("SPARK_APP_NAME is required")
    manifest = deep_merge({"apiVersion": f"{GROUP}/{VERSION}", "kind": "SparkApplication",
                           "metadata": {}, "spec": {}}, defaults)
    meta = manifest["metadata"]
    meta["name"] = sanitize_name(name)
    meta["namespace"] = env("SPARK_NAMESPACE", meta.get("namespace") or "spark", e)
    labels = dict(meta.get("labels") or {})
    labels["app.kubernetes.io/managed-by"] = "argo-workflows"
    if env("WORKFLOW_NAME", None, e):
        labels[WORKFLOW_LABEL] = env("WORKFLOW_NAME", None, e)
    meta["labels"] = labels
    if env("WORKFLOW_UID", None, e):
        meta.setdefault("annotations", {})["workflows.argoproj.io/workflow-uid"] = env("WORKFLOW_UID", None, e)

    spec = manifest["spec"]
    main_file = env("SPARK_MAIN_APPLICATION_FILE", None, e)
    if main_file:
        if main_file.endswith(".py"):
            spec["pyFiles"] = main_file
            spec.pop("jars", None)
        else:
            spec["jars"] = main_file
    if env("SPARK_MAIN_CLASS", None, e):
        spec["mainClass"] = env("SPARK_MAIN_CLASS", None, e)
    args = json_env("SPARK_ARGUMENTS", None, e)
    if args is not None:
        if not isinstance(args, list):
            raise SystemExit("SPARK_ARGUMENTS must be a JSON list")
        spec["driverArgs"] = [str(a) for a in args]

    conf = dict(spec.get("sparkConf") or {})
    shortcuts = {
        "SPARK_IMAGE": "spark.kubernetes.container.image",
        "SPARK_DRIVER_CORES": "spark.driver.cores",
        "SPARK_DRIVER_MEMORY": "spark.driver.memory",
        "SPARK_EXECUTOR_CORES": "spark.executor.cores",
        "SPARK_EXECUTOR_MEMORY": "spark.executor.memory",
        "SPARK_EXECUTOR_INSTANCES": "spark.executor.instances",
    }
    for var, key in shortcuts.items():
        if env(var, None, e):
            conf[key] = env(var, None, e)
    user_conf = json_env("SPARK_CONF", {}, e)
    if not isinstance(user_conf, dict):
        raise SystemExit("SPARK_CONF must be a JSON object")
    conf.update({k: str(v) for k, v in user_conf.items()})
    conf.setdefault("spark.app.name", meta["name"])
    spec["sparkConf"] = conf

    overrides = json_env("SPARK_SPEC_OVERRIDES", {}, e)
    if not isinstance(overrides, dict):
        raise SystemExit("SPARK_SPEC_OVERRIDES must be a JSON object")
    manifest = deep_merge(manifest, overrides)
    if not (manifest["spec"].get("pyFiles") or manifest["spec"].get("jars")
            or manifest["spec"].get("mainClass")):
        raise SystemExit("set SPARK_MAIN_APPLICATION_FILE and/or SPARK_MAIN_CLASS")
    return manifest


def transitions(status):
    history = (status or {}).get("stateTransitionHistory") or {}
    ordered = []
    for key, entry in history.items():
        try:
            idx = int(key)
        except (TypeError, ValueError):
            continue
        ordered.append((idx, entry or {}))
    return [entry for _, entry in sorted(ordered, key=lambda t: t[0])]


def outcome(status):
    """-> (finished, succeeded, state, message) for the latest attempt."""
    current = ((status or {}).get("currentState") or {}).get("currentStateSummary")
    if current not in FINAL_STATES:
        return False, None, current, ""
    for entry in reversed(transitions(status)):
        state = entry.get("currentStateSummary")
        if state and state not in FINAL_STATES:
            return True, state == SUCCEEDED, state, entry.get("message", "")
    return True, False, current, "no terminal state recorded before resource release"


def write_output(name, value, environ=None):
    out = env("OUTPUT_DIR", "/tmp/outputs", environ)
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, name), "w") as f:
        f.write(str(value))


def log(msg):
    print(f"[spark-submit] {msg}", flush=True)


def create(kube, manifest):
    ns, name = manifest["metadata"]["namespace"], manifest["metadata"]["name"]
    try:
        kube.request("POST", apps_path(ns), manifest)
        log(f"created SparkApplication {ns}/{name}")
    except KubeError as e:
        if e.status != 409:
            raise
        log(f"SparkApplication {ns}/{name} already exists (step retry) — attaching to it")


def delete(kube, ns, name):
    try:
        kube.request("DELETE", apps_path(ns, name), {"propagationPolicy": "Background"})
        log(f"deleted SparkApplication {ns}/{name}")
    except KubeError as e:
        if e.status != 404:
            raise


def driver_log_tail(kube, ns, name, lines=200):
    selector = urllib.parse.quote(f"spark-role=driver,spark-app-name={name}")
    try:
        pods = kube.request("GET", f"/api/v1/namespaces/{ns}/pods?labelSelector={selector}")
        for pod in pods.get("items", [])[-1:]:
            pod_name = pod["metadata"]["name"]
            text = kube.request("GET", f"/api/v1/namespaces/{ns}/pods/{pod_name}/log"
                                       f"?tailLines={lines}", raw=True)
            log(f"--- last {lines} lines of driver {pod_name} ---")
            print(text, flush=True)
    except (KubeError, OSError, KeyError) as e:
        log(f"(driver log unavailable: {e})")


def wait(kube, ns, name, poll, timeout, sleep=time.sleep, clock=time.monotonic):
    """Poll until finished. Returns (succeeded, state, message)."""
    start, seen, last = clock(), 0, None
    while True:
        try:
            status = kube.request("GET", apps_path(ns, name)).get("status") or {}
        except KubeError as e:
            if e.status != 404:
                raise
            if last and last[0]:
                return last[1], last[2], last[3]
            return False, "Deleted", "SparkApplication was deleted before it finished"
        history = transitions(status)
        for entry in history[seen:]:
            log(f"state {entry.get('currentStateSummary')}"
                f" @ {entry.get('lastTransitionTime', '?')}"
                + (f": {entry['message']}" if entry.get("message") else ""))
        seen = max(seen, len(history))
        last = outcome(status)
        if last[0]:
            return last[1], last[2], last[3]
        if timeout and clock() - start > timeout:
            return False, "TimedOut", f"no terminal state after {timeout}s"
        sleep(poll)


def load_defaults(environ=None):
    """Platform defaults: SPARK_DEFAULTS_JSON (env, from the ConfigMap via
    configMapKeyRef — works through templateRef, unlike volumes) or a file."""
    inline = env("SPARK_DEFAULTS_JSON", None, environ)
    if inline:
        return json.loads(inline)
    path = env("SPARK_DEFAULTS_FILE", "/etc/spark-platform/defaults.json", environ)
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    return {}


def submit(kube, environ=None):
    manifest = build_manifest(load_defaults(environ), environ)
    ns, name = manifest["metadata"]["namespace"], manifest["metadata"]["name"]
    write_output("app-name", name, environ)
    log("manifest:\n" + json.dumps(manifest, indent=2, sort_keys=True))

    def on_term(signum, _frame):
        log(f"signal {signum}: workflow stopped — deleting {ns}/{name}")
        delete(kube, ns, name)
        sys.exit(128 + signum)

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    create(kube, manifest)
    poll = int(env("POLL_SECONDS", "10", environ))
    timeout = int(env("TIMEOUT_SECONDS", "0", environ))
    ok, state, message = wait(kube, ns, name, poll, timeout)
    write_output("final-state", state, environ)
    if state == "TimedOut":
        delete(kube, ns, name)
    if ok:
        log(f"SparkApplication {ns}/{name} SUCCEEDED")
        return 0
    log(f"SparkApplication {ns}/{name} FAILED: {state} {message}".rstrip())
    driver_log_tail(kube, ns, name)
    log(f"inspect: kubectl -n {ns} get sparkapp {name} -o yaml  |  History Server UI")
    return 1


def cleanup(kube, environ=None):
    ns = env("SPARK_NAMESPACE", "spark", environ)
    wf = env("WORKFLOW_NAME", None, environ)
    if not wf:
        log("WORKFLOW_NAME unset — nothing to clean up")
        return 0
    selector = urllib.parse.quote(f"{WORKFLOW_LABEL}={wf}")
    apps = kube.request("GET", f"{apps_path(ns)}?labelSelector={selector}")
    for app in apps.get("items", []):
        finished, _, state, _ = outcome(app.get("status"))
        name = app["metadata"]["name"]
        if finished:
            log(f"{ns}/{name} already finished ({state}) — kept for debugging/TTL")
        else:
            log(f"{ns}/{name} still {state or 'pending'} — deleting")
            delete(kube, ns, name)
    return 0


def main(argv):
    mode = argv[1] if len(argv) > 1 else "submit"
    kube = Kube()
    if mode == "submit":
        return submit(kube)
    if mode == "cleanup":
        return cleanup(kube)
    raise SystemExit(f"unknown mode {mode!r} (submit|cleanup)")


if __name__ == "__main__":
    sys.exit(main(sys.argv))
