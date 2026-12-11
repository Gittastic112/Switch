"""Sample the disposable Chrome windows independently of the installed Switch build."""
import argparse
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import time
from fixture import build_probe, validate_directory


def main(directory):
    validate_directory(directory)
    fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY)
    try:
        with tempfile.TemporaryDirectory(prefix="SwitchStackProbe-") as scratch:
            sample(fd, build_probe(Path(scratch)))
    finally:
        os.close(fd)


def record(directory_fd, name):
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory_fd)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as source:
        attrs = os.fstat(fd)
        if not stat.S_ISREG(attrs.st_mode) or attrs.st_uid != os.getuid() or attrs.st_size > 262_144:
            raise ValueError("Invalid fixture record")
        return json.loads(source.read(262_145))


def sample(directory_fd, probe):
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        data = record(directory_fd, "chrome-fixture.json")
        if data and "windowNumbers" in data:
            break
        time.sleep(0.05)
    else:
        raise SystemExit("No enrolled disposable Chrome windows")
    pid = data["pid"]
    if type(pid) is not int or pid <= 0:
        raise ValueError("Invalid fixture PID")
    by_number = {number: label for label, number in data["windowNumbers"].items()}
    if sorted(by_number.values()) not in (["W1"], ["W1", "W2"], ["W1", "W2", "W3"]):
        raise ValueError("Invalid fixture labels")
    profile = os.open("profile", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory_fd)
    try:
        if not os.readlink("SingletonLock", dir_fd=profile).endswith("-" + str(pid)):
            raise SystemExit("Disposable profile owner changed")
    finally:
        os.close(profile)
    out = os.open("fixture-stack-samples.jsonl", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                  0o600, dir_fd=directory_fd)
    with os.fdopen(out, "w", encoding="utf-8") as stream:
        end_seen = None
        while time.monotonic() < deadline and not os.access("stop-chrome-fixture", os.F_OK, dir_fd=directory_fd):
            before = record(directory_fd, "chrome-active.json")
            ids = [int(value) for value in subprocess.check_output([probe, str(pid)], timeout=3).splitlines()]
            after = record(directory_fd, "chrome-active.json")
            if after is None or after.get("window") not in (*by_number.values(), None) or type(after.get("sequence")) is not int:
                raise ValueError("Invalid fixture observation")
            order = [by_number[n] for n in ids if n in by_number]
            sample = {"time": time.time(), "chromeOrder": order, "pageWindow": after["window"],
                      "pageSequence": after["sequence"], "pageStable": before == after}
            stream.write(json.dumps(sample) + "\n")
            stream.flush()
            trial = record(directory_fd, "trial.json")
            if trial and trial["state"] in ("passed", "failed"):
                if end_seen is None:
                    end_seen = time.monotonic()
                if time.monotonic() - end_seen >= 1:
                    break
            time.sleep(0.05)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    main(parser.parse_args().directory)
