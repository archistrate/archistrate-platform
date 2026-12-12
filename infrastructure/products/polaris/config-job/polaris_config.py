#!/usr/bin/env python3
"""Idempotent Apache Polaris configuration-as-code (management REST API v1).

Applies the environment's desired state (JSON payload, /config/polaris.json):

  catalogs        INTERNAL catalogs with storageConfigInfo + properties
                  (created, or updated in place when storage/properties drift)
  principalRoles  Polaris principal roles. Engines authenticate with Keycloak
                  tokens; Polaris maps the token's realm roles `polaris-<role>`
                  to PRINCIPAL_ROLE:<role> (values.yaml oidc.principalRolesMapper)
  principals      principals whose NAME equals the Keycloak `preferred_username`
                  claim (service accounts: service-account-<clientId>) + their
                  principal-role assignments
  catalogRoles    per-catalog roles, their privilege grants, and the principal
                  roles they are assigned to

Strictly ADDITIVE: nothing is revoked or deleted (removing an entry from the
payload leaves it in Polaris; revoke by hand or with a follow-up change). Every
call is read-then-write, so a re-run with an unchanged payload makes no changes.

Authentication: the bootstrapped ROOT principal (mixed auth mode — internal
token endpoint) from Secret polaris-root-credentials, mounted as env
POLARIS_ROOT_CLIENT_ID / POLARIS_ROOT_CLIENT_SECRET.

Environment:
  POLARIS_URL (http://polaris:8181)  POLARIS_REALM (POLARIS)
  POLARIS_CONFIG (/config/polaris.json)
  POLARIS_WAIT_SECONDS (300)  time to wait for the server to accept a token
"""
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


class PolarisError(Exception):
    def __init__(self, status, body):
        super().__init__(f"HTTP {status}: {body}")
        self.status = status


class Polaris:
    def __init__(self, url, realm, client_id, client_secret, opener=None):
        self.url = url.rstrip("/")
        self.realm = realm
        self.client_id = client_id
        self.client_secret = client_secret
        self.opener = opener or urllib.request.urlopen
        self.token = None

    def _send(self, method, path, body=None, form=None, auth=True):
        headers = {"Accept": "application/json", "Polaris-Realm": self.realm}
        data = None
        if form is not None:
            data = urllib.parse.urlencode(form).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        elif body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if auth:
            headers["Authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(self.url + path, data=data, method=method, headers=headers)
        try:
            with self.opener(req, timeout=30) as resp:
                text = resp.read().decode()
        except urllib.error.HTTPError as e:
            raise PolarisError(e.code, e.read().decode(errors="replace")) from None
        return json.loads(text) if text else {}

    def login(self):
        resp = self._send("POST", "/api/catalog/v1/oauth/tokens", auth=False, form={
            "grant_type": "client_credentials", "client_id": self.client_id,
            "client_secret": self.client_secret, "scope": "PRINCIPAL_ROLE:ALL"})
        self.token = resp["access_token"]

    def get(self, path):
        try:
            return self._send("GET", "/api/management/v1" + path)
        except PolarisError as e:
            if e.status == 404:
                return None
            raise

    def _write(self, method, path, body, attempts=5):
        # Two runs can overlap (Argo CD may start the Sync-hook Job twice).
        # Polaris then rejects a concurrent write to the same entity with a
        # RetryOnConcurrencyException that asks the caller to retry.
        for attempt in range(1, attempts + 1):
            try:
                return self._send(method, "/api/management/v1" + path, body)
            except PolarisError as e:
                if attempt == attempts or "RetryOnConcurrencyException" not in str(e):
                    raise
                time.sleep(0.5 * attempt)

    def post(self, path, body):
        return self._write("POST", path, body)

    def put(self, path, body):
        return self._write("PUT", path, body)

    def create(self, path, body):
        """POST a new entity; False if it already exists (a concurrent run won)."""
        try:
            self.post(path, body)
            return True
        except PolarisError as e:
            if e.status == 409 and "AlreadyExistsException" in str(e):
                return False
            raise


def q(name):
    return urllib.parse.quote(name, safe="")


def log(msg):
    print(f"[polaris-config] {msg}", flush=True)


def _norm_storage(cfg):
    cfg = dict(cfg or {})
    if "allowedLocations" in cfg:
        cfg["allowedLocations"] = sorted(cfg["allowedLocations"])
    return cfg


def storage_drift(desired, actual):
    """Only compare keys we declare (the server adds derived fields)."""
    want, have = _norm_storage(desired), _norm_storage(actual)
    return {k: v for k, v in want.items() if have.get(k) != v}


def ensure_catalog(api, spec):
    name = spec["name"]
    current = api.get(f"/catalogs/{q(name)}")
    if current is None:
        catalog = {"type": spec.get("type", "INTERNAL"), "name": name,
                   "properties": spec.get("properties", {}),
                   "storageConfigInfo": spec["storageConfigInfo"]}
        if api.create("/catalogs", {"catalog": catalog}):
            log(f"catalog {name}: created")
            return True
        log(f"catalog {name}: created concurrently by another run")
        return False
    props = current.get("properties") or {}
    prop_drift = {k: v for k, v in (spec.get("properties") or {}).items() if props.get(k) != v}
    stor_drift = storage_drift(spec["storageConfigInfo"], current.get("storageConfigInfo"))
    if not prop_drift and not stor_drift:
        log(f"catalog {name}: unchanged")
        return False
    update = {"currentEntityVersion": current["entityVersion"]}
    if prop_drift:
        update["properties"] = {**props, **prop_drift}
    if stor_drift:
        update["storageConfigInfo"] = spec["storageConfigInfo"]
    api.put(f"/catalogs/{q(name)}", update)
    log(f"catalog {name}: updated {sorted(prop_drift) + sorted(stor_drift)}")
    return True


def ensure_principal_role(api, name):
    if api.get(f"/principal-roles/{q(name)}") is not None:
        return False
    if not api.create("/principal-roles", {"principalRole": {"name": name}}):
        return False
    log(f"principal-role {name}: created")
    return True


def ensure_principal(api, spec):
    name, changed = spec["name"], False
    if api.get(f"/principals/{q(name)}") is None:
        # Credentials returned here are discarded: these principals authenticate
        # with Keycloak tokens (mixed/external auth), never Polaris secrets.
        if api.create("/principals", {"principal": {"name": name, "properties": spec.get("properties", {})},
                                      "credentialRotationRequired": False}):
            log(f"principal {name}: created")
            changed = True
    have = {r["name"] for r in (api.get(f"/principals/{q(name)}/principal-roles") or {}).get("roles", [])}
    for role in spec.get("principalRoles", []):
        if role not in have:
            api.put(f"/principals/{q(name)}/principal-roles", {"principalRole": {"name": role}})
            log(f"principal {name}: granted principal-role {role}")
            changed = True
    return changed


def grant_key(grant):
    return json.dumps({k: grant[k] for k in sorted(grant)}, sort_keys=True)


def ensure_catalog_role(api, spec):
    cat, name, changed = spec["catalog"], spec["name"], False
    base = f"/catalogs/{q(cat)}/catalog-roles"
    if api.get(f"{base}/{q(name)}") is None:
        if api.create(base, {"catalogRole": {"name": name}}):
            log(f"catalog-role {cat}/{name}: created")
            changed = True
    have = {grant_key(g) for g in (api.get(f"{base}/{q(name)}/grants") or {}).get("grants", [])}
    for grant in spec.get("grants", []):
        if grant_key(grant) not in have:
            api.put(f"{base}/{q(name)}/grants", {"grant": grant})
            log(f"catalog-role {cat}/{name}: granted {grant.get('privilege')} on {grant.get('type')}")
            changed = True
    for prole in spec.get("principalRoles", []):
        path = f"/principal-roles/{q(prole)}/catalog-roles/{q(cat)}"
        assigned = {r["name"] for r in (api.get(path) or {}).get("roles", [])}
        if name not in assigned:
            api.put(path, {"catalogRole": {"name": name}})
            log(f"principal-role {prole}: assigned catalog-role {cat}/{name}")
            changed = True
    return changed


def apply(api, config):
    changed = 0
    for spec in config.get("catalogs", []):
        changed += ensure_catalog(api, spec)
    for role in config.get("principalRoles", []):
        changed += ensure_principal_role(api, role)
    for spec in config.get("principals", []):
        changed += ensure_principal(api, spec)
    for spec in config.get("catalogRoles", []):
        changed += ensure_catalog_role(api, spec)
    return changed


def login_with_retry(api, wait_seconds, sleep=time.sleep):
    deadline = time.monotonic() + wait_seconds
    while True:
        try:
            api.login()
            return
        except (PolarisError, OSError) as e:
            if time.monotonic() >= deadline:
                raise
            log(f"waiting for Polaris ({e}) ...")
            sleep(5)


def main():
    with open(os.environ.get("POLARIS_CONFIG", "/config/polaris.json")) as f:
        config = json.load(f)
    api = Polaris(os.environ.get("POLARIS_URL", "http://polaris:8181"),
                  os.environ.get("POLARIS_REALM", "POLARIS"),
                  os.environ["POLARIS_ROOT_CLIENT_ID"], os.environ["POLARIS_ROOT_CLIENT_SECRET"])
    login_with_retry(api, int(os.environ.get("POLARIS_WAIT_SECONDS", "300")))
    changed = apply(api, config)
    log(f"done — {changed} change(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
