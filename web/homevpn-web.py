#!/usr/bin/env python3
"""HomeVPN web panel.

A tiny, dependency-free administration UI for the HomeVPN WireGuard server:
list clients, see live handshakes and transfer counters, create and revoke
clients, and download each client's QR code or .conf file.

Design notes
------------
* Python standard library only (http.server). No Flask, no pip, no venv, so
  it installs on a stock Raspberry Pi OS image and adds no resident services
  beyond this one small process (~25 MiB).
* This process runs as the unprivileged ``homevpn`` user. Every privileged
  action goes through ``scripts/web-helper.sh`` via a narrow ``sudo -n`` rule,
  so a bug here cannot rewrite arbitrary root-owned files.
* Authentication is HTTP Basic against a password stored in
  /etc/homevpn/web.env (mode 0600). Credentials are compared in constant time.
* Mutating requests must carry ``X-HomeVPN: 1``. A cross-site form post cannot
  set a custom header without a CORS preflight, which this server never allows,
  so Basic auth plus that header is CSRF-safe.
* Only relative, validated client names ever reach the helper; the helper
  re-validates them with the same regex before touching the filesystem.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import hmac
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

VERSION = "1.0.0"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
DEFAULTS = {
    "WEB_HOST": "0.0.0.0",
    "WEB_PORT": "6067",
    "WEB_USER": "admin",
    "WEB_PASSWORD": "",
    "WEB_TLS_CERT": "",
    "WEB_TLS_KEY": "",
    "HV_ENV_FILE": "/etc/homevpn/homevpn.env",
}

NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$")
BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTALL_DIR = os.environ.get("INSTALL_DIR") or BASE_DIR
HELPER = os.path.join(INSTALL_DIR, "scripts", "web-helper.sh")
INDEX_HTML = os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html")

# Brute-force damper: after this many failures a client address is locked out
# for LOCKOUT_SECONDS. Deliberately in-memory - a restart clears it, which is
# fine for a single-admin panel.
MAX_FAILURES = 8
LOCKOUT_SECONDS = 300


def load_env_file(path: str) -> dict:
    """Parse a shell-style KEY=VALUE file without executing it."""
    out: dict[str, str] = {}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, _, val = line.partition("=")
                key = key.strip()
                val = val.strip()
                if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
                    quote = val[0]
                    val = val[1:-1]
                    if quote == '"':
                        val = val.replace('\\"', '"').replace("\\\\", "\\")
                out[key] = val
    except FileNotFoundError:
        pass
    return out


def read_config() -> dict:
    cfg = dict(DEFAULTS)
    env_file = os.environ.get("WEB_ENV_FILE", "/etc/homevpn/web.env")
    cfg.update(load_env_file(env_file))
    # Environment wins over the file, which lets systemd or a test harness
    # override the listen address without editing the config.
    for key in DEFAULTS:
        if os.environ.get(key):
            cfg[key] = os.environ[key]
    return cfg


# ---------------------------------------------------------------------------
# Helper bridge
# ---------------------------------------------------------------------------
class HelperError(Exception):
    """Raised when web-helper.sh fails; the message is safe to show users."""


def run_helper(args: list[str], timeout: int = 30) -> str:
    """Run web-helper.sh as root and return its stdout.

    Uses sudo -n (non-interactive): the sudoers drop-in written by the
    installer allows exactly this script and nothing else. Set
    HOMEVPN_NO_SUDO=1 to run the helper directly - only useful for tests,
    where the panel already runs as an unprivileged user with a fake helper.
    """
    if os.environ.get("HOMEVPN_NO_SUDO") == "1":
        cmd = [HELPER, *args]
    else:
        cmd = ["sudo", "-n", HELPER, *args]
    # sudo applies env_reset, so the helper must not depend on inherited
    # variables; it derives INSTALL_DIR from its own path.
    env = dict(os.environ)
    env["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    env.setdefault("LANG", "C.UTF-8")
    env["INSTALL_DIR"] = INSTALL_DIR
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
            check=False,
        )
    except FileNotFoundError:
        raise HelperError("web-helper.sh is missing; re-run ./install.sh")
    except subprocess.TimeoutExpired:
        raise HelperError("the server took too long to answer; try again")

    if proc.returncode == 0:
        return proc.stdout

    detail = (proc.stderr or "").strip().splitlines()
    msg = detail[-1] if detail else f"helper exited with status {proc.returncode}"
    raise HelperError(msg)


def helper_status() -> dict:
    raw = run_helper(["status"])
    out: dict = {}
    for line in raw.splitlines():
        if "=" not in line:
            continue
        key, _, val = line.partition("=")
        out[key] = val
    for field in ("peers", "active", "rx", "tx", "listen_port", "mtu"):
        try:
            out[field] = int(out.get(field, 0) or 0)
        except ValueError:
            out[field] = 0

    # Memory is reported in two parts, and "unknown" must stay distinguishable
    # from "zero bytes":
    #   mem        - userspace cgroup RSS. Empty when the unit is Type=oneshot
    #                and has no resident process (the normal case here), because
    #                the tunnel lives in the kernel.
    #   kernel_mem - the wireguard module's own size, when it is loadable.
    #                Empty when the module is built into the kernel.
    for field in ("mem", "kernel_mem"):
        raw_val = (out.get(field) or "").strip()
        if raw_val == "":
            out[field] = None
            continue
        try:
            out[field] = int(raw_val)
        except ValueError:
            out[field] = None

    out.setdefault("mem_state", "ok")
    out["up"] = out.get("up") == "yes"
    # TLS mode: the public listener is wstunnel on TCP, WireGuard is on loopback.
    out["tls"] = out.get("tls") == "yes"
    try:
        out["tls_port"] = int(out.get("tls_port", 0) or 0)
    except ValueError:
        out["tls_port"] = 0
    try:
        out["tls_inner"] = int(out.get("tls_inner", 0) or 0)
    except ValueError:
        out["tls_inner"] = 0
    return out


def helper_list() -> list[dict]:
    raw = run_helper(["list"])
    clients = []
    now = int(time.time())
    for line in raw.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) < 8:
            continue
        name, ip, pub, hs, rx, tx, endpoint, created = parts[:8]
        try:
            handshake = int(hs)
        except ValueError:
            handshake = 0
        try:
            rx_i, tx_i = int(rx), int(tx)
        except ValueError:
            rx_i = tx_i = 0
        age = (now - handshake) if handshake > 0 else None
        clients.append(
            {
                "name": name,
                "ip": ip,
                "public_key": pub,
                "handshake": handshake,
                "handshake_age": age,
                "online": age is not None and age < 180,
                "rx": rx_i,
                "tx": tx_i,
                "endpoint": "" if endpoint in ("", "(none)") else endpoint,
                "created": created,
            }
        )
    return clients


def helper_add(name: str, dns: str) -> dict:
    args = ["add", name]
    if dns:
        args.append(dns)
    raw = run_helper(args, timeout=60)
    ip = ""
    config = ""
    lines = raw.splitlines()
    if lines and lines[0].startswith("OK\t"):
        ip = lines[0].split("\t", 1)[1].strip()
    marker = "---CONF---"
    if marker in lines:
        idx = lines.index(marker)
        config = "\n".join(lines[idx + 1:]) + "\n"
    if not config:
        raise HelperError("the client was created but its config could not be read")
    return {"ip": ip, "config": config}


def helper_remove(name: str) -> None:
    run_helper(["remove", name], timeout=60)


def helper_conf(name: str) -> str:
    return run_helper(["conf", name])


def qr_png(text: str) -> bytes:
    """Render a QR code as PNG using qrencode (installed by install.sh)."""
    try:
        proc = subprocess.run(
            ["qrencode", "-t", "PNG", "-s", "6", "-m", "2", "-l", "M", "-o", "-"],
            input=text.encode("utf-8"),
            capture_output=True,
            timeout=15,
            check=False,
        )
    except FileNotFoundError:
        raise HelperError("qrencode is not installed: sudo apt-get install -y qrencode")
    except subprocess.TimeoutExpired:
        raise HelperError("qrencode timed out")
    if proc.returncode != 0 or not proc.stdout:
        raise HelperError("could not render the QR code")
    return proc.stdout


# ---------------------------------------------------------------------------
# HTTP handler
# ---------------------------------------------------------------------------
class AuthGuard:
    def __init__(self) -> None:
        self._failures: dict[str, list[float]] = {}
        self._lock = threading.Lock()

    def locked(self, ip: str) -> bool:
        with self._lock:
            hits = [t for t in self._failures.get(ip, []) if time.time() - t < LOCKOUT_SECONDS]
            self._failures[ip] = hits
            return len(hits) >= MAX_FAILURES

    def fail(self, ip: str) -> None:
        with self._lock:
            self._failures.setdefault(ip, []).append(time.time())

    def reset(self, ip: str) -> None:
        with self._lock:
            self._failures.pop(ip, None)


GUARD = AuthGuard()


class Handler(BaseHTTPRequestHandler):
    server_version = f"HomeVPN/{VERSION}"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    # Injected by main()
    cfg: dict = DEFAULTS
    verbose: bool = False

    # -- plumbing ---------------------------------------------------------
    def log_message(self, fmt: str, *args) -> None:
        if self.verbose:
            sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _client_ip(self) -> str:
        return self.client_address[0]

    def _send(self, code: int, body: bytes, ctype: str, extra: dict | None = None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code: int, payload: dict | list) -> None:
        self._send(code, json.dumps(payload).encode("utf-8"), "application/json; charset=utf-8")

    def _error(self, code: int, message: str) -> None:
        self._json(code, {"ok": False, "error": message})

    def _authorized(self) -> bool:
        ip = self._client_ip()
        if GUARD.locked(ip):
            self._error(HTTPStatus.TOO_MANY_REQUESTS, "too many failed logins; wait a few minutes")
            return False

        header = self.headers.get("Authorization", "")
        if not header.startswith("Basic "):
            self.send_response(HTTPStatus.UNAUTHORIZED)
            self.send_header("WWW-Authenticate", 'Basic realm="HomeVPN", charset="UTF-8"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            GUARD.fail(ip)
            return False

        try:
            raw = base64.b64decode(header[6:].strip(), validate=True).decode("utf-8")
            user, _, password = raw.partition(":")
        except (binascii.Error, UnicodeDecodeError):
            self._error(HTTPStatus.UNAUTHORIZED, "malformed credentials")
            GUARD.fail(ip)
            return False

        want_user = str(self.cfg.get("WEB_USER", "admin"))
        want_pass = str(self.cfg.get("WEB_PASSWORD", ""))
        if not want_pass:
            self._error(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                "no panel password configured; run: sudo hvctl web reset-password",
            )
            return False

        user_ok = hmac.compare_digest(user.encode(), want_user.encode())
        pass_ok = hmac.compare_digest(password.encode(), want_pass.encode())
        if user_ok and pass_ok:
            GUARD.reset(ip)
            return True

        GUARD.fail(ip)
        self.send_response(HTTPStatus.UNAUTHORIZED)
        self.send_header("WWW-Authenticate", 'Basic realm="HomeVPN", charset="UTF-8"')
        self.send_header("Content-Length", "0")
        self.end_headers()
        return False

    def _check_csrf(self) -> bool:
        """Mutating requests must opt in with a custom header."""
        if self.headers.get("X-HomeVPN") == "1":
            return True
        self._error(HTTPStatus.FORBIDDEN, "missing X-HomeVPN header")
        return False

    def _read_json(self) -> dict:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0 or length > 8192:
            return {}
        try:
            return json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return {}

    # -- routing ----------------------------------------------------------
    def do_GET(self) -> None:
        self._route("GET")

    def do_HEAD(self) -> None:
        self._route("GET")

    def do_POST(self) -> None:
        self._route("POST")

    def do_DELETE(self) -> None:
        self._route("DELETE")

    def _route(self, method: str) -> None:
        try:
            parsed = urlparse(self.path)
            path = unquote(parsed.path)

            # The login page is served without auth so the browser can show the
            # Basic prompt on a real page instead of a JSON blob.
            if path in ("/", "/index.html"):
                self._serve_index()
                return
            if path == "/healthz":
                self._send(200, b"ok\n", "text/plain; charset=utf-8")
                return

            if not self._authorized():
                return

            if path == "/api/status":
                if method != "GET":
                    self._error(HTTPStatus.METHOD_NOT_ALLOWED, "method not allowed")
                    return
                self._json(200, {"ok": True, "status": helper_status()})
                return

            if path == "/api/clients":
                if method == "GET":
                    self._json(200, {"ok": True, "clients": helper_list()})
                elif method == "POST":
                    if not self._check_csrf():
                        return
                    self._create_client()
                else:
                    self._error(HTTPStatus.METHOD_NOT_ALLOWED, "method not allowed")
                return

            # Split the suffix first: dots are legal inside a client name, so a
            # greedy regex would otherwise swallow ".conf" as part of the name.
            if path.startswith("/api/clients/"):
                rest = path[len("/api/clients/"):]
                suffix = ""
                for cand in (".conf", ".png"):
                    if rest.endswith(cand):
                        rest, suffix = rest[: -len(cand)], cand
                        break
                if NAME_RE.match(rest):
                    name = rest
                    if method == "DELETE" and not suffix:
                        if not self._check_csrf():
                            return
                        helper_remove(name)
                        self._json(200, {"ok": True})
                        return
                    if method == "GET" and suffix == ".conf":
                        self._download_conf(name)
                        return
                    if method == "GET" and suffix == ".png":
                        self._download_qr(name)
                        return
                    self._error(HTTPStatus.METHOD_NOT_ALLOWED, "method not allowed")
                    return
                self._error(HTTPStatus.NOT_FOUND, "not found")
                return

            self._error(HTTPStatus.NOT_FOUND, "not found")
        except HelperError as exc:
            self._error(HTTPStatus.BAD_REQUEST, str(exc))
        except BrokenPipeError:
            pass
        except Exception as exc:  # noqa: BLE001 - never leak a traceback to the client
            sys.stderr.write(f"unhandled error on {self.path}: {exc!r}\n")
            self._error(HTTPStatus.INTERNAL_SERVER_ERROR, "internal error")

    # -- handlers ---------------------------------------------------------
    def _serve_index(self) -> None:
        try:
            with open(INDEX_HTML, "rb") as fh:
                body = fh.read()
        except OSError:
            body = b"<h1>HomeVPN</h1><p>index.html is missing from the install.</p>"
        self._send(200, body, "text/html; charset=utf-8")

    def _create_client(self) -> None:
        payload = self._read_json()
        name = str(payload.get("name", "")).strip()
        dns = str(payload.get("dns", "")).strip()
        if not NAME_RE.match(name):
            self._error(HTTPStatus.BAD_REQUEST,
                        "invalid name: use 1-32 letters, digits, dot, dash or underscore")
            return
        if dns and not re.fullmatch(r"(\d{1,3}\.){3}\d{1,3}", dns):
            self._error(HTTPStatus.BAD_REQUEST, "invalid DNS address")
            return
        result = helper_add(name, dns)
        self._json(200, {"ok": True, **result})

    def _download_conf(self, name: str) -> None:
        if not NAME_RE.match(name):
            self._error(HTTPStatus.BAD_REQUEST, "invalid name")
            return
        conf = helper_conf(name)
        self._send(
            200,
            conf.encode("utf-8"),
            "application/x-wireguard-profile",
            {"Content-Disposition": f'attachment; filename="{name}.conf"'},
        )

    def _download_qr(self, name: str) -> None:
        if not NAME_RE.match(name):
            self._error(HTTPStatus.BAD_REQUEST, "invalid name")
            return
        conf = helper_conf(name)
        png = qr_png(conf)
        self._send(
            200,
            png,
            "image/png",
            {"Content-Disposition": f'attachment; filename="{name}-qr.png"'},
        )


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
def main(argv: list[str]) -> int:
    cfg = read_config()
    ap = argparse.ArgumentParser(description="HomeVPN web panel")
    ap.add_argument("--host", default=cfg["WEB_HOST"])
    ap.add_argument("--port", type=int, default=int(cfg["WEB_PORT"]))
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-config", action="store_true",
                    help="validate configuration and exit")
    args = ap.parse_args(argv)

    Handler.cfg = cfg
    Handler.verbose = args.verbose

    if args.check_config:
        if not cfg.get("WEB_PASSWORD"):
            print("error: WEB_PASSWORD is empty in /etc/homevpn/web.env", file=sys.stderr)
            return 1
        if not os.access(HELPER, os.X_OK):
            print(f"error: {HELPER} is not executable", file=sys.stderr)
            return 1
        print("configuration ok")
        return 0

    if not cfg.get("WEB_PASSWORD"):
        print("error: no panel password; run: sudo hvctl web reset-password",
              file=sys.stderr)
        return 2

    try:
        httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    except OSError as exc:
        print(f"error: cannot bind {args.host}:{args.port}: {exc}", file=sys.stderr)
        return 1

    httpd.daemon_threads = True

    scheme = "http"
    cert, key = cfg.get("WEB_TLS_CERT", ""), cfg.get("WEB_TLS_KEY", "")
    if cert and key:
        import ssl

        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(cert, key)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        scheme = "https"

    host_display = socket.gethostname()
    print(f"HomeVPN web panel {VERSION} on {scheme}://{args.host}:{args.port} "
          f"(host {host_display})", flush=True)

    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
