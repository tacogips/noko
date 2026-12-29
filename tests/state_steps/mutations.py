#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits a staged copy of the sources and must make
its named check fail for the stated reason. The unedited copy must pass every one of
those checks first. The checkout is never edited. The runner, its verdicts and the logs
are those of tests/command_steps/mutations.py."""
import importlib.util
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]

# The staging and test runners of the command controls.
_spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)


def stage(work, name):
    copy = cm.stage(work, name)
    for part in ("data_steps", "state_steps", "workflow_owner"):
        shutil.copytree(ROOT / "tests" / part, copy / "tests" / part)
    # check.py uses the independent issuer from the routine fixtures.
    routine_fixtures = copy / "tests" / "routine"
    routine_fixtures.mkdir()
    shutil.copy2(ROOT / "tests" / "routine" / "bound.py", routine_fixtures)
    # The staged check.py files import the check modes from scripts/.
    (copy / "scripts").mkdir()
    shutil.copy(ROOT / "scripts" / "check_modes.py", copy / "scripts" / "check_modes.py")
    return copy


def build(copy, kind):
    out = copy / (kind + "-bin")
    if kind == "driver":
        argv = ["odin", "build", "odin/runhost/tests/driver", *cm.check_modes.plain(), "-define:RUNHOST_DRIVER=true",
                "-out:" + str(out)]
    else:
        argv = ["odin", "build", "odin/cmd/noko", *cm.check_modes.plain(), "-out:" + str(out)]
    code, text = cm.sh(argv, copy)
    return code, text, out


def case(name, with_noko=False, observer_only=False):
    """One group of check.py against binaries built from the staged sources."""
    def run(copy):
        env = None
        if with_noko:
            code, text, noko = build(copy, "noko")
            if code != 0:
                return code, "BUILD FAILED " + text
            env = {"STATE_NOKO": str(noko)}
        if observer_only:
            driver = copy / "observer-builds-driver"
        else:
            code, text, driver = build(copy, "driver")
            if code != 0:
                return code, "BUILD FAILED " + text
        return cm.sh([sys.executable, "-B", "tests/state_steps/check.py", "case", name, str(driver),
                      str(copy / "scratch")], copy, env)
    return cm.judged_by_case(run, "state_steps", name)


# M12: the invariant run of the model itself must fail.
model = cm.quint_run("odin/runhost/state_step.qnt", "write_crash_after_commit_run")


STRIP_BLOCK = """	state_buf: [STATE_TOKENS]string
	if op == .Run || op == .Resume {
		stripped, grant, found, sok := strip_state(rest, &state_buf)
		if !sok {
			return {}, .Usage
		}
		rest = stripped
		req.state, req.state_grant = found, grant
	}
"""
COMMANDS_BUF = "	command_buf: [32]string\n"

# name, [(file, old, new)], check, the text its failure must show
CONTROLS = [
    ("M1 a key-value set is a read", [
        ("odin/statestep/types.odin", "	case .Kv_Get, .Kv_List,", "	case .Kv_Set, .Kv_Get, .Kv_List,"),
        ("odin/statestep/types.odin", "	case .Kv_Set, .Kv_Delete,", "	case .Kv_Delete,"),
    ], case("killed_write"), "ends ambiguous"),
    ("M2 records need no grant", [
        ("odin/runhost/step_authority_darwin.odin", "case .Records: return .Records in s.authority",
         "case .Records: return true"),
        ("odin/stepgrant/admit.odin", "if given == need {return .Granted}",
         "if given - {.Records} == need - {.Records} {return .Granted}"),
    ], case("grants"), "no --state is refused"),
    ("M3 every name is allowed", [
        ("odin/statestep/types.odin",
         "		if entry.kind == kind && entry.name == name {return true}\n	}\n	return false\n",
         "		if entry.kind == kind && entry.name == name {return true}\n	}\n	return true\n"),
    ], case("scope"), "is refused with denied"),
    ("M4 the request id includes the attempt", [
        ("odin/runhost/records_host_darwin.odin", "state_request_id(s.identity, ticket.serial)",
         "state_request_id(s.identity, ticket.serial + u32(s.head.highest_attempt) * 1000)"),
    ], case("killed_receipt", True), "the repeat finds its receipt"),
    ("M5 an unclear write is a failure", [
        ("odin/statestep/host/records_darwin.odin",
         "if w.effect != .Read && !status_definite(s) {return LOST}",
         "if w.effect != .Read && !status_definite(s) {return failed(.Storage)}"),
    ], cm.unit_in("statestep/host", "statestephost", "an_unclear_write_status_is_lost"), "an_unclear_write_status_is_lost"),
    ("M6 a large write result is a failure", [
        ("odin/statestep/host/host_darwin.odin",
         "if w.effect != .Read {return statestep.render_omitted(out, r.op), .Done}",
         "if w.effect != .Read && len(end.text) == 0 {return statestep.render_omitted(out, r.op), .Done}"),
    ], cm.unit_in("statestep/host", "statestephost", "a_result_over_the_step_limit"), "a_result_over_the_step_limit"),
    ("M7 the fingerprint omits the allowances", [
        ("odin/stepgrant/grant.odin", "for entry in g.allowances {payload += 5 + len(entry.name)}", ""),
        ("odin/stepgrant/grant.odin", "for entry in g.allowances {\n\t\t\t// One field",
         "for entry in g.allowances[:0] {\n\t\t\t// One field"),
    ], case("resume_grant"), "a missing allowance"),
    ("M8 rendered page state is rendered again", [
        ("odin/statestep/host/records_darwin.odin", 'put(&config, `,"state":"{{s}}"`)',
         'put(&config, `,"state":`, state_text)'),
    ], case("page"), "update then load"),
    ("M9 names are checked before rendering", [
        ("odin/statestep/host/host_darwin.odin", "	budget := INPUT_LIMIT\n",
         '	raw, _ := policy.member(w.config, "memoryId")\n'
         "	if raw.kind == .String && !granted(w, .Memory, raw.text) {return .Denied}\n"
         "	budget := INPUT_LIMIT\n"),
    ], case("scope"), "the rendered memory id is granted"),
    ("M10 a missing routine store is a storage failure", [
        ("odin/statestep/host/routine_darwin.odin", "case .Missing, .Missing_Store: return .Missing",
         "case .Missing: return .Missing\n	case .Missing_Store: return .Storage"),
    ], case("fresh"), "is refused with missing"),
    ("M11 the state options are removed after the catalog options", [
        ("odin/runhost/parse.odin", STRIP_BLOCK, ""),
        ("odin/runhost/parse.odin", COMMANDS_BUF, STRIP_BLOCK + COMMANDS_BUF),
    ], cm.unit("runhost", "state_options_fit_with_every_other_option"),
     "state_options_fit_with_every_other_option"),
    ("M12 the model repeats a plain write", [
        ("odin/runhost/state_step.qnt", "val doubtful = cur.phase == 2 and cur.cls == 2", "val doubtful = false"),
    ], model, "write_crash_after_commit_run"),
    ("M13 a second consumer can take the claimed FIFO front", [
        ("odin/memory/queue.odin", '		if items[front].claim != "" {return {.Busy, -1, false}}', ""),
    ], case("queue"), "one FIFO claim excludes another"),
    ("M14 a commit can replace a stale snapshot head", [
        ("odin/statestep/host/snapshot_darwin.odin",
         "if !snapshot_match(w, expected, current.version) {return failed(.Conflict)}", ""),
    ], case("snapshot"), "one conditional commit wins"),
    ("M15 a copied manifest can skip its owner binding", [
        ("odin/statestep/host/transactions_darwin.odin",
         "if t.current.owner != w.tx.owner {return failed(.Denied)}", ""),
    ], case("transaction_grants"), "is refused with denied"),
    ("M16 the result receipt is written after publishing the manifest", [
        ("odin/statestep/host/transactions_darwin.odin",
         "\tif end, ok := tx_write(t, manifest, true); !ok {return end}",
         """	publication := manifest
	if t.revision != 0 {
		before_receipt := t.next
		before_receipt.receipt = t.current.receipt
		publication.text = tx_json(w, before_receipt)
		if end, ok := tx_write(t, publication, true); !ok {return end}
		publication = manifest
		publication.revision += 1
	}
	if end, ok := tx_write(t, publication, true); !ok {return end}"""),
    ], case("transaction_atomic_receipt", observer_only=True), "contains the exact new receipt at publication"),
]


def main():
    cm.run_suite("state_steps", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
