"""Run local tabs in a disposable Chrome profile and record page focus and visibility.

Pass a fresh, owner-only SwitchTrial-<UUID> directory under the macOS user
temporary directory. Read chrome-active.json for the selected label. Create
stop-chrome-fixture to close this browser and remove its temporary profile.
The default opens six tabs in one window. Use --two-windows or --three-windows for overlapping windows with two tabs each.
"""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import signal
import stat
import subprocess
import tempfile
import threading
import time
from fullscreen_pair import browser_process, prepare


CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"


def publish(path, data):
    # Switch may read state on another thread between browser events.
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        json.dump(data, output)
    os.replace(output.name, path)


def pipe_lines(stream, stop):
    # Helpers can inherit stderr after the browser exits. Never wait on EOF
    # or on a trailing newline while the owning thread is shutting down.
    fd = stream.fileno()
    pending = b""
    while not stop.is_set():
        readable, _, _ = select.select([fd], [], [], 0.2)
        if not readable:
            continue
        chunk = os.read(fd, 64 * 1024)
        if not chunk:
            if pending:
                yield pending
            return
        *lines, pending = (pending + chunk).split(b"\n")
        yield from lines


def observe(stream, journal, directory, marker, pid, windows, first_ready):
    pattern = re.compile(rb'"SwitchFixture\|' + marker.encode("ascii") +
                         rb'\|([ABCDEF])\|(load|visibility|focus|blur)\|(visible|hidden)\|([01])"')
    window_for = {label: window for window, labels in windows.items() for label in labels}
    loaded = set()
    current = None
    sequence = 0
    for line in stream:
        match = pattern.search(line)
        if not match:
            continue
        label, event, visibility, focus = (part.decode("ascii") for part in match.groups())
        if label not in window_for:
            continue
        if event == "load":
            loaded.add(label)
        # Two windows can both have a visible tab. Only one document has keyboard focus.
        selected = visibility == "visible" and focus == "1"
        if selected and event != "blur":
            current = label
        elif not selected and current == label:
            current = None
        sequence += 1
        record = {"sequence": sequence, "label": label, "window": window_for[label], "event": event,
                  "visible": visibility == "visible", "focused": focus == "1"}
        journal.write(json.dumps(record) + "\n")
        journal.flush()
        publish(directory / "chrome-active.json",
                {"pid": pid, "label": current, "window": window_for.get(current),
                 "ready": loaded == window_for.keys(),
                 "sequence": sequence})
        if loaded.issuperset(windows["W1"]):
            first_ready.set()


def window_numbers(probe, browser, previous, expected_count):
    # The first window is enrolled before we even ask Chrome to open W2.
    # This associates local labels with WindowServer IDs independently of AX.
    deadline = time.monotonic() + 8
    while browser.poll() is None and time.monotonic() < deadline:
        output = subprocess.check_output([probe, str(browser.pid)], timeout=3)
        ids = {int(value) for value in output.splitlines()}
        new_ids = ids.difference(previous.values())
        if len(ids) == expected_count and len(new_ids) == 1 and set(previous.values()) <= ids:
            return {**previous, "W" + str(expected_count): new_ids.pop()}
        time.sleep(0.1)
    raise RuntimeError("Could not identify the disposable Chrome windows in WindowServer")


def validate_directory(directory):
    attrs = directory.lstat()
    if (not stat.S_ISDIR(attrs.st_mode) or stat.S_IMODE(attrs.st_mode) != 0o700
            or attrs.st_uid != os.getuid()
            or directory.resolve().parent != Path(tempfile.gettempdir()).resolve()
            or not re.fullmatch(r"SwitchTrial-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", directory.name, re.I)):
        raise ValueError("Expected a private SwitchTrial directory in the user temporary directory")


def build_probe(directory):
    probe = directory / "window-numbers"
    subprocess.run(["/usr/bin/xcrun", "clang", "-fobjc-arc", "-Wall", "-Werror", "-framework", "Foundation",
                    "-framework", "CoreGraphics", Path(__file__).resolve().with_name("window_numbers.m"), "-o", probe],
                   check=True, timeout=60)
    return probe


def run(directory, window_count, fullscreen_pair=False):
    validate_directory(directory)
    os.umask(0o077)
    stop_file = directory / "stop-chrome-fixture"
    manifest = directory / "chrome-fixture.json"
    if manifest.exists() or stop_file.exists():
        raise ValueError("Use a fresh trial directory")
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    with ExitStack() as cleanup:
        journal = cleanup.enter_context((directory / "chrome-tab-events.jsonl").open("x", encoding="utf-8"))
        base = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="chrome-pages-", dir=directory)))
        profile = directory / "profile"
        profile.mkdir(mode=0o700)
        cleanup.callback(shutil.rmtree, profile)
        page = base / "tab.html"
        shutil.copyfile(Path(__file__).with_name("tab.html"), page)
        marker = secrets.token_hex(16)
        windows = {"W1": list("ABCDEF")} if window_count == 1 else {"W1": ["A", "B"], "W2": ["C", "D"]}
        if window_count == 3:
            windows["W3"] = ["E", "F"]
        probe = build_probe(base)
        urls = {label: page.as_uri() + "?window=" + window + "&tab=" + label + "&marker=" + marker
                for window, labels in windows.items() for label in labels}
        args = [
            CHROME, "--user-data-dir=" + str(profile), "--no-first-run",
            "--no-default-browser-check", "--disable-sync", "--disable-extensions",
            "--disable-background-networking", "--disable-component-update",
            "--host-resolver-rules=MAP * ~NOTFOUND", "--use-mock-keychain",
            "--enable-logging=stderr", "--new-window", "--window-size=820,600",
        ]
        first_urls = [urls[label] for label in windows["W1"]]
        with browser_process(args + ["--window-position=72,76"] + first_urls, fullscreen_pair) as (browser, control):
            observer = None
            stop_observer = threading.Event()
            result = 0
            try:
                layout = {"pid": browser.pid, "profile": str(profile), "windows": windows,
                          "mode": {1: "one-window", 2: "two-windows", 3: "three-windows"}[window_count]}
                publish(manifest, layout)
                publish(directory / "chrome-active.json",
                        {"pid": browser.pid, "label": None, "window": None, "ready": False, "sequence": 0})
                first_ready = threading.Event()
                lines = pipe_lines(browser.stderr, stop_observer)
                observer = threading.Thread(target=observe, args=(lines, journal, directory, marker,
                                                                  browser.pid, windows, first_ready))
                observer.start()
                enrolled = False
                while not stop.wait(0.2) and not stop_file.exists():
                    if browser.poll() is not None:
                        result = browser.returncode
                        break
                    if not enrolled and first_ready.is_set():
                        if not os.readlink(profile / "SingletonLock").endswith("-" + str(browser.pid)):
                            raise RuntimeError("The test profile no longer belongs to the fixture browser")
                        numbers = window_numbers(probe, browser, {}, 1)
                        for count in range(2, window_count + 1):
                            next_urls = [urls[label] for label in windows["W" + str(count)]]
                            position = "--window-position=" + ("140,124" if count == 2 else "210,172")
                            # Overlap the windows. Each has a visible edge even when behind its sibling.
                            subprocess.run(args + [position] + next_urls,
                                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                           stderr=subprocess.DEVNULL, check=True, timeout=15)
                            numbers = window_numbers(probe, browser, numbers, count)
                        publish(manifest, {**layout, "windowNumbers": numbers})
                        enrolled = True
                    if fullscreen_pair and enrolled and (directory / "prepare-fullscreen").is_file():
                        (directory / "prepare-fullscreen").unlink()
                        try:
                            verification = prepare(browser, control, directory, urls, numbers, probe)
                            publish(directory / "fullscreen-state.json", {"ready": True, **verification})
                        except RuntimeError as error:
                            publish(directory / "fullscreen-state.json", {"ready": False, "issue": str(error)})
            finally:
                # This handle belongs to our new process and fresh profile.
                if browser.poll() is None:
                    browser.terminate()
                    try:
                        browser.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        browser.kill()
                        browser.wait()
                if observer is not None:
                    stop_observer.set()
                    observer.join()
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--two-windows", dest="window_count", action="store_const", const=2)
    group.add_argument("--three-windows", dest="window_count", action="store_const", const=3)
    group.add_argument("--fullscreen-pair", action="store_true",
                       help="Open two windows with a process-private pipe. Touch prepare-fullscreen to enter or revisit their Spaces.")
    parser.set_defaults(window_count=1)
    arguments = parser.parse_args()
    raise SystemExit(run(arguments.directory, 2 if arguments.fullscreen_pair else arguments.window_count, arguments.fullscreen_pair))
