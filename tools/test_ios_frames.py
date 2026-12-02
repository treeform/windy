#!/usr/bin/env python3
"""Measure continuous and on-demand MetalKit callbacks in an iOS simulator."""

import argparse
from pathlib import Path
import plistlib
import shlex
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "local.treeform.windy.frames"
SUCCESS = "Actual MetalKit on-demand callback checks passed."
SIMULATOR_TIMEOUT = 120


def build(target, output, executable, main=True):
    """Cross-compile a Nim test with the Apple Silicon simulator SDK."""
    sdk = subprocess.check_output(
        ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True
    ).strip()
    flags = f"-target arm64-apple-ios16.0-simulator -isysroot {shlex.quote(sdk)}"
    subprocess.run([
        "nim", "c", "--os:ios", "--cpu:arm64", "--cc:clang", "--threads:on",
        f"--noMain:{'off' if main else 'on'}",
        f"--passC:{flags}", f"--passL:{flags}",
        f"--nimcache:{output / ('nimcache-' + target)}",
        f"--out:{executable}", f"tests/{target}.nim",
    ], cwd=ROOT, check=True)


def run_metal_test(device, output):
    """Build and run an app that measures real MetalKit callbacks."""
    bundle = output / "FrameChecks.app"
    bundle.mkdir()
    (bundle / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleExecutable": "FrameChecks",
        "CFBundleName": "FrameChecks",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0",
        "MinimumOSVersion": "16.0",
        "UIDeviceFamily": [1, 2],
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
    }))
    build("ios_frame_callbacks", output, bundle / "FrameChecks", main=False)
    subprocess.run(
        ["xcrun", "simctl", "install", device, str(bundle)],
        check=True, timeout=SIMULATOR_TIMEOUT,
    )
    try:
        result = subprocess.run([
            "xcrun", "simctl", "launch", "--terminate-running-process",
            "--console", device, BUNDLE_ID,
        ], timeout=SIMULATOR_TIMEOUT, capture_output=True, text=True)
        print(result.stdout, end="")
        print(result.stderr, end="")
        result.check_returncode()
        if SUCCESS not in result.stdout:
            raise RuntimeError("The native app did not report successful frame checks.")
    finally:
        subprocess.run(
            ["xcrun", "simctl", "uninstall", device, BUNDLE_ID],
            timeout=SIMULATOR_TIMEOUT,
        )


def main():
    """Run the scheduler and MetalKit checks in a booted iOS simulator."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", default="booted", help="Simulator UDID")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="windy-ios-frames-") as directory:
        output = Path(directory)
        run_metal_test(args.device, output)
        executable = output / "frames"
        build("ios_frames", output, executable)
        subprocess.run(
            ["xcrun", "simctl", "spawn", args.device, str(executable)],
            check=True, timeout=30,
        )


if __name__ == "__main__":
    main()
