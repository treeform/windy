#!/usr/bin/env python3
"""Run the WebSocket protocol checks in an Apple Silicon iOS simulator."""

import argparse
import json
from pathlib import Path
import plistlib
import shlex
import subprocess
import sys
import tempfile
import threading


ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))
from run_ws_protocols import FixtureServer, SUCCESS, TIMEOUT

BUNDLE_ID = "local.treeform.windy.websockettests"
EXECUTABLE = "WebSocketChecks"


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
    """Choose any booted iPhone or a compatible installed iPhone simulator."""
    inventory = json.loads(subprocess.check_output(
        ["xcrun", "simctl", "list", "devices", "available", "--json"],
        text=True,
    ))
    devices = [
        device
        for runtime, entries in inventory["devices"].items()
        if ".iOS-" in runtime
        for device in entries
        if device["name"].startswith("iPhone")
    ]
    if not devices:
        raise RuntimeError("No iPhone simulator runtime is installed.")
    return next((d["udid"] for d in devices if d["state"] == "Booted"),
                devices[0]["udid"])


def run_test(device, bundle):
    """Launch the test and verify the four loopback handshake requests."""
    subprocess.run(["xcrun", "simctl", "install", device, str(bundle)], check=True)
    try:
        with FixtureServer(bundle.parent) as server:
            host, port = server.server_address
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                launch = [
                    "xcrun", "simctl", "launch", "--terminate-running-process",
                    "--console", device, BUNDLE_ID, f"ws://{host}:{port}",
                ]
                try:
                    result = subprocess.run(
                        launch, timeout=TIMEOUT, capture_output=True, text=True,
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
                server.verify()
            finally:
                server.shutdown()
                thread.join()
    finally:
        subprocess.run(["xcrun", "simctl", "uninstall", device, BUNDLE_ID])


def main():
    """Boot a simulator when needed and run the test app."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", help="Simulator UDID or booted")
    args = parser.parse_args()
    device = args.device or available_simulator()
    subprocess.run(["xcrun", "simctl", "bootstatus", device, "-b"], check=True)
    with tempfile.TemporaryDirectory(prefix="windy-ios-websocket-") as directory:
        run_test(device, build_bundle(Path(directory)))


if __name__ == "__main__":
    main()
