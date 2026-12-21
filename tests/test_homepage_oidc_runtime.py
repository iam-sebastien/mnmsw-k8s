"""Run the pinned oauth2-proxy against a local TLS issuer and an upstream spy.

Set OAUTH2_PROXY_BINARY to the verified v7.15.6 executable. No live accounts,
cluster connections, credentials or changes are involved.
"""
import base64
import hashlib
import http.client
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
from urllib.parse import parse_qs, urlencode, urlsplit


ROOT = Path(__file__).resolve().parents[1]
HOST = "homepage.lab.internal"
CALLBACK = f"https://{HOST}/oauth2/callback"
GROUP = "platform-lab-ops-readonly"


def b64url(value):
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


class QuietHandler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def json_response(self, data, status=200):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class IssuerHandler(QuietHandler):
    def do_GET(self):
        fixture = self.server.fixture
        if self.path.endswith("/.well-known/openid-configuration"):
            self.json_response({
                "issuer": fixture.issuer,
                "authorization_endpoint": fixture.issuer + "/authorize",
                "token_endpoint": fixture.issuer + "/token",
                "jwks_uri": fixture.issuer + "/jwks",
                "response_types_supported": ["code"],
                "subject_types_supported": ["public"],
                "id_token_signing_alg_values_supported": ["RS256"],
                "code_challenge_methods_supported": ["S256"],
            })
        elif self.path.endswith("/jwks"):
            self.json_response({"keys": [fixture.jwk]})
        else:
            self.json_response({"error": "not_found"}, 404)

    def do_POST(self):
        fixture = self.server.fixture
        form = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        request = fixture.codes.pop(form.get("code", [""])[0], None)
        client_auth = "Basic " + base64.b64encode(f"homepage:{fixture.client_secret}".encode()).decode()
        if self.headers.get("Authorization") != client_auth:
            self.json_response({"error": "invalid_client"}, 401)
            return
        verifier = form.get("code_verifier", [""])[0]
        if (not request or form.get("redirect_uri") != [CALLBACK]
                or form.get("grant_type") != ["authorization_code"]
                or b64url(hashlib.sha256(verifier.encode()).digest()) != request["challenge"]):
            self.json_response({"error": "invalid_grant"}, 400)
            return
        now = int(time.time())
        claims = {
            "iss": fixture.issuer, "aud": "homepage", "sub": "test-reviewer",
            "iat": now, "exp": now + 300, "nonce": request["nonce"],
            "email": "reviewer@example.test", "email_verified": True,
            "preferred_username": "test-reviewer",
        }
        if request["groups"] is not None:
            claims["groups"] = request["groups"]
        claims.update(request["overrides"])
        token = fixture.sign(claims)
        self.json_response({"access_token": token, "id_token": token,
                            "token_type": "Bearer", "expires_in": 300})


class UpstreamHandler(QuietHandler):
    def do_GET(self):
        self.server.requests.append({"path": self.path, "headers": dict(self.headers)})
        self.json_response({"homepage": "private-test-content"})

    do_OPTIONS = do_GET
    do_POST = do_GET


class HomepageOIDCRuntimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        binary = os.environ.get("OAUTH2_PROXY_BINARY")
        if not binary:
            raise RuntimeError("set OAUTH2_PROXY_BINARY to the verified v7.15.6 executable")
        version = subprocess.check_output([binary, "--version"], text=True)
        if "v7.15.6 " not in version:
            raise RuntimeError(f"unexpected proxy version: {version.strip()}")
        cls.temp = tempfile.TemporaryDirectory(prefix="homepage-oidc-")
        cls.addClassCleanup(cls.temp.cleanup)
        directory = Path(cls.temp.name)
        cls.key, cls.cert = directory / "issuer.key", directory / "issuer.crt"
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-subj", "/CN=homepage-test-issuer", "-addext", "subjectAltName=IP:127.0.0.1",
            "-keyout", str(cls.key), "-out", str(cls.cert),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        modulus = subprocess.check_output([
            "openssl", "rsa", "-in", str(cls.key), "-noout", "-modulus",
        ], text=True).strip().split("=", 1)[1]
        cls.jwk = {"kty": "RSA", "kid": "test-key", "use": "sig", "alg": "RS256",
                   "n": b64url(bytes.fromhex(modulus)), "e": "AQAB"}
        cls.codes = {}
        cls.idp = ThreadingHTTPServer(("127.0.0.1", 0), IssuerHandler)
        cls.idp.fixture = cls
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cls.cert, cls.key)
        cls.idp.socket = context.wrap_socket(cls.idp.socket, server_side=True)
        cls.issuer = f"https://127.0.0.1:{cls.idp.server_port}/realms/homelab"
        cls.upstream = ThreadingHTTPServer(("127.0.0.1", 0), UpstreamHandler)
        cls.upstream.requests = []
        for server in (cls.idp, cls.upstream):
            threading.Thread(target=server.serve_forever, daemon=True).start()
            cls.addClassCleanup(server.server_close)
            cls.addClassCleanup(server.shutdown)

        rendered = subprocess.check_output(["kubectl", "kustomize", "apps/homepage/overlays/prod"], cwd=ROOT)
        documents = json.loads(subprocess.check_output(
            ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_stream(STDIN.read).compact)"],
            input=rendered,
        ))
        deployment = next(doc for doc in documents if doc["kind"] == "Deployment"
                          and doc["metadata"]["name"] == "homepage-auth")
        args = deployment["spec"]["template"]["spec"]["containers"][0]["args"]
        cls.client_secret = secrets.token_urlsafe(32)
        client_file, cookie_file = directory / "client-secret", directory / "cookie-secret"
        client_file.write_text(cls.client_secret)
        cookie_file.write_text(base64.urlsafe_b64encode(secrets.token_bytes(32)).decode())
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            cls.port = sock.getsockname()[1]
        # Only infrastructure endpoints and test credentials change; policy/callback/cookies stay as rendered.
        replacements = {
            "http-address": f"127.0.0.1:{cls.port}", "oidc-issuer-url": cls.issuer,
            "upstream": f"http://127.0.0.1:{cls.upstream.server_port}/",
            "client-secret-file": str(client_file), "cookie-secret-file": str(cookie_file),
            "provider-ca-file": str(cls.cert),
        }
        args = [f"--{key}={replacements.get(key, value)}"
                for key, value in (arg[2:].split("=", 1) for arg in args)]
        cls.logs = (directory / "proxy.log").open("w+")
        cls.addClassCleanup(cls.logs.close)
        env = {key: value for key, value in os.environ.items() if not key.startswith("OAUTH2_PROXY_")}
        env["NO_PROXY"] = "127.0.0.1,localhost"
        cls.process = subprocess.Popen([binary, *args], stdout=cls.logs, stderr=cls.logs, env=env)
        cls.addClassCleanup(cls.stop_proxy)
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and cls.process.poll() is None:
            try:
                connection = http.client.HTTPConnection("127.0.0.1", cls.port, timeout=1)
                connection.request("GET", "/ready")
                response = connection.getresponse()
                response.read()
                connection.close()
                if response.status == 200:
                    return
            except OSError:
                pass
            threading.Event().wait(0.05)
        cls.logs.seek(0)
        raise RuntimeError("local proxy did not start: " + cls.logs.read())

    @classmethod
    def stop_proxy(cls):
        cls.process.terminate()
        try:
            cls.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            cls.process.kill()
            cls.process.wait(timeout=5)

    @classmethod
    def sign(cls, claims):
        message = ".".join(b64url(json.dumps(part).encode()) for part in
                           ({"alg": "RS256", "kid": "test-key"}, claims)).encode()
        signature = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", str(cls.key)], input=message)
        return message.decode() + "." + b64url(signature)

    def setUp(self):
        self.cookies = SimpleCookie()
        self.upstream.requests.clear()
        self.codes.clear()

    def request(self, path, method="GET", headers=None):
        outgoing = {"Host": HOST, **(headers or {})}
        if self.cookies:
            outgoing["Cookie"] = "; ".join(f"{item.key}={item.value}" for item in self.cookies.values())
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            connection.request(method, path, headers=outgoing)
            response = connection.getresponse()
            status, fields, body = response.status, response.getheaders(), response.read()
        finally:
            connection.close()
        for key, value in fields:
            if key.lower() == "set-cookie":
                parsed = SimpleCookie(value)
                for name, item in parsed.items():
                    if item["max-age"] == "0" or not item.value:
                        self.cookies.pop(name, None)
                    else:
                        self.cookies[name] = item
        return status, {key.lower(): value for key, value in fields}, body

    def login(self, groups, overrides=None, headers=None, return_path="/", state_override=None):
        status, fields, _ = self.request(return_path, headers=headers)
        self.assertEqual(status, 302)
        auth = urlsplit(fields["location"])
        self.assertEqual(auth.scheme + "://" + auth.netloc + auth.path, self.issuer + "/authorize")
        query = parse_qs(auth.query)
        self.assertEqual(query["redirect_uri"], [CALLBACK])
        self.assertEqual(query["code_challenge_method"], ["S256"])
        self.assertEqual(query["client_id"], ["homepage"])
        self.assertEqual(query["scope"][0].split(), ["openid", "profile", "email"])
        code = secrets.token_urlsafe(16)
        self.codes[code] = {"groups": groups, "overrides": overrides or {},
                            "nonce": query["nonce"][0], "challenge": query["code_challenge"][0]}
        return self.request("/oauth2/callback?" + urlencode({
            "code": code, "state": state_override or query["state"][0],
        }))

    def test_anonymous_pages_apis_and_preflights_never_reach_upstream(self):
        for path in ("/", "/api/services", "/api/config", "/api/healthcheck", "/_next/static/test.js"):
            for method in ("GET", "OPTIONS", "POST"):
                with self.subTest(path=path, method=method):
                    status, _, body = self.request(path, method=method)
                    self.assertIn(status, (302, 401))
                    self.assertNotIn(b"private-test-content", body)
        self.assertEqual(self.upstream.requests, [])

    def test_required_group_can_open_pages_and_apis_without_token_forwarding(self):
        status, fields, _ = self.login([GROUP], return_path="/api/services?section=platform")
        self.assertEqual(status, 302)
        self.assertEqual(fields["location"], "/api/services?section=platform")
        status, _, body = self.request(fields["location"])
        self.assertEqual(status, 200)
        self.assertIn(b"private-test-content", body)
        upstream = self.upstream.requests[-1]["headers"]
        self.assertEqual(upstream["Host"], HOST)
        for header in ("Authorization", "X-Forwarded-Access-Token", "X-Forwarded-User", "X-Forwarded-Email"):
            self.assertNotIn(header, upstream)
        cookie = self.cookies["__Host-homepage"]
        self.assertTrue(cookie["secure"])
        self.assertTrue(cookie["httponly"])
        self.assertEqual(cookie["samesite"].lower(), "lax")
        self.assertEqual(cookie["path"], "/")
        self.assertEqual(cookie["domain"], "")

    def test_missing_wrong_and_admin_only_groups_are_denied(self):
        for groups in (None, [], ["argocd-admins"], ["homepage-viewers"], ["platform-lab-ops-readonly-extra"]):
            with self.subTest(groups=groups):
                self.cookies.clear()
                status, _, _ = self.login(groups)
                self.assertEqual(status, 403)
                self.assertNotIn("__Host-homepage", self.cookies)
        self.assertEqual(self.upstream.requests, [])

    def test_unverified_email_wrong_audience_issuer_and_nonce_are_denied(self):
        for claims in ({"email_verified": False}, {"aud": "another-client"},
                       {"iss": "https://wrong.example.test"}, {"nonce": "wrong-nonce"}):
            with self.subTest(claims=claims):
                self.cookies.clear()
                status, _, _ = self.login([GROUP], overrides=claims)
                self.assertIn(status, (403, 500))
                self.assertNotIn("__Host-homepage", self.cookies)
        self.assertEqual(self.upstream.requests, [])

    def test_forged_forwarded_headers_cannot_change_callback_or_return_origin(self):
        for path, expected in (("/api/services", "/api/services"),
                               ("/api/services?rd=https://attacker.example.test/", "/")):
            with self.subTest(path=path):
                self.cookies.clear()
                status, fields, _ = self.login([GROUP], headers={
                    "X-Forwarded-Host": "attacker.example.test", "X-Forwarded-Proto": "http",
                    "X-Forwarded-Uri": "//attacker.example.test/",
                    "X-Auth-Request-Redirect": "https://attacker.example.test/",
                }, return_path=path)
                self.assertEqual(status, 302)
                # A nested absolute URL makes the whole return path invalid; the proxy falls back to /.
                self.assertEqual(fields["location"], expected)
                self.assertEqual(urlsplit(fields["location"]).netloc, "")

    def test_callback_with_wrong_csrf_state_is_denied(self):
        status, _, _ = self.login([GROUP], state_override="forged-state:/")
        self.assertEqual(status, 403)
        self.assertNotIn("__Host-homepage", self.cookies)
        self.assertEqual(self.upstream.requests, [])

    def test_forged_cookie_or_identity_headers_do_not_authenticate(self):
        self.cookies["__Host-homepage"] = "unsigned-test-cookie"
        status, _, _ = self.request("/api/services", headers={
            "Authorization": "Bearer unsigned-test-token", "X-Auth-Request-User": "admin",
            "X-Auth-Request-Groups": GROUP, "X-Forwarded-User": "admin",
        })
        self.assertIn(status, (302, 401))
        self.assertEqual(self.upstream.requests, [])


if __name__ == "__main__":
    unittest.main()
