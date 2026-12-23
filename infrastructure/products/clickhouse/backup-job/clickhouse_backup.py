#!/usr/bin/env python3
"""ClickHouse backups in S3: the scheduled backup, restores and the restore drill.

ClickHouse writes and reads the backups itself (BACKUP / RESTORE ... S3). This
script decides what to back up, records it, and deletes what has expired, which
ClickHouse can't. Commands (scripts/clickhouse/restore.sh runs them by hand):

  backup [database ...]     every `Replicated` database, or the named ones, then
                            delete expired backups
  list [database]           the backups in the bucket
  restore <database> [--backup NAME] [--as NEW_NAME]
  restore --all             every database in the bucket (after a lost cluster)
  drill <database> [--fresh]
                            restore into a scratch database, compare the row
                            counts on every replica, drop it again
  delete <database>         delete all backups of a database that no longer exists

Layout. A CHAIN is one full backup and the differential backups made after it:

  <database>/<chain>/full-<time>/...    written by ClickHouse
  <database>/<chain>/full-<time>.json   our manifest, written LAST: a backup
  <database>/<chain>/diff-<time>...     without one is incomplete and never used

Every differential backup is based on the chain's FULL backup, never on another
differential one, so a restore reads two backups at most. Chains expire as a
whole, so a backup never loses its base.

STREAMING TABLES (Kafka and similar engines, and the views that read from them)
are in the backup, but a copy of one would join the consumer group of the
original and take its messages. So a restore under another name leaves them out,
and a restore in place creates them last, after all the data.

KEEPERMAP TABLES keep their rows in Keeper, under a path that is part of the table's
definition. A copy would share the rows of the original, and ClickHouse refuses to
restore over them. So a restore under another name leaves these tables out too.

The name of the named collection is a secret (ADR 0009 "As built (C.3)"). It is
replaced in every log line and error.

Environment:
  CLICKHOUSE_URL, CLICKHOUSE_USER, CLICKHOUSE_PASSWORD, CA_FILE
  BACKUP_COLLECTION         named collection with the bucket and its credentials
  SERVER_CREDENTIALS (0)    1: the collection uses the servers' own cloud identity
  S3_URL                    https://<endpoint>/<bucket>, path-style
  S3_CA_FILE                empty: the public roots
  AWS_REGION, and AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY or EKS Pod Identity
  FULL_EVERY_DAYS (7)  KEEP_CHAINS (2)  WAIT_SECONDS (300)
"""
import argparse
import base64
import datetime as dt
import hashlib
import hmac
import http.client
import json
import os
import re
import socket
import ssl
import sys
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape

STAMP = "%Y%m%dT%H%M%SZ"
NAME = re.compile(r"^[A-Za-z0-9_-]+$")
SCRATCH = "restore_drill_"
STREAMING = {"Kafka", "RabbitMQ", "NATS", "S3Queue", "AzureQueue", "FileLog", "Kinesis"}
# Their data is in Keeper, at a path that a copy would share with the original.
SHARED = {"KeeperMap"}
# A backup without a manifest may still be running; after this it is a failed one.
ABANDONED = dt.timedelta(hours=24)
# Every upload buffers its parts in the server's memory: up to backup_threads (server
# configuration) x this x 16 MiB. ClickHouse's default of 20 took a 1.5 GiB server's
# whole memory, and every other query failed until the backup ended.
TRANSFER = {"s3_max_inflight_parts_for_one_file": 4}


class BackupError(Exception):
    pass


def now():
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)


def parse_stamp(text):
    return dt.datetime.strptime(text, STAMP).replace(tzinfo=dt.timezone.utc)


def ident(name):
    if not NAME.match(name):
        raise BackupError(f"unsupported name {name!r}: use letters, digits, _ and -")
    return f"`{name}`"


def table_ident(name):
    return "`" + name.replace("\\", "\\\\").replace("`", "\\`") + "`"


def literal(value):
    return "'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"


# --- S3 ----------------------------------------------------------------------

class S3:
    """The few S3 calls we need, signed with AWS Signature Version 4."""

    def __init__(self, url, region, credentials, ca_file=None):
        parts = urllib.parse.urlsplit(url)
        self.host, self.base = parts.netloc, parts.path.rstrip("/")
        self.region, self.credentials = region, credentials
        self.context = ssl.create_default_context(cafile=ca_file or None)
        self.conn = None

    def sign(self, method, key, query, body, headers, when):
        """Returns the request path and the signed headers."""
        access, secret, token = self.credentials()
        amz_date, day = when.strftime(STAMP), when.strftime("%Y%m%d")
        path = urllib.parse.quote(f"{self.base}/{key}" if key else self.base or "/", safe="/-_.~")
        pairs = sorted((urllib.parse.quote(k, safe="-_.~"), urllib.parse.quote(v, safe="-_.~"))
                       for k, v in query.items())
        canonical_query = "&".join(f"{k}={v}" for k, v in pairs)
        payload = hashlib.sha256(body).hexdigest()
        signed = {"host": self.host, "x-amz-content-sha256": payload, "x-amz-date": amz_date,
                  **{k.lower(): v for k, v in headers.items()}}
        if token:
            signed["x-amz-security-token"] = token
        names = ";".join(sorted(signed))
        request = "\n".join([method, path, canonical_query,
                             *(f"{k}:{signed[k]}" for k in sorted(signed)), "", names, payload])
        scope = f"{day}/{self.region}/s3/aws4_request"
        to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(request.encode()).hexdigest()])
        k = f"AWS4{secret}".encode()
        for part in (day, self.region, "s3", "aws4_request"):
            k = hmac.new(k, part.encode(), hashlib.sha256).digest()
        signature = hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest()
        signed["authorization"] = (f"AWS4-HMAC-SHA256 Credential={access}/{scope}, "
                                   f"SignedHeaders={names}, Signature={signature}")
        return path + (f"?{canonical_query}" if canonical_query else ""), signed

    def request(self, method, key="", query=None, body=b"", headers=None):
        for attempt in range(4):
            path, signed = self.sign(method, key, query or {}, body, headers or {}, now())
            try:
                if self.conn is None:
                    self.conn = http.client.HTTPSConnection(self.host, timeout=60, context=self.context)
                self.conn.request(method, path, body=body, headers=signed)
                resp = self.conn.getresponse()
                data = resp.read()
            except (OSError, http.client.HTTPException) as e:
                self.conn = None
                error = str(e)
            else:
                if resp.status < 300:
                    return data
                error = f"HTTP {resp.status} {data.decode(errors='replace')[:500]}"
                if resp.status < 500 and resp.status != 429:
                    break
            time.sleep(2 ** attempt)
        raise BackupError(f"S3 {method} {key or query}: {error}")

    def list(self, prefix, delimiter=""):
        """(keys, common prefixes) below prefix."""
        keys, prefixes, token = [], [], None
        while True:
            query = {"list-type": "2", "prefix": prefix}
            if delimiter:
                query["delimiter"] = delimiter
            if token:
                query["continuation-token"] = token
            root = ET.fromstring(self.request("GET", query=query))
            ns = root.tag.partition("}")[0] + "}" if root.tag.startswith("{") else ""
            keys += [e.text for e in root.iterfind(f"{ns}Contents/{ns}Key")]
            prefixes += [e.text for e in root.iterfind(f"{ns}CommonPrefixes/{ns}Prefix")]
            if root.findtext(f"{ns}IsTruncated") != "true":
                return keys, prefixes
            token = root.findtext(f"{ns}NextContinuationToken")

    def get(self, key):
        return self.request("GET", key)

    def put(self, key, body):
        self.request("PUT", key, body=body)

    def delete(self, keys):
        for i in range(0, len(keys), 1000):
            objects = "".join(f"<Object><Key>{escape(k)}</Key></Object>" for k in keys[i:i + 1000])
            body = f"<Delete><Quiet>true</Quiet>{objects}</Delete>".encode()
            md5 = base64.b64encode(hashlib.md5(body).digest()).decode()
            data = self.request("POST", query={"delete": ""}, body=body, headers={"Content-MD5": md5})
            if b"<Error>" in data:
                raise BackupError(f"S3 delete: {data.decode(errors='replace')[:500]}")


def aws_credentials(env):
    """Static keys (kind), or the EKS Pod Identity agent, asked again before they expire."""
    if env.get("AWS_ACCESS_KEY_ID"):
        static = env["AWS_ACCESS_KEY_ID"], env["AWS_SECRET_ACCESS_KEY"], env.get("AWS_SESSION_TOKEN", "")
        return lambda: static
    url, token_file = env.get("AWS_CONTAINER_CREDENTIALS_FULL_URI"), env.get("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE")
    if not url or not token_file:
        raise BackupError("no S3 credentials: neither AWS_ACCESS_KEY_ID nor EKS Pod Identity")
    cache = {}

    def fetch():
        if not cache or cache["until"] - now() < dt.timedelta(minutes=5):
            with open(token_file) as f:
                req = urllib.request.Request(url, headers={"Authorization": f.read().strip()})
            with urllib.request.urlopen(req, timeout=10) as resp:
                c = json.load(resp)
            cache.update(value=(c["AccessKeyId"], c["SecretAccessKey"], c["Token"]),
                         until=dt.datetime.fromisoformat(c["Expiration"].replace("Z", "+00:00")))
        return cache["value"]
    return fetch


# --- ClickHouse --------------------------------------------------------------

class KeepAliveConnection(http.client.HTTPSConnection):
    """A BACKUP can be silent for a long time; keep the connection known to the network."""

    def connect(self):
        super().connect()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 60)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 30)


class ClickHouse:
    def __init__(self, url, user, password, ca_file=None, settings=None):
        # Without wait_end_of_query a failing statement can still return 200.
        self.params = {"wait_end_of_query": 1, "distributed_ddl_task_timeout": 300,
                       "distributed_ddl_output_mode": "throw", **(settings or {})}
        self.host = urllib.parse.urlsplit(url).netloc
        self.headers = {"X-ClickHouse-User": user, "X-ClickHouse-Key": password}
        self.context = ssl.create_default_context(cafile=ca_file or None)

    def run(self, sql, timeout=120):
        conn = KeepAliveConnection(self.host, timeout=timeout, context=self.context)
        try:
            conn.request("POST", "/?" + urllib.parse.urlencode(self.params), body=sql.encode(), headers=self.headers)
            resp = conn.getresponse()
            data = resp.read().decode(errors="replace")
        finally:
            conn.close()
        if resp.status != 200:
            raise BackupError(data.strip()[:2000])
        return data

    def rows(self, sql, timeout=120):
        return [json.loads(line) for line in self.run(sql + " FORMAT JSONEachRow", timeout).splitlines() if line]


# --- Backups -----------------------------------------------------------------

def replayable(tables):
    """The tables that a restore may create at once, and the streaming ones."""
    return ([t for t in tables if not t["streaming"]], [t for t in tables if t["streaming"]])


def expired(chains, keep, when):
    """What to delete of one database: (chain, backup), or (chain, None) for a whole chain.

    chains: {chain: {backup: manifest or None}}.
    """
    out = []
    complete = [c for c in sorted(chains, reverse=True) if chains[c].get(f"full-{c}")]
    kept = set(complete[:keep])
    for chain in sorted(chains):
        if chain in kept:
            out += [(chain, b) for b, m in sorted(chains[chain].items())
                    if not m and when - parse_stamp(b.split("-", 1)[1]) > ABANDONED]
        elif chain in complete or all(when - parse_stamp(b.split("-", 1)[1]) > ABANDONED for b in chains[chain]):
            out.append((chain, None))
    return out


class Backups:
    def __init__(self, server, s3, collection, full_every_days=7, keep_chains=2, clock=now, long_timeout=6 * 3600):
        self.server, self.s3, self.collection = server, s3, collection
        self.full_every, self.keep = dt.timedelta(days=full_every_days), keep_chains
        self.clock, self.long_timeout = clock, long_timeout
        if self.keep < 1:
            raise BackupError("KEEP_CHAINS must be 1 or more")

    def log(self, msg):
        print(f"[clickhouse-backup] {self.redact(msg)}", flush=True)

    def redact(self, text):
        return str(text).replace(self.collection, "backups_***")

    def location(self, database, chain, backup):
        # An identifier: ClickHouse takes a quoted name for a URL.
        return f"S3({ident(self.collection)}, {literal(f'{database}/{chain}/{backup}')})"

    def wait(self, seconds):
        deadline = time.monotonic() + seconds
        while True:
            try:
                return self.server.run("SELECT 1", timeout=10)
            except (BackupError, OSError, http.client.HTTPException) as e:
                if time.monotonic() >= deadline:
                    raise BackupError(f"no login within {seconds}s: {e}") from None
                self.log(f"waiting for the server: {str(e)[:200]}")
                time.sleep(5)

    # What exists.
    def databases(self):
        return [r["name"] for r in self.server.rows(
            "SELECT name FROM system.databases WHERE engine = 'Replicated' ORDER BY name")]

    def tables(self, database):
        rows = self.server.rows(
            "SELECT name, engine, total_rows AS rows, dependencies_table AS views FROM system.tables "
            f"WHERE database = {literal(database)} AND NOT is_temporary ORDER BY name")
        fed = {v for r in rows if r["engine"] in STREAMING for v in r["views"]}
        return [{"name": r["name"], "engine": r["engine"],
                 "rows": int(r["rows"]) if r["rows"] is not None and r["engine"].endswith("MergeTree") else None,
                 "streaming": r["engine"] in STREAMING or r["name"] in fed} for r in rows]

    def stored_databases(self):
        return sorted(p.rstrip("/") for p in self.s3.list("", "/")[1])

    def chains(self, database):
        out = {}
        for prefix in self.s3.list(f"{database}/", "/")[1]:
            chain = prefix.split("/")[-2]
            keys, dirs = self.s3.list(prefix, "/")
            backups = {d.split("/")[-2]: None for d in dirs}
            for key in keys:
                name = key.rsplit("/", 1)[1]
                if name.endswith(".json"):
                    backups[name[:-5]] = json.loads(self.s3.get(key))
            out[chain] = backups
        return out

    def newest(self, database, name=None):
        """(chain, backup, manifest) of the newest complete backup, or of the named one."""
        found = [(c, b, m) for c, backups in self.chains(database).items() if backups.get(f"full-{c}")
                 for b, m in backups.items() if m and name in (None, b)]
        if not found:
            raise BackupError(f"no complete backup {name or ''} of {database}".replace("  ", " "))
        return max(found, key=lambda f: f[1].split("-", 1)[1])

    # backup
    def backup(self, database):
        when = self.clock()
        full = [c for c, b in self.chains(database).items() if b.get(f"full-{c}")]
        # Half a day of slack: the daily run never starts at exactly the same second.
        base = max(full, default=None)
        if base and when - parse_stamp(base) < self.full_every - dt.timedelta(hours=12):
            try:
                return self.create(database, base, f"diff-{when.strftime(STAMP)}", when)
            except BackupError as e:
                self.log(f"{database}: the differential backup failed, trying a full one: {e}")
                when = self.clock()
        chain = when.strftime(STAMP)
        return self.create(database, chain, f"full-{chain}", when)

    def create(self, database, chain, backup, when):
        base = None if backup == f"full-{chain}" else f"full-{chain}"
        before = self.tables(database)
        settings = f" SETTINGS base_backup = {self.location(database, chain, base)}" if base else ""
        result = self.server.rows(f"BACKUP DATABASE {ident(database)} ON CLUSTER default "
                                  f"TO {self.location(database, chain, backup)}{settings}", self.long_timeout)
        if [r.get("status") for r in result] != ["BACKUP_CREATED"]:
            raise BackupError(f"{database}: BACKUP returned {result}")
        after = {t["name"]: t["rows"] for t in self.tables(database)}
        tables = [{**t, "rows": sorted([t["rows"], after.get(t["name"]) or 0])} if t["rows"] is not None else t
                  for t in before]
        manifest = {"database": database, "chain": chain, "backup": backup, "base": base,
                    "started": when.isoformat(), "finished": self.clock().isoformat(), "tables": tables}
        self.s3.put(f"{database}/{chain}/{backup}.json", json.dumps(manifest, indent=1).encode())
        self.log(f"{database}: {backup} complete ({len(tables)} tables"
                 f"{f', based on {base}' if base else ''})")
        return manifest

    def prune(self, database):
        for chain, backup in expired(self.chains(database), self.keep, self.clock()):
            self.remove(f"{database}/{chain}/{backup}" if backup else f"{database}/{chain}/")

    def remove(self, prefix):
        # `<backup>/` and `<backup>.json`, not another backup that starts the same.
        keys = self.s3.list(prefix)[0] if prefix.endswith("/") else (
            self.s3.list(f"{prefix}/")[0] + [k for k in self.s3.list(f"{prefix}.json")[0]])
        # Manifests first: an interrupted delete leaves an incomplete backup, not a broken one.
        keys.sort(key=lambda k: not k.endswith(".json"))
        self.s3.delete(keys)
        self.log(f"deleted {prefix} ({len(keys)} objects)")

    def backup_all(self, names):
        existing = self.databases()
        missing = sorted(set(names) - set(existing))
        failed = [(n, "no such Replicated database") for n in missing]
        for database in names or existing:
            if database in missing or database.startswith(SCRATCH):
                continue
            try:
                self.backup(database)
                self.prune(database)
            except (BackupError, OSError, http.client.HTTPException) as e:
                failed.append((database, e))
        for database in sorted(set(self.stored_databases()) - set(existing)):
            self.log(f"WARNING: {database} no longer exists, but its backups do. "
                     f"Delete them with: restore.sh delete {database}")
        for database, e in failed:
            self.log(f"FAILED {database}: {e}")
        return 1 if failed else 0

    # restore
    def restore(self, database, name=None, target=None):
        chain, backup, manifest = self.newest(database, name)
        plain, streaming = replayable(manifest["tables"])
        existing = {r["name"] for r in self.server.rows("SELECT name FROM system.databases")}
        if target and target in existing:
            raise BackupError(f"database {target} exists already")
        if not target and database in existing:
            present = [t["name"] for t in self.tables(database)]
            if present:
                raise BackupError(f"database {database} exists and has tables ({', '.join(present[:5])}). Restore it "
                                  "under another name (--as) and copy what you need, or drop its tables first")
        source = f"FROM {self.location(database, chain, backup)}"
        if manifest["base"]:
            # Explicit: the backup itself names its base by the collection's old name.
            source += f" SETTINGS base_backup = {self.location(database, chain, manifest['base'])}"
        self.log(f"restoring {database} from {backup}{f' as {target}' if target else ''}")
        renamed = f" AS {ident(target)}" if target else ""
        shared = [t for t in plain if t["engine"] in SHARED] if target else []
        left_out = sorted(streaming + shared, key=lambda t: t["name"])
        without = (" EXCEPT TABLES " + ", ".join(f"{ident(database)}.{table_ident(t['name'])}" for t in left_out)
                   if left_out else "")
        self.run_restore(f"DATABASE {ident(database)}{renamed}{without} ON CLUSTER default {source}")
        if streaming and target:
            self.log("left out (they would take messages from the originals): "
                     + ", ".join(t["name"] for t in streaming))
        if shared:
            self.log("left out (they would share the originals' rows in Keeper): "
                     + ", ".join(t["name"] for t in shared))
        if streaming and not target:
            # The source tables first, then the views, which start the consumption.
            for t in sorted(streaming, key=lambda t: t["engine"] not in STREAMING):
                self.run_restore(f"TABLE {ident(database)}.{table_ident(t['name'])} ON CLUSTER default {source}")
            self.log("streaming tables created last: " + ", ".join(t["name"] for t in streaming))
        self.log(f"restored {len(plain) - len(shared) + (0 if target else len(streaming))} tables")
        return manifest

    def run_restore(self, what):
        result = self.server.rows(f"RESTORE {what}", self.long_timeout)
        if [r.get("status") for r in result] != ["RESTORED"]:
            raise BackupError(f"RESTORE returned {result}")

    def restore_all(self):
        failed = []
        for database in self.stored_databases():
            try:
                self.restore(database)
            except (BackupError, OSError, http.client.HTTPException) as e:
                self.log(f"FAILED {database}: {e}")
                failed.append(database)
        return 1 if failed else 0

    def drill(self, database, fresh=False):
        name = self.backup(database)["backup"] if fresh else None
        scratch = f"{SCRATCH}{self.clock().strftime(STAMP).lower()}"
        wrong = 0
        try:
            manifest = self.restore(database, name, scratch)
            # Not system.clusters: the database `default` adds a second cluster of that name.
            replicas = int(self.server.rows(
                "SELECT uniqExact(hostName()) AS n FROM clusterAllReplicas('default', system.one)")[0]["n"])
            for t in replayable(manifest["tables"])[0]:
                if t["rows"] is None:
                    continue
                table = f"{ident(scratch)}.{table_ident(t['name'])}"
                if t["engine"].startswith("Replicated"):
                    self.server.run(f"SYSTEM SYNC REPLICA ON CLUSTER default {table}", self.long_timeout)
                counts = [int(r["n"]) for r in self.server.rows(
                    f"SELECT hostName() AS h, count() AS n FROM clusterAllReplicas('default', {table}) "
                    "GROUP BY h ORDER BY h", self.long_timeout)]
                counts += [0] * (replicas - len(counts))  # an empty table gives no row
                low, high = t["rows"]
                good = all(low <= n <= high for n in counts)
                wrong += not good
                self.log(f"{'ok  ' if good else 'FAIL'} {t['name']}: {low if low == high else f'{low}..{high}'} rows "
                         f"when backed up, {counts} on the replicas after the restore")
        finally:
            self.server.run(f"DROP DATABASE IF EXISTS {ident(scratch)} ON CLUSTER default SYNC", 900)
        self.log(f"drill of {manifest['backup']} of {database}: {'FAILED' if wrong else 'PASSED'}")
        return 1 if wrong else 0

    def show(self, database=None):
        for db in [database] if database else self.stored_databases():
            for chain, backups in sorted(self.chains(db).items()):
                for backup, m in sorted(backups.items(), key=lambda b: b[0].split("-", 1)[1]):
                    rows = sum(t["rows"][1] for t in m["tables"] if t["rows"]) if m else 0
                    print(f"{db}\t{backup}\t" + (f"{len(m['tables'])} tables, {rows} rows" if m else "INCOMPLETE"))
        return 0

    def forget(self, database):
        if database in self.databases():
            raise BackupError(f"database {database} still exists")
        self.remove(f"{database}/")
        return 0


def arguments(argv):
    p = argparse.ArgumentParser(prog="clickhouse-backup")
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("backup").add_argument("databases", nargs="*")
    sub.add_parser("list").add_argument("database", nargs="?")
    r = sub.add_parser("restore")
    r.add_argument("database", nargs="?")
    r.add_argument("--all", action="store_true")
    r.add_argument("--backup")
    r.add_argument("--as", dest="target")
    d = sub.add_parser("drill")
    d.add_argument("database")
    d.add_argument("--fresh", action="store_true")
    sub.add_parser("delete").add_argument("database")
    a = p.parse_args(argv)
    if a.command == "restore" and (a.all == bool(a.database) or a.all and (a.backup or a.target)):
        p.error("restore needs a database, or --all alone")
    for name in (*getattr(a, "databases", []), getattr(a, "database", None), getattr(a, "target", None)):
        if name is not None:
            ident(name)
    return a


def main():
    env = os.environ
    b = None
    try:
        a = arguments(sys.argv[1:])
        settings = dict(TRANSFER)
        if env.get("SERVER_CREDENTIALS") == "1":
            settings["s3_allow_server_credentials_in_user_queries"] = 1
        server = ClickHouse(env["CLICKHOUSE_URL"], env["CLICKHOUSE_USER"], env["CLICKHOUSE_PASSWORD"],
                            env.get("CA_FILE"), settings)
        s3 = S3(env["S3_URL"], env.get("AWS_REGION", "us-east-1"), aws_credentials(env), env.get("S3_CA_FILE"))
        b = Backups(server, s3, env["BACKUP_COLLECTION"], int(env.get("FULL_EVERY_DAYS", "7")),
                    int(env.get("KEEP_CHAINS", "2")))
        if a.command != "list":
            b.wait(int(env.get("WAIT_SECONDS", "300")))
        if a.command == "backup":
            return b.backup_all(a.databases)
        if a.command == "list":
            return b.show(a.database)
        if a.command == "restore":
            if a.all:
                return b.restore_all()
            b.restore(a.database, a.backup, a.target)
            return 0
        if a.command == "drill":
            return b.drill(a.database, a.fresh)
        return b.forget(a.database)
    except (BackupError, OSError, http.client.HTTPException) as e:
        print(f"[clickhouse-backup] FAILED: {b.redact(e) if b else e}", flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
