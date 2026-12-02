#!/usr/bin/env python3
"""Run the WebSocket protocol checks in an Apple Silicon iOS simulator."""

import argparse
from http.client import HTTPConnection
import json
from pathlib import Path
import plistlib
import re
import select
import shlex
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "local.treeform.windy.websockettests"
EXECUTABLE = "WebSocketChecks"
SUCCESS = "WebSocket protocols ok"
TIMEOUT = 30
SIMULATOR_COMMAND_TIMEOUT = 120


def build_bundle(directory):
    """Build and package the native test client."""
    bundle = directory / f"{EXECUTABLE}.app"
    bundle.mkdir()
    (bundle / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleExecutable": EXECUTABLE,
        "CFBundleName": EXECUTABLE,
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0",
        "MinimumOSVersion": "16.0",
        "UIDeviceFamily": [1, 2],
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
        "NSAppTransportSecurity": {"NSAllowsArbitraryLoads": True},
    }))
    sdk = subprocess.check_output(
        ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"],
        text=True,
    ).strip()
    flags = f"-target arm64-apple-ios16.0-simulator -isysroot {shlex.quote(sdk)}"
    subprocess.run([
        "nim", "c", "--os:ios", "--cpu:arm64", "--cc:clang", "--noMain:on",
        f"--passC:{flags}", f"--passL:{flags}",
        f"--nimcache:{directory / 'nimcache'}", f"--out:{bundle / EXECUTABLE}",
        "tests/ios_websocket_protocols.nim",
    ], cwd=ROOT, check=True)
    return bundle


def available_simulator():
    """Choose a booted iPhone or an iPhone in the newest installed runtime."""
    inventory = json.loads(subprocess.check_output(
        ["xcrun", "simctl", "list", "devices", "available", "--json"],
        text=True,
    ))
    runtimes = []
    for identifier, devices in inventory["devices"].items():
        match = re.search(r"\.iOS-(\d+(?:-\d+){0,2})", identifier)
        if match:
            version = tuple(map(int, match[1].split("-")))
            runtimes.append((version, match.end() == len(identifier), devices))
    devices = [
        device
        for _, _, entries in sorted(runtimes, key=lambda item: item[:2], reverse=True)
        for device in entries
        if device["name"].startswith("iPhone")
    ]
    if not devices:
        raise RuntimeError("No iPhone simulator runtime is installed.")
    return next((d["udid"] for d in devices if d["state"] == "Booted"),
                devices[0]["udid"])


def run_client(device, bundle, address):
    """Run the packaged test client against the Mummy server."""
    print("Installing the WebSocket test app", flush=True)
    subprocess.run(
        ["xcrun", "simctl", "install", device, str(bundle)],
        check=True, timeout=SIMULATOR_COMMAND_TIMEOUT,
    )
    try:
        print("Launching the WebSocket test app", flush=True)
        launch = [
            "xcrun", "simctl", "launch", "--terminate-running-process",
            "--console", device, BUNDLE_ID, address,
        ]
        try:
            result = subprocess.run(
                launch, timeout=SIMULATOR_COMMAND_TIMEOUT,
                capture_output=True, text=True,
            )
        except subprocess.TimeoutExpired as error:
            for output in (error.stdout, error.stderr):
                if output:
                    print(output.decode(errors="replace"), end="", file=sys.stderr)
            raise
        print(result.stdout, end="")
        print(result.stderr, end="", file=sys.stderr)
        result.check_returncode()
        if SUCCESS not in result.stdout.splitlines():
            raise RuntimeError("The iOS app did not report success.")
    finally:
        print("Removing the WebSocket test app", flush=True)
        subprocess.run(
            ["xcrun", "simctl", "uninstall", device, BUNDLE_ID],
            timeout=SIMULATOR_COMMAND_TIMEOUT,
        )


def run_test(device, bundle, fixture):
    """Run the Mummy fixture and verify its recorded handshake requests."""
    with subprocess.Popen([str(fixture)], stdout=subprocess.PIPE, text=True) as server:
        try:
            if not select.select([server.stdout], [], [], TIMEOUT)[0]:
                raise RuntimeError("The WebSocket test server did not start.")
            address = server.stdout.readline().strip()
            if not address.startswith("ws://127.0.0.1:"):
                raise RuntimeError(f"Unexpected WebSocket test server address: {address!r}")
            run_client(device, bundle, address)
            connection = HTTPConnection(address.removeprefix("ws://"), timeout=TIMEOUT)
            try:
                connection.request("GET", "/verify")
                with connection.getresponse() as response:
                    if response.status != 200:
                        error = response.read().decode(errors="replace")
                        raise RuntimeError(f"WebSocket test server: {error}")
            finally:
                connection.close()
        finally:
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill()


def main():
    """Boot a simulator when needed and run the test app."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path, help="Compiled tests/ws_fixture server")
    parser.add_argument("--device", help="Simulator UDID or booted")
    args = parser.parse_args()
    fixture = args.fixture.resolve(strict=True)
    device = args.device or available_simulator()
    print(f"Waiting for iOS simulator {device}", flush=True)
    subprocess.run(
        ["xcrun", "simctl", "bootstatus", device, "-b"], check=True, timeout=300,
    )
    with tempfile.TemporaryDirectory(prefix="windy-ios-websocket-") as directory:
        run_test(device, build_bundle(Path(directory)), fixture)


if __name__ == "__main__":
    main()
