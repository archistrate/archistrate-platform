#!/usr/bin/env python3
"""Offline tests for egress_proxy.py (fake Keycloak token endpoint + fake
agentgateway). Checks identity injection, token caching/refresh on 401, the
path allow-list, error mapping and incremental (SSE) streaming.

  python3 -m unittest discover -s infrastructure/products/kagent/agentgateway-egress/tests -v
"""

import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
PROXY = os.path.join(HERE, "..", "egress_proxy.py")


class State:
    def __init__(self):
        self.token_calls = []
        self.upstream = []
        self.reject = set()
        self.token_status = 200


def start(handler_cls):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def fakes(state):
    class Token(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"])).decode()
            state.token_calls.append((dict(self.headers), body))
            if state.token_status != 200:
                raw = b'{"error":"unauthorized_client"}'
                self.send_response(state.token_status)
            else:
                raw = json.dumps({"access_token": f"tok-{len(state.token_calls)}", "expires_in": 300}).encode()
                self.send_response(200)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, *a):
            pass

    class Upstream(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _do(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            auth = self.headers.get("Authorization")
            state.upstream.append((self.command, self.path, auth, body, self.headers.get("X-Custom")))
            if auth in state.reject:
                self.send_response(401)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if self.path.endswith("/sse"):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for i in range(3):
                    data = f"data: event-{i}\n\n".encode()
                    self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                    self.wfile.flush()
                    time.sleep(0.5)
                self.wfile.write(b"0\r\n\r\n")
                return
            raw = json.dumps({"path": self.path, "echo": body.decode()}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        do_GET = do_POST = do_DELETE = _do

        def log_message(self, *a):
            pass

    return start(Token), start(Upstream)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class EgressProxyTest(unittest.TestCase):
    def setUp(self):
        self.state = State()
        self.token_srv, self.up_srv = fakes(self.state)
        self.secret = tempfile.NamedTemporaryFile("w", delete=False)
        self.secret.write("s3cret\n")
        self.secret.close()
        self.port = free_port()
        env = {**os.environ,
               "UPSTREAM_URL": f"http://127.0.0.1:{self.up_srv.server_port}",
               "TOKEN_URL": f"http://127.0.0.1:{self.token_srv.server_port}/realms/platform/protocol/openid-connect/token",
               "TOKEN_FORWARDED_HOST": "iam.local", "CLIENT_ID": "kagent",
               "CLIENT_SECRET_FILE": self.secret.name, "LISTEN_PORT": str(self.port)}
        self.proc = subprocess.Popen([sys.executable, PROXY], env=env, stderr=subprocess.PIPE, text=True)
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=0.1).close()
                break
            except OSError:
                time.sleep(0.05)

    def tearDown(self):
        self.proc.terminate()
        self.proc.wait(5)
        self.proc.stderr.close()
        for srv in (self.token_srv, self.up_srv):
            srv.shutdown()
            srv.server_close()
        os.unlink(self.secret.name)

    def request(self, method, path, body=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        data = resp.read()
        conn.close()
        return resp.status, data

    def test_injects_identity_and_caches_token(self):
        status, data = self.request("POST", "/mcp/opensearch", body=b'{"jsonrpc":"2.0"}',
                                    headers={"Authorization": "Bearer caller-chosen", "X-Custom": "kept",
                                             "Content-Type": "application/json"})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data)["echo"], '{"jsonrpc":"2.0"}')
        self.request("POST", "/mcp/opensearch", body=b"{}")
        self.assertEqual(len(self.state.token_calls), 1)
        method, path, auth, _, custom = self.state.upstream[0]
        self.assertEqual((method, path, auth, custom), ("POST", "/mcp/opensearch", "Bearer tok-1", "kept"))
        token_headers, token_body = self.state.token_calls[0]
        self.assertIn("grant_type=client_credentials", token_body)
        self.assertIn("scope=microprofile-jwt", token_body)
        self.assertEqual(token_headers["X-Forwarded-Host"], "iam.local")
        self.assertEqual(token_headers["X-Forwarded-Proto"], "https")
        self.assertTrue(token_headers["Authorization"].startswith("Basic "))

    def test_refreshes_token_on_401(self):
        self.request("POST", "/mcp/x", body=b"{}")
        self.state.reject.add("Bearer tok-1")
        status, _ = self.request("POST", "/mcp/x", body=b"{}")
        self.assertEqual(status, 200)
        self.assertEqual([u[2] for u in self.state.upstream], ["Bearer tok-1", "Bearer tok-1", "Bearer tok-2"])

    def test_path_allow_list(self):
        status, _ = self.request("GET", "/api/agents")
        self.assertEqual(status, 403)
        self.assertEqual(self.state.upstream, [])
        self.assertEqual(self.request("GET", "/healthz")[0], 200)

    def test_token_failure_is_502(self):
        self.state.token_status = 401
        status, data = self.request("POST", "/mcp/x", body=b"{}")
        self.assertEqual(status, 502)
        self.assertIn("unauthorized_client", data.decode())
        self.assertEqual(self.state.upstream, [])

    def test_streams_sse_incrementally(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        start = time.time()
        conn.request("GET", "/mcp/sse", headers={"Accept": "text/event-stream"})
        resp = conn.getresponse()
        self.assertEqual(resp.getheader("Content-Type"), "text/event-stream")
        first = resp.read1(1024)
        first_at = time.time() - start
        rest = resp.read()
        conn.close()
        self.assertIn(b"event-0", first)
        self.assertLess(first_at, 0.4, "first event must arrive before the upstream finishes")
        self.assertIn(b"event-2", first + rest)


if __name__ == "__main__":
    unittest.main()
