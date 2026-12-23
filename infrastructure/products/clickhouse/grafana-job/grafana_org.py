#!/usr/bin/env python3
"""Grafana's organization for ClickHouse: the organization, its data source, dashboards.

Grafana OSS can't limit a data source to a role: every member of an organization can
query all of its data sources. So ClickHouse gets its own organization, and Keycloak's
realm roles clickhouse-admin and clickhouse-user decide who is in it (org_mapping in
monitoring/stack-values.yaml).

This uses the API and not provisioning files, because Grafana doesn't start when a file
names an organization that doesn't exist yet. Every run sets the same state again, and
ends with a query through the data source, so a finished Job means that it works.

Environment:
  GRAFANA_URL, GRAFANA_USER, GRAFANA_PASSWORD   the local admin
  ORG_NAME (ClickHouse)
  CLICKHOUSE_HOST, CLICKHOUSE_USER, CLICKHOUSE_PASSWORD, CA_FILE
  DASHBOARDS_DIR (/dashboards)  WAIT_SECONDS (300)
"""
import base64
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

UID = "clickhouse"


class GrafanaError(Exception):
    pass


def log(msg):
    print(f"[clickhouse-grafana] {msg}", flush=True)


class Grafana:
    def __init__(self, url, user, password, opener=urllib.request.urlopen):
        self.url, self.opener, self.org = url.rstrip("/"), opener, None
        self.auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

    def call(self, method, path, body=None, allow=()):
        """The parsed answer, or None for a status in `allow`."""
        headers = {"Authorization": self.auth, "Content-Type": "application/json"}
        if self.org:
            headers["X-Grafana-Org-Id"] = str(self.org)
        req = urllib.request.Request(self.url + path, method=method, headers=headers,
                                     data=json.dumps(body).encode() if body is not None else None)
        try:
            with self.opener(req, timeout=60) as resp:
                return json.loads(resp.read() or b"{}")
        except urllib.error.HTTPError as e:
            if e.code in allow:
                return None
            raise GrafanaError(f"{method} {path}: HTTP {e.code} {e.read().decode(errors='replace')[:500]}") from None

    def wait(self, seconds):
        deadline = time.monotonic() + seconds
        while True:
            try:
                return self.call("GET", "/api/org")
            except (GrafanaError, OSError) as e:
                if time.monotonic() >= deadline:
                    raise GrafanaError(f"Grafana didn't accept the login within {seconds}s: {e}") from None
                log(f"waiting for Grafana: {str(e)[:200]}")
                time.sleep(5)


def ensure_org(grafana, name, admin):
    """Creates the organization if needed and works in it from here on."""
    found = grafana.call("GET", f"/api/orgs/name/{urllib.parse.quote(name)}", allow=(404,))
    if found:
        org = found["id"]
        # 409: a member already.
        grafana.call("POST", f"/api/orgs/{org}/users", {"loginOrEmail": admin, "role": "Admin"}, allow=(409,))
    else:
        org = grafana.call("POST", "/api/orgs", {"name": name})["orgId"]
    grafana.org = org
    log(f"organization {name}: {'exists' if found else 'created'} (id {org})")


def datasource(host, user, password, ca):
    return {"uid": UID, "name": "ClickHouse", "type": "grafana-clickhouse-datasource", "access": "proxy",
            "isDefault": True,
            "jsonData": {"host": host, "port": 9440, "protocol": "native", "secure": True,
                         "username": user, "tlsAuthWithCACert": True,
                         # The driver asks for 5 s more than this as max_execution_time, and
                         # the profile `reader` allows 60.
                         "dialTimeout": "10", "queryTimeout": "55"},
            "secureJsonData": {"password": password, "tlsCACert": ca}}


def ensure_datasource(grafana, wanted):
    if grafana.call("GET", f"/api/datasources/uid/{UID}", allow=(404,)):
        grafana.call("PUT", f"/api/datasources/uid/{UID}", wanted)
    else:
        grafana.call("POST", "/api/datasources", wanted)
    log("data source ClickHouse: set")


def ensure_dashboards(grafana, directory):
    for path in sorted(pathlib.Path(directory).glob("*.json")):
        dashboard = json.loads(path.read_text())
        dashboard["id"] = None
        grafana.call("POST", "/api/dashboards/db", {"dashboard": dashboard, "overwrite": True})
        log(f"dashboard {dashboard['title']}: set")


def check_query(grafana):
    answer = grafana.call("POST", "/api/ds/query", {"from": "now-1h", "to": "now", "queries": [{
        "refId": "A", "datasource": {"uid": UID}, "editorType": "sql", "format": 1,
        "rawSql": "SELECT currentUser() AS user"}]})
    try:
        user = answer["results"]["A"]["frames"][0]["data"]["values"][0][0]
    except (KeyError, IndexError):
        raise GrafanaError(f"the test query failed: {json.dumps(answer)[:500]}") from None
    log(f"a query through the data source runs as SQL user {user}")


def main():
    env = os.environ
    try:
        grafana = Grafana(env["GRAFANA_URL"], env["GRAFANA_USER"], env["GRAFANA_PASSWORD"])
        grafana.wait(int(env.get("WAIT_SECONDS", "300")))
        ensure_org(grafana, env.get("ORG_NAME", "ClickHouse"), env["GRAFANA_USER"])
        ensure_datasource(grafana, datasource(env["CLICKHOUSE_HOST"], env["CLICKHOUSE_USER"],
                                              env["CLICKHOUSE_PASSWORD"], pathlib.Path(env["CA_FILE"]).read_text()))
        ensure_dashboards(grafana, env.get("DASHBOARDS_DIR", "/dashboards"))
        check_query(grafana)
    except (GrafanaError, OSError) as e:
        log(f"FAILED: {e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
