"""Exercise install.sh with real curl, HTTPS redirects and controlled failures."""

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import platform
import re
import shutil
import ssl
import subprocess
import tarfile
import tempfile
import threading
import unittest


REPO = Path(__file__).resolve().parents[1]
RELEASE = "klang-v0.2.2-" + {
    ("Darwin", "arm64"): "macos-arm64-core",
    ("Darwin", "x86_64"): "macos-x64",
    ("Linux", "aarch64"): "linux-arm64-cloud",
    ("Linux", "arm64"): "linux-arm64-cloud",
    ("Linux", "x86_64"): "linux-x64",
}[(platform.system(), platform.machine())]
ORIGIN = f"/kense-labs/klang/releases/download/v0.2.2/{RELEASE}.tar.gz"
COMPILER = """#!/bin/sh
set -eu
while [ "$1" != -o ]; do shift; done
printf '#!/bin/sh\necho test-kpm resumed\n' > "$2"
chmod 755 "$2"
"""


def command(*args, **kwargs):
    return subprocess.run(args, check=True, capture_output=True, timeout=15, **kwargs)


def make_test_certificate(directory):
    (directory / "index").touch()
    (directory / "serial").write_text("01\n")
    (directory / "ca.cnf").write_text("""\
[ca]
default_ca = test
[test]
new_certs_dir = .
database = index
serial = serial
private_key = key.pem
default_md = sha256
policy = policy
x509_extensions = extensions
[policy]
commonName = supplied
[extensions]
basicConstraints = critical,CA:TRUE
subjectAltName = DNS:github.com
""")
    command("openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
            "-subj", "/CN=github.com", "-keyout", "key.pem", "-out", "req.pem", cwd=directory)
    # A guest clock can step backward while the retry is in progress.
    start = (datetime.now(timezone.utc) - timedelta(days=1)).strftime("%Y%m%d%H%M%SZ")
    command("openssl", "ca", "-batch", "-selfsign", "-config", "ca.cnf",
            "-startdate", start, "-days", "1", "-in", "req.pem", "-out", "cert.pem", cwd=directory)
    return directory / "cert.pem", directory / "key.pem"


@contextmanager
def serve(payload, actions, context):
    requests = []
    redirects = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            if self.path == ORIGIN:
                redirects.append(self.path)
                self.send_response(302)
                self.send_header("Location", f"/asset/{len(redirects)}")
                self.end_headers()
                return
            index = int(self.path.rsplit("/", 1)[1]) - 1
            offset = self.headers.get("Range", "bytes=0-")
            start = int(offset.split("=")[1].split("-")[0])
            requests.append(start)
            if index >= len(actions):
                self.send_error(500)
                return
            action = actions[index]
            if action in {"missing", "unavailable"}:
                self.send_error(404 if action == "missing" else 503)
                return
            if action == "reject":
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{len(payload)}")
                self.end_headers()
                return
            if action == "ignore":
                start = 0
            remaining = payload[start:]
            if action == "corrupt":
                remaining = bytes([remaining[0] ^ 0xff]) + remaining[1:]
            self.send_response(206 if start else 200)
            self.send_header("Content-Length", str(len(remaining) + (action == "long-length")))
            if start:
                self.send_header("Content-Range", f"bytes {start}-{len(payload) - 1}/{len(payload)}")
            self.end_headers()
            try:
                if action in {"timeout", "disconnect"}:
                    self.wfile.write(remaining[:len(payload) // 4])
                    self.wfile.flush()
                    if action == "timeout":
                        threading.Event().wait(1.25)
                else:
                    self.wfile.write(remaining)
            except (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError):
                pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.socket = context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server.server_port, requests, redirects
        finally:
            server.shutdown()
            thread.join()


class InstallTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory(prefix="kpm-install-ca-")
        cls.addClassCleanup(scratch.cleanup)
        cls.cert, key = make_test_certificate(Path(scratch.name).resolve())
        cls.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.context.load_cert_chain(cls.cert, key)

    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="kpm-install-test-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        compiler = self.root / RELEASE / "k"
        compiler.parent.mkdir()
        compiler.write_text(COMPILER)
        compiler.chmod(0o755)
        archive = self.root / "compiler.tar.gz"
        with tarfile.open(archive, "w:gz") as compressed:
            compressed.add(compiler.parent, arcname=RELEASE)
        self.payload = archive.read_bytes()
        self.cut = len(self.payload) // 4

        self.source = self.root / "source"
        self.source.mkdir()
        installer = (REPO / "install.sh").read_text()
        installer = re.sub(r"digest=[0-9a-f]{64}", f"digest={sha256(self.payload).hexdigest()}", installer)
        (self.source / "install.sh").write_text(installer)
        (self.source / "kpm.k").touch()
        shutil.copytree(REPO / "src", self.source / "src")
        self.prefix = self.root / "install with space"
        bin_dir = self.prefix / "bin"
        bin_dir.mkdir(parents=True)
        self.previous = self.prefix / "libexec/kpm/build.old/kpm"
        self.previous.parent.mkdir(parents=True)
        self.previous.write_text("#!/bin/sh\necho previous kpm\n")
        self.previous.chmod(0o755)
        self.binary = bin_dir / "kpm"
        self.binary.symlink_to("../libexec/kpm/build.old/kpm")
        self.tmp = self.root / "tmp"
        self.tmp.mkdir()

    def install(self, actions):
        with serve(self.payload, actions, self.context) as (port, offsets, redirects):
            wrapper = self.root / "curl"
            curl = shutil.which("curl")
            args = [curl, "--disable", "--connect-to", f"github.com:443:127.0.0.1:{port}",
                    "--noproxy", "github.com", "--cacert", str(self.cert)]
            wrapper.write_text("#!/usr/bin/env python3\nimport os, sys\n"
                               f"os.execv({curl!r}, {args!r} + sys.argv[1:] + ['--max-time', '1'])\n")
            wrapper.chmod(0o755)
            env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}", TMPDIR=str(self.tmp))
            env.pop("KPM_K", None)
            result = subprocess.run(["sh", str(self.source / "install.sh"), "--prefix", str(self.prefix)],
                                    env=env, capture_output=True, text=True, timeout=20)
        self.assertFalse(list(self.tmp.iterdir()))
        self.assertEqual(len(redirects), len(offsets))
        return result, offsets

    def assert_recovered(self, actions, offsets):
        result, actual = self.install(actions)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(actual, offsets)
        self.assertEqual(command(self.binary).stdout, b"test-kpm resumed\n")
        for name in ("kpm-detach", "kpm-runas"):
            self.assertTrue(os.access(self.binary.resolve().with_name(name), os.X_OK))
        self.assertEqual(command(self.previous).stdout, b"previous kpm\n")

    def assert_rolled_back(self, actions, offsets, diagnostic):
        result, actual = self.install(actions)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(diagnostic, result.stderr)
        self.assertEqual(actual, offsets)
        self.assertEqual(self.binary.resolve(), self.previous)
        self.assertEqual(command(self.binary).stdout, b"previous kpm\n")
        self.assertEqual(list(self.previous.parent.parent.iterdir()), [self.previous.parent])

    def test_resume_after_timeout(self):
        self.assert_recovered(["timeout", "complete"], [0, self.cut])

    def test_restart_when_server_ignores_range(self):
        self.assert_recovered(["disconnect", "ignore", "complete"], [0, self.cut, 0])

    def test_restart_when_server_rejects_range(self):
        self.assert_recovered(["disconnect", "reject", "complete"], [0, self.cut, 0])

    def test_accept_verified_complete_file_after_range_rejection(self):
        self.assert_recovered(["long-length", "reject"], [0, len(self.payload)])

    def test_retry_on_transient_http_error(self):
        self.assert_recovered(["unavailable", "complete"], [0, 0])

    def test_restart_when_resumed_bytes_do_not_match_digest(self):
        self.assert_recovered(["disconnect", "corrupt", "complete"], [0, self.cut, 0])

    def test_reject_corrupt_archive(self):
        self.assert_rolled_back(["corrupt"], [0], "SHA-256 verification failed")

    def test_exhausted_retries_leave_previous_install(self):
        self.assert_rolled_back(["disconnect"] * 3, [0, self.cut, self.cut * 2],
                                "K download failed after 3 attempts")

    def test_nonretryable_http_error(self):
        self.assert_rolled_back(["missing"], [0], "HTTP 404")


if __name__ == "__main__":
    unittest.main(verbosity=2)
