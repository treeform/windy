"""Run the native or Emscripten WebSocket client against a loopback fixture."""

import argparse
import base64
import hashlib
import subprocess
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote


OFFERS = ["windy.v1", "windy.v2"]
SELECTIONS = {
    "/legacy": None,
    "/selected": "windy.v2",
    "/missing": None,
    "/wrong": "windy.other",
}
WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
WELCOME = b"windy-ready"
SUCCESS = "WebSocket protocols ok"
TIMEOUT = 30


class FixtureServer(ThreadingHTTPServer):
    """Track requests so client-side errors cannot hide handshake failures."""

    def __init__(self, directory):
        super().__init__(
            ("127.0.0.1", 0), partial(FixtureHandler, directory=directory)
        )
        self.paths = set()
        self.failures = []
        self.lock = threading.Lock()

    def check_offer(self, path, offers, key):
        """Record the request and verify the requested subprotocols in order."""
        with self.lock:
            if path not in SELECTIONS:
                problem = f"Unexpected WebSocket request to {path}"
            elif not key:
                problem = f"Missing Sec-WebSocket-Key at {path}"
            else:
                expected = [] if path == "/legacy" else OFFERS
                problem = None
                if offers != expected:
                    problem = f"{path} offered {offers!r}, expected {expected!r}"
            if problem:
                self.failures.append(problem)
            else:
                self.paths.add(path)
            return problem

    def verify(self):
        """Require the client to reach every handshake scenario."""
        with self.lock:
            problems = list(self.failures)
            missing = sorted(SELECTIONS.keys() - self.paths)
        if missing:
            problems.append(f"No valid WebSocket request at {', '.join(missing)}")
        if problems:
            raise AssertionError("\n".join(problems))


class FixtureHandler(SimpleHTTPRequestHandler):
    """Upgrade loopback WebSocket requests and serve the browser build."""

    protocol_version = "HTTP/1.1"
    extensions_map = {
        **SimpleHTTPRequestHandler.extensions_map,
        ".wasm": "application/wasm",
    }

    def end_headers(self):
        """Enable cross-origin isolation for browser builds with pthreads."""
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        super().end_headers()

    def do_GET(self):
        """Send the selected protocol and the welcome message after upgrade."""
        if self.headers.get("Upgrade", "").lower() != "websocket":
            super().do_GET()
            return

        offers = [
            offer.strip()
            for value in self.headers.get_all("Sec-WebSocket-Protocol", [])
            for offer in value.split(",")
        ]
        key = self.headers.get("Sec-WebSocket-Key")
        problem = self.server.check_offer(self.path, offers, key)
        if problem:
            self.send_error(400, problem)
            return

        accept = base64.b64encode(
            hashlib.sha1((key + WEBSOCKET_GUID).encode("ascii")).digest()
        ).decode("ascii")
        self.send_response_only(101, "Switching Protocols")
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        if (selection := SELECTIONS[self.path]) is not None:
            self.send_header("Sec-WebSocket-Protocol", selection)
        self.close_connection = True

        try:
            self.end_headers()
            self.wfile.write(bytes((0x81, len(WELCOME))) + WELCOME)
            self.connection.settimeout(TIMEOUT)
            self.echo_frames()
        except OSError:
            # Clients can close the socket as soon as they reject the upgrade.
            pass

    def echo_frames(self):
        """Echo short client text, binary, and close frames."""
        while header := self.rfile.read(2):
            if len(header) != 2 or header[0] not in (0x81, 0x82, 0x88):
                return
            opcode, size = header
            if not 0x80 <= size <= 0xFD:
                return
            size &= 0x7F
            mask = self.rfile.read(4)
            payload = self.rfile.read(size)
            if len(mask) != 4 or len(payload) != size:
                return
            content = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
            self.wfile.write(bytes((opcode, size)) + content)
            if opcode == 0x88:
                return

    def log_message(self, format, *args):
        """Leave the test output to the runner."""


def run_browser(artifact, address):
    """Wait for the Emscripten test to report success in Chromium."""
    from playwright.sync_api import sync_playwright

    with sync_playwright() as playwright:
        browser = playwright.chromium.launch()
        page = browser.new_page()
        diagnostics = []
        page.on("console", lambda message: diagnostics.append(message.text))
        page.on("pageerror", lambda error: diagnostics.append(str(error)))
        try:
            with page.expect_console_message(
                predicate=lambda message: message.text == SUCCESS,
                timeout=TIMEOUT * 1000,
            ):
                page.goto(f"http://{address}/{quote(artifact.name)}")
        except Exception:
            for message in diagnostics:
                print(message)
            raise
        finally:
            browser.close()
    print(SUCCESS)


def main():
    """Run the supplied client and verify its loopback handshake requests."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifact", type=Path, help="executable or Emscripten HTML")
    artifact = parser.parse_args().artifact.resolve(strict=True)

    with FixtureServer(artifact.parent) as server:
        address = f"{server.server_address[0]}:{server.server_address[1]}"
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            if artifact.suffix == ".html":
                run_browser(artifact, address)
            else:
                subprocess.run(
                    [str(artifact), f"ws://{address}"], check=True, timeout=TIMEOUT
                )
        finally:
            server.shutdown()
            thread.join()
        server.verify()


if __name__ == "__main__":
    main()
