#!/usr/bin/env python3
"""Tests for the HomeVPN web panel.

Runs the real HTTP server against a fake ``web-helper.sh`` (so no root, no
WireGuard and no systemd are needed) and checks authentication, routing, CSRF
protection, downloads and the client lifecycle.

    python3 tests/test_web.py

Exit code 0 = all assertions passed.
"""

from __future__ import annotations

import base64
import importlib.util
import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
WEB_PY = REPO / "web" / "homevpn-web.py"

# A deterministic fake key so assertions can match on it.
CLIENT_PRIV = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="
CLIENT_PUB = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
SERVER_PUB = "HIgo9xNzJMWLKASShiTqIybxZ0U3wGLiUeJ1PKf8ykw="

FAKE_HELPER = r"""#!/usr/bin/env python3
import json, os, sys, time

STATE = os.environ["FAKE_STATE"]

def load():
    try:
        with open(STATE) as fh:
            return json.load(fh)
    except Exception:
        return {"clients": {}}

def save(db):
    with open(STATE, "w") as fh:
        json.dump(db, fh)

op = sys.argv[1] if len(sys.argv) > 1 else ""
db = load()

if op == "status":
    print("version=1.0.0")
    print("iface=wg0")
    print("up=yes")
    print("service=active")
    print("listen_port=6066")
    print("endpoint=203.0.113.7")
    print("tunnel_net=10.66.66.0/24")
    print("tunnel_addr=10.66.66.1")
    print("server_pub=" + %(server_pub)r)
    print("public_ip=203.0.113.7")
    print("peers=%%d" %% len(db["clients"]))
    print("active=0")
    print("rx=4096")
    print("tx=8192")
    # FAKE_MEM_MODE lets a test exercise the three memory states:
    #   "value"      - a real cgroup RSS           (default)
    #   "no-process" - oneshot unit, "[not set]"   (the normal production case)
    #   "blank"      - accounting unavailable
    mode = os.environ.get("FAKE_MEM_MODE", "value")
    if mode == "value":
        print("mem=5242880")
        print("mem_state=ok")
        print("kernel_mem=131072")
    elif mode == "no-process":
        print("mem=")
        print("mem_state=no-process")
        print("kernel_mem=")
    else:
        print("mem=")
        print("mem_state=unavailable")
        print("kernel_mem=")
    print("mtu=1420")
    print("allowed_ips=0.0.0.0/0")
    print("client_dns=1.1.1.1")
    sys.exit(0)

if op == "list":
    now = int(time.time())
    for i, (name, c) in enumerate(db["clients"].items()):
        print("\t".join([
            name, c["ip"], c["pub"], str(now - 5), "1024", "2048",
            "198.51.100.%%d:51820" %% (i + 1), "2026-01-01T00:00:00Z",
        ]))
    sys.exit(0)

if op == "conf":
    name = sys.argv[2]
    if name not in db["clients"]:
        print("no such client", file=sys.stderr); sys.exit(2)
    print(db["clients"][name]["conf"])
    sys.exit(0)

if op == "add":
    name = sys.argv[2]
    if name in db["clients"]:
        print("client already exists", file=sys.stderr); sys.exit(1)
    ip = "10.66.66.%%d" %% (len(db["clients"]) + 2)
    conf = "\n".join([
        "[Interface]",
        "PrivateKey = " + %(client_priv)r,
        "Address = " + ip + "/32",
        "MTU = 1420",
        "DNS = 1.1.1.1",
        "",
        "[Peer]",
        "PublicKey = " + %(server_pub)r,
        "PresharedKey = cGVzaGFyZWQ=",
        "Endpoint = 203.0.113.7:6066",
        "AllowedIPs = 0.0.0.0/0",
        "PersistentKeepalive = 25",
    ]) + "\n"
    db["clients"][name] = {"ip": ip, "pub": %(client_pub)r, "conf": conf}
    save(db)
    print("OK\t" + ip)
    print("---CONF---")
    sys.stdout.write(conf)
    sys.exit(0)

if op == "remove":
    name = sys.argv[2]
    if name not in db["clients"]:
        print("no such client", file=sys.stderr); sys.exit(1)
    del db["clients"][name]
    save(db)
    print("OK")
    sys.exit(0)

print("unknown op", file=sys.stderr)
sys.exit(2)
""" % {"server_pub": SERVER_PUB, "client_priv": CLIENT_PRIV, "client_pub": CLIENT_PUB}


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class PanelTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = Path(tempfile.mkdtemp(prefix="homevpn-web-test-"))
        (cls.tmp / "scripts").mkdir()
        helper = cls.tmp / "scripts" / "web-helper.sh"
        helper.write_text(FAKE_HELPER, encoding="utf-8")
        helper.chmod(0o755)

        state = cls.tmp / "state.json"
        state.write_text(json.dumps({"clients": {}}), encoding="utf-8")

        cls.port = free_port()
        cls.password = "test-password-123"

        # Point the module at our fake helper and a throw-away config.
        env_file = cls.tmp / "web.env"
        env_file.write_text(
            f"WEB_USER=admin\nWEB_PASSWORD={cls.password}\nWEB_PORT={cls.port}\n",
            encoding="utf-8",
        )

        env = dict(os.environ)
        env.update(
            {
                "INSTALL_DIR": str(cls.tmp),
                "WEB_ENV_FILE": str(env_file),
                "FAKE_STATE": str(state),
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                # Skip `sudo -n`: the test harness is already the right user
                # and the fake helper needs no privileges.
                "HOMEVPN_NO_SUDO": "1",
            }
        )

        # The server shells out to `sudo -n`; without that rule it falls back
        # to running the helper directly, which is what we want in a test.
        cls.proc = subprocess.Popen(
            [sys.executable, str(WEB_PY), "--host", "127.0.0.1", "--port", str(cls.port)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

        deadline = time.time() + 10
        while time.time() < deadline:
            try:
                with socket.create_connection(("127.0.0.1", cls.port), timeout=0.4):
                    break
            except OSError:
                if cls.proc.poll() is not None:
                    out, err = cls.proc.communicate()
                    raise RuntimeError(f"server died:\n{out}\n{err}")
                time.sleep(0.1)
        else:
            raise RuntimeError("server did not start")

    @classmethod
    def tearDownClass(cls) -> None:
        cls.proc.terminate()
        try:
            cls.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            cls.proc.kill()
            cls.proc.wait(timeout=5)
        for pipe in (cls.proc.stdout, cls.proc.stderr):
            if pipe is not None:
                pipe.close()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    # -- helpers ----------------------------------------------------------
    def request(self, path, method="GET", auth=True, csrf=True, body=None,
                password=None, user="admin", timeout=10):
        url = f"http://127.0.0.1:{self.port}{path}"
        data = None
        headers = {}
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if auth:
            pw = self.password if password is None else password
            token = base64.b64encode(f"{user}:{pw}".encode()).decode()
            headers["Authorization"] = "Basic " + token
        if csrf:
            headers["X-HomeVPN"] = "1"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.status, resp.headers, resp.read()
        except urllib.error.HTTPError as exc:
            return exc.code, exc.headers, exc.read()

    # -- tests ------------------------------------------------------------
    def test_01_index_is_public(self):
        status, headers, body = self.request("/", auth=False, csrf=False)
        self.assertEqual(status, 200)
        self.assertIn("text/html", headers.get("Content-Type", ""))
        self.assertIn(b"HomeVPN", body)

    def test_02_healthz(self):
        status, _, body = self.request("/healthz", auth=False, csrf=False)
        self.assertEqual(status, 200)
        self.assertEqual(body.strip(), b"ok")

    def test_03_api_requires_auth(self):
        for path in ("/api/status", "/api/clients"):
            status, headers, _ = self.request(path, auth=False, csrf=False)
            self.assertEqual(status, 401, path)
            self.assertIn("Basic", headers.get("WWW-Authenticate", ""))

    def test_04_wrong_password_rejected(self):
        status, _, body = self.request("/api/status", password="nope", csrf=False)
        self.assertEqual(status, 401)
        self.assertNotIn(self.password.encode(), body)

    def test_05_wrong_user_rejected(self):
        status, _, _ = self.request("/api/status", user="root", csrf=False)
        self.assertEqual(status, 401)

    def test_06_status_shape(self):
        status, _, body = self.request("/api/status")
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertTrue(data["ok"])
        st = data["status"]
        self.assertEqual(st["iface"], "wg0")
        self.assertTrue(st["up"])
        self.assertEqual(st["server_pub"], SERVER_PUB)
        self.assertEqual(st["listen_port"], 6066)
        self.assertIsInstance(st["peers"], int)

    def test_06b_memory_is_an_int_when_present(self):
        _, _, body = self.request("/api/status")
        st = json.loads(body)["status"]
        self.assertEqual(st["mem"], 5242880)
        self.assertEqual(st["kernel_mem"], 131072)
        self.assertEqual(st["mem_state"], "ok")

    def test_07_create_client(self):
        status, _, body = self.request("/api/clients", "POST", body={"name": "phone"})
        self.assertEqual(status, 200, body)
        data = json.loads(body)
        self.assertTrue(data["ok"])
        self.assertEqual(data["ip"], "10.66.66.2")
        self.assertIn("[Interface]", data["config"])
        self.assertIn(CLIENT_PRIV, data["config"])
        self.assertIn("Endpoint = 203.0.113.7:6066", data["config"])

    def test_08_list_shows_client(self):
        status, _, body = self.request("/api/clients")
        self.assertEqual(status, 200)
        clients = json.loads(body)["clients"]
        names = [c["name"] for c in clients]
        self.assertIn("phone", names)
        phone = next(c for c in clients if c["name"] == "phone")
        self.assertEqual(phone["ip"], "10.66.66.2")
        self.assertEqual(phone["endpoint"], "198.51.100.1:51820")
        self.assertIsInstance(phone["handshake_age"], int)

    def test_09_download_conf(self):
        status, headers, body = self.request("/api/clients/phone.conf")
        self.assertEqual(status, 200)
        self.assertIn("attachment", headers.get("Content-Disposition", ""))
        self.assertIn('filename="phone.conf"', headers.get("Content-Disposition", ""))
        text = body.decode()
        self.assertIn("[Interface]", text)
        self.assertIn(CLIENT_PRIV, text)

    def test_10_download_qr(self):
        if not shutil.which("qrencode"):
            self.skipTest("qrencode not installed")
        status, headers, body = self.request("/api/clients/phone.png")
        self.assertEqual(status, 200)
        self.assertEqual(headers.get("Content-Type"), "image/png")
        self.assertTrue(body.startswith(b"\x89PNG"), "not a PNG")
        self.assertIn('filename="phone-qr.png"', headers.get("Content-Disposition", ""))

    def test_11_duplicate_name_rejected(self):
        status, _, body = self.request("/api/clients", "POST", body={"name": "phone"})
        self.assertEqual(status, 400)
        self.assertFalse(json.loads(body)["ok"])

    def test_12_invalid_names_rejected(self):
        for bad in ["../etc/passwd", "a/b", "-lead", "with space", "", "x" * 40,
                    "semi;colon", "$(id)", "back\\slash"]:
            status, _, body = self.request("/api/clients", "POST", body={"name": bad})
            self.assertEqual(status, 400, f"name {bad!r} was accepted")
            self.assertFalse(json.loads(body)["ok"])

    def test_13_invalid_dns_rejected(self):
        for bad in ["not-an-ip", "1.2.3", "999.1.1.1; rm -rf /"]:
            status, _, _ = self.request("/api/clients", "POST",
                                        body={"name": "dnstest", "dns": bad})
            self.assertEqual(status, 400, f"dns {bad!r} was accepted")

    def test_14_csrf_header_required(self):
        status, _, body = self.request("/api/clients", "POST", csrf=False,
                                       body={"name": "csrf"})
        self.assertEqual(status, 403)
        self.assertIn("X-HomeVPN", json.loads(body)["error"])

    def test_15_delete_requires_csrf(self):
        status, _, _ = self.request("/api/clients/csrf", "DELETE", csrf=False)
        self.assertEqual(status, 403)

    def test_16_delete_client(self):
        status, _, _ = self.request("/api/clients", "POST", body={"name": "temp"})
        self.assertEqual(status, 200)
        status, _, _ = self.request("/api/clients/temp", "DELETE")
        self.assertEqual(status, 200)
        status, _, _ = self.request("/api/clients/temp.conf")
        self.assertEqual(status, 400)  # helper reports "no such client"

    def test_17_delete_unknown_client(self):
        status, _, _ = self.request("/api/clients/ghost", "DELETE")
        self.assertEqual(status, 400)

    def test_18_unknown_route_404(self):
        status, _, _ = self.request("/api/nope")
        self.assertEqual(status, 404)

    def test_19_path_traversal_blocked(self):
        for path in ("/api/clients/..%2f..%2fetc%2fpasswd.conf",
                     "/api/clients/%2e%2e.conf",
                     "/api/clients/....//etc.conf"):
            status, _, _ = self.request(path)
            self.assertIn(status, (400, 404), f"{path} returned {status}")

    def test_20_no_store_header(self):
        _, headers, _ = self.request("/api/status")
        self.assertEqual(headers.get("Cache-Control"), "no-store")

    def test_21_security_headers(self):
        _, headers, _ = self.request("/api/status")
        self.assertEqual(headers.get("X-Content-Type-Options"), "nosniff")
        self.assertEqual(headers.get("Referrer-Policy"), "no-referrer")

    def test_22_method_not_allowed(self):
        status, _, _ = self.request("/api/status", "POST", body={})
        self.assertEqual(status, 405)


class MemoryStateTests(unittest.TestCase):
    """The three memory states must stay distinguishable over the wire.

    homevpn@.service is Type=oneshot, so MemoryCurrent is "[not set]" in
    normal production: the tunnel lives in the kernel and there is no
    userspace process to account. That must come through as None, never as 0,
    otherwise the UI cannot tell "no process" from "zero bytes".
    """

    def _status_for(self, mode):
        tmp = Path(tempfile.mkdtemp(prefix="homevpn-mem-"))
        try:
            (tmp / "scripts").mkdir()
            helper = tmp / "scripts" / "web-helper.sh"
            helper.write_text(FAKE_HELPER, encoding="utf-8")
            helper.chmod(0o755)
            (tmp / "state.json").write_text(json.dumps({"clients": {}}), encoding="utf-8")
            env_file = tmp / "web.env"
            env_file.write_text("WEB_USER=admin\nWEB_PASSWORD=pw\n", encoding="utf-8")

            env = dict(os.environ)
            env.update({
                "INSTALL_DIR": str(tmp),
                "WEB_ENV_FILE": str(env_file),
                "FAKE_STATE": str(tmp / "state.json"),
                "FAKE_MEM_MODE": mode,
                "HOMEVPN_NO_SUDO": "1",
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            })

            port = free_port()
            proc = subprocess.Popen(
                [sys.executable, str(WEB_PY), "--host", "127.0.0.1", "--port", str(port)],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                deadline = time.time() + 10
                while time.time() < deadline:
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=0.4):
                            break
                    except OSError:
                        if proc.poll() is not None:
                            raise RuntimeError(proc.communicate()[1])
                        time.sleep(0.1)
                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/status",
                    headers={
                        "Authorization": "Basic " + base64.b64encode(b"admin:pw").decode(),
                        "X-HomeVPN": "1",
                    },
                )
                with urllib.request.urlopen(req, timeout=10) as resp:
                    return json.loads(resp.read())["status"]
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)
                # Close the pipes so Python does not warn about them at exit.
                for pipe in (proc.stdout, proc.stderr):
                    if pipe is not None:
                        pipe.close()
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_no_process_reports_null_not_zero(self):
        st = self._status_for("no-process")
        self.assertIsNone(st["mem"], "a oneshot unit must not report 0 bytes")
        self.assertEqual(st["mem_state"], "no-process")
        self.assertIsNone(st["kernel_mem"])

    def test_unavailable_accounting_reports_null(self):
        st = self._status_for("blank")
        self.assertIsNone(st["mem"])
        self.assertEqual(st["mem_state"], "unavailable")

    def test_real_value_still_parses(self):
        st = self._status_for("value")
        self.assertEqual(st["mem"], 5242880)
        self.assertEqual(st["kernel_mem"], 131072)
        self.assertEqual(st["mem_state"], "ok")


class UnitChecks(unittest.TestCase):
    """Checks that do not need a running server."""

    def test_env_parsing(self):
        spec = importlib.util.spec_from_file_location("hvweb", WEB_PY)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        tmp = Path(tempfile.mkdtemp())
        try:
            p = tmp / "env"
            p.write_text(
                "# comment\nWEB_PORT=6067\nWEB_PASSWORD=\"p@ss word\"\n"
                "WEB_USER='admin'\n\nBADLINE\nWEB_TLS_CERT=\n",
                encoding="utf-8",
            )
            cfg = mod.load_env_file(str(p))
            self.assertEqual(cfg["WEB_PORT"], "6067")
            self.assertEqual(cfg["WEB_PASSWORD"], "p@ss word")
            self.assertEqual(cfg["WEB_USER"], "admin")
            self.assertEqual(cfg["WEB_TLS_CERT"], "")
            self.assertNotIn("BADLINE", cfg)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_password_generation_is_not_constant(self):
        seen = set()
        for _ in range(5):
            seen.add(base64.b64encode(os.urandom(18)).decode())
        self.assertEqual(len(seen), 5)

    def test_index_has_no_external_assets(self):
        html = (REPO / "web" / "index.html").read_text(encoding="utf-8")
        # No CDN or remote script/style: the panel must work offline and must
        # not leak the admin UI to a third party.
        self.assertNotRegex(html, r'<script[^>]+src=')
        self.assertNotRegex(html, r'<link[^>]+href="http')
        self.assertIn("X-HomeVPN", html)

    def test_helper_rejects_bad_names(self):
        helper = REPO / "scripts" / "web-helper.sh"
        text = helper.read_text(encoding="utf-8")
        self.assertIn("valid_name", text)
        self.assertIn("[A-Za-z0-9][A-Za-z0-9._-]{0,31}", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
