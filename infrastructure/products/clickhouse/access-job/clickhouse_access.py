#!/usr/bin/env python3
"""Idempotent ClickHouse access control as code: runs the SQL files in Git.

Reads every *.sql file in SQL_DIR in name order and runs its statements one at a
time as platform_admin over HTTPS. It adds nothing to the SQL, so the files are
the whole truth. The statements have to be safe to repeat (tests/ checks the
payload of every environment):

  * CREATE ... IF NOT EXISTS, then ALTER for everything that may change;
  * a role's privileges are one GRANT ... WITH REPLACE OPTION, so a privilege
    removed from Git is revoked;
  * a user or role removed from Git stays until a statement drops it. The run
    logs a WARNING for each one that exists but isn't in the files.

`${secret:<name>}` inside a quoted literal becomes the content of
SECRETS_DIR/<name>, escaped for SQL. Log lines and errors show the placeholder,
never the value. Every file is parsed and every secret resolved before the first
statement runs.

Environment:
  CLICKHOUSE_URL (https://clickhouse.clickhouse.svc.cluster.local:8443)
      Several addresses, separated by spaces: every statement runs on each of
      them. For SQL with a secret that would otherwise need ON CLUSTER, which
      stores the statement in Keeper in plaintext.
  CLICKHOUSE_USER, CLICKHOUSE_PASSWORD
  CA_FILE (/ca/ca.crt)  SQL_DIR (/sql)  SECRETS_DIR (/secrets)
  WAIT_SECONDS (300)  time to wait for the server to accept the login
"""
import os
import pathlib
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PLACEHOLDER = re.compile(r"\$\{secret:([A-Za-z0-9._-]+)\}")
CREATED = re.compile(r"^\s*CREATE\s+(USER|ROLE)\s+(?:IF\s+NOT\s+EXISTS\s+)?[`\"]?([\w.-]+)[`\"]?", re.I)
# Unknown settings profile, user or role; role not granted. Each connection may reach
# another server, which learns about a new user or role from Keeper a moment later.
NOT_THERE_YET = re.compile(r"^Code: (180|192|511|512)\.")
RETRIES = 20


class AccessError(Exception):
    pass


def log(msg):
    print(f"[clickhouse-access] {msg}", flush=True)


def split_statements(text):
    """Split at ';' outside quotes; drop comments and empty statements."""
    out, buf, i, quote = [], [], 0, None
    while i < len(text):
        c = text[i]
        if quote:
            buf.append(c)
            if c == "\\" and i + 1 < len(text):
                buf.append(text[i + 1])
                i += 1
            elif c == quote:
                quote = None
        elif c in "'\"`":
            quote = c
            buf.append(c)
        elif text.startswith("--", i):
            end = text.find("\n", i)
            i = len(text) if end < 0 else end
            continue
        elif text.startswith("/*", i):
            end = text.find("*/", i)
            if end < 0:
                raise AccessError("unterminated /* comment")
            i = end + 2
            continue
        elif c == ";":
            out.append("".join(buf).strip())
            buf = []
        else:
            buf.append(c)
        i += 1
    if quote:
        raise AccessError(f"unterminated {quote} quote")
    out.append("".join(buf).strip())
    return [s for s in out if s]


def sql_escape(value):
    return value.replace("\\", "\\\\").replace("'", "\\'")


def load_statements(sql_dir):
    files = sorted(pathlib.Path(sql_dir).glob("*.sql"))
    if not files:
        raise AccessError(f"no .sql files in {sql_dir}")
    statements = []
    for f in files:
        try:
            statements += [(f.name, s) for s in split_statements(f.read_text())]
        except AccessError as e:
            raise AccessError(f"{f.name}: {e}") from None
    return statements


def load_secrets(statements, secrets_dir):
    secrets = {}
    for name, stmt in statements:
        for key in PLACEHOLDER.findall(stmt):
            path = pathlib.Path(secrets_dir) / key
            value = path.read_text().rstrip("\n") if path.is_file() else ""
            if not value:
                raise AccessError(f"{name}: secret {key!r} is missing or empty in {secrets_dir}")
            secrets[key] = value
    return secrets


def render(stmt, secrets):
    return PLACEHOLDER.sub(lambda m: sql_escape(secrets[m.group(1)]), stmt)


def redact(text, secrets):
    for key, value in secrets.items():
        for form in (sql_escape(value), value):
            text = text.replace(form, "${secret:%s}" % key)
    return text


class ClickHouse:
    def __init__(self, url, user, password, ca_file=None, opener=None):
        # Without wait_end_of_query a failing ON CLUSTER statement still returns 200.
        params = {"wait_end_of_query": 1, "distributed_ddl_task_timeout": 120,
                  "distributed_ddl_output_mode": "throw"}
        self.url = f"{url.rstrip('/')}/?{urllib.parse.urlencode(params)}"
        self.headers = {"X-ClickHouse-User": user, "X-ClickHouse-Key": password,
                        "Content-Type": "text/plain; charset=utf-8"}
        if opener is None:
            ctx = ssl.create_default_context(cafile=ca_file)
            opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx)).open
        self.opener = opener

    def run(self, sql, timeout=180):
        req = urllib.request.Request(self.url, data=sql.encode(), method="POST", headers=self.headers)
        try:
            with self.opener(req, timeout=timeout) as resp:
                return resp.read().decode()
        except urllib.error.HTTPError as e:
            raise AccessError(e.read().decode(errors="replace").strip()[:2000]) from None

    def wait(self, seconds):
        deadline = time.monotonic() + seconds
        while True:
            try:
                self.run("SELECT 1", timeout=10)
                return
            except (AccessError, OSError) as e:
                if time.monotonic() >= deadline:
                    raise AccessError(f"no login within {seconds}s: {e}") from None
                log(f"waiting for the server: {str(e)[:200]}")
                time.sleep(5)


def summary(stmt):
    return " ".join(stmt.split())[:140]


def unmanaged(server, statements):
    """Users and roles in the replicated storage that the files don't create."""
    declared = {"USER": set(), "ROLE": set()}
    for _, stmt in statements:
        m = CREATED.match(stmt)
        if m:
            declared[m.group(1).upper()].add(m.group(2))
    if not any(declared.values()):
        return []  # these files don't manage users or roles
    found = []
    for kind, table in (("USER", "users"), ("ROLE", "roles")):
        names = server.run(f"SELECT name FROM system.{table} WHERE storage = 'replicated' "
                           "ORDER BY name FORMAT TabSeparatedRaw").split("\n")
        found += [(kind, n) for n in names if n and n not in declared[kind]]
    return found


def run_when_known(server, sql, delay):
    for attempt in range(RETRIES + 1):
        try:
            return server.run(sql)
        except AccessError as e:
            if attempt == RETRIES or not NOT_THERE_YET.match(str(e)):
                raise
            time.sleep(delay)


def apply(server, statements, secrets, delay=0.5):
    for name, stmt in statements:
        try:
            run_when_known(server, render(stmt, secrets), delay)
        except (AccessError, OSError) as e:
            raise AccessError(f"{name}: {summary(stmt)}\n  {redact(str(e), secrets)}") from None
        log(f"{name}: ok  {summary(stmt)}")
    extra = unmanaged(server, statements)
    for kind, name in extra:
        log(f"WARNING: {kind} {name} exists but isn't in Git (drop it with DROP {kind} IF EXISTS)")
    log(f"done: {len(statements)} statements, {len(extra)} unmanaged users or roles")


def main():
    env = os.environ
    try:
        statements = load_statements(env.get("SQL_DIR", "/sql"))
        secrets = load_secrets(statements, env.get("SECRETS_DIR", "/secrets"))
        for url in env.get("CLICKHOUSE_URL", "https://clickhouse.clickhouse.svc.cluster.local:8443").split():
            log(f"server {url}")
            server = ClickHouse(url, env["CLICKHOUSE_USER"], env["CLICKHOUSE_PASSWORD"],
                                env.get("CA_FILE", "/ca/ca.crt"))
            server.wait(int(env.get("WAIT_SECONDS", "300")))
            apply(server, statements, secrets)
    except AccessError as e:
        log(f"FAILED: {e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
