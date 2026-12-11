"""Check the installed release or a newly signed bundle in its private build staging directory."""

import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys


PROJECT = Path(__file__).resolve().parents[1]
BUILD = PROJECT / "build"
APP = BUILD / "Switch.app"
APP_ID = "local.macproductivity.Switch"
APPLE_EVENTS = "com.apple.security.automation.apple-events"

# Deny synthetic input, legacy captures and continuous capture. The optional
# selected-window still preview uses ScreenCaptureKit's SCScreenshotManager.
BLOCKED_IMPORTS = {
    "_AXUIElementPostKeyboardEvent", "_CGPostKeyboardEvent", "_CGEventCreateKeyboardEvent",
    "_CGEventPost", "_CGEventPostToPid", "_CGEventPostToPSN", "_CGEventTapPostEvent",
    "_CGWindowListCopyWindowInfo", "_CGWindowListCreateImage", "_CGWindowListCreateImageFromArray",
    "_CGDisplayCreateImage", "_CGDisplayCreateImageForRect", "_CGDisplayStreamCreate",
    "_CGDisplayStreamCreateWithDispatchQueue", "_OBJC_CLASS_$_SCStream",
    "_OBJC_CLASS_$_SCRecordingOutput", "_OBJC_CLASS_$_SCScreenshotConfiguration",
    "_CGImageDestinationCreateWithURL", "_OBJC_CLASS_$_NSURLConnection",
    "_socket", "_connect", "_connectx", "_sendto", "_sendmsg", "_getaddrinfo",
    "_CFStreamCreatePairWithSocketToHost", "_CFReadStreamCreateForHTTPRequest",
}
BLOCKED_IMPORT_PREFIXES = ("_nw_connection_", "_nw_listener_", "_nw_browser_", "_curl_easy_")
BLOCKED_IMPORT_NAMES = ("NSURLSession", "URLSession", "NWConnection")
# Selectors occur in the Objective-C method name table even for Swift callers.
# Limit the compiled capture surface to a desktop-independent window and a still image.
BLOCKED_CAPTURE_MARKERS = (
    b"initWithDisplay:", b"captureImageInRect:", b"captureSampleBufferWithFilter:",
    b"captureScreenshotWithRect:", b"captureScreenshotWithFilter:", b"setFileURL:",
    b"setOutputURL:", b"addRecordingOutput:", b"startCaptureWithCompletionHandler:",
)
TRIAL_MARKERS = (
    b"--live-test", b"--chrome-live-test", b"--chrome-window-live-test", b"--chrome-windows-live-test",
    b"--chrome-cold-live-test", b"--chrome-fullscreen-live-test", b"--chrome-peer-live-test",
    b"--chrome-three-windows-live-test", b"--chrome-address-three-windows-live-test",
    b"chrome-fixture.json", b"chrome-tab-events.jsonl", b"local.macproductivity.Switch.LiveTests",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_layout():
    contents = APP / "Contents"
    executable = contents / "MacOS" / "Switch"
    require(executable.is_file() and os.access(executable, os.X_OK), "Missing Switch executable")
    require(APP == BUILD / "Switch.app" or
            (APP.name == "Switch.app" and APP.parent.parent == BUILD and APP.parent.name.startswith(".Switch-build.")),
            "Expected the installed bundle or one in a release staging directory")
    files = {contents / "Info.plist", contents / "_CodeSignature" / "CodeResources", executable}
    directories = {APP, contents, contents / "MacOS", contents / "_CodeSignature"}
    for path in [PROJECT.parent, PROJECT, BUILD, APP.parent, APP, *APP.rglob("*")]:
        mode = path.lstat().st_mode
        require(not stat.S_ISLNK(mode), f"Unexpected symbolic link: {path}")
        require(mode & 0o022 == 0, f"Group- or world-writable path: {path}")
        if path.is_relative_to(APP) and stat.S_ISDIR(mode):
            require(path in directories, f"Unexpected bundle directory: {path}")
        elif path.is_relative_to(APP):
            require(path in files and stat.S_ISREG(mode), f"Unexpected bundle file: {path}")
            require(path == executable or mode & 0o111 == 0, f"Unexpected additional executable: {path}")
    with (contents / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    require(info.get("CFBundleIdentifier") == APP_ID and info.get("CFBundleExecutable") == "Switch",
            "Unexpected release bundle identity or executable")
    return executable


def check_signature(architecture):
    command = ["/usr/bin/codesign", "--display", "--arch", architecture]
    # codesign writes its descriptive display to stderr and its XML entitlement blob to stdout.
    metadata = subprocess.run(command + ["--verbose=4", APP], check=True, capture_output=True, text=True).stderr
    flags = re.search(r"^CodeDirectory .*?\bflags=0x([0-9a-fA-F]+)", metadata, re.MULTILINE)
    require(flags and int(flags[1], 16) & 0x10000, f"Missing Hardened Runtime on {architecture}")
    require(f"Identifier={APP_ID}" in metadata.splitlines(), "Unexpected signing identifier")
    blob = subprocess.run(command + ["--entitlements", "-", "--xml", APP], check=True, capture_output=True).stdout
    entitlements = plistlib.loads(blob)
    require(set(entitlements) == {APPLE_EVENTS} and entitlements[APPLE_EVENTS] is True,
            f"Unexpected signed entitlements on {architecture}: {entitlements!r}")


def check_binary(executable, architecture):
    links = subprocess.check_output(["/usr/bin/otool", "-arch", architecture, "-L", executable], text=True)
    libraries = [line.strip().split(" (compatibility version ", 1)[0]
                 for line in links.splitlines() if line.startswith(("\t", " "))]
    require(libraries, f"No linked libraries reported for {architecture}")
    for library in libraries:
        require(library.startswith(("/System/Library/", "/usr/lib/")) and ".." not in Path(library).parts,
                f"Non-system dependency on {architecture}: {library}")
    symbols = subprocess.check_output(["/usr/bin/nm", "-arch", architecture, "-u", executable], text=True)
    imports = {line.split()[-1] for line in symbols.splitlines() if line.strip()}
    blocked = sorted(symbol for symbol in imports if symbol in BLOCKED_IMPORTS
                     or symbol.split("$", 1)[0] in BLOCKED_IMPORTS
                     or symbol.startswith(BLOCKED_IMPORT_PREFIXES)
                     or any(name in symbol for name in BLOCKED_IMPORT_NAMES))
    require(not blocked, f"Unexpected direct imports on {architecture}: {blocked}")


def verify():
    executable = check_layout()
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", APP], check=True)
    architectures = subprocess.check_output(["/usr/bin/lipo", "-archs", executable], text=True).split()
    require(architectures, "No release architectures found")
    for architecture in architectures:
        check_signature(architecture)
        check_binary(executable, architecture)
    data = executable.read_bytes()
    for marker in TRIAL_MARKERS:
        require(marker not in data, f"Found embedded fixture marker {marker!r}")
    for marker in BLOCKED_CAPTURE_MARKERS:
        require(marker not in data, f"Found blocked capture selector {marker!r}")
    if b"SCScreenshotManager" in data:
        require(b"initWithDesktopIndependentWindow:" in data and b"captureImageWithFilter:" in data,
                "Expected the single-window still preview API")

    # These invocations should exit before AppKit, TCC, hotkeys or fixture setup.
    for args in (["--chrome-cold-live-test", "SwitchTrial-00000000-0000-0000-0000-000000000000"],
                 ["--check", "--extra"], ["-psn_invalid"]):
        result = subprocess.run([executable, *args], capture_output=True, timeout=3)
        require(result.returncode == os.EX_USAGE, f"Unexpected exit {result.returncode} for {args}")
    print(f"Release checks passed ({', '.join(architectures)}): signature, runtime, entitlements, "
          "bundle permissions, direct dependencies/imports, fixture markers, and CLI rejection.")


if __name__ == "__main__":
    try:
        require(len(sys.argv) <= 2, "Usage: verify_release.py [staged-release-bundle]")
        if len(sys.argv) == 2:
            requested = Path(sys.argv[1])
            require(not requested.is_symlink() and not requested.parent.is_symlink(), "Unexpected bundle symlink")
            APP = requested.resolve(strict=True)
        verify()
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        sys.exit(f"Release check failed: {error}")
