"""Controls of what the five app suites accept as evidence, and of how they end a
held run. Nothing here compiles, starts an Odin program or runs Quint: every
process is a fake and every output is written by hand.

usage: checks_test.py
"""
from contextlib import redirect_stdout
import fcntl
import http.client
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
for folder in ("tests/app_shell", "tests/app_topics"):
    sys.path.append(str(ROOT / folder))

import harness  # noqa: E402
import held  # noqa: E402


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shell = load("control_shell_check", "tests/app_shell/check.py")
runs = load("control_runs_check", "tests/app_runs/check.py")
gate = load("control_instances_gate", "tests/app_instances/gate.py")
workflows = load("control_workflows_check", "tests/app_workflows/check.py")
shell_mutants = load("control_shell_mutants", "tests/app_shell/mutants.py")
runs_mutants = load("control_runs_mutants", "tests/app_runs/mutants.py")
topics = load("control_topics_check", "tests/app_topics/check.py")


def done(code, out=b"", err=b""):
    return SimpleNamespace(returncode=code, stdout=out, stderr=err)


def big(value):
    return {"#bigint": str(value)}


VIOLATION = b"[violation] Found an issue (12ms at 830 traces/second).\n  x safe\n"
INVARIANT = b"error: Invariant violated\n"
RED = b"\x1b[31m"

def request(ticket, key=1):
    return {"ticket": big(ticket), "key": big(key)}


def members(*values):
    return {"#set": [big(value) for value in values]}


def need(key, shown=False):
    return {"kind": "need", "key": big(key), "shown": shown, "ticket": big(0), "done": False}


def screen(stamp, detail):
    return {"stamp": big(stamp), "detail": big(detail)}


def pending(asked, ticket=0):
    return {"ticket": big(ticket), "asked": big(asked)}


def sent(run=1, phase="Sent", ticket=0):
    return {"phase": phase, "runId": big(run), "ticket": big(ticket)}


def screened(ticket, key):
    """What follow.qnt's screen holds after it posted this ticket for this key."""
    return {"ticket": big(ticket), "nextTicket": big(ticket + 1), "asked": big(key), "wanted": big(key)}


def confirmed(kind="confirm", run=0, ticket=0, live=True):
    return {"kind": kind, "runId": big(run), "ticket": big(ticket), "live": live}


def armed(run=1, live=(1, 2), sends=0):
    """confirm.qnt: the state before an undrawn send of this run, after `sends`
    confirmations that each sent and were refused, so no ticket was issued."""
    return {"c": sent(run, "Armed"), "sent": False, "shown": big(0), "bad": False, "live": members(*live),
            "sends": big(sends),
            "confirms": big(sends), "outstanding": members(), "answered": members(), "nextTicket": big(1)}


def quiet(state):
    """ask.qnt: the state before a need that led to `state`."""
    return {**state, "post": False, "posting": False,
            "ev": {"kind": "none", "key": big(0), "shown": False, "ticket": big(0), "done": False}}


def before_post(state, failed=1):
    """follow.qnt: the state the post of `state` started from, without its tail
    request and with the request answered or queued before it still open. With
    no answer the last action was a want, which keeps the key asked before (the
    head of the queue, 0 before the first post). With an answer pending it was
    the work that answered the request of key `failed`, which the answer does
    not say. {} for a state no post can have led to."""
    queue, answers = state["queue"], state["answers"]
    if type(queue) is not list or type(answers) is not list or not queue:
        return {}
    entries = answers + queue
    if any(type(entry) is not dict or "ticket" not in entry for entry in entries):
        return {}
    older = entries[0]["ticket"] if len(entries) > 1 else big(0)
    if answers:
        last = {"lastAction": "work", "argument": big(1 if answers[-1].get("ok") is True else 0),
                "asked": big(failed)}
    else:
        last = {"lastAction": "want", "argument": state["wanted"],
                "asked": queue[0].get("key", big(0)) if len(queue) > 1 else big(0)}
    return {**state, **last, "queue": queue[:-1], "ticket": older, "nextTicket": queue[-1]["ticket"]}


def predecessor(name, state):
    """The state before the final one of the defect `name`, which is a step."""
    return {"confirm": lambda _: armed(), "ask": quiet, "second request": before_post,
            "post before open": before_post}[name](state)


# ask.qnt after select(1), its detail loaded and taken, and select(2): the second
# request of the detail now asked for. Three moves: two selections and one take.
OTHER_DETAIL = {"selected": big(2), "want": big(2), "seen": screen(2, 1), "ev": need(22), "a": pending(22),
                "list": big(2), "read": big(1), "moves": big(3), "posts": big(2), "nextTicket": big(3)}

# predicate -> (a final state that shows the seeded defect, changes of it that do not)
DEFECTS = {
    "confirm": (
        shell.sent_before_display,
        {"bad": True, "sent": True, "ev": confirmed(), "shown": big(0), "c": sent(), "live": members(1, 2),
         "sends": big(1), "confirms": big(1), "outstanding": members(), "answered": members(),
         "nextTicket": big(1)},
        [{"outstanding": members(1)}, {"outstanding": members(1, 2)}, {"sends": big(0)}, {"sends": big(2)}, {"sends": True},
         {"bad": False}, {"sent": False}, {"ev": confirmed("arm")}, {"ev": confirmed(live=False)},
         {"ev": confirmed(run=1)}, {"ev": confirmed(ticket=1)}, {"live": members(2)},
         {"live": members(1, 3)}, {"live": members(0, 1)}, {"c": sent(phase="Armed")}, {"c": sent(ticket=1)},
         # The prompt of this run was drawn, or of the other one: no undrawn send.
         {"shown": big(1)}, {"shown": big(2)},
         # No run is the zero subject, whatever was drawn.
         {"c": sent(run=0), "live": members(0, 1, 2)}, {"c": sent(run=3), "live": members(1, 2, 3)}]),
    "ask": (
        gate.reposts_answered_key,
        # answered_waits_run of ask.qnt and then the mutant's second request.
        {"post": True, "posting": True, "ev": need(11), "a": pending(11), "selected": big(1),
         "seen": screen(1, 0), "list": big(1), "want": big(1), "read": big(0), "flight": {"#set": []},
         "posts": big(1), "refusals": big(0), "moves": big(1), "nextTicket": big(2)},
        [{"want": big(0)}, {"want": big(2)}, {"flight": {"#set": [{"ticket": big(1), "key": big(11)}]}},
         {"refusals": big(1)}, {"refusals": big(-1)}, {"posts": big(0), "nextTicket": big(1)},
         {"nextTicket": big(1)}, {"nextTicket": big(3)},
         {"want": True}, {"flight": []}, {"flight": {"#set": {}}}, {"posts": True}, {"refusals": False},
         {"nextTicket": 2.0},
         {"post": False}, {"posting": False}, {"ev": {**need(11), "kind": "outcome"}}, {"a": pending(0)},
         {"ev": need(11, shown=True)}, {"a": pending(11, ticket=1)},
         {"ev": need(0), "a": pending(0)}, {"ev": need(13), "a": pending(13)},
         {"ev": need(41), "a": pending(41)},
         # The key is not that of the screen.
         {"selected": big(2), "want": big(2)}, {"selected": big(0), "want": big(0)}, {"seen": screen(2, 0)},
         {"selected": big(3), "want": big(3), "ev": need(13), "a": pending(13)},
         {"seen": screen(4, 0), "ev": need(41), "a": pending(41)},
         # The detail is on screen already, or is none of ask.qnt.
         {"seen": screen(1, 1)}, {"seen": screen(1, 3)},
         # A detail that the one successful answer, for 1, cannot have loaded.
         {"read": big(3)}, {"read": big(2)}, {"read": big(-1)}, {"read": True}, {"seen": screen(1, 2)},
         {"ev": {**need(11), "ticket": big(1)}}, {"ev": {**need(11), "done": True}},
         # More posts than moves and refusals allow: safe was broken before.
         {"moves": big(0)}, {"moves": big(-1)}, {"moves": True}, {**OTHER_DETAIL, "moves": big(1)},
         {**OTHER_DETAIL, "moves": big(2)},
         {**OTHER_DETAIL, "moves": big(2), "seen": screen(2, 0)}]),
    "second request": (
        runs.second_request,
        {"lastAction": "post", "queue": [request(1), request(2, 2)], "answers": [], "ready": True, "opened": True,
         "held": False, "argument": big(0), "known": True, "sent": big(0), "target": big(0), **screened(2, 2)},
        # Where the queue changes, the screen's fields follow its new tail, so
        # that the rule named alone refuses the state.
        [{"lastAction": "work"}, {"queue": [request(1)], **screened(1, 1)},
         {"queue": [request(1), request(2), request(3)], **screened(3, 1)},
         {"queue": [request(1), request(1, 2)], **screened(1, 2)}, {"queue": [{}, {}]},
         {"queue": [request(1), request(0)], **screened(0, 1)},
         {"queue": [request(1), request(2, 3)], **screened(2, 3)},
         # No delivery before ticket 1 is answered: key 0 was never due.
         {"queue": [request(1), request(2, 0)], **screened(2, 0)}, {"queue": [request(1, 0), request(2, 2)]},
         {"queue": [request(2, 0)], "answers": [{"ticket": big(1), "ok": False}], **screened(2, 0)},
         # The open ticket and the new one follow each other.
         {"queue": [request(2), request(1)], **screened(1, 1)}, {"queue": [request(1), request(3)], **screened(3, 1)},
         {"queue": [request(1)], "answers": [{"ticket": big(2), "ok": True}], **screened(1, 1)},
         {"queue": [], "answers": [{"ticket": big(1), "ok": True}, {"ticket": big(2), "ok": True}]},
         {"queue": [request(2)], "answers": [{"ticket": big(2), "ok": True}], **screened(2, 1)},
         {"queue": [request(2)], "answers": [{"ticket": big(1), "ok": 1}], **screened(2, 1)},
         # What is wanted was sent already, and a first history that cannot be.
         {"sent": big(2)}, {"sent": big(1)}, {"known": False},
         {"known": 1}, {"sent": False}, {"sent": big(3)}, {"sent": "0"},
         # One field that a post of this queue cannot leave.
         {"ticket": big(1)}, {"ticket": big(0)}, {"nextTicket": big(2)}, {"nextTicket": big(4)},
         {"asked": big(1)}, {"wanted": big(1)}, {"argument": big(1)}, {"held": True}, {"ready": False},
         {"opened": False},
         # Nothing has worked yet: a target that no work could have set.
         {"target": big(1)}, {"target": big(3)}, {"target": big(-1)}, {"target": True},
         {"queue": [request(2, 2)], "answers": [{"ticket": big(1), "ok": False}], **screened(2, 2),
          "target": big(1)},
         # A success of ticket 1 set the target to its key, 1.
         {"queue": [request(2, 2)], "answers": [{"ticket": big(1), "ok": True}], **screened(2, 2)},
         {"queue": [request(2, 2)], "answers": [{"ticket": big(1), "ok": True}], **screened(2, 2),
          "target": big(2)},
         # The value in another type.
         {"held": 0}, {"ready": 1}, {"opened": 1}, {"argument": False}, {"ticket": 2.0}, {"nextTicket": "3"},
         {"asked": True}, {"wanted": {"#bigint": 2}}]),
    "post before open": (
        runs.posted_before_open,
        {"lastAction": "post", "ready": False, "opened": False, "queue": [request(1, 1)], "answers": [],
         "held": False, "argument": big(0), "known": True, "sent": big(0), "target": big(0), **screened(1, 1)},
        [{"opened": True}, {"ready": True}, {"lastAction": "want"}, {"queue": []}, {"queue": [{}]},
         {"queue": [request(1, 0)], **screened(1, 0)}, {"queue": [request(2, 1)], **screened(2, 1)},
         {"queue": [request(1), request(2)], **screened(2, 1)}, {"answers": [{"ticket": big(1), "ok": True}]},
         {"sent": big(1)}, {"sent": big(2)}, {"known": False}, {"known": 1}, {"sent": False}, {"sent": "0"},
         {"held": True}, {"argument": big(1)}, {"ticket": big(0)}, {"nextTicket": big(3)}, {"asked": big(2)},
         {"asked": big(0)},
         {"wanted": big(2)}, {"target": big(1)}, {"target": big(3)},
         {"ready": 0}, {"opened": 0}, {"held": 0}, {"argument": False}, {"ticket": True}, {"nextTicket": 2.0},
         {"asked": "1"}, {"wanted": True}]),
}


class Verdict(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp()).resolve()
        self.number = 0

    def model(self):
        self.number += 1
        folder = self.base / str(self.number)
        folder.mkdir()
        model = folder / "seeded.qnt"
        model.write_text("")
        return model

    def trace(self, model, state, status="violation", source=None, before=None):
        path = model.parent / "seeded-violation.itf.json"
        path.write_text(json.dumps({"#meta": {"status": status, "source": str(source or model)},
                                    "states": [before or {}, state]}))
        return path

    def test_each_seeded_defect(self):
        for name, (shows, good, others) in DEFECTS.items():
            model = self.model()
            path = self.trace(model, good, before=predecessor(name, good))
            shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
            for change in others:
                model = self.model()
                other = {**good, **change}
                with self.subTest(name, change=change), self.assertRaises(AssertionError):
                    path = self.trace(model, other, before=predecessor(name, other))
                    shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_every_reachable_undrawn_send(self):
        shows, good, _ = DEFECTS["confirm"]
        # arm(1) and the mutant confirm; run 2 armed again after run 1 was drawn.
        for run, live in ((1, (1, 2)), (1, (1,)), (2, (1, 2)), (2, (2,))):
            model = self.model()
            # Run 2 follows a run 1 that was drawn and sent once.
            earlier = run - 1
            state = {**good, "c": sent(run), "live": members(*live), "sends": big(earlier + 1),
                     "confirms": big(earlier + 1)}
            with self.subTest(run=run, live=live):
                path = self.trace(model, state, before=armed(run, live, earlier))
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_the_send_leaves_an_armed_run(self):
        shows, good, _ = DEFECTS["confirm"]
        before = armed()
        for what, other in (
                ("no state before", None),
                ("idle", {**before, "c": sent(0, "Idle")}),
                ("ready", {**before, "c": sent(1, "Ready")}),
                ("another run", {**before, "c": sent(2, "Armed")}),
                ("a ticket", {**before, "c": sent(1, "Armed", 1)}),
                ("drawn", {**before, "shown": big(1)}),
                ("bad already", {**before, "bad": True}),
                ("a send before", {**before, "sent": True}),
                ("zero for no send", {**before, "sent": 0}),
                ("no send decision", {name: value for name, value in before.items() if name != "sent"}),
                ("a run that had ended", {**before, "live": members(2)}),
                ("no new send", {**before, "sends": big(1)}),
                ("a run that ends with the send", {**before, "live": members(1)}),
                ("the confirmation not counted", {**before, "confirms": big(1)}),
                ("a negative count of sends", {**before, "sends": big(-1), "confirms": big(0)}),
                ("more sends than confirmations", {**before, "confirms": big(-1)}),
                ("a ticket the confirmation ends", {**before, "outstanding": members(1)})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, good, before=other)
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_no_ticket_is_outstanding_at_an_undrawn_send(self):
        shows, good, _ = DEFECTS["confirm"]
        # Both records of the accepted pair, past the model's limit and at it; a
        # ticket that the confirmation itself brings.
        for what, open_before, open_after in (("two tickets", (1, 2), (1, 2)), ("one ticket", (1,), (1,)),
                                              ("brought by confirm", (), (1,))):
            model = self.model()
            state = {**good, "outstanding": members(*open_after)}
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, state, before={**armed(), "outstanding": members(*open_before)})
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
        # Armed again after ticket 1 was answered: nothing is outstanding.
        model = self.model()
        state = {**good, "sends": big(2), "confirms": big(2), "answered": members(1), "nextTicket": big(2)}
        before = {**armed(sends=1), "answered": members(1), "nextTicket": big(2)}
        shell.violated(done(1, VIOLATION, INVARIANT), self.trace(model, state, before=before), model, shows)

    def test_the_ticket_history_is_kept(self):
        shows, good, _ = DEFECTS["confirm"]

        def pair(sends, issued, answered, changed={}):
            """The accepted step after `sends` sends and tickets below `issued`."""
            history = {"nextTicket": big(issued), "answered": members(*answered)}
            return ({**good, **history, "sends": big(sends + 1), "confirms": big(sends + 1), **changed},
                    {**armed(sends=sends), **history})

        for what, (state, before), accepted in (
                ("the first send", pair(0, 1, ()), True),
                ("after a refused send", pair(1, 1, ()), True),
                ("after two answered tickets", pair(2, 3, (2, 1)), True),
                ("after one ticket and one refusal", pair(2, 2, (1,)), True),
                ("a ticket issued by the confirmation", pair(0, 1, (), {"nextTicket": big(2)}), False),
                ("a ticket answered by it", pair(0, 1, (), {"answered": members(1)}), False),
                ("an answer lost by it", pair(1, 2, (1,), {"answered": members()}), False),
                ("a ticket without an answer", pair(2, 3, (1,)), False),
                ("an answer that was never issued", pair(2, 3, (1, 3)), False),
                ("an answer for ticket zero", pair(1, 2, (0,)), False),
                ("a ticket before any send", pair(0, 2, (1,)), False),
                ("more tickets than sends", pair(1, 3, (1, 2)), False),
                ("no ticket number at all", pair(0, 0, ()), False),
                ("a huge ticket number", pair(1, 1 << 62, (1,)), False)):
            model = self.model()
            with self.subTest(what):
                path = self.trace(model, state, before=before)
                if accepted:
                    shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
                else:
                    with self.assertRaisesRegex(AssertionError, "seeded defect"):
                        shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_each_step_of_a_confirmation(self):
        shows, good, _ = DEFECTS["confirm"]
        # A send after a drawn one, with the set in another order, for both runs.
        for run in (1, 2):
            model = self.model()
            state = {**good, "c": sent(run), "live": members(2, 1), "sends": big(2), "confirms": 3}
            before = {**armed(run, (1, 2), 1), "confirms": big(2)}
            with self.subTest(run=run):
                shell.violated(done(1, VIOLATION, INVARIANT), self.trace(model, state, before=before), model, shows)
        # Run 1 was armed beside run 2 and only it is left at the send; and a
        # final state whose counts do not fit its step.
        for what, change in (("the live runs changed", {"live": members(1)}),
                             ("confirmations unchanged", {"confirms": big(0)}),
                             ("two confirmations", {"confirms": big(2)})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, {**good, **change}, before=armed())
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_the_repost_follows_a_quiet_state(self):
        shows, good, _ = DEFECTS["ask"]
        before = quiet(good)
        for what, other in (
                ("no state before", None),
                ("nothing asked", {**before, "a": pending(0)}),
                ("another key", {**before, "a": pending(12)}),
                ("a ticket", {**before, "a": pending(11, ticket=1)}),
                ("a post decided", {**before, "post": True}),
                ("posting", {**before, "posting": True}),
                ("an open request", {**before, "flight": {"#set": [{"ticket": big(1), "key": big(11)}]}}),
                ("another selection", {**before, "selected": big(2)}),
                ("another screen stamp", {**before, "seen": screen(2, 0)}),
                ("another detail", {**before, "seen": screen(1, 2)}),
                ("another list", {**before, "list": big(2)}),
                ("another want", {**before, "want": big(0)}),
                ("another detail read", {**before, "read": big(1)}),
                ("another ticket to issue", {**before, "nextTicket": big(1)}),
                ("a post since", {**before, "posts": big(0)}),
                ("a refusal since", {**before, "refusals": big(1)}),
                ("a move since", {**before, "moves": big(0)}),
                ("a boolean count", {**before, "moves": True})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, good, before=other)
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_a_second_request_is_one_post(self):
        shows, good, _ = DEFECTS["second request"]
        before = before_post(good)
        # want(1), post, want(2): the key asked before is that of the head, and the
        # post replaces it. Nor does it matter how an integer is written.
        self.assertEqual((before["queue"], before["asked"], before["wanted"], before["argument"], good["asked"]),
                         ([request(1, 1)], big(1), big(2), big(2), big(2)))
        for what, other in (("the state the model leaves", before),
                            ("plain integers", {**before, "nextTicket": 2, "ticket": 1})):
            model = self.model()
            with self.subTest(what):
                shell.violated(done(1, VIOLATION, INVARIANT), self.trace(model, good, before=other), model, shows)
        answered = {**good, "queue": [request(2, 2)], "answers": [{"ticket": big(1), "ok": False}]}
        for what, state, other in (
                ("no state before", good, None),
                ("an empty queue and no answer", good, {**before, "queue": []}),
                ("the head replaced", good, {**before, "queue": [request(1, 2)]}),
                ("a lost answer", good, {**before, "queue": [], "answers": [{"ticket": big(1), "ok": True}]}),
                ("another answer", answered, {**before_post(answered), "answers": [{"ticket": big(1), "ok": True}]}),
                ("a skipped ticket", good, {**before, "nextTicket": big(3)}),
                ("no open ticket", good, {**before, "ticket": big(0)}),
                ("another want", good, {**before, "wanted": big(1)}),
                ("another target", good, {**before, "target": big(1)}),
                ("the source not yet ready", good, {**before, "ready": False}),
                ("not yet opened", good, {**before, "opened": False}),
                ("held", good, {**before, "held": True}),
                ("something sent", good, {**before, "sent": big(1)}),
                ("a number for a boolean", good, {**before, "known": 1}),
                ("another key asked than queued", good, {**before, "asked": big(2)}),
                ("no key of the model asked", answered, {**before_post(answered), "asked": big(3)})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, state, before=other)
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_a_post_before_open_is_one_post(self):
        shows, good, _ = DEFECTS["post before open"]
        before = before_post(good)
        for what, other in (
                ("no state before", None),
                ("the source open", {**before, "ready": True, "opened": True}),
                ("a ticket open", {**before, "ticket": big(1)}),
                ("a request queued", {**before, "queue": [request(1, 1)]}),
                ("something asked", {**before, "asked": big(1)}),
                ("a skipped ticket", {**before, "nextTicket": big(2)})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, good, before=other)
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_every_reachable_repost(self):
        shows, good, _ = DEFECTS["ask"]
        for what, change in (
                ("the reader has a newer list", {"list": big(3)}),
                ("an earlier post was refused", {"refusals": big(1), "posts": big(2), "nextTicket": big(3),
                                                 "list": big(2), "seen": screen(2, 0), "ev": need(21),
                                                 "a": pending(21), "moves": big(2)}),
                ("the other detail is shown", OTHER_DETAIL),
                ("two choices at the first stamp",
                 {**OTHER_DETAIL, "list": big(1), "seen": screen(1, 1), "ev": need(12),
                  "a": pending(12), "moves": big(2)}),
                ("the detail is loaded and not yet taken", {"read": big(1)})):
            model = self.model()
            with self.subTest(what):
                state = {**good, **change}
                path = self.trace(model, state, before=quiet(state))
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_each_refusal_advanced_the_screen(self):
        shows, good, _ = DEFECTS["ask"]

        def at(stamp, refusals, moves):
            """The mutant's repeat of a request that succeeded after `refusals`."""
            key = stamp * 10 + 1
            return {**good, "seen": screen(stamp, 0), "list": big(stamp), "ev": need(key), "a": pending(key),
                    "refusals": big(refusals), "posts": big(refusals + 1), "nextTicket": big(refusals + 2),
                    "moves": big(moves)}

        for what, stamp, refusals, moves, accepted in (
                ("a retry at the next stamp", 2, 1, 2, True),
                ("one stale answer past two lists", 3, 1, 2, True),
                ("two stale answers, one for each list", 3, 2, 3, True),
                ("a refusal with the first list on screen", 1, 1, 2, False),
                ("two refusals for one advance", 2, 2, 3, False),
                ("a refusal that moved nothing", 2, 1, 1, False)):
            model = self.model()
            with self.subTest(what):
                state = at(stamp, refusals, moves)
                path = self.trace(model, state, before=quiet(state))
                if accepted:
                    shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
                else:
                    with self.assertRaisesRegex(AssertionError, "seeded defect"):
                        shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_the_moves_are_those_of_the_model(self):
        shows, good, _ = DEFECTS["ask"]

        def at(stamp, listed, moves):
            """The mutant's repeat of one request that succeeded, never refused."""
            key = stamp * 10 + 1
            return {**good, "seen": screen(stamp, 0), "list": big(listed), "ev": need(key), "a": pending(key),
                    "moves": big(moves)}

        for what, stamp, listed, moves, accepted in (
                ("a newer list not yet seen", 1, 3, 1, True),
                ("a jump over one list", 3, 3, 2, True),
                ("six selections", 1, 1, 6, True),
                ("six selections and two advances", 3, 3, 8, True),
                ("a newer screen that no move led to", 2, 2, 1, False),
                ("a seventh selection", 1, 1, 7, False),
                ("more than two advances", 3, 3, 9, False)):
            model = self.model()
            with self.subTest(what):
                state = at(stamp, listed, moves)
                path = self.trace(model, state, before=quiet(state))
                if accepted:
                    shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
                else:
                    with self.assertRaisesRegex(AssertionError, "seeded defect"):
                        shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_the_list_is_not_older_than_the_screen(self):
        shows, good, _ = DEFECTS["ask"]
        other = {**good, **OTHER_DETAIL}
        for listed in (big(2), big(3), 2, 3):
            model = self.model()
            with self.subTest(listed=listed):
                state = {**other, "list": listed}
                path = self.trace(model, state, before=quiet(state))
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
        for listed in (big(1), big(4), big(0), True, False, 2.0, 2.5, {"#bigint": "2.5"}, {"#bigint": 2}, "2", None):
            model = self.model()
            with self.subTest(listed=listed), self.assertRaises(AssertionError):
                state = {**other, "list": listed}
                path = self.trace(model, state, before=quiet(state))
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_every_reachable_second_request(self):
        shows, good, _ = DEFECTS["second request"]
        # failed: the key of the request the pending answer is about, 0 a pause.
        for queue, answers, ticket, key, delivered, failed in (
                # Ticket 1 still open, answered or queued: both keys are nonzero.
                ([request(2, 2)], [{"ticket": big(1), "ok": False}], 2, 2, {}, 1),
                ([request(1, 2), request(2, 1)], [], 2, 1, {}, 0),
                # Ticket 1 answered with success: the target is its key, sent is not.
                ([request(2, 2)], [{"ticket": big(1), "ok": True}], 2, 2, {"target": big(1)}, 1),
                # The same key again: nothing says it was sent.
                ([request(1, 2), request(2, 2)], [], 2, 2, {}, 0),
                # After a delivery key 0, the pause, can be due: another key was
                # sent, or the last answer left it unknown.
                ([request(2, 0), request(3, 0)], [], 3, 0, {"sent": big(1), "target": big(1)}, 0),
                ([request(3, 0)], [{"ticket": big(2), "ok": False}], 3, 0, {"known": False}, 0),
                # Ticket 3 is still undelivered, so two earlier deliveries: a
                # success for another key, then the failure that left it unknown.
                ([request(4, 0)], [{"ticket": big(3), "ok": False}], 4, 0,
                 {"known": False, "sent": big(1), "target": big(1)}, 0),
                # A successful pause not delivered yet: the target is 0, sent is 1.
                ([request(3, 0)], [{"ticket": big(2), "ok": True}], 3, 0,
                 {"known": True, "sent": big(1), "target": big(0)}, 0)):
            model = self.model()
            state = {**good, "queue": queue, "answers": answers, **screened(ticket, key), **delivered}
            with self.subTest(queue=queue, answers=answers, delivered=delivered):
                path = self.trace(model, state, before=before_post(state, failed))
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
        pause = {**good, "queue": [request(3, 0)], "answers": [{"ticket": big(2), "ok": True}],
                 **screened(3, 0), "sent": big(1), "target": big(0)}
        before = before_post(pause, 0)
        # The work that paused, then a post that keeps its answer.
        self.assertEqual((before["argument"], before["answers"], before["nextTicket"], pause["nextTicket"]),
                         (big(1), pause["answers"], big(3), big(4)))
        first = {**good, "queue": [request(2, 2)], "answers": [{"ticket": big(1), "ok": True}], **screened(2, 2)}
        failed = {**first, "answers": [{"ticket": big(1), "ok": False}]}
        # The pause of ticket 2 is still queued, so target is what was sent.
        queued = {**good, "queue": [request(2, 0), request(3, 2)], **screened(3, 2), "sent": big(1),
                  "target": big(1)}
        model = self.model()
        shell.violated(done(1, VIOLATION, INVARIANT),
                       self.trace(model, queued, before=before_post(queued, 0)), model, shows)
        for what, state in (
                ("a target the successful pause did not set", {**pause, "target": big(1)}),
                # Ticket 1 was never for key 0: nothing had been delivered.
                ("a first request that paused", first),
                ("a first request that paused and failed", failed),
                ("a queued pause that already moved the target", {**queued, "target": big(2)})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, state, before=before_post(state, 0))
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_the_open_request_was_due(self):
        shows, good, _ = DEFECTS["second request"]

        def state(older_key, key, sent_key, known, ok=None):
            """Ticket 2 open, queued or with its answer pending, and ticket 3."""
            open_ = ({"queue": [request(2, older_key), request(3, key)], "answers": []} if ok is None else
                     {"queue": [request(3, key)], "answers": [{"ticket": big(2), "ok": ok}]})
            return {**good, **open_, **screened(3, key), "sent": big(sent_key), "known": known,
                    "target": big(older_key if ok else sent_key)}

        for what, shown, accepted in (
                ("queued for the key known to be sent", state(1, 2, 1, True), False),
                ("its success pending for that key", state(1, 2, 1, True, ok=True), False),
                ("its failure pending for that key", state(1, 2, 1, True, ok=False), False),
                ("a success of ticket 1 that sent nothing", state(2, 1, 0, True), False),
                ("a failure of ticket 1 that sent a key", state(2, 1, 1, False), False),
                ("the same key again after a failure", state(1, 1, 0, False), True),
                ("a pause after a failure", state(0, 2, 0, False), True),
                ("a pause after sending key 1", state(2, 0, 1, True), True),
                ("a new request that repeats the known sent key", state(2, 1, 1, True), False)):
            model = self.model()
            with self.subTest(what):
                # An answer pending is that of the older key; before_post is told it.
                path = self.trace(model, shown, before=before_post(shown, 1))
                if accepted:
                    shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)
                else:
                    with self.assertRaisesRegex(AssertionError, "seeded defect"):
                        shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_every_other_end_is_refused(self):
        shows, good, _ = DEFECTS["post before open"]
        ok = b"[ok] No violation found (12ms at 830 traces/second).\n"
        for what, result in (
                ("a signal", done(-9, VIOLATION, INVARIANT)),
                ("no violation", done(0, ok)),
                ("a tool error", done(1, b"", b"error: Name 'isDue' not found\n")),
                ("contradictory verdicts", done(1, VIOLATION + ok, INVARIANT)),
                ("two violations", done(1, VIOLATION + VIOLATION, INVARIANT)),
                ("another error beside it", done(1, VIOLATION, INVARIANT + b"error: other\n")),
                ("a runtime error on stderr", done(1, VIOLATION, INVARIANT + b"[error] Runtime error (12ms).\n")),
                ("a second violation on stderr", done(1, VIOLATION, INVARIANT + VIOLATION)),
                ("another error on stdout", done(1, VIOLATION + b"error: other\n", INVARIANT)),
                ("a coloured second violation", done(1, VIOLATION + RED + VIOLATION, INVARIANT)),
                ("a coloured violation on stderr", done(1, VIOLATION, INVARIANT + RED + VIOLATION)),
                ("a coloured error on stderr", done(1, VIOLATION, INVARIANT + RED + b"error: other\n")),
                ("a coloured error on stdout", done(1, VIOLATION + RED + b"error: other\n", INVARIANT)),
                ("switched streams", done(1, INVARIANT, VIOLATION)),
                ("a verdict without the error", done(1, VIOLATION))):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                shell.violated(result, self.trace(model, good, before=before_post(good)), model, shows)

    def test_malformed_observations(self):
        for what, name, change in (
                ("a boolean selection", "ask", {"selected": True}),
                ("a fraction for the detail", "ask", {"seen": {"stamp": big(1), "detail": 0.5}}),
                ("true for the key 1", "ask", {"ev": {"kind": "need", "key": True}, "a": {"asked": big(1)}}),
                ("a fraction", "confirm", {"shown": 0.5}),
                ("a boolean run", "confirm", {"c": {"runId": True}}),
                ("a fraction for a bigint", "confirm", {"shown": {"#bigint": "1.5"}}),
                ("a number in a bigint", "confirm", {"shown": {"#bigint": 0}}),
                ("a two-character queue", "second request", {"queue": "ab", "answers": []}),
                ("live runs that are no set", "confirm", {"live": [big(1)]}),
                ("answers that are no list", "second request", {"queue": [{}], "answers": {"a": 1}})):
            shows, good, _ = DEFECTS[name]
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, {**good, **change}, before=predecessor(name, good))
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_a_repeated_field_is_refused(self):
        shows, good, _ = DEFECTS["post before open"]
        model = self.model()
        path = self.trace(model, good, before=before_post(good))
        text = path.read_text()
        # The last "opened" is that of the final state.
        for what, old, new, count in (
                ("in a state", '"opened": false', '"opened": true, "opened": false', 2),
                ("in the metadata", '"status": "violation"', '"status": "ok", "status": "violation"', 1)):
            self.assertEqual(text.count(old), count)
            head, _, tail = text.rpartition(old)
            path.write_text(head + new + tail)
            with self.subTest(what), self.assertRaisesRegex(AssertionError, "a key twice"):
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_wrong_or_missing_traces(self):
        shows, good, _ = DEFECTS["post before open"]
        model = self.model()
        with self.assertRaises(AssertionError):
            shell.violated(done(1, VIOLATION, INVARIANT), model.parent / "none.itf.json", model, shows)
        for what, extra in (("a clean trace", {"status": "ok"}), ("another model", {"source": self.base / "a.qnt"})):
            model = self.model()
            with self.subTest(what), self.assertRaises(AssertionError):
                path = self.trace(model, good, before=before_post(good), **extra)
                shell.violated(done(1, VIOLATION, INVARIANT), path, model, shows)

    def test_the_run_and_a_stale_trace(self):
        shows, good, _ = DEFECTS["post before open"]
        seen = []

        def run(directory, *args, check=True):
            seen.append(args)
            self.trace(model, good, before=before_post(good))
            return done(1, VIOLATION, INVARIANT)

        model = self.model()
        shell.seeded(model.parent, model, shows, run)
        [args] = seen
        for option in ("--invariant=safe", "--max-samples=20000", "--max-steps=30", "--seed=12345"):
            self.assertIn(option, args)
        # The trace of that run is there now: nothing is run over it.
        with self.assertRaisesRegex(AssertionError, "earlier run"):
            shell.seeded(model.parent, model, shows, run)
        self.assertEqual(len(seen), 1)

    def test_the_counterexample_is_a_fresh_regular_file(self):
        shows, good, _ = DEFECTS["post before open"]
        for what, accepted in (("a link to a valid trace", False), ("an empty file", False), ("a copy", True)):
            model = self.model()

            def run(directory, *args, check=True):
                output = Path(args[args.index("--out-itf") + 1])
                earlier = model.parent / "earlier.itf.json"
                self.trace(model, good, before=before_post(good)).rename(earlier)
                if what == "a link to a valid trace":
                    output.symlink_to(earlier)
                else:
                    output.write_bytes(earlier.read_bytes() if accepted else b"")
                return done(1, VIOLATION, INVARIANT)

            with self.subTest(what):
                if accepted:
                    shell.seeded(model.parent, model, shows, run)
                else:
                    with self.assertRaisesRegex(AssertionError, "no trace of the violation"):
                        shell.seeded(model.parent, model, shows, run)


def require_echo(out, model):
    """The init record and the usage of the fake both name `model`."""
    negative_zero = object()
    records = []
    for line in out.splitlines():
        shell.strict_object(line)
        records.append(json.loads(line, parse_int=lambda text: negative_zero if text == "-0" else int(text)))
    init = [r for r in records if r.get("type") == "system" and r.get("subtype") == "init"]
    result = [r for r in records if r.get("type") == "result"]
    harness.require(len(init) == 1 and init[0].get("model") == model, "the init record names another model")
    harness.require(len(result) == 1, "expected exactly one result")
    usage = result[0].get("modelUsage")
    harness.require(type(usage) is dict, "modelUsage must be an object")
    harness.require(list(usage) == [model], "the usage names another model")
    entry = usage[model]
    harness.require(type(entry) is dict, "modelUsage entry must be an object")
    window = entry.get("contextWindow")
    harness.require(window is None or (type(window) is int and 0 <= window < 2**64),
                    "contextWindow must be an unsigned 64-bit integer")


class Selection(unittest.TestCase):
    """The offline agent of both held journeys, without noko: its route, the
    echo of what it is asked for and the ledger the journeys read."""

    # Names no real model, and is not what the fake says without --model.
    SYNTHETIC = "noko-echo-model"

    def box(self):
        folder = Path(tempfile.mkdtemp(dir=self.scratch.name))
        base = shell.private(folder / "box")
        home = shell.private(base / "home")
        shell.private(home / Path(shell.APP).parts[0])
        shell.private(home / shell.APP)
        return SimpleNamespace(base=base, home=home)

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)

    def launch(self, box, *args):
        prompt = json.dumps({"message": {"content": [{"type": "text", "text": "ASK:q"}]}}) + "\n"
        done_ = subprocess.run([str(box.base / "claude"), *args], input=prompt.encode(), capture_output=True,
                               cwd=box.base, env={"PATH": "/usr/bin:/bin", "HOME": str(box.home)},
                               timeout=harness.PROCESS_LIMIT)
        self.assertEqual((done_.returncode, done_.stderr), (0, b""))
        return done_.stdout

    def test_both_journeys_write_the_synthetic_route(self):
        self.assertEqual(shell.FIXTURE_MODEL, self.SYNTHETIC)
        self.assertEqual(runs.shell.FIXTURE_MODEL, self.SYNTHETIC)
        for writer in (shell.offline_agent, runs.shell.offline_agent):
            box = self.box()
            grant = writer(box)
            models = box.home / shell.APP / "models.conf"
            self.assertEqual(models.read_text(),
                             f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={self.SYNTHETIC}\n")
            self.assertEqual(models.stat().st_mode & 0o777, 0o600)
            self.assertEqual(grant, ["--authorize-launch", "--claude", str(box.base / "claude"), "--workdir",
                                     str(box.base / "work"), "--home", str(box.base / "agent-home")])

    def test_the_fake_echoes_the_selection(self):
        box = self.box()
        shell.offline_agent(box)
        out = self.launch(box, "--model", self.SYNTHETIC, "--permission-mode", "plan")
        require_echo(out, self.SYNTHETIC)
        self.assertIn(b'"permissionMode":"plan"', out)
        ledger = box.base / "record" / "ledger"
        shell.require_selected(ledger)
        # Each echo is checked on its own.
        quoted = f'"model":"{self.SYNTHETIC}"'.encode()
        usage = f'"modelUsage":{{"{self.SYNTHETIC}"'.encode()
        for old, new in ((quoted, b'"model":"other"'), (usage, b'"modelUsage":{"other"')):
            self.assertEqual(out.count(old), 1)
            with self.assertRaises(AssertionError):
                require_echo(out.replace(old, new), self.SYNTHETIC)

        records = [shell.strict_object(line) for line in out.splitlines()]
        [result] = [r for r in records if r.get("type") == "result"]
        original = next(line for line in out.splitlines() if shell.strict_object(line) == result)
        prefix = json.dumps({k: v for k, v in result.items() if k != "modelUsage"}).encode()[:-1]
        key = json.dumps(self.SYNTHETIC).encode()

        def echo(usage=None):
            field = b', "modelUsage":' + usage if usage is not None else b""
            require_echo(out.replace(original, prefix + field + b"}"), self.SYNTHETIC)

        def entry(value):
            return b"{" + key + b":" + value + b"}"

        for usage_value in (None, b"null", b"[" + key + b"]"):
            with self.subTest(usage=usage_value), self.assertRaisesRegex(AssertionError, "modelUsage must be an object"):
                echo(usage_value)
        for value in (b"null", b"false", b"1", b'""', b"[]"):
            with self.subTest(entry=value), self.assertRaisesRegex(AssertionError, "entry must be an object"):
                echo(entry(value))
        for window in (b"true", b"false", b"-1", b"-0", b"1.0", b"1e0", b'"1"', b"{}", b"[]",
                       b"18446744073709551616"):
            with self.subTest(window=window), self.assertRaisesRegex(AssertionError, "contextWindow must be"):
                echo(entry(b'{"contextWindow":' + window + b"}"))
        for value in (b"{}", b'{"contextWindow":null}', b'{"contextWindow":0}',
                      b'{"contextWindow":18446744073709551615}'):
            echo(entry(value))

    def test_another_selection_is_refused(self):
        for args in (["--model", "other"], []):
            box = self.box()
            shell.offline_agent(box)
            out = self.launch(box, *args)
            with self.assertRaises(AssertionError):
                require_echo(out, self.SYNTHETIC)
            with self.assertRaises(AssertionError):
                shell.require_selected(box.base / "record" / "ledger")
        with self.assertRaises(AssertionError):
            shell.require_selected(self.box().base / "record" / "ledger")


class Inventory(unittest.TestCase):
    """traces_of with a stub in place of quint."""

    def generate(self, module, name, change=lambda folder: None):
        directory = Path(tempfile.mkdtemp()) / name

        def quint(folder, *args, **_):
            if args[0] == "test":
                for witness in module.MODELS[name][1]:
                    (folder / f"{witness}.itf.json").write_text("{}")
            elif "--out-itf" in args:
                Path(args[args.index("--out-itf") + 1]).write_text("{}")
                if "--seed=20" in args:  # the last of the traces
                    change(folder)

        with mock.patch.object(module, "quint", quint):
            return module.traces_of(name, directory)

    def suites(self):
        follow = mock.patch.dict(runs.shell.MODELS, {"follow": (runs.FOLLOW, runs.WITNESSES)})
        follow.start()
        self.addCleanup(follow.stop)
        return (shell, "confirm"), (shell, "feed"), (gate.check, "ask"), (runs.shell, "follow")

    def test_each_complete_inventory(self):
        for module, name in self.suites():
            with self.subTest(name):
                traces = [Path(p).name for p in self.generate(module, name)]
                self.assertEqual(len(traces), len(module.MODELS[name][1]) + 20)
                self.assertEqual([t for t in traces if t.startswith("seed-")],
                                 sorted(f"seed-{n}.itf.json" for n in range(20)))

    def test_another_file_or_an_empty_seed_is_refused(self):
        def substituted(folder):
            (folder / "seed-3.itf.json").rename(folder / "seed-20.itf.json")

        def empty(folder):
            (folder / "seed-7.itf.json").write_text("")

        def linked(folder):
            (folder / "seed-5.itf.json").unlink()
            (folder / "seed-5.itf.json").symlink_to("seed-6.itf.json")

        for module, name in self.suites():
            for what, change in (("another name", substituted), ("an empty seed", empty), ("a link", linked)):
                with self.subTest(name, what=what), self.assertRaises(AssertionError):
                    self.generate(module, name, change)


class Refusals(unittest.TestCase):
    def test_the_unsynced_package(self):
        hint = b"package: package store not synced to database; run 'noko package sync'\n"
        workflows.require_unsynced(done(1, b"", hint))
        for what, result in (
                ("a signal", done(-11, b"", hint)),
                ("a usage error", done(2, b"", b"usage: noko package run NAME\n")),
                ("a missing dependency", done(1, b"", b"package: missing dependency: lib\n")),
                ("extra stdout", done(1, b"{}\n", hint)),
                ("a cut hint", done(1, b"", hint[:-1])),
                ("a success", done(0, b"", hint))):
            with self.subTest(what), self.assertRaises(AssertionError):
                workflows.require_unsynced(result)

    def test_the_removed_instance(self):
        line = b"noko: instance: NotFound revision=2\n"
        gate.require_removed(done(1, b"", line), 2)
        for what, result in (
                ("a key never made", done(1, b"", b"noko: instance: NotFound\n")),
                ("another revision", done(1, b"", b"noko: instance: NotFound revision=3\n")),
                ("the wrong stream", done(1, line, b"")),
                ("a crash with the text", done(-6, b"", line))):
            with self.subTest(what), self.assertRaises(AssertionError):
                gate.require_removed(result, 2)

    def test_the_lock_entries_are_the_fixtures(self):
        registry, digests = Path("/synthetic/registry"), {"app": "a" * 64, "lib": "b" * 64}

        def entry(name, needs):
            return {"name": name, "version": "1.0.0", "kind": "workflow", "registry": "one",
                    "source": {"kind": "Registry", "reference": f"/synthetic/registry/{name}"},
                    "integrity": {"algorithm": "sha256", "format": workflows.store_cli.FORMAT, "digest": digests[name]},
                    "dependencies": needs, "plugins": []}

        good = {"app": entry("app", ["lib"]), "lib": entry("lib", [])}
        workflows.require_pinned([good, json.loads(json.dumps(good))], registry, digests)

        def changed(package_key, **fields):
            return {**good, package_key: {**good[package_key], **fields}}

        def pinned(name, **fields):
            return {**good[name]["integrity"], **fields}

        def without(name, field, inside=None):
            entry_of = json.loads(json.dumps(good[name]))
            del (entry_of[inside] if inside else entry_of)[field]
            return {**good, name: entry_of}

        unpinned = [(f"{name} without {field}", without(name, field, inside))
                    for name in ("app", "lib")
                    for field, inside in (("algorithm", "integrity"), ("format", "integrity"),
                                          ("digest", "integrity"), ("kind", None), ("plugins", None))]
        for what, wrong in (
                *unpinned,
                ("another algorithm", changed("app", integrity=pinned("app", algorithm="sha1"))),
                ("another format", changed("lib", integrity=pinned("lib", format="noko-pkg-sha256-v2"))),
                ("another pinned kind", changed("app", kind="plugin")),
                ("a plugin", changed("lib", plugins=["extra"])),
                ("null plugins", changed("app", plugins=None)),
                ("no map", None),
                ("no package", {}),
                ("a package missing", {"app": good["app"]}),
                ("a package more", {**good, "other": entry("lib", [])}),
                ("null entries", {"app": None, "lib": None}),
                ("another name", changed("lib", name="app")),
                ("another version", changed("app", version="9.9.9")),
                ("another registry", changed("app", registry="two")),
                ("no registry", changed("lib", registry=None)),
                ("another path", changed("app", source={"kind": "Registry", "reference": "/synthetic/home/app"})),
                ("another kind", changed("app", source={"kind": "Source", "reference": "/synthetic/registry/app"})),
                ("another pin", changed("app", integrity=pinned("app", digest="c" * 64))),
                ("the other pin", changed("lib", integrity=pinned("lib", digest="a" * 64))),
                ("no integrity", changed("lib", integrity=None)),
                ("no dependency", changed("app", dependencies=[])),
                ("a dependency of the leaf", changed("lib", dependencies=["app"]))):
            # Alike in both, and in one alone.
            for locks in ([wrong, wrong], [wrong, good], [good, wrong]):
                with self.subTest(what, locks=locks.count(wrong)), self.assertRaises(AssertionError):
                    workflows.require_pinned(locks, registry, digests)


def status(drone, state, code=0):
    return done(code, json.dumps({"record": {"id": drone, "state": state}}).encode())


class Drones(unittest.TestCase):
    def test_the_running_row(self):
        listed = "d0 Completed topic:side\nd9 Running topic:other\nd1 Running topic:side\n"
        self.assertEqual(topics.running_row(listed), "d1")
        self.assertIsNone(topics.running_row("d0 Completed topic:side\nd9 Running topic:other\n"))
        self.assertIsNone(topics.running_row(""))
        with self.assertRaises(AssertionError):
            topics.running_row("d1 Running topic:side\nd2 Running topic:side\n")

    def test_one_id_in_all_three(self):
        log = b"Drone: d1\nProgress: Running\ndrone d1 ended: Cancelled\n"
        topics.require_cancelled("d1", 1, log, status("d1", "Cancelled"))
        topics.require_cancelled("d1", 1, b"drone d1 ended: Cancelled: asked\n", status("d1", "Cancelled"))
        for what, code, said, answer in (
                ("a wrong id in the line", 1, log.replace(b"drone d1 ended", b"drone d2 ended"), None),
                ("a second line", 1, log + b"drone d2 ended: Cancelled\n", None),
                ("no cancellation line", 1, b"Drone: d1\n", None),
                ("another end", 1, b"drone d1 ended: Failed_Error\n", None),
                ("a sender that succeeded", 0, log, None),
                ("a sender that was signalled", -2, log, None),
                ("a failed status with valid JSON", 1, log, status("d1", "Cancelled", code=1)),
                ("a wrong id in the record", 1, log, status("d2", "Cancelled")),
                ("another state", 1, log, status("d1", "Completed"))):
            with self.subTest(what), self.assertRaises(AssertionError):
                topics.require_cancelled("d1", code, said, answer or status("d1", "Cancelled"))

    def test_every_end_line_counts(self):
        cancelled, failed = b"drone d1 ended: Cancelled\n", b"drone d1 ended: Failed_Error\n"
        for what, log in (
                ("a failure before", failed + cancelled),
                ("a failure after", cancelled + failed),
                ("a foreign end", cancelled + b"drone d2 ended: Completed\n"),
                ("a repeated end", cancelled + cancelled),
                ("a cut end", cancelled[:-1]),
                ("a cut final line", cancelled + b"drone d2 end"),
                ("a longer name", b"drone d1 ended: Cancelled_Not\n")):
            with self.subTest(what), self.assertRaises(AssertionError):
                topics.require_cancelled("d1", 1, log, status("d1", "Cancelled"))

    def test_the_paused_row(self):
        def fields(bot="1", topic="topic:side", life="paused", title="Side"):
            return [f"bot={bot}", f"id={topic}", f"lifecycle={life}", "pinned=false", "index=1", "revision=2",
                    "deadline=0", "delegatable_tags=", "allow_delegate_nodes=", "preferred_workflows=",
                    f"title={title}"]

        def line(parts):
            return ("\t".join(parts) + "\n").encode()

        def row(**changed):
            return line(fields(**changed))

        topics.require_paused(row())
        topics.require_paused(line([*fields()[:-1], 'kind="General"', fields()[-1]]))
        topics.require_paused(row(title="Caf\u00e9 \u65e5\u672c a=b lifecycle=active\\tbot=2\\n"))
        with self.assertRaisesRegex(AssertionError, "not UTF-8"):
            topics.require_paused(row(title="Side").replace(b"title=Side", b"title=Si\xffe"))
        for what, shown in (
                ("active with a decoy title", row(life="active", title="lifecycle=paused")),
                ("another topic", row(topic="topic:other")),
                ("another bot", row(bot="10")),
                ("three fields", b"bot=1\tid=topic:side\tlifecycle=paused\n"),
                ("the state twice", line([*fields(), "lifecycle=paused"])),
                ("another state first", line([*fields(life="active"), "lifecycle=paused"])),
                ("an extra field", line([*fields()[:-1], "owner=me", fields()[-1]])),
                ("a kind after the title", line([*fields(), 'kind="General"'])),
                ("fields out of order", line([fields()[1], fields()[0], *fields()[2:]])),
                ("a second row", row() + row(topic="topic:other")),
                ("a cut row", row()[:-1]),
                ("a CR before the LF", row()[:-1] + b"\r\n"),
                ("a raw CR in the title", row(title="a\rb")),
                ("a field without a value", line([*fields()[:3], "pinned", *fields()[4:]])),
                ("nothing", b"")):
            with self.subTest(what), self.assertRaises(AssertionError):
                topics.require_paused(shown)
        for index, field in enumerate(fields()):
            key = field.partition("=")[0]
            with self.subTest(without=key), self.assertRaises(AssertionError):
                topics.require_paused(line([*fields()[:index], *fields()[index + 1:]]))
            with self.subTest(repeated=key), self.assertRaises(AssertionError):
                topics.require_paused(line([*fields()[:index], field, *fields()[index:]]))


class Asked(unittest.TestCase):
    def lines(self):
        return [{"run": 1}, {"run": 1, "attempt": 1}, {"run": 2}, {"run": 2, "attempt": 1},
                {"run": 2, "attempt": 2}, {"run": 3}, {"run": 3, "attempt": 2}]

    def test_every_id_counts(self):
        runs.require_asked(self.lines())
        for index, line in enumerate(self.lines()):
            for key in line:
                for what, value in (("changed", line[key] + 4), ("omitted", None)):
                    lines = self.lines()
                    if value is None:
                        del lines[index][key]
                    else:
                        lines[index][key] = value
                    with self.subTest(what, line=index, key=key), self.assertRaises(AssertionError):
                        runs.require_asked(lines)


# What kit/home.odin check_home says of a HOME, by what follows the scratch
# folder; Not_Child for every other one.
REASONS = {"/none": b"Missing", "/link": b"Not_Private", "/open": b"Not_Private", "/file": b"Not_Private"}


class Progress(unittest.TestCase):
    STEP, ASK, DONE, LAST = "reserve||", "dispatch||", "complete|success|", "complete|success|succeeded"
    MORE = "progress||"

    def test_progress_only_while_dispatched(self):
        step, ask, done_, last, more = self.STEP, self.ASK, self.DONE, self.LAST, self.MORE
        two = [step, ask, done_, step, ask, last]
        held_run = two[:-1]
        for what, events, want in (
                ("none", two, two),
                ("a burst before each completion", [step, ask, more, more, done_, step, ask, more, last], two),
                ("a trailing burst while held", [*held_run, more, more, more], held_run)):
            with self.subTest(what):
                runs.require_events(events, want, what)
        for what, at in (("before the first reserve", 0), ("before the dispatch", 1), ("between steps", 3),
                         ("after a reserve", 4), ("after the end", 6)):
            with self.subTest(what), self.assertRaisesRegex(AssertionError, "outside a dispatch"):
                runs.require_events([*two[:at], more, *two[at:]], two, what)
        with self.assertRaises(AssertionError):
            runs.require_events([step, ask, more, last], two, "a step missing")

    def test_an_object_is_no_event_array(self):
        want = [self.STEP, self.ASK, self.LAST]
        for events in (want, [self.STEP, self.ASK, self.MORE, self.LAST]):
            with self.subTest(events=events):
                runs.require_events(events, want, "an array")
                # Its keys iterate in the same order.
                with self.assertRaisesRegex(AssertionError, "no array"):
                    runs.require_events(dict.fromkeys(events), want, "an object")

    def test_events_are_formatted_only_for_a_failure(self):
        class Counted(list):
            formatted = 0

            def __repr__(self):
                self.formatted += 1
                return super().__repr__()

        want = [self.STEP, self.ASK, self.LAST]
        burst = Counted([self.STEP, self.ASK, self.MORE, self.MORE, self.MORE, self.LAST])
        runs.require_events(burst, want, "a burst")
        self.assertEqual(burst.formatted, 0)
        misplaced = Counted([self.MORE, *want])
        with self.assertRaises(AssertionError) as caught:
            runs.require_events(misplaced, want, "misplaced")
        self.assertEqual(str(caught.exception), f"misplaced: progress outside a dispatch: {list(misplaced)!r}")
        self.assertEqual(misplaced.formatted, 1)


class Homes(unittest.TestCase):
    def check(self, accepted=(), writes=None, says=None):
        """require_contained against a driver that refuses every HOME but the
        private child and those named in accepted. writes: (suffix, what the
        driver does to that HOME before it refuses it). says: suffix -> the
        stderr of that refusal."""
        base = Path(tempfile.mkdtemp()).resolve()
        homes = []

        def run(command, env=None, **_):
            mode, scratch, home = command[1], command[2], env["HOME"]
            homes.append((mode, home))
            suffix = home.removeprefix(scratch)
            if home == f"{scratch}/home" or suffix in accepted:
                return done(0, b'{"ran":true}\n')
            if writes is not None and suffix == writes[0]:
                writes[1](Path(home))
            refusal = b"driver: HOME refused: " + REASONS.get(suffix, b"Not_Child") + b"\n"
            return done(1, b"", (says or {}).get(suffix, refusal))

        return harness.require_contained("driver", "runs", base, run), homes

    def test_every_case_then_the_private_child(self):
        lines, homes = self.check()
        self.assertEqual(lines, [{"ran": True}])
        self.assertEqual([mode for mode, _ in homes], ["runs"] * 11 + ["session"])
        self.assertEqual(len({home for _, home in homes[:11]}), 11)

    def test_one_accepted_case_fails(self):
        for suffix in ("/link", "/open", "/home/deeper", "/none"):
            with self.subTest(suffix), self.assertRaises(AssertionError):
                self.check(accepted=(suffix,))

    def test_a_refusal_changes_no_fixture(self):
        def repoint(home):
            home.unlink()
            home.symlink_to("home")

        for what, writes in (
                ("a sentinel below the sibling", ("-sibling/home", lambda home: (home / "sentinel").write_bytes(b"x"))),
                ("another mode", ("/open", lambda home: home.chmod(0o700))),
                ("the missing child made", ("/none", lambda home: home.mkdir(mode=0o700))),
                ("other bytes", ("/file", lambda home: home.write_bytes(b"x"))),
                ("another link target", ("/link", repoint))):
            with self.subTest(what), self.assertRaisesRegex(AssertionError, "changed the fixtures"):
                self.check(writes=writes)

    def test_each_refusal_is_the_whole_one(self):
        for what, suffix, said in (
                ("a cut reason", "/open", b"driver: HOME refused: Not_Priv"),
                ("no LF", "/open", b"driver: HOME refused: Not_Private"),
                ("memory for privacy", "/open", b"driver: HOME refused: Memory\n"),
                ("another reason", "/none", b"driver: HOME refused: Not_Child\n"),
                ("more after it", "/file", b"driver: HOME refused: Not_Private\nmore\n")):
            with self.subTest(what), self.assertRaisesRegex(AssertionError, "HOME "):
                self.check(says={suffix: said})

    def test_the_link_leaves_the_scratch_folder(self):
        _, scratch, outside = harness.home_cases(Path(tempfile.mkdtemp()).resolve() / "cases")
        self.assertEqual((scratch / "link").resolve(), outside)
        self.assertNotIn(scratch, outside.parents)

    def test_a_wrong_grace_is_refused(self):
        lines = harness.session_lines([(10_000, True)])
        harness.require_sessions(lines, [(10_000, True)])
        for configs in ([(3000, True)], [(10_000, False)]):
            with self.subTest(configs), self.assertRaises(AssertionError):
                harness.require_sessions(lines, configs)


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += max(seconds, 1.0)


class Child:
    """A started noko. ends: by itself, at the second wait, on SIGINT, on kill or
    never. refuses: the signals that cannot be sent ("SIGINT", "kill")."""

    def __init__(self, ends="itself", refuses=()):
        self.ends, self.refuses, self.over, self.sent, self.waits = ends, refuses, False, [], []

    def poll(self):
        return 0 if self.over else None

    def wait(self, timeout):
        if self.ends == "itself" or (self.ends == "at the second wait" and self.waits):
            self.over = True
        self.waits.append((timeout, self.over))
        if not self.over:
            raise subprocess.TimeoutExpired("noko", timeout)

    def send_signal(self, number):
        self.sent.append(number)
        if "SIGINT" in self.refuses:
            raise PermissionError("SIGINT refused")
        if self.ends == "on SIGINT":
            self.over = True

    def kill(self):
        self.sent.append("kill")
        if "kill" in self.refuses:
            raise PermissionError("kill refused")
        if self.ends != "never":
            self.over = True


def launch(pid):
    return json.dumps({"prompt": "q", "argv": [], "pid": pid}).encode() + b"\n"


class Held(unittest.TestCase):
    def setUp(self):
        self.ledger = Path(tempfile.mkdtemp()) / "ledger"
        self.clock = Clock()
        self.probed = []

    def settle(self, child, passed, ready=False, records=launch(100) + launch(200), before=1, alive=0):
        """alive: how many probes of the new launch still find it."""
        if records is not None:
            self.ledger.write_bytes(records)

        def probe(pid):
            self.probed.append(pid)
            return len(self.probed) <= alive

        return held.settle_launch(self.ledger, child, before, passed, ready, probe, self.clock, self.clock.sleep)

    def finished_runs(self, records):
        """runs.runs up to the launch of its held run, with a fake noko whose
        completed ask run left `records` (None: no ledger). No process starts."""
        base = Path(tempfile.mkdtemp()).resolve()
        home = base / "home"
        (home / shell.APP).mkdir(parents=True)

        def run(noko, *args):
            if args[:2] == ("run", "ask") and records is not None:
                (base / "record" / "ledger").write_bytes(records)

        box = SimpleNamespace(base=base, home=home, run=run, env=dict)
        with mock.patch.object(runs.shell, "Box", lambda *a: box), \
                mock.patch.object(runs.subprocess, "Popen", side_effect=LookupError("launched")) as popen:
            try:
                runs.runs("driver", "noko", base)
            finally:
                self.launched = popen.call_count

    def test_the_finished_run_launched_once(self):
        with self.assertRaisesRegex(LookupError, "launched"):
            self.finished_runs(launch(100))
        self.assertEqual(self.launched, 1)
        for what, records in (("two launches", launch(100) + launch(200)), ("no ledger", None), ("an empty one", b""),
                              ("a cut record", launch(100)[:-1]), ("a record without a prompt", b'{"pid": 100}\n'),
                              ("a cut record after one", launch(100) + launch(200)[:-1])):
            with self.subTest(what):
                with self.assertRaisesRegex(AssertionError, "finished run"):
                    self.finished_runs(records)
                self.assertEqual(self.launched, 0)
        self.assertEqual(self.probed, [])

    def test_an_overflowing_number_is_no_launch(self):
        record = launch(200)[:-2] + b', "x": 1e400}\n'
        problems = self.settle(Child(), True, records=launch(100) + record)
        self.assertEqual(len(problems), 2, problems)
        self.assertIn("beyond the floats", problems[0])
        self.assertIn("no complete launch record", problems[1])
        self.assertNotIn("1e400", str(problems))
        self.assertEqual(self.probed, [])

    def test_a_passed_run_signals_nothing(self):
        child = Child()
        self.assertEqual(self.settle(child, True, ready=True), [])
        self.assertEqual(child.sent, [])
        # The finished launch before this one is never looked at.
        self.assertEqual(self.probed, [200])

    def test_one_held_agent_is_one_new_launch(self):
        records = launch(100) + launch(200) + launch(300)
        for passed, ready in ((True, True), (True, False), (False, True), (False, False)):
            with self.subTest(passed=passed, ready=ready):
                self.probed = []
                [problem] = self.settle(Child(), passed, ready=ready, records=records)
                self.assertEqual(problem, "2 complete launch records for one held agent")
                # Both are observed, gone or not; the earlier one never.
                self.assertEqual(self.probed, [200, 300])

    def test_a_failure_before_readiness_interrupts_first(self):
        child = Child("on SIGINT")
        self.assertEqual(self.settle(child, False, records=launch(100)), [])
        self.assertEqual(child.sent, [signal.SIGINT])

    def test_a_failure_after_readiness_needs_a_new_record(self):
        for what, records in (("only the earlier launch", launch(100)), ("no ledger", None)):
            with self.subTest(what):
                self.ledger = Path(tempfile.mkdtemp()) / "ledger"
                problems = self.settle(Child("on SIGINT"), False, ready=True, records=records)
                self.assertTrue(any("no complete launch record" in p for p in problems), problems)
        self.assertEqual(self.probed, [])

    def test_the_child_is_killed_only_after_the_interrupt(self):
        child = Child("on kill")
        self.assertEqual(self.settle(child, False, ready=True),
                         ["the held noko did not end", "the held noko was killed"])
        self.assertEqual(child.sent, [signal.SIGINT, "kill"])
        child = Child("on SIGINT")
        self.assertEqual(self.settle(child, True, ready=True), ["the held noko did not end"])
        self.assertEqual(child.sent, [signal.SIGINT])

    def test_a_child_that_cannot_be_reaped_is_told(self):
        [first, second] = self.settle(Child("never"), False, ready=True)
        self.assertEqual(first, "the held noko did not end")
        self.assertIn("not reaped", second)
        self.assertEqual(self.probed, [200])

    def failed_body(self, child):
        """The driver fails in a held run after one earlier launch; the problem
        told, and its cause."""
        self.probed = []
        self.ledger.write_bytes(launch(100) + launch(200))

        def probe(pid):
            self.probed.append(pid)
            return False

        with self.assertRaises(AssertionError) as caught:
            with held.held_run(self.ledger, child, 1, probe=probe, clock=self.clock, sleep=self.clock.sleep):
                raise KeyError("the driver failed")
        self.assertIsInstance(caught.exception.__cause__, KeyError)
        self.assertEqual(self.probed, [200])
        return str(caught.exception)

    def test_a_refused_interrupt_is_still_waited_for(self):
        limit = held.REAP_LIMIT
        child = Child("itself", refuses=("SIGINT",))
        told = self.failed_body(child)
        self.assertIn("not interrupted: SIGINT refused", told)
        self.assertNotIn("not reaped", told)
        self.assertEqual((child.sent, child.waits), ([signal.SIGINT], [(limit, True)]))

        child = Child("on kill", refuses=("SIGINT",))
        told = self.failed_body(child)
        self.assertIn("not interrupted", told)
        self.assertIn("was killed", told)
        self.assertEqual((child.sent, child.waits), ([signal.SIGINT, "kill"], [(limit, False), (limit, True)]))

    def test_a_refused_interrupt_after_a_passed_body(self):
        limit = held.REAP_LIMIT
        child = Child("at the second wait", refuses=("SIGINT",))
        problems = self.settle(child, True, ready=True)
        self.assertEqual(problems, ["the held noko did not end",
                                    "the held noko was not interrupted: SIGINT refused"])
        self.assertEqual((child.sent, child.waits), ([signal.SIGINT], [(limit, False), (limit, True)]))

        child = Child("on kill", refuses=("SIGINT",))
        problems = self.settle(child, True, ready=True)
        self.assertEqual(problems[-1], "the held noko was killed")
        self.assertEqual(child.sent, [signal.SIGINT, "kill"])
        self.assertEqual(child.waits, [(limit, False), (limit, False), (limit, True)])

    def test_a_refused_kill_is_still_waited_for(self):
        limit = held.REAP_LIMIT
        child = Child("at the second wait", refuses=("kill",))
        told = self.failed_body(child)
        self.assertIn("could not be killed: kill refused", told)
        self.assertNotIn("not reaped", told)
        self.assertNotIn("was killed", told)
        self.assertEqual(child.waits, [(limit, False), (limit, True)])

        child = Child("never", refuses=("kill",))
        told = self.failed_body(child)
        self.assertIn("could not be killed", told)
        self.assertIn("not reaped", told)
        self.assertEqual(child.waits, [(limit, False), (limit, False)])

    def test_two_process_numbers_are_no_launch(self):
        twice = b'{"prompt": "q", "argv": [], "pid": 200, "pid": 201}\n'
        # Only the last number is gone: it must not stand for the launch.
        self.ledger.write_bytes(launch(100) + twice + launch(300))
        probed = []

        def probe(pid):
            probed.append(pid)
            return pid == 200

        [problem] = held.settle_launch(self.ledger, Child(), 1, True, False, probe, self.clock, self.clock.sleep)
        self.assertIn("a key twice", problem)
        self.assertEqual(probed, [300])

    def test_cut_and_malformed_records(self):
        [problem] = self.settle(Child(), True, records=launch(100) + launch(200) + launch(300)[:-1])
        self.assertIn("a cut record", problem)
        self.assertEqual(self.probed, [200])
        for pid in (True, 0, -1, 1 << 31, "7", None):
            with self.subTest(pid=pid):
                self.probed = []
                problems = self.settle(Child(), True, records=launch(100) + launch(pid))
                self.assertEqual(len(problems), 2, problems)
                self.assertEqual(self.probed, [])

    def test_a_number_alone_is_no_launch(self):
        secret = "a secret prompt"
        for what, record in (
                ("a number alone", {"pid": 200}),
                ("no prompt", {"argv": [], "pid": 200}),
                ("no arguments", {"prompt": secret, "pid": 200}),
                ("a prompt that is no text", {"prompt": [secret], "argv": [], "pid": 200}),
                ("arguments that are no list", {"prompt": secret, "argv": "-p", "pid": 200}),
                ("an argument that is no text", {"prompt": secret, "argv": ["-p", 1], "pid": 200})):
            with self.subTest(what):
                self.probed = []
                bad = json.dumps(record).encode() + b"\n"
                problems = self.settle(Child(), True, records=launch(100) + bad)
                self.assertEqual(len(problems), 2, problems)
                self.assertIn("line 2", problems[0])
                self.assertIn("no complete launch record", problems[1])
                self.assertNotIn(secret, str(problems))
                # The number is still watched.
                self.assertEqual(self.probed, [200])
                # A genuine record after it is a launch; the fault stays told.
                self.probed = []
                [problem] = self.settle(Child(), True, records=launch(100) + bad + launch(300))
                self.assertIn("line 2", problem)
                self.assertEqual(self.probed, [200, 300])

    def test_a_delayed_exit_is_waited_for(self):
        self.assertEqual(self.settle(Child(), True, alive=3), [])
        self.assertEqual(self.probed, [200] * 4)
        self.probed = []
        [problem] = self.settle(Child(), True, alive=10 ** 6)
        self.assertIn("exit not observed: [200]", problem)
        self.assertGreaterEqual(self.clock.now, held.GONE_LIMIT)

    def test_the_driver_error_is_kept(self):
        def run(child, records):
            self.ledger.write_bytes(records)
            with held.held_run(self.ledger, child, 0, probe=lambda pid: False, clock=self.clock,
                               sleep=self.clock.sleep):
                raise KeyError("the driver failed")

        with self.assertRaises(KeyError):
            run(Child("on SIGINT"), launch(7))
        with self.assertRaisesRegex(AssertionError, "the driver failed.*killed") as caught:
            run(Child("on kill"), launch(7))
        self.assertIsInstance(caught.exception.__cause__, KeyError)


class Records(unittest.TestCase):
    def test_complete_records(self):
        separator = "a\u2028b"
        data = json.dumps({"a": separator}, ensure_ascii=False).encode() + b"\n" + b'{"run":1}\n'
        self.assertEqual(harness.read_objects(data), [{"a": separator}, {"run": 1}])
        self.assertEqual(harness.read_objects(b""), [])

    def test_every_other_output_is_refused(self):
        for what, data in (
                ("no LF", b'{"a":1}'),
                ("a cut last record", b'{"a":1}\n{"a"'),
                ("a key twice", b'{"a":1,"a":1}\n'),
                ("a nested key twice", b'{"a":[{"b":1,"b":2}]}\n'),
                ("a blank line", b'{"a":1}\n\n'),
                ("a scalar", b"1\n"),
                ("an array", b"[1]\n"),
                ("no number of JSON", b'{"a":NaN}\n'),
                ("no UTF-8", b'{"a":"\xff"}\n')):
            with self.subTest(what), self.assertRaises(AssertionError):
                harness.read_objects(data)

    def test_types_count(self):
        harness.exact({"run": 1, "code": 0}, {"run": 1, "code": 0}, "same")
        for what, got in (("true for run 1", {"run": True, "code": 0}), ("false for code 0", {"run": 1, "code": False}),
                          ("a float", {"run": 1.0, "code": 0})):
            with self.subTest(what), self.assertRaises(AssertionError):
                harness.exact(got, {"run": 1, "code": 0}, what)
        lines = [{"run": run, **({} if attempt is None else {"attempt": attempt})} for run, attempt in runs.ASKED]
        lines[0]["run"] = True
        with self.assertRaises(AssertionError):
            runs.require_asked(lines)

    def test_the_drivers_are_read_so(self):
        box = SimpleNamespace(base=Path("/none"), run=lambda *args: done(0, b'{"a":1}'))
        with self.assertRaisesRegex(AssertionError, "LF"):
            gate.drive(box, "driver", "mode")
        with self.assertRaisesRegex(AssertionError, "LF"):
            shell.Box.driver(box, "driver", "mode")
        with self.assertRaisesRegex(AssertionError, "LF"):
            workflows.Box.driver(box, None, "driver", "mode")


class CancelledRun(unittest.TestCase):
    def test_only_the_cancelled_end(self):
        row = shell.row(2, "ask", "cancelled")
        shell.require_cancelled_run(130, row, 2)
        for what, code, newest in (
                ("a signal", -2, row), ("success", 0, row), ("a failure", 1, row),
                ("another run", 130, shell.row(1, "ask", "cancelled")),
                ("still running", 130, shell.row(2, "ask", "running"))):
            with self.subTest(what), self.assertRaises(AssertionError):
                shell.require_cancelled_run(code, newest, 2)


class Transcripts(unittest.TestCase):
    def test_every_row_counts(self):
        for want in (workflows.MISSING, workflows.DIFFERS, workflows.MATCHING):
            for at in (0, 2):
                rows = want[at]["packages"]
                for what, packages in (("omitted", rows[:-1]), ("extra", rows + ["more Offered"]),
                                       ("stale", ["app Installed" if rows[0] == "app Offered" else "app Offered",
                                                  *rows[1:]])):
                    got = json.loads(json.dumps(want))
                    got[at]["packages"] = packages
                    with self.subTest(what, at=at), self.assertRaises(AssertionError):
                        workflows.equal(got, want, what)


class DamagedNeighbour(unittest.TestCase):
    def test_the_three_records(self):
        workflows.require_damaged(json.loads(json.dumps(workflows.DAMAGED)))

        def changed(change):
            got = json.loads(json.dumps(workflows.DAMAGED))
            change(got)
            return got

        for what, change in (
                ("a missing offer", lambda got: got[0]["packages"].pop()),
                ("a missing offer after", lambda got: got[2]["packages"].pop(0)),
                ("a second problem", lambda got: got[0].update(problems=["", workflows.MISMATCH, "boom"])),
                ("a second problem after", lambda got: got[2].update(problems=["boom", workflows.MISMATCH, ""])),
                ("a fourth record", lambda got: got.append(dict(got[2])))):
            with self.subTest(what), self.assertRaises(AssertionError):
                workflows.require_damaged(changed(change))


class BusyLock(unittest.TestCase):
    def test_contention_starts_no_driver(self):
        base = Path(tempfile.mkdtemp()).resolve()
        home = base / "home"
        lock = home / ".noko/nokoapp/catalog/store/catalog.lock"
        lock.parent.mkdir(parents=True)
        lock.write_bytes(b"")
        box = SimpleNamespace(base=base, home=lambda name: home, run=lambda *args: done(0), env=lambda h: {})
        asked, spawned = [], []

        def flock(guard, flags):
            asked.append((guard, flags))
            raise BlockingIOError("held")

        with self.assertRaisesRegex(AssertionError, "already locked"):
            workflows.busy(box, "driver", "noko", flock=flock, popen=lambda *a, **k: spawned.append(a))
        [(guard, flags)] = asked
        self.assertEqual(flags, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertTrue(guard.closed)
        self.assertEqual(spawned, [])


class Piped:
    """A fake child with real pipes, so that they can be read and closed.
    Nothing is started. refuses: its kill cannot be sent. stuck: no wait ever
    collects it."""

    def __init__(self, case, out=b"", err=b"", speaks=False, refuses=False, stuck=False, status=0):
        self.refuses, self.stuck, self.status = refuses, stuck, status
        self.returncode, self.kills, self.waits = None, 0, 0
        self.stdin = io.BytesIO()
        self.stdout, self.out = self.pipe(case)
        self.stderr, self.err = self.pipe(case)
        os.write(self.out.fileno(), out)
        os.write(self.err.fileno(), err)
        if not speaks:
            self.close_writers()

    def pipe(self, case):
        read, write = os.pipe()
        ends = os.fdopen(read, "rb", 0), os.fdopen(write, "wb", 0)
        for end in ends:
            case.addCleanup(end.close)
        return ends

    def close_writers(self):
        self.out.close()
        self.err.close()

    def poll(self):
        return self.returncode

    def kill(self):
        self.kills += 1
        if self.refuses:
            raise PermissionError("kill refused")
        self.status = -9

    def wait(self, timeout):
        self.waits += 1
        if self.stuck:
            raise subprocess.TimeoutExpired("child", timeout)
        self.returncode = self.status
        return self.returncode

    def communicate(self, timeout):
        self.wait(timeout)
        return b"", b""


def record(value):
    return json.dumps(value).encode() + b"\n"


LOCKED_ROW = record(workflows.listing([], [], (workflows.LOCKED, "", "")))
UNLOCK = record({"unlock": True})
DAILY_ROW = record(workflows.listing(["daily"], []))


class BusyDriver(unittest.TestCase):
    def follow(self, child, after=DAILY_ROW, limit=30):
        released = []

        def unlock():
            released.append(True)
            os.write(child.out.fileno(), after)
            child.close_writers()

        try:
            workflows.follow_busy(child, unlock, limit)
        except AssertionError as error:
            return error, released
        finally:
            self.assertTrue(child.stdout.closed and child.stderr.closed)
        return None, released

    def test_three_records_around_the_release(self):
        child = Piped(self, LOCKED_ROW + UNLOCK, speaks=True)
        self.assertEqual(self.follow(child), (None, [True]))
        self.assertEqual((child.waits, child.kills), (1, 0))

    def test_every_other_output(self):
        for what, out, after in (
                ("a row too many", LOCKED_ROW + UNLOCK, DAILY_ROW + DAILY_ROW),
                ("the request first", UNLOCK + LOCKED_ROW, DAILY_ROW),
                ("no recovered row", LOCKED_ROW + UNLOCK, b""),
                ("a cut recovered row", LOCKED_ROW + UNLOCK, DAILY_ROW[:-1])):
            with self.subTest(what):
                error, _ = self.follow(Piped(self, out, speaks=True), after)
                self.assertIsNotNone(error)
        error, _ = self.follow(Piped(self, LOCKED_ROW + UNLOCK, speaks=True, status=1))
        self.assertIn("got 1, want 0", str(error))

    def refused_before_the_release(self, child):
        error, released = self.follow(child, after=b"")
        self.assertIn("before its time", str(error))
        self.assertEqual(released, [])
        self.assertEqual((child.kills, child.waits), (1, 1))

    def test_output_already_read_before_the_release(self):
        # One read takes all that is queued, so the third row is in the buffer
        # and the pipe is empty with its writer open.
        for what, early in (("the whole row", DAILY_ROW), ("its first byte", DAILY_ROW[:1])):
            with self.subTest(what):
                child = Piped(self, LOCKED_ROW + UNLOCK + early, speaks=True)
                error, released = self.follow(child, after=DAILY_ROW[len(early):])
                self.assertIn("before its time", str(error))
                self.assertEqual(released, [])
                self.assertEqual((child.kills, child.waits), (1, 1))

    def test_output_still_in_the_pipe_before_the_release(self):
        child = Piped(self, LOCKED_ROW + UNLOCK + DAILY_ROW, speaks=True)
        stdout, sizes = child.stdout.fileno(), [len(LOCKED_ROW + UNLOCK)]

        def read(fd, size):
            # The first read of stdout stops after the second record.
            return os.read(fd, sizes.pop() if fd == stdout and sizes else size)

        with mock.patch.object(harness, "os", SimpleNamespace(read=read)):
            self.refused_before_the_release(child)
        self.assertEqual(sizes, [])

    def test_an_end_of_stream_before_the_release(self):
        self.refused_before_the_release(Piped(self, LOCKED_ROW + UNLOCK))

    def test_a_cut_first_line_and_a_refused_kill(self):
        child = Piped(self, LOCKED_ROW[:-9], b"said why", refuses=True)
        error, released = self.follow(child)
        self.assertEqual(released, [])
        self.assertIn("ended in a record", str(error))
        self.assertIn("said why", str(error))
        self.assertIn("could not be killed: kill refused", str(error))
        self.assertIsInstance(error.__cause__, AssertionError)
        self.assertEqual((child.kills, child.waits), (1, 1))

    def test_a_stalled_stream(self):
        child = Piped(self, speaks=True)
        error, _ = self.follow(child, limit=0.05)
        self.assertIn("did not speak in time", str(error))
        self.assertNotIn("cleanup", str(error))
        self.assertEqual((child.kills, child.waits), (1, 1))

    def test_a_refused_kill_and_a_final_timeout(self):
        child = Piped(self, speaks=True, refuses=True, stuck=True)
        error, _ = self.follow(child, limit=0.05)
        for part in ("did not speak in time", "could not be killed", "not reaped"):
            self.assertIn(part, str(error))
        self.assertIn("did not speak in time", str(error.__cause__))


class Readiness(unittest.TestCase):
    VALID = ((b"/graphql", b"http://127.0.0.1:8080/graphql\n", 8080), (b"", b"http://127.0.0.1:65535\n", 65535))

    def port(self, path, parts, wait=lambda r, w, x, t: (r, [], [])):
        left = list(parts)
        process = SimpleNamespace(stdout=SimpleNamespace(fileno=lambda: 7))
        return gate.ready_port(process, path, wait=wait, read=lambda fd, size: left.pop(0) if left else b"")

    def test_split_at_every_byte(self):
        for path, line, port in self.VALID:
            for at in range(1, len(line)):
                with self.subTest(line=line, at=at):
                    self.assertEqual(self.port(path, [line[:at], line[at:]]), port)
            self.assertEqual(self.port(path, [line[i:i + 1] for i in range(len(line))]), port)

    def refused(self):
        good = b"http://127.0.0.1:8080/graphql\n"
        yield "early EOF", [good[:-1]]
        yield "surplus", [good + b"x"]
        yield "a second line", [good + good]
        yield "another path", [good.replace(b"graphql", b"other")]
        yield "another host", [good.replace(b"127.0.0.1", b"127.0.0.2")]
        yield "too long", [b"h" * 300]
        for port in (b"+80", b"-1", b"0", b"080", b"65536", b"999999", b""):
            yield f"port {port!r}", [good.replace(b"8080", port)]

    def test_refused_before_any_connection(self):
        base = Path(tempfile.mkdtemp())
        box = SimpleNamespace(env=dict, base=base)
        cases = [(what, parts, lambda r, w, x, t: (r, [], [])) for what, parts in self.refused()]
        cases.append(("a timeout", [], lambda r, w, x, t: ([], [], [])))
        for what, parts, wait in cases:
            child, connected = Piped(self), []
            with self.subTest(what), self.assertRaises(AssertionError):
                gate.set_environment(box, "noko", base, popen=lambda *a, **k: child,
                                     connect=lambda *a, **k: connected.append(a),
                                     ready=lambda process, path: self.port(path, parts, wait))
            self.assertEqual(connected, [])
            self.assertEqual((child.kills, child.waits), (1, 1))


class Connection:
    """fails: where the request breaks, at the answer or at its decoding."""

    def __init__(self, fails):
        self.fails, self.closed, self.answered = fails, 0, []
        self.sock = None

    def connect(self):
        self.sock = SimpleNamespace()

    def request(self, *args):
        pass

    def getresponse(self):
        if self.fails == "answer":
            raise ConnectionResetError("answer lost")
        parts = [b"not JSON", b""]
        response = SimpleNamespace(status=200, length=None, read1=lambda n: parts.pop(0), closed=0)
        response.close = lambda: setattr(response, "closed", response.closed + 1)
        self.answered.append(response)
        return response

    def close(self):
        self.closed += 1


class Wire:
    """The server's side of one connection as its socket shows it: each part of
    the reply arrives `every` seconds after the one before."""

    def __init__(self, clock, parts, every=0.0):
        self.clock, self.parts, self.every = clock, iter(parts), every
        self.sent, self.timeouts, self.closed, self.reader = b"", [], 0, None

    def settimeout(self, seconds):
        self.timeouts.append(seconds)

    def sendall(self, data):
        self.sent += data

    def makefile(self, mode, buffering=None):
        wire = self

        class Raw(io.RawIOBase):
            held = b""

            def readable(self):
                return True

            def readinto(self, buffer):
                if not self.held:
                    self.held = next(wire.parts, b"")
                    wire.clock.now += wire.every
                count = min(len(buffer), len(self.held))
                buffer[:count], self.held = self.held[:count], self.held[count:]
                return count

        self.reader = Raw()
        return self.reader

    def close(self):
        self.closed += 1


class Replies(unittest.TestCase):
    """gate.exchange over the real parser of http.client and a fake socket."""

    def exchange(self, parts, every=0.0):
        clock = Clock()
        wire, made = Wire(clock, parts, every), []

        class Faked(http.client.HTTPConnection):
            def connect(self):
                self.sock = wire

            def close(self):
                made.append("closed")
                super().close()

        try:
            return wire, made, gate.exchange(Faked, 1, "GET", "/x", clock=clock)
        except BaseException as error:
            error.wire, error.made = wire, made
            raise

    def test_a_split_reply(self):
        head = b"HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n"
        reply = head + b"abcdef"
        parts = [reply[i:i + 1] for i in range(len(reply))]
        wire, made, got = self.exchange(parts, every=0.5)
        self.assertEqual(got, (200, b"abcdef"))
        self.assertTrue(wire.sent.startswith(b"GET /x HTTP/1.1\r\n"))
        # Each read waits at most for what is left of the one deadline.
        self.assertTrue(all(0 < seconds <= gate.REPLY_LIMIT for seconds in wire.timeouts))
        self.assertEqual(wire.timeouts[-1], min(wire.timeouts))
        self.assertTrue(wire.reader.closed)
        self.assertTrue(made)

    def test_refused_replies(self):
        head = b"HTTP/1.1 200 OK\r\n"
        long = gate.REPLY_BYTES + 1
        for what, parts, every, say in (
                ("an excessive length", [head + b"Content-Length: %d\r\n\r\n" % long], 0.0, "announces"),
                ("a streamed overflow", [head + b"Connection: close\r\n\r\n"] + [b"x" * 65536] * 17, 0.0,
                 "too long"),
                ("a chunked overflow", [head + b"Transfer-Encoding: chunked\r\n\r\n"]
                 + [b"10000\r\n" + b"x" * 65536 + b"\r\n"] * 17, 0.0, "too long"),
                ("endless headers", [head] + [b"X: " + b"y" * 60000 + b"\r\n"] * 40, 0.0, "too long"),
                # A fragment a second never meets the inactivity timeout.
                ("a slow body", [head + b"Content-Length: 1000\r\n\r\n"] + [b"x"] * 1000, 1.0, "took too long"),
                ("slow headers", [head] + [b"x"] * 1000, 1.0, "took too long"),
                ("a cut body", [head + b"Content-Length: 9\r\n\r\nabc"], 0.0, "cut")):
            with self.subTest(what), self.assertRaisesRegex(AssertionError, say) as caught:
                self.exchange(parts, every)
            self.assertTrue(caught.exception.made, "the connection was not closed")
            self.assertTrue(caught.exception.wire.closed, "the socket was not closed")

    def test_a_failed_exchange_collects_the_server(self):
        base = Path(tempfile.mkdtemp())
        box = SimpleNamespace(env=dict, base=base, home=base)
        clock = Clock()
        wire = Wire(clock, [b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % (gate.REPLY_BYTES + 1)])

        class Faked(http.client.HTTPConnection):
            def connect(self):
                self.sock = wire

        for call in (lambda **hooks: gate.set_environment(box, "noko", base, **hooks),
                     lambda **hooks: gate.serving(box, "noko", "driver", False, **hooks)):
            child = Piped(self)
            wire.parts = iter([b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % (gate.REPLY_BYTES + 1)])
            with self.assertRaisesRegex(AssertionError, "announces"):
                call(popen=lambda *a, **k: child, connect=Faked, ready=lambda process, path: 1)
            self.assertEqual((child.kills, child.waits), (1, 1))
            self.assertTrue(child.stdout.closed and child.stderr.closed)


class Servers(unittest.TestCase):
    def test_a_broken_request_closes_and_collects(self):
        base = Path(tempfile.mkdtemp())
        box = SimpleNamespace(env=dict, base=base, home=base)
        calls = {
            "update": lambda **hooks: gate.set_environment(box, "noko", base, **hooks),
            "serve": lambda **hooks: gate.serving(box, "noko", "driver", False, **hooks),
        }
        for what, call in calls.items():
            for fails, error, refuses, stuck in (("answer", ConnectionResetError, False, False),
                                                 ("answer", ConnectionResetError, True, False),
                                                 ("answer", ConnectionResetError, True, True),
                                                 ("decoding", ValueError, True, True)):
                # The update's reply may hold the private value, so its gate drops the
                # decoder's error, which keeps the reply, for one of its own.
                dropped = what == "update" and fails == "decoding"
                error = AssertionError if dropped else error
                with self.subTest(what, fails=fails, refuses=refuses, stuck=stuck):
                    child, connection = Piped(self, refuses=refuses, stuck=stuck), Connection(fails)
                    with self.assertRaises(AssertionError if refuses or stuck else error) as caught:
                        call(popen=lambda *a, **k: child, connect=lambda *a, **k: connection,
                             ready=lambda process, path: 1)
                    self.assertEqual(connection.closed, 1)
                    self.assertEqual([response.closed for response in connection.answered],
                                     [1] * len(connection.answered))
                    self.assertEqual((child.kills, child.waits), (1, 1))
                    self.assertTrue(child.stdout.closed and child.stderr.closed)
                    if refuses or stuck:
                        self.assertIsInstance(caught.exception.__cause__, error)
                        self.assertIn(type(caught.exception.__cause__).__name__, str(caught.exception))
                        self.assertIn("could not be killed", str(caught.exception))
                    self.assertEqual("not reaped" in str(caught.exception), stuck)
                    if dropped:
                        self.assertIn("the reply is not one strict JSON object", str(caught.exception))
                        self.assertNotIn("not JSON", str(caught.exception))

    def test_a_collected_server_is_not_signalled(self):
        child = Piped(self)
        child.returncode = 0
        self.assertEqual(harness.end_child(child, "server"), [])
        self.assertEqual((child.kills, child.waits), (0, 0))


def reply_wire(case, body, status=b"200 OK"):
    """A server child and a connection class whose one reply is `body`."""
    clock = Clock()
    wire = Wire(clock, [b"HTTP/1.1 %s\r\nContent-Length: %d\r\n\r\n" % (status, len(body)) + body])

    class Faked(http.client.HTTPConnection):
        def connect(self):
            self.sock = wire

    return Piped(case), Faked


UPDATED = {"identity": "nightly", "workflowId": "daily", "scope": "user", "workflowScope": "user",
           "revision": "2", "displayName": "Nightly", "configuration": {"environmentVariables": ["GATE_NAME"]}}


class Updates(unittest.TestCase):
    def update(self, body, status=b"200 OK"):
        base = Path(tempfile.mkdtemp())
        box = SimpleNamespace(env=dict, base=base, home=base)
        child, connect = reply_wire(self, body, status)
        try:
            gate.set_environment(box, "noko", base, popen=lambda *a, **k: child, connect=connect,
                                 ready=lambda process, path: 1)
        finally:
            self.assertEqual(child.waits, 1)
            self.assertTrue(child.stdout.closed and child.stderr.closed)

    def body(self, row):
        return json.dumps({"data": {"updateWorkflowInstance": row}}).encode()

    def test_the_updated_instance(self):
        self.update(self.body(UPDATED))
        self.update(b'{"errors":[],' + self.body(UPDATED)[1:])

    def test_the_fields_the_update_left_alone(self):
        def without(name, renamed=None):
            row = dict(UPDATED)
            value = row.pop(name)
            if renamed:
                row[renamed] = value
            return self.body(row)

        for what, body in (
                ("the auto workflow scope", self.body({**UPDATED, "workflowScope": "auto"})),
                ("the project workflow scope", self.body({**UPDATED, "workflowScope": "project"})),
                ("no workflow scope", without("workflowScope")),
                ("a renamed workflow scope", without("workflowScope", "workflow_scope")),
                ("another display name", self.body({**UPDATED, "displayName": "Team"})),
                ("no display name", without("displayName")),
                ("a renamed display name", without("displayName", "name"))):
            with self.subTest(what), self.assertRaisesRegex(AssertionError, "not the updated instance"):
                self.update(body)
        for errors in (b"false", b"{}", b"null", b"0", b'""'):
            with self.subTest(errors=errors), self.assertRaisesRegex(AssertionError, "has errors"):
                self.update(b'{"errors":' + errors + b"," + self.body(UPDATED)[1:])

    def test_every_other_reply(self):
        errors = b'{"errors":[{"message":"x"}],"errors":[],' + self.body(UPDATED)[1:]
        for what, body, error in (
                ("an empty object", b"{}", AssertionError),
                ("no instance", b'{"data":{}}', AssertionError),
                ("a null instance", self.body(None), AssertionError),
                ("another identity", self.body({**UPDATED, "identity": "team"}), AssertionError),
                ("the project scope", self.body({**UPDATED, "scope": "project"}), AssertionError),
                ("another workflow", self.body({**UPDATED, "workflowId": "ask"}), AssertionError),
                ("the old revision", self.body({**UPDATED, "revision": "1"}), AssertionError),
                ("a numeric revision", self.body({**UPDATED, "revision": 2}), AssertionError),
                ("no variable", self.body({**UPDATED, "configuration": {"environmentVariables": []}}), AssertionError),
                ("no configuration", self.body({**UPDATED, "configuration": None}), AssertionError),
                ("the value", self.body({**UPDATED, "displayName": gate.MARKER}), AssertionError),
                ("an error beside the data", b'{"errors":[{"message":"x"}],' + self.body(UPDATED)[1:], AssertionError),
                ("errors twice", errors, AssertionError),
                ("an array", b"[]", AssertionError),
                ("no UTF-8", b'{"data":"\xff"}', AssertionError)):
            with self.subTest(what), self.assertRaises(error) as caught:
                self.update(body)
            self.assertNotIn(gate.MARKER, str(caught.exception))
        with self.assertRaisesRegex(AssertionError, "status 500"):
            self.update(self.body(UPDATED), b"500 Internal Server Error")

    def test_the_value_is_found_however_it_is_written(self):
        encoded = gate.MARKER.replace("-", "\\u002d", 1).encode()

        def written(row):
            return self.body(row).replace(gate.MARKER.encode(), encoded)

        configuration = {**UPDATED["configuration"], "extra": [{"deep": [gate.MARKER]}]}
        for what, body in (
                ("the display name", written({**UPDATED, "displayName": gate.MARKER})),
                ("a nested field", written({**UPDATED, "configuration": configuration})),
                ("a nested key", written({**UPDATED, "extra": [[{gate.MARKER: 0}]]})),
                ("a repeated key", b'{"%s":1,"%s":2,' % (encoded, encoded) + self.body(UPDATED)[1:])):
            with self.subTest(what):
                self.assertNotIn(gate.MARKER.encode(), body)
                self.assertIn(encoded, body)
                with self.assertRaises(AssertionError) as caught:
                    self.update(body)
                error = caught.exception
                while error is not None:
                    self.assertNotIn(gate.MARKER, f"{error} {getattr(error, 'doc', '')}")
                    error = error.__cause__ or error.__context__


WHITE, CANVAS = [0xff] * 4, [0xf9, 0xf6, 0xf4, 0xff]
DARK = [0x14, 0x0f, 0x0c, 0xff]


def capture(name, scale, **more):
    return {"shot": name, "scale": scale, "width": 1380 * scale, "height": 840 * scale,
            "sidebar": WHITE, "canvas": DARK if name == "dark" else CANVAS, **more}


def shell_shots():
    return [capture(name, scale, row_targets=17, bar_ink=0, commands=60, labels=40,
                    held_rows=100 if name == "hundred" else 256)
            for name, scale in (("light", 1), ("light", 2), ("hundred", 1), ("again", 1), ("scrolled", 1),
                                ("scrolled", 2), ("dark", 1))]


def topic_shots():
    return [capture(name, scale, topic_targets=17, task_targets=20, bar_ink=0, commands=90, labels=60,
                    held_topics=100 if name == "hundred" else 256, held_tasks=100 if name == "hundred" else 4096)
            for name, scale in (("light", 1), ("light", 2), ("hundred", 1), ("again", 1), ("dark", 1))]


def workflow_shots():
    bar = {"graph": [0xfa, 0x90, 0x2e, 0xff], "dark": [0xf8, 0xbd, 0x38, 0xff]}
    return [capture(name, scale, rows=18, strip_ink=0, commands=70, bar=bar.get(name, CANVAS),
                    held_workflows=100 if name == "hundred" else 4096, held_packages=2048)
            for name, scale in (("list", 1), ("graph", 1), ("graph", 2), ("dark", 1), ("dark", 2), ("hundred", 1),
                                ("again", 1), ("tall", 1), ("tall", 2), ("packages", 1))]


def run_shots():
    emerald, track = [0x4a, 0xa3, 0x16, 0xff], [0xf6, 0xf1, 0xee, 0xff]
    bars = {"row1": emerald, "row2": track, "row1_far": track, "row2_far": emerald}
    steps = [capture("steps", scale, run_rows=18, event_rows=0, commands=80, labels=50, held_events=40, **bars)
             for scale in (1, 2)]
    events = [capture(name, 1, run_rows=18, event_rows=31, commands=80, labels=50, held_events=count)
              for name, count in (("events40", 40), ("events4095", 4095))]
    return steps + events


class DrawnCounters(unittest.TestCase):
    """Two captures that both lack a measurement do not cost the same."""

    def suites(self):
        def boxed(box):
            def run(shots):
                with mock.patch.object(box, "driver", lambda self, *args: shots):
                    box_pixels[box](Path(tempfile.mkdtemp()))
            return run

        box_pixels = {shell.Box: lambda base: shell.pixels("driver", base),
                      topics.Box: lambda base: topics.pixels("driver", base),
                      runs.shell.Box: lambda base: runs.pixels("driver", base)}

        def flows(shots):
            workflows.pixels(SimpleNamespace(home=lambda: None, driver=lambda *args: shots), "driver")

        # (suite, its pixel rules, the captures, the captures compared, the
        # least value of each counter)
        return (("shell", boxed(shell.Box), shell_shots, (2, 3), {"commands": 17, "labels": 17}),
                ("topics", boxed(topics.Box), topic_shots, (2, 3), {"commands": 37, "labels": 37}),
                ("workflows", flows, workflow_shots, (5, 6), {"commands": 18}),
                ("runs", boxed(runs.shell.Box), run_shots, (2, 3), {"commands": 18, "labels": 31}))

    def test_real_pairs_pass_and_every_other_is_refused(self):
        for suite, pixels, shots, pair, counters in self.suites():
            with self.subTest(suite), redirect_stdout(io.StringIO()):
                pixels(shots())
            for counter, least in counters.items():
                for value in (None, 0, True, -1, least - 1, 1.0 * least, str(least)):
                    got = shots()
                    for index in pair:
                        got[index][counter] = value
                    with self.subTest(suite, counter=counter, value=value), self.assertRaises(AssertionError):
                        pixels(got)
                got = shots()
                got[pair[1]][counter] += 1
                with self.subTest(suite, counter=counter, value="unequal"), self.assertRaises(AssertionError):
                    pixels(got)
                got = shots()
                del got[pair[0]][counter], got[pair[1]][counter]
                with self.subTest(suite, counter=counter, value="absent"), self.assertRaises(AssertionError):
                    pixels(got)


    def test_the_compared_captures_drew_their_inputs(self):
        held = {"shell": ("held_rows",), "topics": ("held_topics", "held_tasks"),
                "workflows": ("held_workflows",), "runs": ("held_events",)}
        for suite, pixels, shots, (first, second), _ in self.suites():
            for key in held[suite]:
                small, large = shots()[first][key], shots()[second][key]
                for what, values in (
                        ("the smaller input twice", (small, small)),
                        ("swapped", (large, small)),
                        ("absent", (None, None)),
                        ("one absent", (small, None)),
                        ("a fraction", (float(small), large)),
                        ("a text", (small, str(large))),
                        ("a boolean", (True, large))):
                    got = shots()
                    for index, value in zip((first, second), values):
                        if value is None:
                            del got[index][key]
                        else:
                            got[index][key] = value
                    with self.subTest(suite, key=key, what=what), redirect_stdout(io.StringIO()), \
                            self.assertRaises(AssertionError):
                        pixels(got)

    def test_the_packages_capture_held_every_package(self):
        suite, pixels, shots, _, _ = self.suites()[2]
        self.assertEqual((suite, shots()[-1]["shot"], shots()[-1]["rows"]), ("workflows", "packages", 18))
        with redirect_stdout(io.StringIO()):
            pixels(shots())
        for value in (None, 0, 18, 2047, 2049, 2048.0, "2048", True):
            got = shots()
            if value is None:
                del got[-1]["held_packages"]
            else:
                got[-1]["held_packages"] = value
            with self.subTest(value=value), redirect_stdout(io.StringIO()), self.assertRaises(AssertionError):
                pixels(got)

    def test_every_capture_has_its_viewport(self):
        suite, pixels, shots, pair, _ = self.suites()[-1]
        self.assertEqual((suite, [s["shot"] for s in shots()[pair[0]:]]), ("runs", ["events40", "events4095"]))
        self.assertEqual((shots()[1]["width"], shots()[1]["height"]), (2760, 1680))
        with redirect_stdout(io.StringIO()):
            pixels(shots())
        for side, wrong in (("width", 1381), ("height", 839)):
            for value in (0, wrong):
                for indexes in ((pair[0],), (pair[1],), pair):
                    got = shots()
                    for index in indexes:
                        got[index][side] = value
                    with self.subTest(side=side, value=value, shots=indexes), self.assertRaises(AssertionError):
                        pixels(got)


class DuplicateKeys(unittest.TestCase):
    """Of two fields of one name neither is taken, also with the expected value
    last."""

    def test_the_two_roots(self):
        self.assertEqual(held.strict_value(b'[{"a":1}]\n', list), [{"a": 1}])
        self.assertEqual(held.strict_value(b'{"a":[]}\n', dict), {"a": []})
        for data, root in ((b'{}', list), (b'[]', dict), (b'1', list), (b'[\xff]', list), (b'[NaN]', list),
                           ('{}'.encode("utf-16"), dict),
                           (b'[{"n":{"state":"a","state":"b"}}]', list)):
            with self.subTest(data=data), self.assertRaises(ValueError):
                held.strict_value(data, root)

    def test_a_number_beyond_the_floats(self):
        for data, root in ((b'[1e400]', list), (b'{"a":{"b":-1e400}}', dict)):
            with self.subTest(data=data), self.assertRaisesRegex(ValueError, "beyond the floats"):
                held.strict_value(data, root)
        big_integer = 10 ** 400 + 1
        self.assertEqual(held.strict_value(b"[1.5e300, %d]" % big_integer, list), [1.5e300, big_integer])

    def test_the_session_list(self):
        def listed(out):
            return shell.listing(SimpleNamespace(run=lambda *a, **k: done(0, out)), "noko")

        self.assertEqual(listed(b'[{"sessionId":"1","status":"running"}]\n'), [{"sessionId": "1", "status": "running"}])
        for out in (b'[{"sessionId":"1","status":"failed","status":"running"}]',
                    b'[{"sessionId":"9","sessionId":"1","status":"running"}]', b'{}'):
            with self.subTest(out=out), self.assertRaises(ValueError):
                listed(out)

    def test_the_drone_record(self):
        log = b"drone d1 ended: Cancelled\n"
        for out in (b'{"record":{"id":"d1","state":"Completed","state":"Cancelled"}}',
                    b'{"record":{"id":"d2","id":"d1","state":"Cancelled"}}',
                    b'{"record":{},"record":{"id":"d1","state":"Cancelled"}}', b'[]'):
            with self.subTest(out=out), self.assertRaises(ValueError):
                topics.require_cancelled("d1", 1, log, done(0, out))

    def test_the_lock_entries(self):
        home = Path(tempfile.mkdtemp())
        (home / ".noko").mkdir()
        lock = home / ".noko/noko-lock.json"
        lock.write_bytes(b'{"packages":{"app":{"version":"1.0.0"}}}\n')
        self.assertEqual(workflows.lock_entries(home), {"app": {"version": "1.0.0"}})
        for data in (b'{"packages":{"app":{"version":"9.9.9"},"app":{"version":"1.0.0"}}}',
                     b'{"packages":{"app":{"version":"9.9.9","version":"1.0.0"}}}', b'[]', b'{"packages":"\xff"}'):
            lock.write_bytes(data)
            with self.subTest(data=data), self.assertRaises(ValueError):
                workflows.lock_entries(home)

    def test_the_bootstrap_token(self):
        base = Path(tempfile.mkdtemp())
        box = SimpleNamespace(env=dict, base=base, home=base)
        child, connect = reply_wire(self, b'{"csrfToken":"first-secret","csrfToken":"last-secret"}')
        with self.assertRaises(ValueError) as caught:
            gate.serving(box, "noko", "driver", False, popen=lambda *a, **k: child, connect=connect,
                         ready=lambda process, path: 1)
        self.assertNotIn("secret", str(caught.exception))
        self.assertEqual((child.kills, child.waits), (1, 1))


class Replays(unittest.TestCase):
    """A replay is clean only when it says what the files hold."""

    def trace(self, name, states):
        path = Path(tempfile.mkdtemp()) / f"{name}.itf.json"
        path.write_text(json.dumps({"states": states}))
        return str(path)

    def test_only_the_whole_count(self):
        traces = [self.trace("a", [{}, {}, {}]), self.trace("b", [{}, {}])]
        line = b"replayed 2 traces, 3 steps\n"
        shell.require_replayed(done(0, line), traces)
        for what, result in (
                ("silence", done(0)),
                ("a partial count", done(0, b"replayed 2 traces, 2 steps\n")),
                ("one of the files", done(0, b"replayed 1 traces, 2 steps\n")),
                ("two reports", done(0, line + line)),
                ("a cut report", done(0, line[:-1])),
                ("a mismatch beside it", done(0, line, b"mismatch step=1 field=due trace=a\n")),
                ("a failure that reports", done(1, line))):
            with self.subTest(what), self.assertRaises(AssertionError):
                shell.require_replayed(result, traces)

    def test_the_events_that_ask_does_not_feed(self):
        def step(kind):
            return {"ev": {"kind": kind}}

        trace = [self.trace("ask", [step("none"), step("need"), step("none"), step("outcome")])]
        shell.require_replayed(done(0, b"replayed 1 traces, 2 steps\n"), trace, ignored="none")
        for ignored, steps in (("none", 3), (None, 2)):
            with self.subTest(ignored=ignored), self.assertRaises(AssertionError):
                shell.require_replayed(done(0, f"replayed 1 traces, {steps} steps\n".encode()), trace, ignored)

    def test_a_shortened_witness(self):
        trace = [self.trace("latest_wins_run", [{}] * 5)]
        shell.require_replayed(done(0, b"replayed 1 traces, 4 steps\n"), trace)

    def sweep(self, *results):
        """scarce_feed over a replay that ends as `results` say, in turn."""
        folder = Path(tempfile.mkdtemp())
        actions = ("init", "post", "post", "stop", "stop", "deliver", "deliver")
        (folder / "queued_stop_run.itf.json").write_text(
            json.dumps({"states": [{"lastAction": action} for action in actions]}))
        trace = str(folder / "queued_stop_run.itf.json")
        ends, asked = list(results), []

        def run(command, **_):
            asked.append(command[1])
            code, out, err = ends.pop(0)
            return done(code, out, err.replace(b"TRACE", os.fsencode(trace)))

        with mock.patch.object(shell.subprocess, "run", run):
            shell.scarce_feed("replay", folder)
        self.assertEqual((ends, asked), ([], [f"-fail-after={n}" for n in range(len(results))]))

    def test_only_a_refused_allocation_passes_the_sweep(self):
        startup = (1, b"", b"replay TRACE: out of memory\n")
        delivery = (1, b"", b"replay TRACE step 5 deliver: out of memory\n")
        clean = (0, b"replayed 1 traces, 6 steps\n", b"")
        self.sweep(startup, delivery, clean)
        for what, end in (
                ("another diagnostic", (1, b"", b"replay TRACE: cannot read the trace\n")),
                ("another trace", (1, b"", b"replay other: out of memory\n")),
                ("another action", (1, b"", b"replay TRACE step 5 post: out of memory\n")),
                ("a step past the end", (1, b"", b"replay TRACE step 7 deliver: out of memory\n")),
                ("a line before it", (1, b"", b"mismatch\nreplay TRACE: out of memory\n")),
                ("stdout beside it", (1, clean[1], startup[2])),
                ("the mismatch exit", (3, b"", startup[2]))):
            with self.subTest(what), self.assertRaises(AssertionError):
                self.sweep(end, clean)
        for what, end in (
                ("a silent success", (0, b"", b"")),
                ("a short replay", (0, b"replayed 1 traces, 5 steps\n", b""))):
            with self.subTest(what), self.assertRaises(AssertionError):
                self.sweep(startup, end)
        with self.assertRaisesRegex(AssertionError, "no allocation was failed"):
            self.sweep(clean)


class Mismatches(unittest.TestCase):
    """Each caller of require_mismatch hands it what the replay said on both
    streams: beside the right mismatch, stdout must be empty."""

    CLEAN = b"replayed 1 traces, 2 steps\n"
    BESIDE = (b"", CLEAN, b"\n")

    def outcomes(self, call):
        """call(stdout of the seeded replay): only silence passes."""
        for stdout in self.BESIDE:
            with self.subTest(stdout=stdout), redirect_stdout(io.StringIO()):
                if stdout:
                    with self.assertRaisesRegex(AssertionError, "no mismatch"):
                        call(stdout)
                else:
                    call(stdout)

    def test_the_checker(self):
        shell.mismatch_selftest()
        shell_mutants.check.mismatch_selftest()

    def test_the_corrupted_feed(self):
        def call(stdout):
            base = Path(tempfile.mkdtemp())
            for witness in ("replace_pending_run", "late_post_run"):
                state = {"previous": big(0), "nextRevision": big(1), "nextTicket": big(1), "stopped": True}
                (base / f"{witness}.itf.json").write_text(json.dumps({"states": [state] * 6}))

            def run(command, **_):
                copy = Path(command[1])
                _, step, field, _ = shell.FEED_CORRUPTIONS[int(copy.parent.name)]
                said = f"mismatch step={step} field={field} trace={copy}\n".encode()
                return done(shell.MISMATCH_EXIT, stdout, said)

            with mock.patch.object(shell.subprocess, "run", run):
                shell.corrupted_feed("replay", base, base / "corrupted")

        self.outcomes(call)

    def test_the_shell_and_ask_controls(self):
        # tests/app_instances/mutants.py goes through this one too, for ask.qnt.
        for ignored in (None, "none"):
            def call(stdout):
                base = Path(tempfile.mkdtemp())
                trace = base / "witness.itf.json"
                step = {"ev": {"kind": "need"}}
                trace.write_text(json.dumps({"states": [step] * 3}))

                def run(command, **_):
                    if command[0] == "odin":
                        return done(0)
                    if command[0].endswith("replay-clean"):
                        return done(0, self.CLEAN)
                    return done(shell.MISMATCH_EXIT, stdout, f"mismatch step=2 field=due trace={trace}\n".encode())

                with mock.patch.object(shell_mutants.subprocess, "run", run):
                    shell_mutants.replay_control(base, "program", "A=b", "witness", 2, "due", ignored)

            with self.subTest(ignored=ignored):
                self.outcomes(call)

    def test_the_follow_controls(self):
        # The whole witness, and one cut at the post where the defect shows.
        for cut in (False, True):
            def call(stdout):
                base = Path(tempfile.mkdtemp())
                states = [{"lastAction": "post"}] * 6

                def quint(folder, *args, **_):
                    (folder / "witness.itf.json").write_text(json.dumps({"states": states}))

                def run(command, **_):
                    if command[0] == "odin":
                        return done(0)
                    held = len(json.loads(Path(command[1]).read_text())["states"])
                    self.assertEqual(held, 5 if cut else 6)
                    if command[0].endswith("clean"):
                        return done(0, f"replayed 1 traces, {held - 1} steps\n".encode())
                    said = f"mismatch step=4 field=due trace={command[1]}\n".encode()
                    return done(shell.MISMATCH_EXIT, stdout, said)

                with mock.patch.object(runs_mutants.shell, "quint", quint), \
                        mock.patch.object(runs_mutants.subprocess, "run", run):
                    runs_mutants.replay_fails(base, "seeded", "witness", 4, "due", cut)

            with self.subTest(cut=cut):
                self.outcomes(call)


if __name__ == "__main__":
    unittest.main()
