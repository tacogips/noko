"""Whole command cases of the changes of `noko apple` against a fake Mac
(docs/migration/noko-apple-write.md, section 7.2).

usage: check.py run <driver> <noko> <dir> [<case>...]

The driver, the fake program and the fake Mac are those of tests/apple_read, so
no case reaches an Apple app or a permission dialog. Expected values are written
by hand from the design. Only `injection` uses a double quote in a text and only
`outcome` expects an unknown outcome, so that each mutant fails one case. The
shipped noko is only given arguments that stop before a process starts.
"""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("apple_read_check", ROOT / "tests" / "apple_read" / "check.py")
read = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(read)
case_selection = read.case_selection

require, equal, iso, NOW = read.require, read.equal, read.iso, read.NOW
observed = read.observed
PROCESS_LIMIT = read.PROCESS_LIMIT

MAYBE = "The change may have been made. Look before you repeat it."
MAYBE_AFTER_DIALOG = ("No answer in time. If macOS shows a permission dialog, answer it. "
                      "The change may have been made: look before you repeat it.")


def writes(result):
    """The changes the fake Mac was asked to make, in order."""
    found = []
    for line in result.log.splitlines():
        if line.startswith("EVENT write "):
            kind, data = line[len("EVENT write "):].split(" ", 1)
            found.append((kind, json.loads(data)))
    return found


def done(result, data, *changes):
    equal(result.data(), data, "data")
    equal(writes(result), list(changes), "changes")


def refused(result, code, status, message=None):
    """A failure that certainly changed nothing."""
    got = result.failed(code, status)
    equal(result.json.get("write_outcome"), "not_dispatched", f"outcome of {code}")
    equal(writes(result), [], f"changes of a refused command ({code})")
    if message is not None:
        equal(got, message, f"message of {code}")


def read_failure(result, code, status):
    message = result.failed(code, status)
    require("write_outcome" not in result.json, "a read reports an outcome")
    return message


CALENDARS = [{"source": "iCloud", "title": "Work"}, {"source": "iCloud", "title": "Shared", "fixed": True}]
FIXED = "This calendar or list cannot be changed."
NO_DEFAULT = "There is no default calendar or list. Choose one in the settings of the app."


def event(name, at, calendar=0, **more):
    return {"id": name, "title": "t-" + name, "start": NOW + at, "end": NOW + at + 60, "allDay": False,
            "calendar": calendar, **more}


def saved(name, title, start, end):
    return ("save_event", {"id": name, "title": title, "start": start, "end": end, "span": 0})


def row(name, title, start, end):
    return {"id": name, "title": title, "start": iso(start), "end": iso(end), "all_day": False}


CREATE = ("calendar", "create", "--title", "Dentist", "--start", "2026-03-01T09:00:00+09:00",
          "--end", "2026-03-01T10:00:00+09:00")


def events(c):
    world = {"calendars": CALENDARS, "events": [event("a", 100), event("f", 100, 1)]}
    created = {"id": "new", "title": "Dentist", "start": "2026-03-01T00:00:00Z", "end": "2026-03-01T01:00:00Z",
               "all_day": False}
    change = saved(None, "Dentist", 1772323200, 1772326800)
    done(c.apple(*CREATE, world=world), created, change)
    done(c.apple("calendar", "update", "--id", "a", "--title", "Renamed", world=world),
         row("a", "Renamed", NOW + 100, NOW + 160), saved("a", "Renamed", NOW + 100, NOW + 160))
    done(c.apple("calendar", "update", "--id", "a", "--start", iso(NOW + 500), "--end", iso(NOW + 900), world=world),
         row("a", "t-a", NOW + 500, NOW + 900), saved("a", "t-a", NOW + 500, NOW + 900))
    done(c.apple("calendar", "delete", "--id", "a", world=world), True,
         ("remove_event", {"id": "a", "title": "t-a", "start": NOW + 100, "end": NOW + 160, "span": 0}))
    for command in (("update", "--id", "f", "--title", "x"), ("delete", "--id", "f")):
        refused(c.apple("calendar", *command, world=world), "UNSUPPORTED_OPERATION", 2, FIXED)
    refused(c.apple("calendar", "delete", "--id", "none", world=world), "NOT_FOUND", 5)
    # With the add-only permission an event can be added and none can be read.
    only_add = {**world, "state": {"0": 4}}
    done(c.apple(*CREATE, world=only_add), created, change)
    refused(c.apple("calendar", "update", "--id", "a", "--title", "x", world=only_add), "PERMISSION_DENIED", 4,
            "Only adding is allowed. Run: noko apple permissions request --domain calendar")
    refused(c.apple(*CREATE, world={**world, "no_default": True}), "UNSUPPORTED_OPERATION", 2, NO_DEFAULT)
    refused(c.apple(*CREATE, world={"calendars": [CALENDARS[1]]}), "UNSUPPORTED_OPERATION", 2, FIXED)


def series(c):
    days = [event("s", at, repeats=True) for at in (100, 86_500, 172_900)]
    world = {"calendars": CALENDARS, "events": days + [event("d", 100, detached=True)]}
    message = "The event repeats. Name one with --occurrence and its start from calendar events."
    for command in (("update", "--id", "s", "--title", "x"), ("delete", "--id", "s"), ("delete", "--id", "d")):
        r = c.apple("calendar", *command, world=world)
        observed(not writes(r), "first_occurrence", "a series was changed without an occurrence")
        refused(r, "AMBIGUOUS_TARGET", 2, message)
    second = ("--id", "s", "--occurrence", iso(NOW + 86_500))
    done(c.apple("calendar", "update", *second, "--title", "x", world=world),
         row("s", "x", NOW + 86_500, NOW + 86_560), saved("s", "x", NOW + 86_500, NOW + 86_560))
    done(c.apple("calendar", "delete", *second, world=world), True,
         ("remove_event", {"id": "s", "title": "t-s", "start": NOW + 86_500, "end": NOW + 86_560, "span": 0}))
    refused(c.apple("calendar", "delete", "--id", "s", "--occurrence", iso(NOW + 86_501), world=world),
            "NOT_FOUND", 5)


def reminders(c):
    def world(fixed=False):
        return {"calendars": [{"source": "iCloud", "title": "List", "type": 1, "fixed": fixed}],
                "reminders": [{"id": "r", "title": "old", "completed": False, "due": None, "done": None,
                               "calendar": 0}]}

    def save(name, title, completed):
        return ("save_reminder", {"id": name, "title": title, "completed": completed})

    def shown(name, title, completed):
        return {"id": name, "title": title, "completed": completed, "due": None}

    done(c.apple("reminders", "create", "--title", "Milk", world=world()), shown("new", "Milk", False),
         save(None, "Milk", False))
    done(c.apple("reminders", "create", "--title", "Milk", "--completed", "true", world=world()),
         shown("new", "Milk", True), save(None, "Milk", True))
    done(c.apple("reminders", "update", "--id", "r", "--title", "New", world=world()), shown("r", "New", False),
         save("r", "New", False))
    done(c.apple("reminders", "update", "--id", "r", "--completed", "true", world=world()), shown("r", "old", True),
         save("r", "old", True))
    done(c.apple("reminders", "delete", "--id", "r", world=world()), True, ("remove_reminder", {"id": "r"}))
    refused(c.apple("reminders", "delete", "--id", "none", world=world()), "NOT_FOUND", 5)
    refused(c.apple("reminders", "delete", "--id", "r", world=world(True)), "UNSUPPORTED_OPERATION", 2, FIXED)
    refused(c.apple("reminders", "create", "--title", "x", world=world(True)), "UNSUPPORTED_OPERATION", 2, FIXED)
    refused(c.apple("reminders", "create", "--title", "x", world={"no_default": True}), "UNSUPPORTED_OPERATION", 2,
            NO_DEFAULT)


def notes_world(*entries, **extra):
    folders = [{"id": "F", "name": "f", "notes": list(entries)}, {"id": "G", "name": "g", "notes": []}]
    return {"notes": {"accounts": [{"id": "A", "name": "a", "folders": folders}]}, **extra}


BODY = "<div>caf\u00e9 \U0001F600</div>\n<b>x \\ y</b>"


def notes(c):
    world = notes_world(read.note("1", "b"))
    create = ("notes", "create", "--folder", "F", "--name", "Plan")
    change = ("create_note", {"folder": "F", "name": "Plan", "body": BODY})
    (c.dir / "body.html").write_bytes(BODY.encode())
    for source, data in ((("--body", BODY), None), (("--body-file", "body.html"), None),
                         (("--body-file", "-"), BODY.encode())):
        done(c.apple(*create, *source, world=world, data=data), {"id": "new", "name": "Plan"}, change)
    done(c.apple("notes", "replace", "--id", "1", "--body", BODY, world=world), {"id": "1", "name": "n-1"},
         ("set_body", {"id": "1", "body": BODY}))
    done(c.apple("notes", "move", "--id", "1", "--folder", "G", world=world), True,
         ("move_note", {"id": "1", "folder": "G"}))
    done(c.apple("notes", "delete", "--id", "1", world=world), True, ("delete_note", {"id": "1"}))
    done(c.apple("notes", "create-folder", "--account", "A", "--name", "New", world=world),
         {"id": "new", "name": "New"}, ("create_folder", {"account": "A", "name": "New"}))
    done(c.apple("notes", "delete-folder", "--id", "G", world=world), True, ("delete_folder", {"id": "G"}))
    for command in (("create", "--folder", "Z", "--name", "n", "--body", "b"), ("move", "--id", "1", "--folder", "Z"),
                    ("delete", "--id", "9"), ("delete-folder", "--id", "Z"),
                    ("create-folder", "--account", "Z", "--name", "n")):
        refused(c.apple("notes", *command, world=world), "NOT_FOUND", 5)


def attachments(c):
    world = notes_world({**read.note("1", "b"), "attachments": ["picture"]}, read.note("2", "b"))
    kept = c.apple("notes", "replace", "--id", "1", "--body", "n", world=world)
    observed(not writes(kept), "attachments_dropped", "a note with attachments was rewritten")
    refused(kept, "UNSUPPORTED_OPERATION", 2, "The note has attachments. Replacing its text would delete them.")
    done(c.apple("notes", "replace", "--id", "2", "--body", "n", world=world), {"id": "2", "name": "n-2"},
         ("set_body", {"id": "2", "body": "n"}))


def mail(c):
    message = [{"id": 1, "subject": "s", "source": "\n"}]
    world = {"mail": {
        "accounts": [{"id": "acct", "name": "a", "type": "imap", "mailboxes": [
            read.box("In", messages=message), read.box("Archive", None, [read.box("2026")])]}],
        "local": [read.box("Old", None, [read.box("A")])]}}
    at = ("--mailbox", "imap://acct/In", "--id", "1")

    def run(verb, *args):
        return c.apple("mail", verb, *args, world=world)

    done(run("set-read", *at, "--read", "true"), True, ("set_read", {"box": "acct/In", "id": 1, "value": True}))
    done(run("set-flagged", *at, "--flagged", "false"), True,
         ("set_flagged", {"box": "acct/In", "id": 1, "value": False}))
    for target, path in (("imap://acct/Archive/2026", "acct/Archive/2026"), ("local:///Old/A", "local/Old/A")):
        done(run("move", *at, "--to", target), True, ("move_message", {"id": 1, "from": "acct/In", "to": path}))
    done(run("delete", *at), True, ("delete_message", {"box": "acct/In", "id": 1}))
    refused(run("delete", "--mailbox", "imap://acct/In", "--id", "9"), "NOT_FOUND", 5)
    refused(run("delete", "--mailbox", "imap://acct/None", "--id", "1"), "NOT_FOUND", 5)
    refused(run("delete", "--mailbox", "imap://other/In", "--id", "1"), "NOT_FOUND", 5)
    refused(run("move", *at, "--to", "imap://acct/None"), "NOT_FOUND", 5)


def notification(c):
    done(c.apple("notifications", "post", "--title", "Tea", "--body", "Ready"), True,
         ("notification", {"title": "Tea", "body": "Ready"}))


def alarm(label, time, enabled=True):
    return {"label": label, "time": time, "enabled": enabled}


def clock_world(*alarms, **clock):
    return {"trusted": True, "clock": {"running": True, "tab": "alarms", "alarms": list(alarms), **clock}}


def presses(result):
    """The presses of Add or Edit and the typed fields, in order."""
    return [line[len("EVENT "):] for line in result.log.splitlines()
            if line.startswith(("EVENT click ", "EVENT field "))]


def alarms(c):
    wake, nap = alarm("Wake", "07:00"), alarm("Nap", "13:00", False)
    world = clock_world(wake, nap)

    def run(verb, *args, world=world):
        return c.apple("alarms", verb, *args, world=world)

    def save(old, label, time):
        return ("save_alarm", {"old": old, "label": label, "time": time})

    done(run("list"), [wake, nap])
    create = ("create", "--label", "Tea", "--time", "16:00")
    rename = ("update", "--label", "Wake", "--new-label", "Up", "--time", "06:30")
    created = run(*create)
    done(created, alarm("Tea", "16:00"), save(None, "Tea", "16:00"))
    equal(presses(created), ["click add", "field Label", "field Time"], "one new editor")
    renamed = run(*rename)
    done(renamed, alarm("Up", "06:30"), save("Wake", "Up", "06:30"))
    equal(presses(renamed), ["click edit", "field Label", "field Time"], "one edit of the named alarm")
    done(run("toggle", "--label", "Nap", "--enabled", "true"), alarm("Nap", "13:00"),
         ("toggle_alarm", {"label": "Nap", "enabled": True}))
    done(run("toggle", "--label", "Wake", "--enabled", "true"), wake)
    done(run("delete", "--label", "Nap"), True, ("delete_alarm", {"label": "Nap"}))
    refused(run("delete", "--label", "none"), "NOT_FOUND", 5)
    refused(run("delete", "--label", "Wake", world=clock_world(wake, wake)), "AMBIGUOUS_TARGET", 2,
            "More than one alarm has this label.")
    exists = "An alarm with this label exists."
    refused(run("create", "--label", "Nap", "--time", "1:00"), "CONFLICT", 2, exists)
    refused(run("update", "--label", "Wake", "--new-label", "Nap", "--time", "1:00"), "CONFLICT", 2, exists)

    # An editor that is already open belongs to someone else.
    for command in (create, rename):
        busy = run(*command, world=clock_world(wake, editing=True))
        refused(busy, "APP_UNAVAILABLE", 5)
        equal(presses(busy), [], "an open editor was touched")

    # A checkbox says on or off as 1, 0, true or false, and anything else is unknown.
    for state, on in ((True, True), (False, False), (1, True), (0, False)):
        done(run("list", world=clock_world({**wake, "checkbox": state})), [alarm("Wake", "07:00", on)])
    done(run("toggle", "--label", "Wake", "--enabled", "true", world=clock_world({**wake, "checkbox": True})), wake)
    for state in (None, 2):
        unreadable = clock_world({**wake, "checkbox": state})
        read_failure(run("list", world=unreadable), "NATIVE_FAILURE", 6)
        for value in ("true", "false"):
            refused(run("toggle", "--label", "Wake", "--enabled", value, world=unreadable), "NATIVE_FAILURE", 6)

    # The answer is the row that was confirmed, not a later reading of the list.
    for drift in ({"time": "23:59"}, {"label": "Other"}):
        done(run(*rename, world=clock_world(wake, drift=drift)), alarm("Up", "06:30"), save("Wake", "Up", "06:30"))
    done(run("toggle", "--label", "Nap", "--enabled", "true", world=clock_world(nap, drift={"enabled": False})),
         alarm("Nap", "13:00"), ("toggle_alarm", {"label": "Nap", "enabled": True}))

    denied = {**world, "trusted": False}
    message = "noko may not use the Clock window yet. Run: noko apple permissions request --domain accessibility"
    equal(read_failure(run("list", world=denied), "PERMISSION_DENIED", 4), message, "list without permission")
    refused(run("create", "--label", "x", "--time", "1:00", world=denied), "PERMISSION_DENIED", 4, message)
    asked = c.apple("permissions", "request", "--domain", "accessibility", world=denied)
    equal(asked.data(), {"domain": "accessibility", "state": "denied"}, "after asking")
    equal(asked.log.count("EVENT ask accessibility"), 1, "asked once")


def clock_labels(c):
    """A label that cannot be read proves neither absence nor uniqueness: nothing
    is pressed."""
    wake, blank = alarm("Wake", "07:00"), alarm(None, "08:00")
    world = clock_world(wake, blank)
    read_failure(c.apple("alarms", "list", world=world), "NATIVE_FAILURE", 6)
    for command in (("create", "--label", "Tea", "--time", "1:00"), ("delete", "--label", "Wake"),
                    ("update", "--label", "Wake", "--new-label", "Up", "--time", "1:00"),
                    ("toggle", "--label", "Wake", "--enabled", "false")):
        blind = c.apple("alarms", *command, world=world)
        refused(blind, "NATIVE_FAILURE", 6)
        equal(presses(blind), [], f"a press beside an unread label: {command[0]}")
    # A genuine empty string is a label.
    done(c.apple("alarms", "list", world=clock_world(alarm("", "07:00"))), [alarm("", "07:00")])


def clock_tab(c):
    wake = alarm("Wake", "07:00")
    # The other tab comes first: it is the check the mutant removes.
    for clock in ({"tab": "timers"}, {"window": False}, {"running": False}):
        world = clock_world(wake, **clock)
        listed = c.apple("alarms", "list", world=world)
        observed(listed.code != 0, "clock_tab_ignored", "alarms were listed from another view of Clock")
        read_failure(listed, "APP_UNAVAILABLE", 5)
        refused(c.apple("alarms", "create", "--label", "x", "--time", "1:00", world=world), "APP_UNAVAILABLE", 5)
    # The tab goes away after the script started, while the rows are first read:
    # an empty reading of another view is neither a list nor an absence.
    switching = clock_world(wake, switches=True)
    read_failure(c.apple("alarms", "list", world=switching), "APP_UNAVAILABLE", 5)
    for command in (("create", "--label", "x", "--time", "1:00"), ("delete", "--label", "Wake"),
                    ("update", "--label", "Wake", "--new-label", "Up", "--time", "1:00"),
                    ("toggle", "--label", "Wake", "--enabled", "false")):
        refused(c.apple("alarms", *command, world=switching), "APP_UNAVAILABLE", 5)
    done(c.apple("alarms", "list", world=clock_world()), [])


def outcome(c):
    world = notes_world(read.note("1", "b"))
    delete = ("notes", "delete", "--id", "1")
    started = 0

    def check(result, code, status, state, message=None, ran=True):
        nonlocal started
        got = result.failed(code, status)
        observed(not (state == "unknown" and result.json.get("write_outcome") == "not_dispatched"),
                 "unknown_as_clean", "a change that may have been made is reported as not sent")
        equal(result.json.get("write_outcome"), state, f"outcome of {code}")
        if message is not None:
            equal(got, message, f"message of {code}")
        started += 1 if ran else 0
        equal(len(c.records()), started, f"processes after {code}")

    absent = c.apple(*delete, world={**world, "errors": {"Notes": -600}})
    check(absent, "APP_UNAVAILABLE", 5, "not_dispatched")
    late = c.apple("notes", "create", "--folder", "F", "--name", "n", "--body", "b",
                   world={**world, "fail": {"kind": "create_note", "number": -1712}})
    check(late, "APPLE_EVENT_TIMEOUT", 6, "unknown", MAYBE)
    equal([kind for kind, _ in writes(late)], ["create_note"], "the change before the timeout")
    stuck = c.apple("alarms", "create", "--label", "x", "--time", "1:00", world=clock_world(stuck=True))
    check(stuck, "NATIVE_FAILURE", 6, "unknown", MAYBE)
    equal([kind for kind, _ in writes(stuck)], ["save_alarm"], "the change of a stuck sheet")
    # Ten seconds, not one: the fake has to start and record itself on a loaded machine.
    check(c.apple(*delete, mode={"kind": "sleep"}, limit=10_000), "TIMEOUT", 6, "unknown", MAYBE_AFTER_DIALOG)
    require(read.gone(c.records()[-1]["pid"]), "the child is alive")
    check(c.apple(*delete, mode={"kind": "text", "text": '{"ok":true,"value":true}', "code": 1}),
          "NATIVE_FAILURE", 6, "unknown", MAYBE)
    check(c.apple(*delete, program=c.dir / "absent"), "APP_UNAVAILABLE", 5, "not_dispatched", ran=False)
    # Save closes and the alarm keeps its old time under the same label.
    retime = ("alarms", "update", "--label", "Wake", "--new-label", "Wake", "--time", "06:30")
    wake = alarm("Wake", "07:00")
    ignored = c.apple(*retime, world=clock_world(wake, keeps_time=True))
    check(ignored, "NATIVE_FAILURE", 6, "unknown", MAYBE)
    equal([kind for kind, _ in writes(ignored)], ["save_alarm"], "one Save of an ignored time")
    retimed = ("save_alarm", {"old": "Wake", "label": "Wake", "time": "06:30"})
    # The list is read once more after the last of the 50 delays.
    for delays in (3, 50):
        slow = c.apple(*retime, world=clock_world(wake, slow=delays))
        done(slow, alarm("Wake", "06:30"), retimed)
        started += 1
    late = c.apple(*retime, world=clock_world(wake, slow=51))
    check(late, "NATIVE_FAILURE", 6, "unknown", MAYBE)
    equal(writes(late), [retimed], "one Save of a change that shows too late")
    # After Add or Edit, only one new editor that shows the named alarm is filled.
    for command, clock in ((("alarms", "create", "--label", "x", "--time", "1:00"), {"double": True}),
                           (retime, {"double": True}), (retime, {"opens": "Nap"})):
        foreign = c.apple(*command, world=clock_world(wake, **clock))
        check(foreign, "NATIVE_FAILURE", 6, "unknown", MAYBE)
        require(writes(foreign) == [] and "EVENT field" not in foreign.log, f"an unexpected editor was used {clock}")
    # Another tab shows no alarms: that does not prove that Delete worked, also
    # when Alarms is back after the empty list, or goes away while it is read.
    for hides in (True, "returns", "during"):
        hidden = c.apple("alarms", "delete", "--label", "Wake", world=clock_world(wake, hides=hides))
        check(hidden, "APP_UNAVAILABLE", 5, "unknown", MAYBE)
        equal(writes(hidden), [("delete_alarm", {"label": "Wake"})], f"one Delete {hides}")
    # The one Delete is ignored and the label of the row can no longer be read.
    muted = c.apple("alarms", "delete", "--label", "Wake", world=clock_world(wake, mutes=True))
    check(muted, "NATIVE_FAILURE", 6, "unknown", MAYBE)
    equal(writes(muted), [("delete_alarm", {"label": "Wake"})], "one Delete of an unread label")
    blurred = c.apple("alarms", "toggle", "--label", "Wake", "--enabled", "false",
                      world=clock_world(wake, blurs=None))
    check(blurred, "NATIVE_FAILURE", 6, "unknown", MAYBE)
    equal(writes(blurred), [("toggle_alarm", {"label": "Wake", "enabled": False})], "one click")


def injection(c):
    # Unescaped, this closes `input` and leaves a valid program that calls Mail.
    body = '"}; Application("Mail"); const rest = {"x":"'
    r = c.apple("notes", "create", "--folder", "F", "--name", "n", "--body", body, world=notes_world())
    observed("EVENT app Mail" not in r.log, "raw_input", "the body ran as a program")
    done(r, {"id": "new", "name": "n"}, ("create_note", {"folder": "F", "name": "n", "body": body}))


def body_file(c):
    world = notes_world()
    create = ("notes", "create", "--folder", "F", "--name", "n", "--body-file")
    largest = c.dir / "largest"
    largest.write_bytes(b"a" * 1_048_576)
    r = c.apple(*create, str(largest), world=world)
    equal(r.data(), {"id": "new", "name": "n"}, "a file of 1 MiB")
    equal([len(data["body"]) for _, data in writes(r)], [1_048_576], "the whole body arrives")
    # The same limit counted in bytes of standard input, which then ends.
    started = len(c.records())
    r = c.apple(*create, "-", world=world, data=b"a" * 1_048_576)
    equal(r.data(), {"id": "new", "name": "n"}, "1 MiB of standard input")
    # require, not equal: a failure message must not format megabytes.
    require(writes(r) == [("create_note", {"folder": "F", "name": "n", "body": "a" * 1_048_576})],
            "the body from standard input did not arrive whole and once")
    equal(len(c.records()), started + 1, "one process for a body from standard input")
    refused(c.apple(*create, "-", world=world, data=b"a" * 1_048_577), "FILE_TOO_LARGE", 2,
            "The body is larger than 1 MiB.")
    equal(len(c.records()), started + 1, "a process ran for a body over the limit")
    before = len(c.records())
    (c.dir / "over").write_bytes(b"a" * 1_048_577)
    (c.dir / "folder").mkdir()
    os.mkfifo(c.dir / "pipe")
    (c.dir / "latin").write_bytes(b"caf\xe9")
    refused(c.apple(*create, "over", world=world), "FILE_TOO_LARGE", 2, "The body is larger than 1 MiB.")
    for name, message in (("missing", "cannot be read"), ("folder", "cannot be read"), ("pipe", "cannot be read"),
                          ("latin", "is not UTF-8")):
        r = c.apple(*create, name, world=world)
        equal(r.failed("INVALID_ARGUMENT", 2), f"The body file {message}.", name)
        require("write_outcome" not in r.json, "a refused argument reports an outcome")
    equal(len(c.records()), before, "a process ran for a refused body")


def shipped(c):
    # Only arguments that stop before a process: a complete command would reach
    # the real program and change real data.
    def noko(*args):
        return subprocess.run([str(c.run.noko), "apple", *args], cwd=c.dir, env=c.environment(),
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)

    r = noko("--help")
    require(r.returncode == 0 and b"noko apple alarms create" in r.stdout, f"help {r}")
    for args in (("calendar", "delete"), ("notes", "create", "--folder", "f", "--name", "n"),
                 ("notes", "replace", "--id", "n", "--body-file", str(c.dir / "absent"))):
        r = noko(*args)
        equal((r.returncode, json.loads(r.stdout)["code"]), (2, "INVALID_ARGUMENT"), f"arguments {args}")
    equal(sorted(os.listdir(c.home)), [], "HOME stays empty")


CASES = [events, series, reminders, notes, attachments, mail, notification, alarms, clock_labels, clock_tab, outcome, injection,
         body_file, shipped]


def run_cases(driver, noko, directory, names=None):
    return read.run_cases(driver, noko, directory, names, CASES)


def main():
    case_selection.self_test()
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
