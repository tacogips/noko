"""Independent decoder of the extension record of a settings file.

controls() shows that the fields land in their places and that a record of
another or no version is refused, also under `python -O`. Run as a program it
runs them. Stdlib only.
"""
import sys

VERSION = "1"


def netstrings(text):
    data, pos, out = text.encode(), 0, []
    while pos < len(data):
        colon = data.index(b":", pos)  # ValueError without one
        digits = data[pos:colon]
        # ASCII digits only: a sign could move the cursor back or hold it still.
        if not digits.isdigit():
            raise ValueError(f"netstring length {digits!r}")
        end = colon + 1 + int(digits)
        if end > len(data):
            raise ValueError("netstring shorter than its length")
        out.append(data[colon + 1:end].decode())
        pos = end
    return out


def record(text):
    """The record as a dict. ValueError for another version than VERSION."""
    it = iter(netstrings(text))
    # Read outside any assert, which optimization would remove with the read.
    version = next(it, None)
    if version != VERSION:
        raise ValueError(f"settings record version {version!r}")
    r = {k: next(it) for k in ("assistance", "vendor", "model", "port", "enabled", "storage")}
    r["directories"] = [next(it) for _ in range(int(next(it)))]
    r["instances"] = []
    for _ in range(int(next(it))):
        inst = {k: next(it) for k in ("identity", "workflow", "source", "workdir", "variables")}
        inst["events"] = [{k: next(it) for k in ("binding", "sourceId", "kind", "schedule", "sourceEnabled",
                                                 "bindingEnabled", "mapped", "mirror")}
                          for _ in range(int(next(it)))]
        r["instances"].append(inst)
    return r


def bounded(call, lines=10_000):
    """call(), ended by RuntimeError after that many traced lines, so a decoder
    that stops advancing fails a control before it exhausts memory."""
    left = lines

    def trace(frame, event, arg):
        nonlocal left
        if event == "line":
            left -= 1
            if left < 0:
                raise RuntimeError("no progress")
        return trace

    previous = sys.gettrace()
    sys.settrace(trace)
    try:
        return call()
    finally:
        sys.settrace(previous)


def controls():
    """Returns the names of the controls that did not behave."""
    # Written by hand: length, colon, bytes. Every field has its own value.
    head = "9:an-helper9:synthetic7:model-x4:43211:17:storage1:13:dir1:0"
    valid = "1:1" + head
    want = {"assistance": "an-helper", "vendor": "synthetic", "model": "model-x", "port": "4321",
            "enabled": "1", "storage": "storage", "directories": ["dir"], "instances": []}
    failed = []
    try:
        if record(valid) != want:
            failed.append("fields out of place")
    except (ValueError, StopIteration):
        failed.append("a valid record was refused")
    for name, text in (("later version", "1:2" + head), ("no version", head), ("empty", "")):
        try:
            record(text)
        except ValueError:
            continue
        failed.append(name)
    # Empty fields next to each other, then two bytes in one character.
    try:
        if netstrings("0:0:2:\u00e91:x") != ["", "", "\u00e9", "x"]:
            failed.append("empty or multibyte field")
    except ValueError:
        failed.append("empty or multibyte field refused")
    for name, text in (("negative length", "-3:"), ("signed length", "+1:a"), ("empty length", ":a"),
                       ("spaced length", " 1:a"), ("no colon", "3abc"), ("truncated", "5:ab")):
        try:
            bounded(lambda: netstrings(text))
        except ValueError:
            continue
        except RuntimeError:
            pass
        failed.append(name)
    return failed


if __name__ == "__main__":
    broken = controls()
    if broken:
        print(f"settings record controls failed: {broken}")
        sys.exit(1)
    print("settings record controls ok")
