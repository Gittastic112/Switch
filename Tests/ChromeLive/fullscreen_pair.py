"""Prepare a disposable pair through pipes inherited by our own Chrome child."""
from contextlib import ExitStack, contextmanager
import fcntl
import json
import os
import select
import subprocess
import sys
import time


@contextmanager
def browser_process(args, use_pipe):
    """Chrome expects the command pipe on fd 3 and the reply pipe on fd 4."""
    with ExitStack() as cleanup:
        pipe = None
        keep = ()
        if use_pipe:
            def channels():
                ends = []
                for fd in os.pipe():
                    try:
                        duplicate = fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 5)
                    finally:
                        os.close(fd)
                    cleanup.callback(os.close, duplicate)
                    ends.append(duplicate)
                return ends
            read_commands, write_commands = channels()
            read_replies, write_replies = channels()
            pipe = Pipe(write_commands, read_replies)
            keep = (read_commands, write_replies)
            # exec preserves the PID and fixes only this child’s descriptor numbers.
            bootstrap = ("import os, sys; a,b=map(int,sys.argv[1:3]); "
                         "os.dup2(a,3); os.dup2(b,4); os.close(a); os.close(b); "
                         "os.execv(sys.argv[3], sys.argv[3:])")
            # The live trial identifies its disposable profile by the first Chrome flag.
            args = [sys.executable, "-I", "-c", bootstrap, str(read_commands), str(write_replies),
                    *args[:2], "--remote-debugging-pipe", *args[2:]]
        browser = cleanup.enter_context(subprocess.Popen(args, pass_fds=keep, stdin=subprocess.DEVNULL,
                                                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE))
        yield browser, pipe


class Pipe:
    def __init__(self, commands, replies):
        self.commands = commands
        self.replies = replies
        self.serial = 0
        self.pending = bytearray()

    def call(self, method, **params):
        self.serial += 1
        packet = json.dumps({"id": self.serial, "method": method, "params": params}).encode() + b"\0"
        if os.write(self.commands, packet) != len(packet):
            raise RuntimeError("Incomplete command to the disposable browser")
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            boundary = self.pending.find(0)
            if boundary < 0:
                ready, _, _ = select.select([self.replies], [], [], max(0, deadline - time.monotonic()))
                if not ready:
                    break
                chunk = os.read(self.replies, 65536)
                if not chunk or len(self.pending) + len(chunk) > 2_000_000:
                    raise RuntimeError("Invalid reply from fixture Chrome")
                self.pending.extend(chunk)
                continue
            reply = json.loads(self.pending[:boundary])
            del self.pending[:boundary + 1]
            if reply.get("id") != self.serial:
                continue
            if "error" in reply:
                raise RuntimeError("Disposable Chrome declined " + method)
            return reply["result"]
        raise RuntimeError("Disposable Chrome timed out on " + method)


def prepare(browser, pipe, directory, urls, numbers, probe):
    pid = browser.pid
    expected = {url: label for label, url in urls.items()}
    if set(expected.values()) != set("ABCD"):
        raise ValueError("Expected two fixture windows with two enrolled tabs each")

    def attest():
        if browser.poll() is not None or not os.readlink(directory / "profile/SingletonLock").endswith("-" + str(pid)):
            raise RuntimeError("Lost the disposable browser or its profile")
        if (directory / "stop-chrome-fixture").exists():
            raise RuntimeError("Fixture stopped during preparation")

    def command(method, **params):
        attest()
        return pipe.call(method, **params)

    def settled(label, window, state):
        tab = "A" if label == "W1" else "C"
        state_row = command("Browser.getWindowBounds", windowId=window)["bounds"]
        focus = json.loads((directory / "chrome-active.json").read_text())
        if state_row.get("windowState") != state or focus.get("pid") != pid or focus.get("label") != tab:
            return False
        if state == "fullscreen":
            visible = subprocess.check_output([probe, str(pid), str(numbers["W1"]), str(numbers["W2"])], timeout=3)
            return {int(value) for value in visible.splitlines()} == {numbers[label]}
        return True

    def wait_until(predicate, description):
        deadline = time.monotonic() + 9
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(0.12)
        raise RuntimeError("Could not confirm " + description)

    targets = {expected[entry["url"]]: entry["targetId"] for entry in command("Target.getTargets")["targetInfos"]
               if entry["type"] == "page" and entry["url"] in expected}
    if set(targets) != set(expected.values()):
        raise RuntimeError("The disposable browser did not expose the four synthetic tabs")
    windows = {tab: command("Browser.getWindowForTarget", targetId=target)["windowId"] for tab, target in targets.items()}
    if windows["A"] != windows["B"] or windows["C"] != windows["D"] or windows["A"] == windows["C"]:
        raise RuntimeError("Disposable browser tab and window identities disagreed")

    for label, tab in (("W1", "A"), ("W2", "C"), ("W1", "A")):
        window = windows[tab]
        command("Target.activateTarget", targetId=targets[tab])
        state = command("Browser.getWindowBounds", windowId=window)["bounds"]["windowState"]
        if state != "fullscreen":
            wait_until(lambda: settled(label, window, "normal"), label + " before entering full screen")
            command("Browser.setWindowBounds", windowId=window, bounds={"windowState": "fullscreen"})
        wait_until(lambda: settled(label, window, "fullscreen"), label + " alone on its full-screen desktop")
        time.sleep(0.75)
        wait_until(lambda: settled(label, window, "fullscreen"), label + " after the Space transition")
    if not all(command("Browser.getWindowBounds", windowId=windows[tab])["bounds"]["windowState"] == "fullscreen"
               for tab in ("A", "C")):
        raise RuntimeError("Both disposable windows must still be in full screen")
    return {"pid": pid, "states": {"W1": "fullscreen", "W2": "fullscreen"}, "visited": ["W1", "W2", "W1"],
            "selected": {"W1": "A", "W2": "C"}, "front": "W1", "uniqueVisibleWindowVerified": True}
