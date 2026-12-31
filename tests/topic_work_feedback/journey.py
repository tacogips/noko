"""Verify Topics Local Work through committed frames, hub outcomes and private stores.

Run with the project's Python: python -B tests/topic_work_feedback/journey.py CLI DRIVER EVIDENCE
Build DRIVER with NOKO_CATALOG_DURABILITY_PROBE=true for the existing report cut.
EVIDENCE must be a new directory and TMPDIR must be a private run directory.
"""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "catalog_lifecycle"))
from native_work import launch as launch_desk, work


OPEN, BACK, FIRST, MORE, ROW, START, RECOVER, REQUEST, ALLOW, CANCEL = range(16, 26)
TOPIC, BOARD_ROW, PAUSE, RESUME = 1, 2, 4, 8
DONE, REQUESTED, GONE, BUSY, REFUSED, FAILED = 0, 1, 2, 3, 4, 6
STOPPED, UNSUPPORTED = 254, 255

UNSENT = "Request not sent. Review and try again."
APPROVAL_UNSENT = "Approval not sent."
CANCEL_UNCONFIRMED = "Cancellation could not be confirmed."
QUEUED = "Request queued."
CHANGED = "Local Work changed. Review again."
UNAVAILABLE = "Local Work unavailable. Review again."
FAILED_START = "Could not start this request."
RECEIVED = "Request received. Awaiting result."
UNKNOWN = "Result unknown. Inspect Local Work."
WARN = "Another attempt will execute this ordered suffix once."
UNCONFIRMED = "Work produced no confirmed result. Inspect the task before requesting again."


def targets(frame, kind):
    return [t for t in frame["targets"] if t["kind"] == kind]


def notice(frame, text, *, prefix=False):
    for line in frame["labels"]:
        label = line["text"]
        if label != text and not (prefix and label.startswith(text)):
            continue
        clip = line["clip"]
        x, y = line["x"], line["y"]
        assert 0 <= clip["left"] <= x < clip["left"] + clip["width"] <= frame["width"], line
        assert 0 <= clip["top"] < y <= clip["top"] + clip["height"] <= frame["height"], line
        return True
    return False


def label(frame, text, *, prefix=False):
    assert notice(frame, text, prefix=prefix), (text, [line["text"] for line in frame["labels"]])


def no_old_prompt(frame, old):
    assert not targets(frame, ALLOW) and not targets(frame, CANCEL), frame
    for text in (WARN, "Destination attempt", "Remaining visit budget", "Allow this continuation once"):
        assert not notice(frame, text, prefix=True), (text, frame)
    assert frame["body_pixels"] != old["body_pixels"], "old proposal pixels remain"


def neutral(frame):
    return notice(frame, CHANGED) or notice(frame, UNAVAILABLE)


def no_job(frame):
    assert frame["entries"] == frame["waiting"] == frame["results"] == 0, frame


def private_subdir(home, name):
    root = home.path / name
    root.mkdir(mode=0o700)
    return str(root)


def seed(name, cli, flow=None, *, plan=None):
    home, store = work.run_store(name, cli, [flow or work.work_suspension_flow()], plan=plan or {})
    config, cache, data, state, temporary = (private_subdir(home, name) for name in ("config", "cache", "data", "state", "tmp"))
    home.env.update(XDG_CONFIG_HOME=config, XDG_CACHE_HOME=cache, XDG_DATA_HOME=data,
                    XDG_STATE_HOME=state, TMPDIR=temporary, TMP=temporary, TEMP=temporary)
    return home, store


class Desk:
    def __init__(self, raw):
        self.raw = raw
        self.current = None
        self.outcomes = []

    def command(self, command):
        self.raw.send(command)
        frame = json.loads(self.raw.see(lambda line: line.startswith(b'{'), seconds=25))
        assert frame["pixels"] and frame["body_pixels"] and frame["labels"], self.raw.log
        self.current = frame
        self.outcomes.extend(frame["outcomes"])
        return frame

    def until(self, predicate, *, seconds=12):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            frame = self.command("tick")
            if predicate(frame):
                return frame
            time.sleep(0.01)
        raise AssertionError(f"Frame condition not met in {self.raw.log}")

    def button(self, kind):
        return self.until(lambda f: f["presented"] and targets(f, kind))

    def click(self, kind, *, double=False, frame=None, key=None):
        frame = self.current if frame is None else frame
        target, = [t for t in targets(frame, kind) if key is None or key == t["key"]]
        box = target["box"]
        x, y = box["left"] + box["width"] / 2, box["top"] + box["height"] / 2
        assert box["width"] > 0 and box["height"] > 0
        return self.click_at(frame, x, y, double=double)

    def click_at(self, frame, x, y, *, double=False):
        assert 0 < x < frame["width"] and 0 < y < frame["height"]
        return self.command(f"{'double' if double else 'click'} {x:.4f} {y:.4f}")

    def open(self):
        self.button(OPEN)
        self.click(OPEN)
        return self.button(BACK)

    def outcome(self, offset, key, code):
        self.until(lambda _: any(o["key"] == key and o["code"] == code for o in self.outcomes[offset:]))
        outcome, = [o for o in self.outcomes[offset:] if o["key"] == key and o["code"] == code]
        assert outcome["ticket"] > 0 and outcome["section"] == 0, outcome
        return outcome

    def prompt(self, *, acknowledge=True):
        offset = len(self.outcomes)
        self.button(REQUEST)
        self.click(REQUEST)
        frame = self.button(ALLOW)
        label(frame, WARN)
        label(frame, "Next step")
        label(frame, "next")
        key = targets(frame, ALLOW)[0]["key"]
        assert key != 0 and key == frame["prompt"]
        cancel, = targets(frame, CANCEL)
        assert cancel["key"] == key and cancel["box"]["left"] < targets(frame, ALLOW)[0]["box"]["left"]
        if acknowledge:
            self.outcome(offset, key, DONE)
            frame = self.button(ALLOW)
        return frame

    def finish(self, *args, **kwargs):
        self.raw.finish(*args, **kwargs)


@contextmanager
def launch(driver, home, evidence, name, mode="normal", point=None):
    with launch_desk(driver, home, evidence, name, mode, point) as (raw, cut):
        desk = Desk(raw)
        try:
            yield desk, cut
        finally:
            if raw.proc.poll() is None:
                desk.finish()


def withhold(desk, kind, *, repeat=False):
    # Fill all sixteen reservations and wait for the last outcome to be
    # undrained. A click happens against the already committed frame.
    text = APPROVAL_UNSENT if kind == ALLOW else UNSENT
    full = desk.command("fill")
    assert full["presented"]
    target, = targets(full, kind)
    assert notice(full, text) == repeat, "unexpected notice before clicking the full queue"
    last = full["probe"]
    offset = len(desk.outcomes)
    marked = desk.click(kind)
    assert marked["click"] == {"kind": kind, "key": target["key"]}
    if repeat:
        assert marked["pixels"] == full["pixels"], "the same refusal changed visible feedback"
    else:
        assert marked["pixels"] != full["pixels"], "the unsent feedback did not paint"
    label(marked, text)
    no_job(marked)
    for _ in range(2):
        frame = desk.command("frame")
        assert frame["pixels"] == marked["pixels"], "unsent notice changed without an observation"
    desk.command("release")
    drained = desk.until(lambda _: any(o["ticket"] == last for o in desk.outcomes[offset:]))
    label(drained, text)
    assert drained["pixels"] == marked["pixels"], "unrelated outcomes changed the refusal"
    assert sorted(o["ticket"] for o in desk.outcomes[offset:]) == list(range(last - 15, last + 1))
    assert [(o["key"], o["code"]) for o in desk.outcomes[offset:]] == [(i, UNSUPPORTED) for i in range(1, 17)]
    assert desk.command("probe")["probe"] == last + 1, "replayed click consumed a hidden ticket"
    desk.until(lambda _: any(o["ticket"] == last + 1 for o in desk.outcomes[offset:]))
    no_job(desk.current)


def queue_capacity(cli, driver, evidence):
    home, store = seed("queue", cli)
    for i in range(34):
        store.add(work.task(f"z-{i:02}"))
    before = work.run_rows(store)
    with launch(driver, home, evidence, "open-and-repeat-start") as (desk, _):
        desk.button(OPEN)
        withhold(desk, OPEN)
        desk.open()
        desk.button(START)
        withhold(desk, START)
        withhold(desk, START, repeat=True)
    assert work.run_rows(store) == before

    with launch(driver, home, evidence, "more-and-first") as (desk, _):
        initial = desk.open()
        label(initial, "task-1")
        more, = targets(desk.button(MORE), MORE)
        withhold(desk, MORE)
        offset = len(desk.outcomes)
        assert not notice(desk.current, "z-31")
        desk.click(MORE)
        desk.outcome(offset, more["key"], DONE)
        second = desk.until(lambda f: notice(f, "z-31"))
        assert second["body_pixels"] != initial["body_pixels"] and not targets(second, MORE)
        first, = targets(desk.button(FIRST), FIRST)
        withhold(desk, FIRST)
        offset = len(desk.outcomes)
        desk.click(FIRST)
        desk.outcome(offset, first["key"], DONE)
        restored = desk.button(START)
        label(restored, "task-1")
        assert restored["body_pixels"] != second["body_pixels"] and targets(restored, MORE)
        no_job(restored)
    assert work.run_rows(store) == before

    with launch(driver, home, evidence, "narrow-start") as (desk, _):
        desk.open()
        desk.command("resize narrow")
        desk.button(START)
        withhold(desk, START)
    assert work.run_rows(store) == before


def outcome_cases(cli, driver, evidence):
    for code, text in ((BUSY, "Local Work is busy."), (REFUSED, "Request refused."),
                       (GONE, CHANGED), (UNSUPPORTED, "Local Work unavailable."),
                       (DONE, UNKNOWN), (7, UNKNOWN), (253, UNKNOWN)):
        home, store = seed(f"code-{code}", cli)
        before = work.run_rows(store)
        with launch(driver, home, evidence, f"code-{code}") as (desk, _):
            desk.open()
            key = targets(desk.button(START), START)[0]["key"]
            desk.command(f"code {code}")
            desk.command("hold-read")
            offset = len(desk.outcomes)
            label(desk.click(START, double=True), QUEUED)
            desk.command("held")
            result = desk.outcome(offset, key, code)
            label(desk.current, text)
            assert desk.command("probe")["probe"] == result["ticket"] + 1, "double-click replaced the ticket"
            no_job(desk.current)
            desk.command("release")
        assert work.run_rows(store) == before

    home, store = seed("stopped", cli)
    before = work.run_rows(store)
    with launch(driver, home, evidence, "stopped") as (desk, _):
        desk.open()
        key = targets(desk.button(START), START)[0]["key"]
        desk.command("barrier")
        offset = len(desk.outcomes)
        label(desk.click(START), QUEUED)
        desk.command("stop")
        desk.outcome(offset, key, STOPPED)
        label(desk.current, "Request stopped before processing.")
        no_job(desk.current)
        desk.command("release")
    assert work.run_rows(store) == before

    home, store = seed("crossed", cli)
    before = work.run_rows(store)
    with launch(driver, home, evidence, "crossed-outcomes") as (desk, _):
        desk.open()
        key = targets(desk.button(START), START)[0]["key"]
        desk.command(f"code {FAILED}")
        desk.command("defer-outcome")
        desk.command("hold-read")
        offset = len(desk.outcomes)
        desk.click(START)
        desk.command("held")
        genuine = desk.outcome(offset, key, FAILED)
        for wrong in ("ticket", "key", "section", "selection"):
            replay = desk.command(f"outcome {wrong}")
            assert replay["replayed"] == genuine["ticket"] + (wrong == "ticket")
            label(desk.command("frame"), QUEUED)
        assert desk.command("outcome exact")["replayed"] == genuine["ticket"]
        label(desk.command("frame"), FAILED_START)
        desk.command("release")
        desk.button(START)
        # Replay the first completion while a second genuine action is still
        # admitted. The second click must retain its own ticket and meaning.
        desk.command(f"code {BUSY}")
        desk.command("hold-act")
        offset = len(desk.outcomes)
        desk.click(START)
        desk.command("held")
        assert desk.command("outcome exact")["replayed"] == genuine["ticket"]
        label(desk.command("frame"), QUEUED)
        desk.command("release")
        newer = desk.outcome(offset, key, BUSY)
        assert newer["ticket"] > genuine["ticket"]
        label(desk.current, "Local Work is busy.")
        no_job(desk.current)
    assert work.run_rows(store) == before


def submission_failure(cli, driver, evidence):
    for previous in (False, True):
        home, store = seed(f"submission-{previous}", cli)
        if previous:
            store.add(work.task("task-2", "ready", workflow="custody", intent="intent-2"))
        with launch(driver, home, evidence, f"submission-{previous}") as (desk, _):
            desk.open()
            if previous:
                frame = desk.button(START)
                first, second = targets(frame, START)
                desk.command("defer-outcome")
                desk.command("hold-act")
                offset = len(desk.outcomes)
                queued = desk.click(START, key=first["key"])
                label(queued, QUEUED)
                desk.command("held")
                desk.command("release")
                accepted = desk.outcome(offset, first["key"], REQUESTED)
                waiting = desk.until(lambda f: f["result"] == "Waiting")
                assert queued["acted"] < accepted["ticket"] <= waiting["acted"]
                assert waiting["pixels"] != queued["pixels"]
                label(waiting, "Waiting for the task answer.")
                assert not notice(waiting, QUEUED) and not notice(waiting, RECEIVED)
                # Deliver the actual acceptance after its result is current.
                assert desk.command("outcome exact")["replayed"] == accepted["ticket"]
                settled = desk.command("resize wide")
                label(settled, "Waiting for the task answer.")
                assert not notice(settled, QUEUED) and not notice(settled, RECEIVED)
                assert settled["pixels"] == waiting["pixels"]
            frame = desk.button(START)
            target, = targets(frame, START)
            key = target["key"]
            if previous:
                assert target["box"] == second["box"] and key != first["key"]
            revision = frame["revision"]
            before = work.run_rows(store)
            counts = [frame[field] for field in ("entries", "waiting", "results")]
            desk.command("fail-job")
            if not previous:
                desk.command("hold-read")
            offset = len(desk.outcomes)
            queued = desk.click(START)
            label(queued, QUEUED)
            assert not notice(queued, "Waiting for the task answer.")
            if not previous:
                desk.command("held")
                desk.outcome(offset, key, FAILED)
                assert desk.current["revision"] == revision, "fixture did not exercise the unchanged stamp"
                desk.command("release")
            else:
                desk.outcome(offset, key, FAILED)
                desk.until(lambda f: f["result"] == "None" and f["revision"] > revision)
            label(desk.current, FAILED_START)
            assert desk.current["allocations"] == 1
            assert [desk.current[field] for field in ("entries", "waiting", "results")] == counts
            assert work.run_rows(store) == before


def interrupt_report(driver, home, store, evidence, name):
    with launch(driver, home, evidence, name, point="work-report-before") as (desk, cut):
        desk.open()
        desk.button(START)
        desk.click(START)
        cut.wait()
        source, = store.sql("SELECT session_id FROM work_attempts")[0]
        work.check_signed_suspension(store, source, packet_expected=False)
        at_cut = desk.command("frame")
        assert at_cut["entries"] == 2 and at_cut["waiting"] == at_cut["results"] == 0
        desk.finish(-signal.SIGKILL, kill=True)
    return source


def recover_and_schedule(driver, home, store, evidence, name, *, faults=False):
    source = interrupt_report(driver, home, store, evidence, f"{name}-interrupt")
    before = work.run_rows(store)
    if faults:
        with launch(driver, home, evidence, f"{name}-unconfirmed") as (desk, _):
            desk.open()
            desk.button(RECOVER)
            withhold(desk, RECOVER)
            # Readers and the drawn button still work. A real SQLite writer
            # reservation prevents the native report publisher from entering.
            connection = sqlite3.connect(store.path)
            try:
                connection.execute("BEGIN IMMEDIATE")
                desk.click(RECOVER)
                unconfirmed = desk.until(lambda f: f["result"] == "Unconfirmed")
                label(unconfirmed, UNCONFIRMED)
                assert not notice(unconfirmed, "Work was refused.")
                no_job(unconfirmed)
            finally:
                connection.close()
        assert work.run_rows(store) == before
    with launch(driver, home, evidence, f"{name}-recover") as (desk, _):
        desk.open()
        desk.button(RECOVER)
        desk.click(RECOVER)
        recovered = desk.until(lambda f: f["result"] == "Waiting")
        label(recovered, "Waiting for the task answer.")
        label(recovered, "q  continue?")
        label(recovered, f"Source session  {source}")
        assert recovered["entries"] == recovered["results"] == 0 and recovered["waiting"] == 1
    work.check_signed_suspension(store, source)
    args = ("answer", "task-1", "--question", "q", "--answer-json", "{}")
    work.ok(home, args, '{"state":"scheduled","taskId":"task-1"}\n')
    assert work.task_row(store) == ("scheduled", 4, 2)
    work.refused(home, store, ("run", "task-1"), "task reservation is pending")
    return source


def prepare_scheduled(cli, driver, evidence, name):
    home, store = seed(name, cli)
    with launch(driver, home, evidence, f"{name}-start") as (desk, _):
        desk.open()
        key = targets(desk.button(START), START)[0]["key"]
        desk.command("hold-read")
        offset = len(desk.outcomes)
        queued = desk.click(START)
        label(queued, QUEUED)
        desk.command("held")
        accepted = desk.outcome(offset, key, REQUESTED)
        pending = desk.current
        label(pending, RECEIVED)
        assert pending["acted"] < accepted["ticket"] and pending["result"] == "None"
        assert pending["pixels"] != queued["pixels"]
        desk.command("release")
        waiting = desk.until(lambda f: f["result"] == "Waiting")
        label(waiting, "Waiting for the task answer.")
        assert waiting["acted"] >= accepted["ticket"] and waiting["pixels"] != pending["pixels"]
        assert not notice(waiting, RECEIVED)
        assert waiting["entries"] == 2 and waiting["waiting"] == 1 and waiting["results"] == 0
    source, = store.sql("SELECT session_id FROM work_attempts")[0]
    work.check_signed_suspension(store, source)
    work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
            '{"state":"scheduled","taskId":"task-1"}\n')
    return home, store, source


def consent_refusal(cli, driver, evidence):
    home, store, _ = prepare_scheduled(cli, driver, evidence, "consent")
    before = work.run_rows(store)
    with launch(driver, home, evidence, "request-and-allow-unsent") as (desk, _):
        desk.open()
        desk.button(REQUEST)
        withhold(desk, REQUEST)
        prompt = desk.prompt()
        assert work.run_rows(store) == before
        withhold(desk, ALLOW)
        desk.command("return")
        desk.button(ALLOW)
        assert work.run_rows(store) == before
        desk.click(CANCEL)
        refused = desk.until(lambda f: f["result"] == "Refused")
        label(refused, "Work was refused.")
        no_old_prompt(refused, prompt)
        no_job(refused)
    for action in ("cancel", "escape", "back", "hide"):
        with launch(driver, home, evidence, f"discard-{action}") as (desk, _):
            desk.open()
            prompt = desk.prompt()
            last = desk.command("fill")["probe"] if action in ("cancel", "escape") else 0
            if action in ("cancel", "back"):
                desk.click(CANCEL if action == "cancel" else BACK)
            else:
                desk.command(action)
            if last:
                desk.command("release")
                desk.until(lambda _: any(o["ticket"] == last for o in desk.outcomes))
            closed = desk.until(lambda f: not f["open"] and not targets(f, ALLOW))
            no_old_prompt(closed, prompt)
            assert not notice(closed, "Work completed.") and not notice(closed, QUEUED)
            if last:
                label(closed, CANCEL_UNCONFIRMED)
                assert desk.command("probe")["probe"] == last + 1
            no_job(closed)
        assert work.run_rows(store) == before

    with launch(driver, home, evidence, "presented-unsent-incomplete") as (desk, _):
        desk.open()
        desk.command("resize short")
        desk.button(REQUEST)
        desk.click(REQUEST)
        short = desk.until(lambda f: f["prompt"] != 0)
        assert targets(short, CANCEL) and not targets(short, ALLOW) and short["presentations"] == 0
        scrolled = desk.command("scroll")
        assert scrolled["body_pixels"] != short["body_pixels"]
        assert not targets(scrolled, ALLOW) and scrolled["presentations"] == 0
        desk.command("resize narrow")
        narrow = desk.command("frame")
        assert not targets(narrow, ALLOW) and narrow["presentations"] == 0
        last = desk.command("fill")["probe"]
        offset = len(desk.outcomes)
        desk.command("resize wide")
        wide = desk.command("frame")
        assert wide["presented"] and targets(wide, CANCEL) and not targets(wide, ALLOW)
        assert wide["presentations"] == 0 and wide["prompt"] == short["prompt"]
        label(wide, "Review pending.")
        label(wide, "Allow this continuation once")
        inert, = [line for line in wide["labels"] if line["text"] == "Allow this continuation once"]
        clicked = desk.click_at(wide, inert["x"] + 8, inert["y"] - 6)
        assert clicked["click"] == {"kind": 0, "key": 0}
        desk.command("return")
        assert work.run_rows(store) == before
        desk.command("release")
        acknowledged = desk.outcome(offset, wide["prompt"], DONE)
        assert acknowledged["ticket"] == last + 1, "another request preceded the review acknowledgement"
        desk.button(ALLOW)
        assert desk.current["presentations"] == 1
        no_job(desk.current)
        desk.click(CANCEL)
        no_job(desk.until(lambda f: not f["busy"] and not targets(f, ALLOW)))
    assert work.run_rows(store) == before


def revoke(cli, driver, evidence):
    for fault in ("panel", "draft", "before-allow", "queued-allow", "store", "expiry"):
        home, store, _ = prepare_scheduled(cli, driver, evidence, fault)
        baseline = work.run_rows(store)
        with launch(driver, home, evidence, f"revoked-{fault}") as (desk, _):
            desk.open()
            old = desk.prompt()
            if fault == "panel":
                store.sql("ALTER TABLE work_tasks RENAME TO withheld_work_tasks")
                try:
                    desk.command("refresh")
                    revoked = desk.until(neutral)
                    no_old_prompt(revoked, old)
                finally:
                    store.sql("ALTER TABLE withheld_work_tasks RENAME TO work_tasks")
            elif fault == "draft":
                desk.command("fail-draft")
                desk.command("held")
                failed = desk.until(lambda f: f["failed"])
                assert failed["draft_failures"] == 1 and failed["revision"] == old["revision"]
                assert neutral(failed), failed
                no_old_prompt(failed, old)
                desk.command("release")
                desk.command("held")
                unchanged = desk.until(lambda f: not f["failed"])
                assert unchanged["revision"] == old["revision"], unchanged
                no_old_prompt(unchanged, old)
                assert neutral(unchanged), unchanged
                desk.command("release")
            elif fault in ("before-allow", "queued-allow"):
                desk.command("barrier")
                key = old["prompt"]
                offset = len(desk.outcomes)
                if fault == "before-allow":
                    desk.command("profile other")
                label(desk.click(ALLOW), QUEUED)
                if fault == "queued-allow":
                    desk.command("profile other")
                desk.command("release")
                desk.outcome(offset, key, GONE)
                revoked = desk.until(neutral)
                no_old_prompt(revoked, old)
                desk.command("profile default")
            elif fault == "store":
                saved = store.path.with_suffix(".saved")
                store.path.rename(saved)
                shutil.copyfile(saved, store.path)
                store.path.chmod(0o600)
                try:
                    desk.command("refresh")
                    no_old_prompt(desk.until(neutral), old)
                    assert work.run_rows(store) == baseline
                finally:
                    saved.replace(store.path)
            else:
                timed_out = desk.until(lambda f: f["prompt"] == 0, seconds=35)
                no_old_prompt(timed_out, old)
                assert neutral(timed_out) or timed_out["result"] == "Refused", timed_out
            frame = desk.click(ALLOW, frame=old)
            assert frame["next_entries"] == frame["results"] == 0
            assert work.run_rows(store) == baseline

    home, store, _ = prepare_scheduled(cli, driver, evidence, "desktop-selection")
    baseline = work.run_rows(store)
    with launch(driver, home, evidence, "desktop-selection", "desktop") as (desk, _):
        desk.open()
        old = desk.prompt()
        desk.command("barrier")
        offset = len(desk.outcomes)
        label(desk.click(ALLOW), QUEUED)
        no_old_prompt(desk.command("selection other"), old)
        stale = desk.command("frame")
        assert neutral(stale), stale
        desk.command("selection default")
        desk.command("release")
        desk.outcome(offset, old["prompt"], STOPPED)
        no_old_prompt(desk.current, old)
        desk.button(OPEN)
        assert not targets(desk.current, ALLOW)
        assert desk.current["entries"] == desk.current["results"] == 0
    assert work.run_rows(store) == baseline

    home, store, _ = prepare_scheduled(cli, driver, evidence, "stale-key")
    baseline = work.run_rows(store)
    with launch(driver, home, evidence, "stale-key") as (desk, _):
        desk.open()
        old = desk.prompt()
        desk.click(CANCEL)
        desk.until(lambda f: not f["busy"] and targets(f, REQUEST))
        fresh = desk.prompt()
        assert old["prompt"] != fresh["prompt"]
        offset = len(desk.outcomes)
        posted = desk.command(f"stale {old['prompt']}")["probe"]
        assert desk.outcome(offset, old["prompt"], GONE)["ticket"] == posted
        label(desk.current, WARN)
        assert desk.current["prompt"] == fresh["prompt"]
        no_job(desk.current)
    assert work.run_rows(store) == baseline


def complete(cli, driver, evidence):
    home, store = seed("custody", cli)
    source = recover_and_schedule(driver, home, store, evidence, "custody", faults=True)
    before = work.run_rows(store)
    original = work.session_rows(store, source)
    with launch(driver, home, evidence, "custody-submit", "held") as (desk, _):
        desk.open()
        prompt = desk.prompt()
        assert work.run_rows(store) == before
        desk.click(ALLOW, double=True)
        busy = desk.until(lambda f: f["next_entries"] == 1 and f["busy"] and not targets(f, ALLOW))
        label(busy, "Work request in progress…")
        no_old_prompt(busy, prompt)
        assert busy["entries"] == 1 and busy["results"] == 0
        assert work.task_row(store) == ("running", 5, 3)
        desk.command("release-entry")
        result = desk.until(lambda f: f["result"] == "Completed")
        label(result, "Work completed.")
        assert result["entries"] == result["next_entries"] == result["results"] == 1 and result["waiting"] == 0
    assert work.session_rows(store, source) == original
    work.check_work_successor_settlement(store, source)
    settled = work.run_rows(store)
    for i in range(2):
        with launch(driver, home, evidence, f"custody-reopen-{i}") as (desk, _):
            frame = desk.open()
            assert not any(targets(frame, kind) for kind in (START, RECOVER, REQUEST, ALLOW))
            no_job(frame)
        assert work.run_rows(store) == settled


def topic_setup(home, *args):
    run = subprocess.run([home.binary, *args], env=home.env, cwd=home.path,
                         stdin=subprocess.DEVNULL, capture_output=True, timeout=20, check=False)
    assert run.returncode == 0, (args, run.returncode, run.stderr)


def topic_key(name):
    value = 14695981039346656037
    for byte in name.encode():
        value = ((value ^ byte) * 1099511628211) % (1 << 64)
    return (value & ((1 << 56) - 1)) or 1


def edit_fallthrough(cli, driver, evidence):
    home, store = seed("unrelated-edit", cli)
    topic_setup(home, "topic", "create", "side")
    key = topic_key("topic:side")
    before = work.run_rows(store)
    with launch(driver, home, evidence, "unrelated-edit") as (desk, _):
        desk.until(lambda f: any(t["key"] == key for t in targets(f, TOPIC)))
        desk.click(TOPIC, key=key)
        active = desk.button(PAUSE)
        label(active, "topic:side, active")
        desk.command("defer-outcome")
        offset = len(desk.outcomes)
        clicked = desk.click(PAUSE, key=key)
        assert clicked["click"] == {"kind": PAUSE, "key": key}
        pause = desk.outcome(offset, key, DONE)
        # The held outcome leaves the editor pending even after the real
        # paused row is published. Resume returns only after delivery.
        pending = desk.until(lambda f: f["presented"] and f["acted"] >= pause["ticket"])
        label(pending, "topic:side, paused")
        assert not targets(pending, PAUSE) and not targets(pending, RESUME)
        assert not notice(pending, "The topic is paused.")
        assert pending["body_pixels"] != active["body_pixels"]
        desk.open()
        start_key = targets(desk.button(START), START)[0]["key"]
        desk.command(f"code {BUSY}")
        desk.command("hold-act")
        offset = len(desk.outcomes)
        desk.click(START)
        desk.command("held")
        assert desk.command("outcome exact")["replayed"] == pause["ticket"]
        label(desk.command("frame"), QUEUED)
        desk.command("release")
        desk.outcome(offset, start_key, BUSY)
        label(desk.current, "Local Work is busy.")
        desk.button(BACK)
        desk.click(BACK)
        paused = desk.button(RESUME)
        label(paused, "topic:side, paused")
        label(paused, "The topic is paused.")
        offset = len(desk.outcomes)
        desk.click(RESUME, key=key)
        resumed = desk.outcome(offset, key, DONE)
        active = desk.until(lambda f: f["presented"] and f["acted"] >= resumed["ticket"] and targets(f, PAUSE))
        label(active, "topic:side, active")
        label(active, "The topic is active.")
        no_job(desk.current)
    assert work.run_rows(store) == before


def edit_selection(cli, driver, evidence):
    home, store = seed("edit-selection", cli)
    topic_setup(home, "topic", "create", "side")
    key = topic_key("topic:side")
    general = topic_key("topic:general")
    before = work.run_rows(store)
    with launch(driver, home, evidence, "edit-selection") as (desk, _):
        desk.until(lambda f: f["presented"] and any(t["key"] == key for t in targets(f, TOPIC)))
        desk.click(TOPIC, key=key)
        desk.button(PAUSE)
        desk.command("hold-act")
        offset = len(desk.outcomes)
        desk.click(PAUSE, key=key)
        desk.command("held")
        other = desk.click(TOPIC, key=general)
        label(other, "topic:general, active")
        assert not targets(other, PAUSE) and not targets(other, RESUME)
        desk.command("release")
        pause = desk.outcome(offset, key, DONE)
        other = desk.button(PAUSE)
        label(other, "topic:general, active")
        assert [t["key"] for t in targets(other, PAUSE)] == [general]
        assert not notice(other, "The topic is paused.")
        desk.click(TOPIC, key=key)
        side = desk.until(lambda f: f["presented"] and f["acted"] >= pause["ticket"] and targets(f, RESUME))
        label(side, "topic:side, paused")
        assert [t["key"] for t in targets(side, RESUME)] == [key]
        assert not notice(side, "The topic is paused.")
        no_job(side)
    assert work.run_rows(store) == before


def independent_controls(cli, driver, evidence):
    home, store = seed("no-authority", cli)
    before = work.run_rows(store)
    topic_setup(home, "topic", "create", "side")
    topic_setup(home, "board", "create", "--topic", "side", "--title", "Offline board row", "--status", "todo")
    key = topic_key("topic:side")
    with launch(driver, home, evidence, "no-authority", "disabled") as (desk, _):
        desk.until(lambda f: any(t["key"] == key for t in targets(f, TOPIC)))
        desk.click(TOPIC, key=key)
        frame = desk.button(BOARD_ROW)
        label(frame, "Offline board row")
        assert not any(targets(frame, kind) for kind in range(OPEN, CANCEL + 1))
        assert not neutral(frame)
        no_job(frame)
    assert work.run_rows(store) == before

    home, store = seed("foreground", cli, work.chain("alpha", work.ECHO), plan=work.SEEDED)
    receipt = work.receipt(home, 0)
    work.check_committed_run(store, "completed", "succeeded", got=receipt)
    work.check_session(store, receipt["sessionId"], "completed", [work.ECHO_OUTPUT])
    work.refused(home, store, ("run", "task-1"), "task is not runnable")
    (evidence / "foreground.json").write_text(json.dumps(receipt) + "\n", encoding="utf-8")


def main():
    if len(sys.argv) != 4 or sys.flags.optimize:
        raise SystemExit(__doc__)
    cli, driver, evidence = (Path(arg).resolve() for arg in sys.argv[1:])
    evidence.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="noko-topic-feedback-", dir=os.environ["TMPDIR"]) as tmp:
        work.BASE = Path(tmp).resolve()
        for case in (queue_capacity, outcome_cases, submission_failure, consent_refusal,
                     revoke, complete, edit_fallthrough, independent_controls, edit_selection):
            case(cli, driver, evidence)
    print(f"Topics Local Work feedback passed. Logs: {evidence}")


if __name__ == "__main__":
    main()
