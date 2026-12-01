"""Automated negative TLS, redirect rejection, and static security invariant tests.

Runs strictly against ephemeral loopback servers (127.0.0.1) with temporary
self-signed certificates. Never contacts external hosts or weakens TLS defaults.
"""
import http.server
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import traffic_monitor as monitor


class _QuietOKHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"<html><body><table><tr><td>1</td><td>140.120.1.1</td><td>1G</td><td>1G</td><td>2G</td><td>ok</td></tr></table></body></html>"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


class _QuietRedirectHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(302)
        self.send_header("Location", "http://127.0.0.1/downgrade")
        self.end_headers()

    def log_message(self, format, *args):
        pass


class SecurityNegativeTLSTests(unittest.TestCase):
    def test_self_signed_certificate_rejected_as_tls_error(self):
        if shutil.which("openssl") is None:
            self.skipTest("openssl unavailable")
        with tempfile.TemporaryDirectory() as folder:
            cert = Path(folder) / "cert.pem"
            key = Path(folder) / "key.pem"
            subprocess.run(
                [
                    "openssl", "req", "-x509", "-newkey", "rsa:2048",
                    "-keyout", str(key), "-out", str(cert),
                    "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1",
                ],
                check=True, capture_output=True, timeout=30,
            )
            server = http.server.HTTPServer(("127.0.0.1", 0), _QuietOKHandler)
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(certfile=str(cert), keyfile=str(key))
            server.socket = ctx.wrap_socket(server.socket, server_side=True)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                url = f"https://127.0.0.1:{port}/nchubody2.php?date=2026-12-02"
                real_request = monitor.urllib.request.Request

                def redirected_request(_orig_url, **kwargs):
                    return real_request(url, **kwargs)

                with patch.object(monitor.urllib.request, "Request", side_effect=redirected_request):
                    result = monitor.get_top100_data("140.120.1.1")
                self.assertEqual(result["status"], "unavailable")
                self.assertEqual(result["error_code"], "tls_error")
                self.assertIsNone(result["in_top1000"])
            finally:
                server.shutdown()
                server.server_close()

    def test_http_redirect_rejected_by_no_redirect_handler(self):
        server = http.server.HTTPServer(("127.0.0.1", 0), _QuietRedirectHandler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{port}/nchubody2.php?date=2026-12-02"
            real_request = monitor.urllib.request.Request

            def redirected_request(_orig_url, **kwargs):
                return real_request(url, **kwargs)

            with patch.object(monitor.urllib.request, "Request", side_effect=redirected_request):
                result = monitor.get_top100_data("140.120.1.1")
            self.assertEqual(result["status"], "unavailable")
            self.assertEqual(result["error_code"], "redirect_rejected")
            self.assertIsNone(result["in_top1000"])
        finally:
            server.shutdown()
            server.server_close()

    def test_no_tls_bypass_or_shell_true_in_production_sources(self):
        forbidden = (
            "allowsAnyHTTPSCertificate",
            "URLCredential(trust:",
            "kCFStreamSSLValidatesCertificateChain",
            "CERT_NONE",
            "check_hostname = False",
            "verify=False",
            "shell=True",
        )
        targets = (
            list((ROOT / "src").rglob("*.swift"))
            + list((ROOT / "Sources").rglob("*.swift"))
            + list((ROOT / "scripts").rglob("*.py"))
        )
        self.assertTrue(targets)
        for path in targets:
            text = path.read_text(encoding="utf-8", errors="ignore")
            for token in forbidden:
                self.assertNotIn(token, text, f"Forbidden security bypass token {token!r} found in {path}")


if __name__ == "__main__":
    unittest.main()
