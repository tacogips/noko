"""Whole command cases of `noko apple` against a fake Mac
(docs/migration/noko-apple-read.md, section 7.2).

usage: check.py run <driver> <noko> <dir> [<case>...]

The driver runs the production reader with fake_osascript.py as its program, so
no case reaches an Apple app or a permission dialog. Expected values are written
by hand from the design. The shipped noko is only given arguments that stop
before a process starts.
"""
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import base64
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import time
import traceback
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path.append(str(ROOT / "tests"))
import case_selection  # noqa: E402
PROCESS_LIMIT = 1800
NOW = 1767323045  # 2026-01-02T03:04:05Z


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def observed(ok, fault, what):
    """The behaviour one seeded fault of the mutation run shows. The run counts a
    mutant only when its case fails here, so each fault has its own line."""
    require(ok, f"[{fault}] {what}")


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def iso(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Result:
    def __init__(self, done, log):
        self.code, self.out, self.err, self.log = done.returncode, done.stdout, done.stderr, log
        self.json = json.loads(done.stdout) if done.stdout.startswith(b"{") else None

    def data(self):
        require(self.code == 0 and self.json and self.json["ok"],
                f"failed: {self.code} {self.out!r} {self.err[-600:]!r}\n{self.log[-2000:]}")
        return self.json["data"]

    def failed(self, code, status):
        equal((self.code, self.json and self.json.get("code")), (status, code), f"failure ({self.log[-2000:]})")
        return self.json["message"]


GROWTH_MESSAGES = {
    "FILE_TOO_LARGE": "The result is larger than the limit.",
    "CONFLICT": "The list changed while it was read. Start again without --after.",
}


def growth_refusal(result, code):
    result.failed(code, 2)
    expected = json.dumps(dict(ok=False, code=code, message=GROWTH_MESSAGES[code]), separators=(",", ":"))
    equal((result.out, result.err), ((expected + "\n").encode(), b""), "exact growth error shape")


def growth_refusal_controls():
    code = "FILE_TOO_LARGE"
    body = dict(ok=False, code=code, message=GROWTH_MESSAGES[code])
    page = dict(items=["private snippet"], next_cursor="cursor")
    good = json.dumps(body, separators=(",", ":")).encode()
    growth_refusal(Result(SimpleNamespace(returncode=2, stdout=good + b"\n", stderr=b""), ""), code)
    for extra in (dict(data=page), dict(page=page), dict(items=page["items"]), dict(next_cursor="cursor"),
                  dict(error=dict(page=page)), dict(message=body["message"] + " private snippet")):
        wrong = json.dumps({**body, **extra}, separators=(",", ":")).encode()
        expect_bad_growth(wrong + b"\n", code)
    expect_bad_growth(good[:-1] + b',"ok":false}\n', code)
    try:
        Result(SimpleNamespace(returncode=2, stdout=good + b'\n{"page":{}}\n', stderr=b""), "")
    except json.JSONDecodeError:
        pass
    else:
        raise AssertionError("a second growth output page parsed as one object")


def expect_bad_growth(out, code):
    result = Result(SimpleNamespace(returncode=2, stdout=out, stderr=b""), "")
    try:
        growth_refusal(result, code)
    except AssertionError as error:
        require(str(error).startswith("exact growth error shape:"), "growth control failed at another assertion")
    else:
        raise AssertionError("growth error shape accepted a mutated reply")


class Case:
    def __init__(self, run, name):
        self.run = run
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir(mode=0o700)
        self.program = self.dir / "osascript-fake"
        words = [sys.executable, "-IB", str(HERE / "fake_osascript.py"), str(self.dir)]
        self.program.write_text("#!/bin/sh\nexec " + " ".join(shlex.quote(w) for w in words) + ' "$@"\n')
        self.program.chmod(0o700)

    def environment(self):
        return {"HOME": str(self.home), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin", "SECRET_MARKER": "leak"}

    def records(self):
        path = self.dir / "records.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def apple(self, *args, world=None, mode=None, limit=0, program=None, data=None):
        (self.dir / "mode.json").write_text(json.dumps(mode or {"kind": "world", "world": world or {}}))
        log = self.dir / "events.log"
        log.unlink(missing_ok=True)
        # With data the command reads those bytes from standard input, else none.
        source = {"stdin": subprocess.DEVNULL} if data is None else {"input": data}
        done = subprocess.run(
            [str(self.run.driver), str(program or self.program), str(self.home), str(NOW), str(limit), *args],
            cwd=self.dir, env=self.environment(), capture_output=True, timeout=PROCESS_LIMIT, **source)
        result = Result(done, log.read_text(errors="replace") if log.exists() else "")
        require(result.code != 70 and result.code >= 0, f"driver exit {result.code}: {done.stderr[-800:]!r}")
        return result


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def transport(c):
    c.apple("notes", "search", "--query", "needle-7").data()
    record = c.records()[-1]
    equal(record["argv"], ["-l", "JavaScript", "-"], "arguments of the program")
    require("needle-7" in record["script"], "the query is in the script")
    require(not any("needle-7" in a for a in record["argv"]), "the query is in the arguments")
    for name in ("SECRET_MARKER", "HOME", "TMPDIR"):
        require(name not in record["env"], f"{name} reached the program")


CALENDARS = [{"source": "iCloud", "title": "Work"}, {"source": "Work", "title": "Home"}]


def event(name, at, calendar, all_day=False):
    return {"id": name, "title": "t-" + name, "start": NOW + at, "end": NOW + at + 60, "allDay": all_day,
            "calendar": calendar}


def calendar(c):
    world = {"sources": ["iCloud", "Work", ""], "calendars": CALENDARS,
             "events": [event("b", 200, 1), event("x", 150, 0), event("c", 100, 1, True), event("a", 200, 1)]}
    equal(c.apple("calendar", "sources", world=world).data(), ["iCloud", "Work", ""], "sources")
    equal(c.apple("calendar", "list", world=world).data(), ["Work", "Home"], "calendars")
    chosen = c.apple("calendar", "events", "--source", "Work", world=world).data()
    equal([e["id"] for e in chosen["items"]], ["c", "a", "b"], "events of the source Work")
    equal(chosen["items"][0], {"id": "c", "title": "t-c", "start": iso(NOW + 100), "end": iso(NOW + 160),
                               "all_day": True}, "the all-day event")
    equal(chosen["next_cursor"], None, "one page")
    every = c.apple("calendar", "events", world=world).data()
    equal([e["id"] for e in every["items"]], ["c", "x", "a", "b"], "all events")
    equal(c.apple("calendar", "events", "--source", "none", world=world).data()["items"], [], "no such source")


def calendar_denied(c):
    messages = {
        0: "noko may not read this yet. Run: noko apple permissions request --domain calendar",
        1: "Allow full access in System Settings, Privacy & Security, Calendars.",
        2: "Allow full access in System Settings, Privacy & Security, Calendars.",
        4: "Only adding is allowed. Run: noko apple permissions request --domain calendar",
    }
    for state, message in messages.items():
        for command in ("events", "list"):
            r = c.apple("calendar", command, world={"state": {"0": state}, "calendars": CALENDARS})
            observed(not (r.code == 0 and r.json and r.json["ok"]), "denied_as_empty",
                     "a refused calendar was answered as data")
            equal(r.failed("PERMISSION_DENIED", 4), message, f"state {state} {command}")
            require("EVENT store" not in r.log, "the store was created without permission")


def reminders(c):
    def item(name, due=None, done=None):
        return {"id": name, "title": name, "completed": done is not None, "due": due, "done": done, "calendar": 0}

    world = {"calendars": [{"source": "iCloud", "title": "List", "type": 1}],
             "reminders": [item("undated"), item("done", done=25), item("second", due=20), item("first", due=10)]}

    def ids(*args):
        return [r["id"] for r in c.apple("reminders", "list", *args, world=world).data()["items"]]

    def at(seconds):
        return f"1970-01-01T00:00:{seconds}Z"

    equal(ids("--start", at("00.500"), "--end", at("20")), ["first"], "from 0.5 to 20")
    equal(ids("--start", at("20"), "--end", at("30")), ["second", "done"], "from 20 to 30")
    equal(ids(), ["first", "second", "done", "undated"], "no bounds")
    rows = c.apple("reminders", "list", world=world).data()["items"]
    equal(rows[0], {"id": "first", "title": "first", "completed": False, "due": at("10")}, "a due reminder")
    equal(rows[2], {"id": "done", "title": "done", "completed": True, "due": None}, "a completed reminder")
    c.apple("reminders", "list", world={**world, "never": True}).failed("TIMEOUT", 6)


def note(name, body, modified="2026-01-01T00:00:00Z"):
    return {"id": name, "name": "n-" + name, "body": body, "modified": modified}


def notes(c):
    body = "<div>caf\u00e9 \U0001F600</div>"
    world = {"notes": {"accounts": [
        {"id": "A", "name": "one", "folders": [
            {"id": "F", "name": "f", "notes": [note("1", body), note("2", "", None)]}]},
        {"id": "B", "name": "two", "folders": [{"id": "G", "name": "g", "notes": []}]}]}}
    equal(c.apple("notes", "accounts", world=world).data(), [{"id": "A", "name": "one"}, {"id": "B", "name": "two"}],
          "accounts")
    equal(c.apple("notes", "folders", world=world).data(), [{"id": "F", "name": "f"}, {"id": "G", "name": "g"}],
          "all folders")
    equal(c.apple("notes", "folders", "--account", "B", world=world).data(), [{"id": "G", "name": "g"}],
          "folders of one account")
    listed = c.apple("notes", "list", "--folder", "F", world=world).data()
    equal(listed["items"], [{"id": "1", "name": "n-1", "modificationDate": "2026-01-01T00:00:00.000Z"},
                            {"id": "2", "name": "n-2", "modificationDate": None}], "notes of a folder")
    equal(c.apple("notes", "get", "--id", "1", world=world).data(), {"id": "1", "name": "n-1", "body": body}, "a note")
    c.apple("notes", "get", "--id", "9", world=world).failed("NOT_FOUND", 5)


def notes_world(*entries, **extra):
    return {"notes": {"accounts": [{"id": "A", "name": "a", "folders": [{"id": "F", "name": "f",
                                                                         "notes": list(entries)}]}]}, **extra}


def search(c):
    body = "x" * 50 + "needle" + "y" * 100
    world = notes_world(note("locked", None), note("1", body), note("2", "nothing"))
    found = c.apple("notes", "search", "--query", "needle", world=world).data()
    equal(found["items"], [{"id": "1", "name": "n-1", "snippet": "x" * 40 + "needle" + "y" * 40}], "the hit")
    c.apple("notes", "search", "--query", "needle", world={**world, "short": True}).failed("CONFLICT", 2)
    snippets(c)
    search_pages(c)


def snippets(c):
    """An edge that would cut a UTF-16 pair moves inward; a whole pair stays."""
    face = "\U0001F600"
    # With 39 units the pair straddles the edge; with 38 it lies inside.
    for plain, kept in ((39, False), (38, True)):
        body = "ab" + face + "x" * plain + "needle" + "y" * plain + face + "cd"
        edge = face if kept else ""
        found = c.apple("notes", "search", "--query", "needle", world=notes_world(note("1", body))).data()
        snippet = found["items"][0]["snippet"]
        equal(snippet, edge + "x" * plain + "needle" + "y" * plain + edge, f"snippet with {plain} units")
        snippet.encode()  # raises on an unpaired surrogate
        require("\ufffd" not in snippet, "a replaced character")


def notes_traffic(log, bodies, hits):
    """Whether the log shows one bulk call for the ids and one for the bodies,
    every body acquired once with its UTF-8 size, and from single notes only the
    body and the name of each returned hit."""
    lines = log.splitlines()

    def noted(prefix):
        return sorted(line for line in lines if line.startswith("EVENT " + prefix))

    size = sum(len(body.encode()) for body in bodies if body is not None)
    return (noted("bulk ") == ["EVENT bulk body", "EVENT bulk id"]
            and noted("acquired ") == [f"EVENT acquired {len(bodies)} {size}"]
            and noted("read ") == sorted(f"EVENT read {what} {hit}" for hit in hits for what in ("body", "name")))


def traffic_controls():
    """A second bulk call, a read of a note that is no hit, a missing read and a
    wrong volume are each refused."""
    good = ["EVENT bulk id", "EVENT bulk body", "EVENT acquired 2 9", "EVENT read body 1", "EVENT read name 1"]

    def accepted(lines):
        return notes_traffic("\n".join(lines), ["needle", "\u30c6"], ["1"])

    require(accepted(good), "control: the exact traffic was refused")
    for name, damaged in (("second bulk call", good + ["EVENT bulk body"]),
                          ("non-hit reread", good + ["EVENT read body 2"]),
                          ("repeated hit read", good + ["EVENT read body 1"]),
                          ("missing name", good[:-1]),
                          ("volume", [line.replace(" 2 9", " 2 7") for line in good])):
        require(not accepted(damaged), f"control {name}: accepted")


def search_pages(c):
    def candidates(result):
        return result.log.count("EVENT candidate ")

    def page(world, first, after=()):
        result = c.apple("notes", "search", "--query", "needle", "--first", str(first), *after, world=world)
        data = result.data()
        ids = [h["id"] for h in data["items"]]
        bodies = [n["body"] for n in world["notes"]["accounts"][0]["folders"][0]["notes"]]
        require(notes_traffic(result.log, bodies, ids), f"the Notes traffic of {ids}: {result.log[-2000:]}")
        return ids, data["next_cursor"], candidates(result)

    traffic_controls()
    # A large last body that is no hit: it is acquired and never read again.
    tail = "\u30c6" * 20000
    dense = notes_world(*[note(str(i), "needle") for i in range(1, 8)], note("8", tail), count_bodies=True)
    ids, cursor, inspected = page(dense, 1)
    equal((ids, inspected), (["1"], 2), "one hit and one look ahead")
    require(cursor is not None, "no next page")

    # Hits at the positions 1, 3 and 5.
    sparse = notes_world(*[note(str(i), "needle" if i % 2 else "other") for i in range(6)], note("6", tail),
                         count_bodies=True)
    seen, after = [], ()
    for want, inspected_want in ((["1"], 4), (["3"], 6), (["5"], 7)):
        ids, cursor, inspected = page(sparse, 1, after)
        equal((ids, inspected), (want, inspected_want), "a sparse page")
        seen += ids
        after = ("--after", cursor) if cursor else ()
    equal((seen, cursor), (["1", "3", "5"], None), "no hit skipped and the end reached")

    ids, cursor, _ = page(sparse, 2)
    equal(ids, ["1", "3"], "two hits")
    ids, last, _ = page(sparse, 2, ("--after", cursor))
    equal((ids, last), (["5"], None), "the rest")
    # The hits are gone: the offset is stale.
    fewer = notes_world(note("1", "needle"), note("3", "needle"))
    c.apple("notes", "search", "--query", "needle", "--after", cursor, world=fewer).failed("CONFLICT", 2)
    search_offsets(c, page, ("--after", cursor))


def search_offsets(c, page, after):
    """The cursor at offset two against libraries of other sizes. A note is at most
    one hit, so with no more notes than that the bodies are never acquired."""
    def refused(*notes):
        world = notes_world(*notes, count_bodies=True)
        result = c.apple("notes", "search", "--query", "needle", *after, world=world)
        result.failed("CONFLICT", 2)
        lines = result.log.splitlines()
        return sorted(line for line in lines if line.startswith(("EVENT bulk ", "EVENT acquired ", "EVENT read ")))

    for count in (1, 2):
        tail = [note(str(i), "needle" + "z" * 20000) for i in range(count)]
        equal(refused(*tail), ["EVENT bulk id"], f"traffic with {count} notes at offset two")
    # One note more than the offset: the bodies decide.
    three = notes_world(*[note(str(i), "needle") for i in range(1, 4)], count_bodies=True)
    equal(page(three, 2, after)[:2], (["3"], None), "the third hit of three notes")
    # Enough notes, too few hits: both bulk calls, then the conflict.
    equal(refused(note("1", "needle"), note("2", "needle"), note("3", "other")),
          ["EVENT acquired 3 17", "EVENT bulk body", "EVENT bulk id"], "traffic with too few hits")
    # A first page is never stale, with notes that do not match or with none.
    equal(page(notes_world(note("1", "other"), count_bodies=True), 1)[:2], ([], None), "an empty first page")
    equal(c.apple("notes", "search", "--query", "needle", world=notes_world()).data(),
          {"items": [], "next_cursor": None}, "a search of no notes")


# MAX_CONTENT of apple.odin, the UTF-8 bytes of one note.
NOTE_LIMIT = 25_165_824
# "needle" and this many three-byte characters are exactly the limit.
WIDE = 8_388_606


def repeated(head, unit, times, tail=""):
    return {"head": head, "unit": unit, "times": times, "tail": tail}


def built(body):
    return body["head"] + body["unit"] * body["times"] + body["tail"] if isinstance(body, dict) else body


def search_limits(c):
    """A selected hit over the limit of one note is refused before it is read
    again. What is not returned is not judged."""
    exact = repeated("needle", "\u30c6", WIDE)
    wide = repeated("needle", "\u30c6", WIDE, "z")
    plain = repeated("needle", "z", NOTE_LIMIT - len("needle") + 1)
    pairs = repeated("needle", "\U0001F600", (NOTE_LIMIT - 8) // 4, "zz")
    full = repeated("needle", "z", NOTE_LIMIT - len("needle"))
    equal([len(built(b).encode()) - NOTE_LIMIT for b in (exact, wide, plain, pairs, full)], [0, 1, 1, 0, 0],
          "sizes of the fixtures")

    def run(*entries, first=20, after=(), **extra):
        return c.apple("notes", "search", "--query", "needle", "--first", str(first), *after,
                       world=notes_world(*entries, count_bodies=True, **extra))

    def reads(result):
        return [line for line in result.log.splitlines() if line.startswith("EVENT read ")]

    # At the limit: the snippet and the traffic of any hit.
    for body, snippet in ((exact, "needle" + "\u30c6" * 40), (pairs, "needle" + "\U0001F600" * 20),
                          (full, "needle" + "z" * 40)):
        result = run(note("1", body))
        equal(result.data()["items"], [{"id": "1", "name": "n-1", "snippet": snippet}], "a hit at the limit")
        require(notes_traffic(result.log, [built(body)], ["1"]), f"traffic at the limit: {result.log[-2000:]}")
    # More units than the limit are over it in bytes: not one unit is counted.
    result = run(note("1", plain), trap_units=NOTE_LIMIT)
    require("EVENT scan " not in result.log, f"an oversized body was scanned: {result.log[-2000:]}")
    result.failed("FILE_TOO_LARGE", 2)
    equal(reads(result), [], "reads of a page refused by its length")
    # One byte over, alone or behind a hit of the same page: no note is read.
    for entries in ([note("1", wide)], [note("1", "needle"), note("2", plain)]):
        result = run(*entries)
        result.failed("FILE_TOO_LARGE", 2)
        equal(reads(result), [], "reads of a refused page")
    # Not returned, so not judged: a note that is no hit, and the look ahead.
    for entries in ([note("1", repeated("", "z", NOTE_LIMIT + 1)), note("2", "needle")],
                    [note("2", "needle"), note("3", plain)]):
        result = run(*entries, first=1)
        equal([h["id"] for h in result.data()["items"]], ["2"], "the hit beside an oversized note")
        require(notes_traffic(result.log, [built(e["body"]) for e in entries], ["2"]),
                f"traffic beside an oversized note: {result.log[-2000:]}")
    # A later page skips the oversized hit of an earlier one.
    cursor = run(note("1", "needle"), note("2", "needle"), first=1).data()["next_cursor"]
    result = run(note("1", plain), note("2", "needle"), first=1, after=("--after", cursor))
    equal([h["id"] for h in result.data()["items"]], ["2"], "the page behind an oversized hit")
    equal(reads(result), ["EVENT read body 2", "EVENT read name 2"], "reads of the later page")
    sparse_oversized_pages(run, reads, plain, full)
    # The note grew after the bulk call.
    result = run({**note("1", "needle"), "later": plain})
    result.failed("FILE_TOO_LARGE", 2)
    equal(reads(result), ["EVENT read body 1"], "reads of a note that grew")
    search_growth(c, run, reads, exact, wide, full)
    search_reply_limit(c)


def sparse_oversized_pages(run, reads, oversized, exact):
    def page(entries, first, token, ids, inspected, offset):
        result = run(*entries, first=first, after=("--after", token) if token else ())
        data = result.data()
        equal([item["id"] for item in data["items"]], ids, "ordered sparse continuation behind oversized hits")
        equal([line for line in result.log.splitlines() if line.startswith("EVENT candidate ")],
              [f"EVENT candidate {i}" for i in range(inspected)], "sparse candidates in order")
        require(notes_traffic(result.log, [built(entry["body"]) for entry in entries], ids),
                "sparse continuation bulk volume")
        equal(reads(result), [f"EVENT read {field} {id_}" for id_ in ids for field in ("body", "name")],
              "sparse continuation ordered reads")
        cursor = data["next_cursor"]
        if offset is None:
            equal(cursor, None, "end of sparse continuation")
        else:
            require(cursor and "=" not in cursor, "an unpadded sparse cursor")
            decoded = base64.urlsafe_b64decode(cursor + "=" * (-len(cursor) % 4))
            equal(decoded.split(b":")[:4], [b"1", b"0", b"0", str(offset).encode()], "sparse cursor position")
        return cursor, [item["id"] for item in data["items"]]

    for grow_both in (False, True):
        entries = [note(str(i), "needle" if i % 2 else "other") for i in range(9)]
        cursor, seen = page(entries, 2, None, ["1", "3"], 6, 2)
        entries[1]["body"] = oversized
        if grow_both:
            entries[3]["body"], entries[5]["body"] = oversized, exact
        cursor, middle = page(entries, 1, cursor, ["5"], 8, 3)
        _, last = page(entries, 1, cursor, ["7"], 9, None)
        equal(seen + middle + last, ["1", "3", "5", "7"], "complete unique sparse traversal")


def search_growth(c, run, reads, exact, wide, full):
    """A body read by identifier is judged by its size before it is matched."""

    growth_refusal_controls()

    def lines(result, prefix):
        return [line for line in result.log.splitlines() if line.startswith(prefix)]

    def grown(later, **extra):
        return run({**note("1", "needle"), "later": later}, note("2", "needle"), **extra)

    def refused(result, code, what):
        growth_refusal(result, code)
        equal(sorted(lines(result, "EVENT bulk ")), ["EVENT bulk body", "EVENT bulk id"], f"bulk calls, {what}")
        equal(reads(result), ["EVENT read body 1"], f"reads, {what}")

    # Over the limit without the query: too large, not a change.
    refused(grown(repeated("", "z", NOTE_LIMIT + 1)), "FILE_TOO_LARGE", "a grown note that lost the query")
    # Over the limit with the query at its end: it is never searched for.
    result = grown(repeated("", "z", NOTE_LIMIT + 1 - len("needle"), "needle"), trace_search=NOTE_LIMIT)
    refused(result, "FILE_TOO_LARGE", "a grown note with the query at its end")
    equal(lines(result, "EVENT search "), [], "searches of an oversized body")
    # The control of the trace: a body at the limit is searched once.
    result = run({**note("1", "needle"), "later": full}, trace_search=NOTE_LIMIT - 1)
    result.data()
    equal(lines(result, "EVENT search "), [f"EVENT search {NOTE_LIMIT}"], "the traced search")
    # Within the limit a body without the query is a change.
    refused(grown("z" * 10), "CONFLICT", "a note that lost the query")
    # Growth to exactly the limit in UTF-8 bytes, and one byte over.
    result = run({**note("1", "needle"), "later": exact})
    equal(result.data()["items"], [{"id": "1", "name": "n-1", "snippet": "needle" + "\u30c6" * 40}],
          "a note that grew to the limit")
    require(notes_traffic(result.log, ["needle"], ["1"]), f"traffic of growth to the limit: {result.log[-2000:]}")
    refused(grown(wide), "FILE_TOO_LARGE", "a note that grew one byte over the limit")


# MAX_OUTPUT of apple.odin, the bytes of one list reply.
REPLY_LIMIT = 2_097_152


def search_reply_limit(c):
    """A snippet holds the whole query, and U+007F is six bytes in a reply. A page
    whose copies of the query alone are over the reply limit is refused before a
    note is read by identifier."""
    query = "\x7f" * 4096
    copy = 6 * len(query)
    require(85 * copy < REPLY_LIMIT < 86 * copy, "sizes of the reply fixtures")

    def world(count, **first_note):
        entries = [note(str(i), query) for i in range(1, count + 1)]
        entries[0].update(first_note)
        return notes_world(*entries, count_bodies=True)

    def run(entries, first):
        return c.apple("notes", "search", "--query", query, "--first", str(first), world=entries)

    def traffic(result, count, ids):
        require(notes_traffic(result.log, [query] * count, ids),
                f"traffic of {count} notes and {len(ids)} hits read: {result.log[-2000:]}")

    # Stable, and with a first note that would have grown before its own read.
    for first_note in ({}, {"later": query * 2}):
        result = run(world(86, **first_note), 100)
        result.failed("FILE_TOO_LARGE", 2)
        traffic(result, 86, [])
    # One hit fewer fits, whether the page is cut or the hits end there.
    ids = [str(i) for i in range(1, 86)]
    for count, first, more in ((86, 85, True), (85, 100, False)):
        result = run(world(count), first)
        data = result.data()
        equal([h["id"] for h in data["items"]], ids, f"the hits of {count} notes")
        require(all(h["snippet"] == query for h in data["items"]), "a snippet that is not the query")
        equal(data["next_cursor"] is not None, more, f"a cursor after {count} notes")
        traffic(result, count, ids)
    search_reply_growth(c, query)


def reply_size(rows):
    """The bytes of a last page on standard output: compact ASCII JSON, in which
    U+007F is escaped, and the line end of the fake."""
    items = [{"id": i, "name": name, "snippet": snippet} for i, name, snippet in rows]
    return len(json.dumps({"ok": True, "value": {"more": False, "items": items}}, separators=(",", ":"))) + 1


def search_reply_growth(c, query):
    """85 hits pass the query check. The ids, then each snippet and name, decide
    how far the page is read before it is known to be over the reply limit."""
    ids = [str(i) for i in range(1, 86)]
    padded = [i.zfill(64) for i in ids]
    wide = "\u30c6" * 40 + query + "\u30c6" * 40
    long_name = "\x7f" * 900
    plain = [(i, "n-" + i, query) for i in ids]
    widened = [(i, "n-" + i, wide) for i in ids[:10]] + [(i, "", query) for i in ids[10:]]
    # Sizes less the line end, against the limit: what each step of a case knows.
    require(reply_size([(i, "", query) for i in padded]) - 1 > REPLY_LIMIT, "the padded ids alone")
    require(reply_size([(i, "", query) for i in ids]) - 1 <= REPLY_LIMIT, "the ordinary ids")
    require(reply_size([("1", long_name, query)] + [(i, "", query) for i in ids[1:]]) - 1 > REPLY_LIMIT,
            "the long first name")
    require(reply_size(widened) - 1 <= REPLY_LIMIT, "ten wide snippets")
    require(reply_size(widened[:10] + [("11", "", wide)] + widened[11:]) - 1 > REPLY_LIMIT, "the eleventh")

    def run(entries):
        result = c.apple("notes", "search", "--query", query, "--first", "100",
                         world=notes_world(*entries, count_bodies=True))
        noted = sorted(line for line in result.log.splitlines()
                       if line.startswith(("EVENT bulk ", "EVENT acquired ", "EVENT read ")))
        return result, noted

    def expected(entries, reads):
        size = sum(len(e["body"].encode()) for e in entries)
        return sorted(["EVENT bulk id", "EVENT bulk body", f"EVENT acquired {len(entries)} {size}"]
                      + [f"EVENT read {read}" for read in reads])

    def pairs(hits):
        return [f"{what} {hit}" for hit in hits for what in ("body", "name")]

    def refused(entries, reads, what):
        result, noted = run(entries)
        growth_refusal(result, "FILE_TOO_LARGE")
        require(not result.json.get("data"), f"a page of a refused search: {what}")
        equal(noted, expected(entries, reads), f"traffic refused by {what}")

    def notes_of(numbers):
        return [note(i, query) for i in numbers]

    for grown in ({}, {"later": query * 2}):
        entries = notes_of(padded)
        entries[0].update(grown)
        refused(entries, [], "the ids")
    entries = notes_of(ids)
    entries[0]["name"] = long_name
    refused(entries, pairs(["1"]), "the first name")
    entries = notes_of(ids)
    for entry in entries[:11]:
        entry["later"] = wide
    refused(entries, pairs(ids[:10]) + ["body 11"], "the eleventh snippet")

    # Wide in the bulk answer and short when read: the page fits.
    entries = notes_of(ids)
    for entry in entries[:11]:
        entry.update(body=wide, later=query)
    result, noted = run(entries)
    equal([(h["id"], h["name"], h["snippet"]) for h in result.data()["items"]], plain, "the shrunk page")
    equal(noted, expected(entries, pairs(ids)), "traffic of the shrunk page")

    # Exactly the limit is returned whole.
    exact = [("1", "A" * 4853, query)] + plain[1:]
    equal(reply_size(exact), REPLY_LIMIT, "size of the exact page")
    entries = notes_of(ids)
    entries[0]["name"] = exact[0][1]
    result, noted = run(entries)
    data = result.data()
    equal([(h["id"], h["name"], h["snippet"]) for h in data["items"]], exact, "the exact page")
    equal(data["next_cursor"], None, "a cursor after the exact page")
    equal(noted, expected(entries, pairs(ids)), "traffic of the exact page")


def reordered_notes(c):
    """A reorder between two events never pairs one note's identifier with another's values."""
    dates = ["2026-01-01T00:00:00Z", "2026-02-02T00:00:00Z"]
    for swap in ("moved", "once"):
        world = notes_world(note("A", "nothing", dates[0]), note("B", "a needle", dates[1]), swap=swap)
        c.apple("notes", "search", "--query", "needle", world=world).failed("CONFLICT", 2)
        listed = c.apple("notes", "list", "--folder", "F", world=world).data()["items"]
        equal(listed, [{"id": "A", "name": "n-A", "modificationDate": "2026-01-01T00:00:00.000Z"},
                       {"id": "B", "name": "n-B", "modificationDate": "2026-02-02T00:00:00.000Z"}],
              "a list after a reorder, " + swap)


def box(name, subject=None, mailboxes=(), messages=None):
    if messages is None:
        messages = [] if subject is None else [{"id": 1, "subject": subject, "source": "\n"}]
    return {"name": name, "mailboxes": list(mailboxes), "messages": messages}


def mail_tree(c):
    world = {"mail": {
        "accounts": [
            {"id": "acct", "name": "one", "type": "imap", "mailboxes": [
                box("[Gmail]", "gmail", [box("a/b", "slash")]), box("..", "dots")]},
            {"id": "work", "name": "two", "type": "Exchange", "mailboxes": [box("In", "exchange")]}],
        "local": [box("Local", "local", [box("Child", "child")])]}}
    listed = c.apple("mail", "mailboxes", world=world).data()
    equal([m["id"] for m in listed], [
        "imap://acct/%5BGmail%5D", "imap://acct/%5BGmail%5D/a%2Fb", "imap://acct/%2E%2E", "ews://work/In",
        "local:///Local", "local:///Local/Child"], "identifiers")
    subjects = []
    for mailbox in listed:
        items = c.apple("mail", "messages", "--mailbox", mailbox["id"], world=world).data()["items"]
        subjects.append([m["subject"] for m in items])
    equal(subjects, [["gmail"], ["slash"], ["dots"], ["exchange"], ["local"], ["child"]], "each mailbox")
    equal([m["id"] for m in c.apple("mail", "mailboxes", "--account", "work", world=world).data()], ["ews://work/In"],
          "one account")
    c.apple("mail", "mailboxes", "--account", "none", world=world).failed("NOT_FOUND", 5)
    equal(c.apple("mail", "accounts", world=world).data(), [{"id": "acct", "name": "one"},
                                                           {"id": "work", "name": "two"}], "accounts")


def mail_body(c):
    def message(number, source, size=None):
        entry = {"id": number, "subject": f"s{number}", "source": source}
        if size is not None:
            entry["size"] = size
        return entry

    jis = "Content-Type: text/plain; charset=iso-2022-jp\nContent-Transfer-Encoding: 7bit\n\n\x1b$B%F%9%H\x1b(B"
    sjis = "Content-Type: text/plain; charset=shift_jis\nContent-Transfer-Encoding: base64\n\ng2WDWINn"
    attached = ("Content-Type: multipart/mixed; boundary=m\n\n--m\nContent-Type: text/plain\n\nbody\n--m\n"
                "Content-Type: text/plain\nContent-Disposition: attachment; filename=a.txt\n\nSECRET\n--m--\n")
    nested = ("Content-Type: multipart/mixed; boundary=outer\n\n"
              "--outer\nContent-Type: multipart/alternative; boundary=alt\n\n"
              "--alt\n" + jis + "\n"
              "--alt\nContent-Type: text/html; charset=utf-8\n\n<p>代替</p>\n--alt--\n"
              "--outer\nContent-Type: multipart/mixed; boundary=inner\n"
              "Content-Disposition: attachment; filename=nested.eml\n\n"
              "--inner\nContent-Type: text/plain\n\nSECRET_NESTED\n--inner--\n--outer--\n")
    messages = [message(1, jis), message(2, sjis), message(3, attached), message(4, "x", size=30_000_000),
                message(5, nested)]
    world = {"mail": {"accounts": [{"id": "acct", "name": "a", "type": "imap", "mailboxes": [
        box("Outer", None, [box("Inner", messages=messages)])]}], "local": []}}
    for number, body in ((1, "\u30c6\u30b9\u30c8"), (2, "\u30c6\u30b9\u30c8"), (3, "body"), (5, "\u30c6\u30b9\u30c8")):
        got = c.apple("mail", "get", "--id", str(number), world=world)
        observed("SECRET" not in got.out.decode(), "attachment_in_body", "an attachment is in the body")
        equal(got.data(), {"id": str(number), "subject": f"s{number}", "body": body}, f"message {number}")
    large = c.apple("mail", "get", "--id", "4", world=world)
    large.failed("FILE_TOO_LARGE", 2)
    require("EVENT source" not in large.log, "the source was read")
    c.apple("mail", "get", "--id", "9", world=world).failed("NOT_FOUND", 5)


def paging(c):
    def world(count):
        messages = [{"id": n, "subject": f"s{n}", "source": "\n"} for n in range(1, count + 1)]
        return {"mail": {"accounts": [{"id": "acct", "name": "a", "type": "imap", "mailboxes": [
            box("In", messages=messages), box("Other", messages=messages)]}], "local": []}}

    args = ("mail", "messages", "--mailbox", "imap://acct/In", "--first", "2")
    pages, cursors, after = [], [], ()
    for _ in range(3):
        data = c.apple(*args, *after, world=world(5)).data()
        pages.append([m["id"] for m in data["items"]])
        cursors.append(data["next_cursor"])
        after = ("--after", data["next_cursor"])
    equal(pages, [["1", "2"], ["3", "4"], ["5"]], "pages")
    equal(cursors[2], None, "the last page")
    before = len(c.records())
    foreign = c.apple("mail", "messages", "--mailbox", "imap://acct/Other", "--after", cursors[0], world=world(5))
    observed(foreign.code != 0, "cursor_unbound", "the cursor of another mailbox was accepted")
    foreign.failed("INVALID_ARGUMENT", 2)
    equal(len(c.records()), before, "a process ran for a foreign cursor")
    c.apple(*args, "--after", cursors[0], world=world(1)).failed("CONFLICT", 2)


def injection(c):
    # Unescaped, this closes `input` and leaves a valid program that calls Mail.
    query = '"}; Application("Mail"); const rest = {"x":"'
    world = notes_world(note("1", "before " + query + " after"))
    found = c.apple("notes", "search", "--query", query, world=world)
    observed("EVENT app Mail" not in found.log, "raw_input", "the query ran as a program")
    equal([h["id"] for h in found.data()["items"]], ["1"], "the note with that text")


def permissions(c):
    status = c.apple("permissions", "status", world={"state": {"0": 0, "1": 4}})
    states = {p["domain"]: p["state"] for p in status.data()["permissions"]}
    equal(states, {"calendar": "undetermined", "reminders": "write_only", "contacts": "undetermined",
                   "automation": "undetermined", "accessibility": "denied", "full_disk_access": "undetermined",
                   "notifications": "undetermined", "microphone": "undetermined"}, "status")
    require("EVENT request" not in status.log, "the status asked")

    def request(domain, **world):
        return c.apple("permissions", "request", "--domain", domain, world=world)

    asked = request("calendar", state={"0": 0}, after=3)
    equal(asked.data(), {"domain": "calendar", "state": "granted"}, "after asking")
    equal(asked.log.count("EVENT request 0"), 1, "asked once")
    reminder = request("reminders", state={"1": 0}, after=2)
    equal(reminder.data(), {"domain": "reminders", "state": "denied"}, "refused reminders")
    equal(reminder.log.count("EVENT request 1"), 1, "asked for reminders")
    granted = request("calendar", state={"0": 3}, after=2)
    equal(granted.data(), {"domain": "calendar", "state": "granted"}, "already granted")
    require("EVENT request" not in granted.log, "asked although granted")
    equal(request("notes").data(), {"domain": "notes", "state": "granted"}, "notes")
    equal(request("mail", errors={"Mail": -1743}).data(), {"domain": "mail", "state": "denied"}, "refused mail")


def deadline(c):
    slept = c.dir / "slept.json"
    slept.unlink(missing_ok=True)
    before = len(c.records())
    # Ten seconds, not one: the fake has to start and record itself on a loaded machine.
    r = c.apple("notes", "accounts", mode={"kind": "sleep"}, limit=10_000)
    started = c.records()[before:]
    require(len(started) == 1, f"{len(started)} starts of the program, not one")
    pid = started[0]["pid"]
    require(gone(pid), "the child is alive")
    completed = json.loads(slept.read_text()) if slept.exists() else None
    answer = (r.code, r.json and r.json.get("ok"), r.json and r.json.get("code"))
    # A child left to end by itself wrote nothing, which is a native failure. The
    # same answer without this child's completion says nothing about the limit.
    observed(not (completed == {"pid": pid} and answer == (6, False, "NATIVE_FAILURE")), "deadline_ignored",
             "the child ran to its own end past the limit")
    require(completed is None, f"a child finished its sleep: {completed}")
    r.failed("TIMEOUT", 6)


def output_limit(c):
    r = c.apple("notes", "accounts", mode={"kind": "huge"})
    r.failed("FILE_TOO_LARGE", 2)
    require(gone(c.records()[-1]["pid"]), "the child is alive")


def child_failure(c):
    marker = "STDERR_MARKER"
    cut = '{"ok":true,"value":['
    for mode in ({"kind": "text", "text": '{"ok":true,"value":[]}', "code": 1, "stderr": marker},
                 {"kind": "text", "text": cut, "stderr": marker},
                 {"kind": "noread"}):
        r = c.apple("notes", "accounts", mode=mode)
        r.failed("NATIVE_FAILURE", 6)
        require(marker.encode() not in r.out + r.err, "standard error reached the caller")
    c.apple("notes", "accounts", program=c.dir / "absent").failed("APP_UNAVAILABLE", 5)


def shipped(c):
    # Only arguments that stop before a process: valid ones would reach the
    # real program.
    def noko(*args):
        return subprocess.run([str(c.run.noko), "apple", *args], cwd=c.dir, env=c.environment(),
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)

    r = noko("--help")
    require(r.returncode == 0 and r.stdout.startswith(b"usage: noko apple permissions status"), f"help {r}")
    for args in ((), ("mail", "read"), ("notes", "list", "--folder", "f", "--first", "0"),
                 ("notes", "list", "--folder", "f", "--after", "x")):
        r = noko(*args)
        equal((r.returncode, json.loads(r.stdout)["code"]), (2, "INVALID_ARGUMENT"), f"arguments {args}")
    # Help stops before a process, so a lost stream is safe to try on the shipped command.
    for reader_closes, stderr_full in ((False, False), (True, True), (False, True)):
        lost_output(c, reader_closes, stderr_full)
    equal(sorted(os.listdir(c.home)), [], "HOME stays empty")


# Writes of one size before a pipe that still takes them counts as never full.
FILL_LIMIT = 4096


def full_pipe(ends, io=os):
    """A pipe with no room left: (reader, writer), blocking again. Both ends are
    in ends from the call that makes them, so a failed fill leaks neither. The
    last size is one byte: nothing fits once that would block."""
    reader, writer = io.pipe()
    ends += [reader, writer]
    io.set_blocking(writer, False)
    for size in (65536, 4096, 512, 1):
        for _ in range(FILL_LIMIT):
            try:
                require(io.write(writer, bytes(size)) > 0, "a write to the pipe made no progress")
            except BlockingIOError:
                break
        else:
            raise AssertionError("the pipe does not fill")
    io.set_blocking(writer, True)
    require(io.get_blocking(writer), "the pipe stayed nonblocking")
    return reader, writer


def release(child, ends, io):
    """Ends and reaps the child within a bound and closes every owned end, each
    with one attempt. No step is skipped because an earlier one failed. Returns
    the failed steps."""
    problems = []

    def attempt(step, action):
        try:
            action()
        except Exception as error:
            problems.append(f"{step}: {type(error).__name__}")

    if child is not None:
        attempt("kill", lambda: child.poll() is None and child.kill())
        attempt("wait", lambda: child.wait(timeout=PROCESS_LIMIT))
        if child.stderr:
            attempt("stderr", child.stderr.close)
    while ends:
        end = ends.pop(0)  # forgotten before its close, which is never retried
        attempt("close", lambda: io.close(end))
    return problems


def lost_output(c, reader_closes, stderr_full, io=os, spawn=subprocess.Popen, pause=time.sleep):
    """Standard output takes nothing: it is held open, or held and then closed.
    The command ends by itself and leaves both streams as it got them."""
    what = f"lost output, closes {reader_closes}, stderr full {stderr_full}"
    ends, child, failure = [], None, None
    try:
        out_reader, out_writer = full_pipe(ends, io)
        errors = subprocess.PIPE
        if stderr_full:
            _, errors = full_pipe(ends, io)
        child = spawn([str(c.run.noko), "apple", "--help"], cwd=c.dir, env=c.environment(),
                      stdin=subprocess.DEVNULL, stdout=out_writer, stderr=errors)
        if reader_closes:
            pause(1)
            ends.remove(out_reader)
            io.close(out_reader)
        _, said = child.communicate(timeout=PROCESS_LIMIT)
        equal(child.returncode, 5, what)
        require(io.get_blocking(out_writer), f"{what}: standard output was left nonblocking")
        if stderr_full:
            require(io.get_blocking(errors), f"{what}: standard error was left nonblocking")
        else:
            equal(said, b"noko apple: output failed\n", what)
    except BaseException as error:
        failure = error
        raise
    finally:
        problems = release(child, ends, io)
        if problems and failure is None:
            raise AssertionError(f"{what}: cleanup failed: {problems}")
        for problem in problems:
            failure.add_note(f"{what}: cleanup failed: {problem}")


class ScriptedPipes:
    """The pipe calls of lost_output without a descriptor. A pipe is full at
    once unless its write is scripted otherwise."""

    def __init__(self, refused_pipe=0, write=None, refused_close=None):
        self.refused_pipe, self.written, self.refused_close = refused_pipe, write, refused_close
        self.made, self.acquired, self.closed, self.blocking = 0, [], [], {}

    def pipe(self):
        self.made += 1
        if self.made == self.refused_pipe:
            raise OSError("scripted pipe")
        ends = (self.made * 10, self.made * 10 + 1)
        self.acquired += ends
        return ends

    def set_blocking(self, end, blocking):
        self.blocking[end] = blocking

    def get_blocking(self, end):
        return self.blocking.get(end, True)

    def write(self, end, data):
        if self.written:
            return self.written(data)
        raise BlockingIOError

    def close(self, end):
        self.closed.append(end)
        if end == self.refused_close:
            raise OSError("scripted close")


class ScriptedChild:
    """A command that ends with exit 5, or one that hangs and refuses a signal."""
    stderr = None

    def __init__(self, hung):
        self.hung, self.returncode, self.kills, self.waits = hung, None, 0, []

    def poll(self):
        return self.returncode

    def kill(self):
        self.kills += 1
        raise PermissionError("scripted kill")

    def wait(self, timeout=None):
        self.waits.append(timeout)
        if self.hung:
            raise subprocess.TimeoutExpired("scripted", timeout)
        return self.returncode

    def communicate(self, timeout=None):
        if self.hung:
            raise subprocess.TimeoutExpired("scripted", timeout)
        self.returncode = 5
        return None, b"noko apple: output failed\n"


def lost_output_controls():
    """The ownership of lost_output against scripted pipes and children: no child
    before both pipes are full, bounded waits and one close per acquired end."""
    case = SimpleNamespace(run=SimpleNamespace(noko="noko"), dir=".", environment=dict)

    def refused_write(data):
        raise OSError("scripted write")

    def refused_spawn(*_, **__):
        raise OSError("scripted spawn")

    def attempt(label, pipes, expected, hung=False, spawn=None):
        children = []

        def start(*_, **__):
            children.append(ScriptedChild(hung))
            return children[-1]

        raised = None
        try:
            lost_output(case, True, True, io=pipes, spawn=spawn or start, pause=lambda _: None)
        except Exception as error:
            raised = error
        equal(type(raised), expected, f"ownership control {label}")
        equal(sorted(pipes.closed), sorted(pipes.acquired), f"ownership control {label}, closes")
        return children, raised

    for label, pipes, expected in (("first pipe", ScriptedPipes(refused_pipe=1), OSError),
                                   ("second pipe", ScriptedPipes(refused_pipe=2), OSError),
                                   ("fill", ScriptedPipes(write=refused_write), OSError),
                                   ("no progress", ScriptedPipes(write=lambda _: 0), AssertionError),
                                   ("never full", ScriptedPipes(write=len), AssertionError)):
        children, _ = attempt(label, pipes, expected)
        equal(children, [], f"ownership control {label}, children")
    attempt("spawn", ScriptedPipes(), OSError, spawn=refused_spawn)
    children, _ = attempt("clean", ScriptedPipes(), type(None))
    equal((len(children), children[0].kills, children[0].waits), (1, 0, [PROCESS_LIMIT]), "ownership control clean")
    attempt("refused close", ScriptedPipes(refused_close=11), AssertionError)
    children, raised = attempt("hung child", ScriptedPipes(), subprocess.TimeoutExpired, hung=True)
    equal((children[0].kills, children[0].waits), (1, [PROCESS_LIMIT]), "ownership control hung child")
    equal(len(raised.__notes__), 2, "ownership control hung child, the refused kill and the wait")


CASES = [transport, calendar, calendar_denied, reminders, notes, search, search_limits, reordered_notes,
         mail_tree, mail_body, paging, injection, permissions, deadline, output_limit, child_failure, shipped]


class Run:
    def __init__(self, driver, noko, directory):
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)


def run_cases(driver, noko, directory, names=None, cases=None):
    """Runs the cases with at most two at once; returns {name: error} of the failed ones."""
    chosen = case_selection.select(cases or CASES, names)
    run = Run(driver, noko, directory)

    def one(case):
        start = time.monotonic()
        try:
            case(Case(run, case.__name__))
            error = None
        except Exception:
            error = traceback.format_exc()
        print(f"{'ok  ' if error is None else 'FAIL'} {case.__name__} {time.monotonic() - start:.1f}s", flush=True)
        return case.__name__, error

    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(one, chosen))
    failed = {name: error for name, error in results if error is not None}
    return {**failed, **case_selection.completion(chosen, [name for name, _ in results])}


def main():
    case_selection.self_test()
    lost_output_controls()
    try:
        driver, noko, directory, names, chosen = case_selection.command(sys.argv[1:], CASES, {"run": False})
    except case_selection.Refused as refusal:
        sys.exit(f"selection refused: {refusal}")
    failed = run_cases(driver, noko, directory, names)
    for name, error in failed.items():
        print(f"--- {name}\n{error}")
    sys.exit(case_selection.verdict(chosen, failed))


if __name__ == "__main__":
    main()
