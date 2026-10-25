#!/usr/bin/env python3
"""kagent -> agentgateway egress proxy that injects kagent's OWN identity.

kagent agents reach MCP tools through the agentgateway East/West Gateway, which
requires a valid Keycloak JWT on every request (AgentgatewayPolicy keycloak-jwt,
mode Strict). kagent's RemoteMCPServer only supports STATIC headers, so it
cannot send a short-lived token itself. This proxy sits in between:

  agent / kagent controller --HTTP--> this proxy --HTTP + Bearer--> agentgateway

For every request it attaches a Keycloak client-credentials access token of
the `kagent` client (its service account carries realm roles such as
opensearch-rag-reader — granted by scripts/bootstrap/sync-keycloak-realm.sh),
cached until shortly before it expires. Any Authorization header sent by the
caller is DROPPED (callers can't pick an identity), only ALLOWED_PATH_PREFIXES
are forwarded, and responses are streamed chunk by chunk (MCP Streamable HTTP /
SSE). A 401 from upstream invalidates the cached token and retries once.

Standard library only (runs on the mirrored python:*-slim image).

Env:
  UPSTREAM_URL            agentgateway base URL
  TOKEN_URL               Keycloak token endpoint (in-cluster Service)
  TOKEN_FORWARDED_HOST    sent as X-Forwarded-Host (+ Proto https, Port 443) so
                          Keycloak (proxy-headers=xforwarded) stamps the PUBLIC
                          issuer, e.g. https://iam.local/realms/platform
  CLIENT_ID               Keycloak client id (default kagent)
  CLIENT_SECRET_FILE      file holding the client secret
  TOKEN_SCOPE             requested scope (default microprofile-jwt: realm roles
                          in the `groups` claim)
  ALLOWED_PATH_PREFIXES   comma-separated (default /mcp/)
  LISTEN_PORT             default 8080
  UPSTREAM_TIMEOUT        seconds (default 600)
"""

import base64
import http.client
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = urllib.parse.urlsplit(os.environ.get(
    "UPSTREAM_URL", "http://agentgateway.agentgateway.svc.cluster.local:8080"))
TOKEN_URL = os.environ.get(
    "TOKEN_URL", "http://keycloak-service.keycloak.svc.cluster.local:8080/realms/platform/protocol/openid-connect/token")
FORWARDED_HOST = os.environ.get("TOKEN_FORWARDED_HOST", "")
CLIENT_ID = os.environ.get("CLIENT_ID", "kagent")
CLIENT_SECRET_FILE = os.environ.get("CLIENT_SECRET_FILE", "/var/run/secrets/kagent-client/client-secret")
TOKEN_SCOPE = os.environ.get("TOKEN_SCOPE", "microprofile-jwt")
ALLOWED = tuple(p.strip() for p in os.environ.get("ALLOWED_PATH_PREFIXES", "/mcp/").split(",") if p.strip())
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "8080"))
UPSTREAM_TIMEOUT = float(os.environ.get("UPSTREAM_TIMEOUT", "600"))
REFRESH_SKEW = 30

HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
              "trailer", "trailers", "transfer-encoding", "upgrade", "host", "content-length"}


def log(msg: str) -> None:
    print(time.strftime("%Y-%m-%dT%H:%M:%S ") + msg, file=sys.stderr, flush=True)


class TokenError(Exception):
    pass


class TokenCache:
    def __init__(self):
        self._lock = threading.Lock()
        self._token, self._expires = None, 0.0

    def invalidate(self) -> None:
        with self._lock:
            self._token, self._expires = None, 0.0

    def get(self) -> str:
        with self._lock:
            if self._token and time.time() < self._expires - REFRESH_SKEW:
                return self._token
            self._token, self._expires = self._fetch()
            return self._token

    @staticmethod
    def _fetch():
        try:
            with open(CLIENT_SECRET_FILE, encoding="utf-8") as fh:
                secret = fh.read().strip()
        except OSError as exc:
            raise TokenError(f"cannot read client secret: {exc}") from exc
        form = {"grant_type": "client_credentials"}
        if TOKEN_SCOPE:
            form["scope"] = TOKEN_SCOPE
        req = urllib.request.Request(TOKEN_URL, data=urllib.parse.urlencode(form).encode(), method="POST")
        basic = base64.b64encode(f"{urllib.parse.quote(CLIENT_ID)}:{urllib.parse.quote(secret)}".encode()).decode()
        req.add_header("Authorization", f"Basic {basic}")
        req.add_header("Content-Type", "application/x-www-form-urlencoded")
        if FORWARDED_HOST:
            req.add_header("X-Forwarded-Host", FORWARDED_HOST)
            req.add_header("X-Forwarded-Proto", "https")
            req.add_header("X-Forwarded-Port", "443")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = json.loads(resp.read())
        except urllib.error.HTTPError as err:
            detail = err.read().decode(errors="replace")[:300]
            # e.g. unauthorized_client: the service account is not enabled yet
            # (run scripts/bootstrap/sync-keycloak-realm.sh <env>).
            raise TokenError(f"token endpoint HTTP {err.code}: {detail}") from err
        except (urllib.error.URLError, OSError, ValueError) as exc:
            raise TokenError(f"token endpoint unreachable: {exc}") from exc
        token = body.get("access_token")
        if not token:
            raise TokenError("token endpoint returned no access_token")
        expires = time.time() + float(body.get("expires_in", 60))
        log(f"obtained token for client {CLIENT_ID} (expires in {int(expires - time.time())}s)")
        return token, expires


TOKENS = TokenCache()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "kagent-agentgateway-egress"

    def log_message(self, fmt, *args):
        pass

    def _reply(self, status: int, payload: dict) -> None:
        raw = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _read_body(self) -> bytes:
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            chunks = []
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip() or b"0", 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return b"".join(chunks)
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def _upstream(self, body: bytes, token: str):
        cls = http.client.HTTPSConnection if UPSTREAM.scheme == "https" else http.client.HTTPConnection
        conn = cls(UPSTREAM.hostname, UPSTREAM.port, timeout=UPSTREAM_TIMEOUT)
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP and k.lower() != "authorization"}
        headers["Authorization"] = f"Bearer {token}"
        headers["Content-Length"] = str(len(body))
        conn.request(self.command, (UPSTREAM.path.rstrip("/") + self.path), body=body, headers=headers)
        return conn, conn.getresponse()

    def _proxy(self) -> None:
        if self.path in ("/healthz", "/readyz") and self.command == "GET":
            self._reply(200, {"status": "ok"})
            return
        if not self.path.startswith(ALLOWED):
            self._reply(403, {"error": f"path not allowed by kagent-agentgateway-egress (allowed: {', '.join(ALLOWED)})"})
            log(f"{self.command} {self.path} -> 403 (path)")
            return
        body = self._read_body()
        try:
            conn, resp = self._upstream(body, TOKENS.get())
            if resp.status == 401:
                resp.read()
                conn.close()
                TOKENS.invalidate()
                conn, resp = self._upstream(body, TOKENS.get())
        except TokenError as exc:
            log(f"{self.command} {self.path} -> 502 ({exc})")
            self._reply(502, {"error": f"could not obtain a Keycloak token for {CLIENT_ID}: {exc}"})
            return
        except (OSError, http.client.HTTPException) as exc:
            log(f"{self.command} {self.path} -> 502 (upstream: {exc})")
            self._reply(502, {"error": f"agentgateway unreachable: {exc}"})
            return
        try:
            self._relay(resp)
        finally:
            conn.close()
        log(f"{self.command} {self.path} -> {resp.status}")

    def _relay(self, resp) -> None:
        length = resp.getheader("Content-Length")
        self.send_response(resp.status, resp.reason)
        for key, value in resp.getheaders():
            if key.lower() not in HOP_BY_HOP:
                self.send_header(key, value)
        if length is not None:
            self.send_header("Content-Length", length)
        elif self.command != "HEAD" and resp.status not in (204, 304):
            self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        if self.command == "HEAD" or resp.status in (204, 304):
            return
        chunked = length is None
        try:
            while True:
                data = resp.read1(65536)
                if not data:
                    break
                if chunked:
                    self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                else:
                    self.wfile.write(data)
                self.wfile.flush()
            if chunked:
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = _proxy


def main() -> None:
    server = ThreadingHTTPServer(("0.0.0.0", LISTEN_PORT), Handler)
    server.daemon_threads = True
    log(f"listening on :{LISTEN_PORT} -> {UPSTREAM.geturl()} as Keycloak client {CLIENT_ID} "
        f"(paths: {', '.join(ALLOWED)})")
    server.serve_forever()


if __name__ == "__main__":
    main()
