#!/usr/bin/env python3
"""Mock third-party services for deck's integration smoke suite (scripts/smoke_integrations.sh).

One process serves, on loopback only:
  - an HTTP server: notification webhooks (/hook/...), a Slack-compatible incoming webhook
    (/slack/...), the GitHub REST API (/repos/...), and an OpenID Connect provider
    (/.well-known/openid-configuration, /authorize, /token, /jwks);
  - an SMTP server without TLS, and one with TLS from the start (a self-signed certificate
    made with the openssl command).
Every request is appended to EVENTS (one JSON object per line). Nothing here talks to the
internet. Usage: mock_services.py DIR (writes DIR/ports.json, DIR/ca.pem, DIR/events.jsonl).
"""
import base64
import hashlib
import hmac
import json
import os
import socket
import socketserver
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DIR = sys.argv[1]
EVENTS = os.path.join(DIR, "events.jsonl")
LOCK = threading.Lock()
STATE = {"codes": {}, "fail_next": {}, "comments": 0}
HOOK_SECRET = os.environ.get("MOCK_HOOK_SECRET", "")
GITHUB_TOKEN = os.environ.get("MOCK_GITHUB_TOKEN", "")
SMTP_USER = os.environ.get("MOCK_SMTP_USER", "")
SMTP_PASSWORD = os.environ.get("MOCK_SMTP_PASSWORD", "")
OIDC_CLIENT_ID = os.environ.get("MOCK_OIDC_CLIENT_ID", "deck")
OIDC_CLIENT_SECRET = os.environ.get("MOCK_OIDC_CLIENT_SECRET", "")


def record(kind, **fields):
    fields["kind"] = kind
    fields["at"] = time.time()
    with LOCK:
        with open(EVENTS, "a", encoding="utf-8") as f:
            f.write(json.dumps(fields) + "\n")


def b64u(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def b64u_int(n):
    return b64u(n.to_bytes((n.bit_length() + 7) // 8, "big"))


# --- an RSA key for signing ID tokens, made by openssl, used with plain integers ---

def rsa_key():
    pem = os.path.join(DIR, "oidc.key")
    subprocess.run(["openssl", "genrsa", "-out", pem, "2048"], check=True, capture_output=True)
    text = subprocess.run(["openssl", "rsa", "-in", pem, "-noout", "-text"], check=True, capture_output=True, text=True).stdout
    fields = {}
    cur = None
    for line in text.splitlines():
        if line and not line.startswith(" ") and ":" in line:
            name, _, rest = line.partition(":")
            cur = name.strip()
            rest = rest.strip()
            if cur == "publicExponent":
                fields["e"] = int(rest.split()[0])
                cur = None
            else:
                fields[cur] = ""
        elif cur:
            fields[cur] += line.strip().replace(":", "")
    return int(fields["modulus"], 16), fields["e"], int(fields["privateExponent"], 16)


N, E, D = rsa_key()
KID = "mock-key-1"
SHA256_PREFIX = bytes.fromhex("3031300d060960864801650304020105000420")


def rs256(signing_input, n=N, d=D):
    k = (n.bit_length() + 7) // 8
    t = SHA256_PREFIX + hashlib.sha256(signing_input).digest()
    em = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    return pow(int.from_bytes(em, "big"), d, n).to_bytes(k, "big")


def jwt(claims, alg="RS256", kid=KID, key=None):
    header = {"alg": alg, "typ": "JWT", "kid": kid}
    si = (b64u(json.dumps(header).encode()) + "." + b64u(json.dumps(claims).encode())).encode()
    if alg == "none":
        return si.decode() + "."
    n, d = (N, D) if key is None else key
    return si.decode() + "." + b64u(rs256(si, n, d))


class Http(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, code, body=b"", ctype="application/json", headers=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        elif isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def base(self):
        return f"http://127.0.0.1:{self.server.server_address[1]}"

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/.well-known/openid-configuration":
            b = self.base()
            return self.reply(200, {"issuer": b, "authorization_endpoint": b + "/authorize", "token_endpoint": b + "/token", "jwks_uri": b + "/jwks"})
        if u.path == "/jwks":
            return self.reply(200, {"keys": [{"kty": "RSA", "kid": KID, "alg": "RS256", "use": "sig", "n": b64u_int(N), "e": b64u_int(E)}]})
        if u.path == "/authorize":
            # Logs the "user" in at once: the login_hint the smoke test passes through deck picks
            # the user, and after a colon how the token goes wrong ("alice:expired").
            record("oidc_authorize", query=q)
            code = os.urandom(12).hex()
            user, _, mode = (q.get("login_hint") or "alice").partition(":")
            with LOCK:
                STATE["codes"][code] = {"nonce": q.get("nonce", ""), "user": user, "challenge": q.get("code_challenge", ""), "redirect_uri": q.get("redirect_uri", ""), "mode": mode}
            sep = "&" if "?" in q.get("redirect_uri", "") else "?"
            loc = q.get("redirect_uri", "") + sep + urllib.parse.urlencode({"code": code, "state": q.get("state", "")})
            return self.reply(302, "", headers={"Location": loc})
        if u.path == "/mint":
            # An ID token for the API (no sign-in, no nonce), as a CLI that signed in would hold.
            now = int(time.time())
            claims = {"iss": self.base(), "sub": "sub-" + q.get("user", "alice"), "aud": OIDC_CLIENT_ID, "iat": now, "exp": now + 300}
            mode = q.get("mode", "")
            alg, key, kid = "RS256", None, KID
            if mode == "wrong_aud":
                claims["aud"] = "someone-else"
            elif mode == "expired":
                claims["exp"], claims["iat"] = now - 600, now - 900
            elif mode == "alg_none":
                alg = "none"
            elif mode == "bad_sig":
                key = (N, D - 2)
            elif mode == "unknown_kid":
                kid = "not-published"
            record("oidc_mint", user=q.get("user", "alice"), mode=mode)
            return self.reply(200, {"id_token": jwt(claims, alg=alg, kid=kid, key=key)})
        if u.path == "/state":
            with LOCK:
                return self.reply(200, {"comments": STATE["comments"]})
        return self.reply(404, {"message": "Not Found"})

    def do_PATCH(self):
        return self.do_POST()

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        raw = self.body()
        hdrs = {k.lower(): v for k, v in self.headers.items()}
        with LOCK:
            fails = STATE["fail_next"].get(u.path, 0)
            if fails:
                STATE["fail_next"][u.path] = fails - 1
        if u.path.startswith("/control/fail"):
            q = dict(urllib.parse.parse_qsl(u.query))
            with LOCK:
                STATE["fail_next"][q["path"]] = int(q.get("times", "1"))
            return self.reply(200, {})
        if fails:
            record("refused", path=u.path)
            return self.reply(503, {"message": "try again"})
        if u.path.startswith("/hook/"):
            sig_ok = None
            if HOOK_SECRET:
                want = "sha256=" + hmac.new(HOOK_SECRET.encode(), hdrs.get("x-deck-timestamp", "").encode() + b"." + raw, hashlib.sha256).hexdigest()
                sig_ok = hmac.compare_digest(want, hdrs.get("x-deck-signature", ""))
            record("webhook", path=u.path, event=hdrs.get("x-deck-event"), sig_ok=sig_ok, body=json.loads(raw or b"{}"))
            return self.reply(200, {})
        if u.path.startswith("/slack/"):
            record("slack", path=u.path, body=json.loads(raw or b"{}"))
            return self.reply(200, "ok", "text/plain")
        if u.path.startswith("/repos/"):
            auth = hdrs.get("authorization", "")
            if GITHUB_TOKEN and auth != "Bearer " + GITHUB_TOKEN:
                record("github_unauthorized", path=u.path)
                return self.reply(401, {"message": "Bad credentials"})
            body = json.loads(raw or b"{}")
            record("github", method=self.command, path=u.path, body=body, accept=hdrs.get("accept", ""), version=hdrs.get("x-github-api-version", ""))
            if self.command == "PATCH" and "/issues/comments/" in u.path:
                return self.reply(200, {"id": int(u.path.rsplit("/", 1)[1])})
            if "/comments" in u.path:
                with LOCK:
                    STATE["comments"] += 1
                    n = STATE["comments"]
                return self.reply(201, {"id": 1000 + n})
            return self.reply(201, {"id": 1})
        if u.path == "/token":
            form = dict(urllib.parse.parse_qsl(raw.decode()))
            cid, csec = form.get("client_id", ""), form.get("client_secret", "")
            if hdrs.get("authorization", "").startswith("Basic "):
                cid, _, csec = base64.b64decode(hdrs["authorization"][6:]).decode().partition(":")
                cid, csec = urllib.parse.unquote(cid), urllib.parse.unquote(csec)
            if cid != OIDC_CLIENT_ID or csec != OIDC_CLIENT_SECRET:
                record("oidc_token_refused", why="client")
                return self.reply(401, {"error": "invalid_client"})
            with LOCK:
                c = STATE["codes"].pop(form.get("code", ""), None)
            if c is None:
                record("oidc_token_refused", why="code")
                return self.reply(400, {"error": "invalid_grant"})
            verifier = form.get("code_verifier", "")
            if b64u(hashlib.sha256(verifier.encode()).digest()) != c["challenge"] or form.get("redirect_uri") != c["redirect_uri"]:
                record("oidc_token_refused", why="pkce")
                return self.reply(400, {"error": "invalid_grant"})
            now = int(time.time())
            claims = {"iss": self.base(), "sub": "sub-" + c["user"], "aud": OIDC_CLIENT_ID, "iat": now, "exp": now + 300, "nonce": c["nonce"], "email": c["user"] + "@example.com", "email_verified": True}
            mode = c["mode"]
            alg, key = "RS256", None
            if mode == "wrong_aud":
                claims["aud"] = "someone-else"
            elif mode == "expired":
                claims["exp"] = now - 600
                claims["iat"] = now - 900
            elif mode == "wrong_nonce":
                claims["nonce"] = "not-the-nonce"
            elif mode == "wrong_iss":
                claims["iss"] = "https://evil.example"
            elif mode == "alg_none":
                alg = "none"
            elif mode == "bad_sig":
                key = (N, D - 2)
            elif mode == "no_id_token":
                record("oidc_token", user=c["user"], mode=mode)
                return self.reply(200, {"access_token": "at-" + os.urandom(8).hex(), "token_type": "Bearer"})
            record("oidc_token", user=c["user"], mode=mode)
            return self.reply(200, {"access_token": "at-" + os.urandom(8).hex(), "token_type": "Bearer", "expires_in": 300, "id_token": jwt(claims, alg=alg, key=key)})
        return self.reply(404, {"message": "Not Found"})


# --- SMTP ---

class Smtp(socketserver.StreamRequestHandler):

    def send(self, line):
        self.wfile.write((line + "\r\n").encode())
        self.wfile.flush()

    def handle(self):
        if self.server.implicit_tls:
            self.request = self.server.ctx.wrap_socket(self.request, server_side=True)
            self.rfile = self.request.makefile("rb")
            self.wfile = self.request.makefile("wb")
        self.send("220 mock.smtp ESMTP")
        authed = not SMTP_USER
        mail_from, rcpts = "", []
        tls = self.server.implicit_tls
        while True:
            line = self.rfile.readline()
            if not line:
                return
            cmd = line.decode(errors="replace").rstrip("\r\n")
            up = cmd.upper()
            if up.startswith("EHLO"):
                self.wfile.write(b"250-mock.smtp\r\n")
                if self.server.starttls and not tls:
                    self.wfile.write(b"250-STARTTLS\r\n")
                self.send("250 AUTH PLAIN")
            elif up == "STARTTLS" and self.server.starttls and not tls:
                if self.server.inject:
                    # A man in the middle's trick: answers in clear text that a client
                    # which keeps its read buffer would take as coming from inside TLS.
                    self.wfile.write(b"220 go ahead\r\n250-mock.smtp\r\n250 AUTH PLAIN\r\n")
                    self.wfile.flush()
                    record("smtp_inject_sent")
                else:
                    self.send("220 go ahead")
                self.request = self.server.ctx.wrap_socket(self.request, server_side=True)
                self.rfile = self.request.makefile("rb")
                self.wfile = self.request.makefile("wb")
                tls = True
            elif up.startswith("AUTH PLAIN "):
                record("smtp_auth", port=self.server.server_address[1], tls=tls)
                parts = base64.b64decode(cmd[11:]).split(b"\x00")
                if len(parts) == 3 and parts[1].decode() == SMTP_USER and parts[2].decode() == SMTP_PASSWORD:
                    authed = True
                    self.send("235 ok")
                else:
                    record("smtp_auth_refused")
                    self.send("535 bad credentials")
            elif up.startswith("MAIL FROM:"):
                if not authed:
                    self.send("530 authentication required")
                    continue
                mail_from = cmd[10:]
                self.send("250 ok")
            elif up.startswith("RCPT TO:"):
                rcpts.append(cmd[8:])
                self.send("250 ok")
            elif up == "DATA":
                self.send("354 go")
                data = []
                while True:
                    l = self.rfile.readline().decode(errors="replace")
                    if l in (".\r\n", ".\n", ""):
                        break
                    data.append(l[1:] if l.startswith("..") else l)
                record("smtp", port=self.server.server_address[1], tls=tls, mail_from=mail_from, rcpts=rcpts, data="".join(data))
                self.send("250 queued")
            elif up == "QUIT":
                self.send("221 bye")
                return
            else:
                self.send("502 what")


class SmtpServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def tls_context():
    key, crt = os.path.join(DIR, "smtp.key"), os.path.join(DIR, "ca.pem")
    params = os.path.join(DIR, "ec.params")
    subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-out", params], check=True, capture_output=True)
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec:" + params, "-nodes", "-keyout", key, "-out", crt,
                    "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1"], check=True, capture_output=True)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.load_cert_chain(crt, key)
    return ctx


def main():
    ctx = tls_context()
    http = ThreadingHTTPServer(("127.0.0.1", 0), Http)
    plain = SmtpServer(("127.0.0.1", 0), Smtp)
    plain.implicit_tls, plain.starttls, plain.ctx = False, False, ctx
    starttls = SmtpServer(("127.0.0.1", 0), Smtp)
    starttls.implicit_tls, starttls.starttls, starttls.ctx = False, True, ctx
    implicit = SmtpServer(("127.0.0.1", 0), Smtp)
    implicit.implicit_tls, implicit.starttls, implicit.ctx = True, False, ctx
    inject = SmtpServer(("127.0.0.1", 0), Smtp)
    inject.implicit_tls, inject.starttls, inject.ctx = False, True, ctx
    for s in (plain, starttls, implicit):
        s.inject = False
    inject.inject = True
    for s in (http, plain, starttls, implicit, inject):
        threading.Thread(target=s.serve_forever, daemon=True).start()
    ports = {"http": http.server_address[1], "smtp": plain.server_address[1], "starttls": starttls.server_address[1], "smtps": implicit.server_address[1], "inject": inject.server_address[1]}
    with open(os.path.join(DIR, "ports.json.tmp"), "w") as f:
        json.dump(ports, f)
    os.rename(os.path.join(DIR, "ports.json.tmp"), os.path.join(DIR, "ports.json"))
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
