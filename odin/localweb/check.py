#!/usr/bin/env python3
"""Gate for the loopback web host (`noko serve`), run by `verify:web-bootstrap`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names gate scratch.
CLI acceptance uses a separate private run directory under ODIN_BUILD_ROOT.
Stages: package boundaries, private import probe, public consumer, Lean proof,
counted native tests, Quint witnesses and invariant, production replay with
targeted mutants, and real CLI acceptance. Every stage is a foreground command
with a complete log. Each package's test binary is built once per mode and its
tests are selected at run time. A replay counts only the traces and vectors it
compared, and a mutant counts only by its own first divergence.
"""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.append(str(Path(__file__).resolve().parents[2] / "tests"))
sys.path.append(str(Path(__file__).resolve().parents[2] / "tests" / "web_editor"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from judgments import one_summary  # noqa: E402
from workflow_process import test_build, test_launches, test_run  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FORMAL = "scripts/migration/formal.py"
MODEL = "odin/localweb/web.qnt"
PROOF = "odin/localweb/proofs/Admission.lean"
BOOTSTRAP_MODEL = "odin/localweb/bootstrap.qnt"
BOOTSTRAP_PROOF = "odin/localweb/proofs/Bootstrap.lean"
BOOTSTRAP_REPLAY = "tests/local_web/bootstrap_replay"
STEP_MODEL = "odin/localweb/web_step.qnt"
INDUCTION_PROOF = "odin/localweb/proofs/WebInduction.lean"
CORRESPONDENCE = "tests/local_web/web_induction.py"
INDUCTION_DESIGN = "docs/migration/browser-console-induction.md"
BROWSER_MODEL = "odin/localweb/browser.qnt"
BROWSER_ASSET = "tests/local_web/browser_asset.py"
BROWSER_REPLAY = "tests/local_web/browser_replay.py"
BROWSER_PRIOR = "tests/local_web/browser_prior.py"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
DRAFT_RECOVERY = ("webhost.editor_draft_launch_recovery", "webhost.editor_draft_save_recovery")
TESTS = {
    "localweb": ["size_decisions_cover_the_boundaries", "authority_must_name_the_bound_port",
                 "paths_are_decoded_once_and_classified", "browser_mutation_needs_origin_token_and_json",
                 "announced_limits_follow_the_route", "overview_never_invents_an_empty_inventory",
                 "discovery_record_is_strict", "cleanup_preserves_missing_unsafe_and_replaced_state",
                 "bootstrap_decision_separates_desired_and_bound_ports",
                 "bootstrap_document_is_exact_and_bounded", "capabilities_follow_the_mounts",
                 "graphql_needs_json_the_served_profile_and_the_exact_bearer",
                 "graphql_attempt_reads_once_and_stays_refused", "probe_record_needs_one_literal_token",
                 "graphql_composite_spends_each_decision_once",
                 "graphql_field_authority_names_one_field",
                 "browser_document_requires_exact_navigation_metadata",
                 "browser_document_requires_numeric_host_and_optional_exact_origin",
                 "browser_document_preserves_route_method_and_body_admission"],
    "webconfig": ["granted_reads_follow_each_commit_of_the_shared_owner",
                  "granted_reads_refuse_a_replaced_or_unsafe_root"],
    "webhost": ["head_parsing_rejects_ambiguous_framing", "chunked_bodies_are_capped_before_addition",
                "responses_carry_exact_hardening_headers", "probe_reports_allocation_failure_without_io",
                "probe_releases_its_buffer_without_state",
                "control_requests_need_an_exact_frame", "control_replies_round_trip_names_only",
                "editor_publication_failures_keep_source_and_recover",
                "editor_draft_launch_recovery", "editor_draft_save_recovery",
                "editor_jobs_interleave_and_cancel_only_their_target",
                "combined_routes_select_one_operation", "combined_admission_refusals_reach_no_operation",
                "combined_framing_is_bounded_and_recovers",
                "reported_capabilities_follow_the_live_mounts",
                "workers_client_requests", "workers_client_bootstrap", "workers_client_snapshot",
                "workers_client_faults", "workers_client_bound_send",
                "native_authoring_copy_conflicts_and_join", "native_authoring_publication_cuts_and_stale_edits",
                "browser_transport_preserves_admission_and_route_priority",
                "browser_transport_waits_for_terminal_zero_body",
                "browser_transport_checks_encoding_capacity",
                "browser_transport_fails_before_publication_and_recovers",
                "browser_transport_resumes_partial_send_and_bounds_stalls",
                "browser_transport_refuses_a_late_terminal_chunk",
                "browser_public_serve_mount_and_shutdown", "browser_graph_fixture_matches_probe_contract"],
    "serviceclient": ["accepted_descriptor_matches_only_its_process", "decodes_exact_responses", "poll_request_is_exact",
                      "ticket_compares_revision_incarnation_and_binding", "index_rename_decides_pending_session_recovery",
                      "native_account_requests_keep_account_and_device_headers_separate",
                      "native_device_discard_and_pending_faults",
                      "native_finish_body_accepts_exact_cap_and_refuses_before_writing_overflow",
                      "native_passkey_options_accept_only_an_unexpired_integer_budget"],
    "webcli": ["host_options_take_separate_or_attached_values", "bad_arguments_are_usage_errors",
               "probes_and_help_are_exact",
               "store_selectors_are_paired", "session_allocation_failures_release_everything",
               "editor_options_need_an_explicit_root_and_profile",
               "configuration_grant_needs_one_absolute_root",
               "webcli_catalog_registry_flags_need_the_catalog_and_pair_the_project",
               "directory_count_needs_a_complete_scan",
               "output_stalls_and_setup_failures_are_bounded",
               "output_reaches_a_real_pipe_and_restores_its_flags",
               "session_allocation_sweep_refuses_faulty_constructors",
               "session_lock_wait_stops_at_its_limit",
               "session_fixture_refusals_close_once_and_keep_no_session",
               "committed_success_refuses_unfinished_failed_and_other_runs",
               "session_release_failure_is_recorded_apart_from_the_commit",
               "session_release_failure_is_told_after_the_join",
               "run_root_probe_refuses_a_failed_release",
               "writer_fixture_uses_no_path_after_a_refused_allocation",
               "launch_leaves_a_replaced_run_directory_as_it_is",
               "launch_rechecks_the_privacy_of_the_run_root",
               "definition_read_refuses_a_file_that_changed",
               "reload_keeps_the_old_plan_when_the_definition_grows",
               "definition_read_publishes_nothing_after_a_failed_close",
               "a_substituted_store_is_refused_before_any_projection",
               "quota_serve_help_is_an_exact_effect_free_form",
               "quota_serve_parser_accepts_only_the_explicit_partition_launch",
               "quota_serve_parser_refuses_every_other_grant_and_duplicate",
               "quota_serve_reviewed_synopsis_selects_the_quota_host",
               "ordinary_host_document_contains_packed_bytes_and_exact_csp_tokens"],
}
# The bootstrap replay's own storage and label comparison.
REPLAY_TESTS = ["replayed_reads_own_no_storage", "a_refused_allocation_observes_no_document",
                "label_lists_differ_by_boundary_order_and_count"]
# The web replay's authority headers ask for no temporary memory.
WEB_REPLAY_TESTS = ["authority_formatting_uses_no_temporary_memory", "authority_buffers_hold_any_port"]
MEMORY = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
MAX = "18446744073709551615"
# The boundary rows of the two proofs, inputs and results, written out here: a
# repeated or edited row must not pass because the count is unchanged.
WEB_VECTORS = [
    "sizeAdmit,0,0,0,true", "sizeAdmit,10,10,10,true", "sizeAdmit,11,0,10,false", "sizeAdmit,0,11,10,false",
    f"sizeAdmit,{MAX},0,10,false", "appendFits,0,0,0,true", "appendFits,4,6,10,true", "appendFits,4,7,10,false",
    f"appendFits,1,{MAX},{MAX},false", f"appendFits,0,{MAX},{MAX},true", "appendFits,11,0,10,false",
]
BOOTSTRAP_VECTORS = [
    "0,4100,0,0,0,0,1=1,4100,4100,1,0,0,1", "8787,8787,0,0,0,0,1=1,8787,8787,1,0,0,1",
    "0,4100,1,4100,1,2,1=1,4100,4100,1,2,0,1", "0,4100,1,4200,1,3,1=1,4200,4100,1,3,1,1",
    "4100,4100,1,4100,0,4,1=1,4100,4100,0,4,1,1",
    "65535,65535,1,1,1,2147483647,63=1,1,65535,1,2147483647,1,63",
    "0,0,0,0,0,0,1=0", "8787,8788,0,0,0,0,1=0", "0,4100,1,0,1,2,1=0", "0,4100,1,4100,1,0,1=0",
    "0,4100,0,0,0,0,9=0", "0,4100,0,0,0,0,33=0",
]
# The cases of tests/local_web/cli.py, in the order it runs them for each binary.
CLI_CASES = ["arguments", "lifecycle", "unsafe_startup", "client", "granted", "unset", "refused_grants",
             "live_refusals", "mounts"]
CONSUMER_RECORD = "localweb consumer ok"
BOOTSTRAP_RUNS = ["launchRead", "changeRead", "disableRestore", "refusal", "rebind", "mounts"]
BOOTSTRAP_OPS = {"init", "launch", "read", "commit", "damage", "repair", "stop"}
# name -> (production text, mutated text, witness, first divergent row, field)
BOOTSTRAP_MUTANTS = {
    "duplicated_bound_port": ("view.configured_port = desired.port", "view.configured_port = facts.bound_port",
                              "changeRead", 5, "configuredPort"),
    "frozen_revision": ("view.revision = desired.revision", "view.revision = 3", "changeRead", 5, "revision"),
    "advertised_disabled_write": ("if mounts.editor_writable {set += {.Workflow_Editor_Write}}",
                                  "if mounts.editor {set += {.Workflow_Editor_Write}}", "mounts", 2,
                                  "capabilities"),
}
# The mounts witness reads three labels at row 2 and six at row 5. Each change
# to a private copy of row 2 must be refused there.
THREE_LABELS = ["workflows", "workflow-editor", "workers"]
LABEL_CONTROLS = {
    "merged": ["workflows,workflow-editor", "workers"],
    "swapped": ["workflow-editor", "workflows", "workers"],
    "omitted": ["workflows", "workers"],
}
RUNS = ["bindFailure", "publicationRollback", "repeatedReads", "inventoryChange", "badAuthority",
        "oversizedInput", "expiry", "staleCsrf", "refusedProbe", "successorPreservation",
        "consoleEntry", "consoleRefusal", "consoleRestart"]
WEB_TRACE_ROWS = 90
STEP_NEGATIVES = (
    "neverBindFailure", "neverPublishRollback",
    "neverSendHostPriority", "neverSendMethodPriority", "neverSendSizePriority", "neverSendCsrfPriority",
    "neverRootHostPriority", "neverRootMethodPriority", "neverRootSizePriority", "neverRootAccepted",
    "neverStreamFit", "neverStreamRootExcess", "neverExpiryBoundary", "neverInventoryChange",
    "neverProbeCollision", "neverReplaceCollision", "neverStopCollision", "neverStopBeforeCollision",
    "neverStopAfterCollision", "neverStopGenerationOne", "neverExitIntoCollision", "neverExitAfterClear",
    "neverExitAboveRepresentatives",
)
# Invariant, opt-in step, and the only transition it adds to the normal step.
BROWSER_NEGATIVES = (
    ("ticketSafe", "droppedTicketStep", 'completeWithTicket("obsolete", s.target, false)'),
    ("blockedSafe", "retainedRevokedDetailStep", "revokeWithErase(false)"),
)
CORRESPONDENCE_RECORD = ("web.qnt / WebInduction.lean / web_step.qnt correspondence: "
                         "12 alternatives, 13 original runs, 2034 canonical non-sentinel rows and 48 finite runs")
BROWSER_REPLAY_RECORD = ("PASS browser reducer: 14 directed traces (180 rows), 1000 simulations (61000 rows), "
                         "5 comparator controls, 2 negative witnesses, 2 mutants killed")
# Pinned to the packed reducer edits documented in tests/local_web/browser_replay.md.
BROWSER_EDITS = (
    "--ticket-edit", '"current"!==g', '("complete"!==u&&"current"!==g)',
    "--revoke-edit", '{...c(s,"blocked","revoked"),detail:n}', '{...c(s,"blocked","revoked"),detail:s.detail}',
)
FETCH_METADATA = (
    '\tmode, _, mode_ok := one(headers, "sec-fetch-mode")\n'
    '\tdest, _, dest_ok := one(headers, "sec-fetch-dest")\n'
    '\tsite, _, site_ok := one(headers, "sec-fetch-site")\n'
    '\treturn mode_ok && mode == "navigate" && dest_ok && dest == "document" &&\n'
    '\t       site_ok && (site == "none" || site == "same-origin")'
)
# name -> (source file, production text, mutated text, witness that must diverge,
#          first divergent row from zero, field, expected, actual)
MUTANTS = {
    "cap_equality": ("admission.odin", "return announced <= cap && accumulated <= cap",
                     "return announced < cap && accumulated <= cap", "oversizedInput", 3, "status", 404, 413),
    "wrong_port": ("admission.odin", "return number == int(port)", "return number > 0 && port > 0", "badAuthority",
                   3, "status", 403, 200),
    "stale_token": ("admission.odin", "return difference == 0", "return len(supplied) > 0", "staleCsrf",
                    8, "status", 403, 404),
    "fabricated_zero": ("projection.odin", 'return {503, `{"error":"unavailable","serviceName":"noko"}`, true}',
                        'return {200, `{"error":"unavailable","serviceName":"noko"}`, true}', "inventoryChange",
                        5, "status", 503, 200),
    "renamed_overview_error": ("projection.odin",
                               'return {503, `{"error":"unavailable","serviceName":"noko"}`, true}',
                               'return {503, `{"error":"busy","serviceName":"noko"}`, true}', "inventoryChange",
                               5, "code", "unavailable", "busy"),
    "unconditional_unlink": ("discovery.odin",
                             "if !present || !safe || string(current) != string(published) {return .Preserve}",
                             "if !present || !safe || len(published) < 0 {return .Preserve}",
                             "successorPreservation", 4, "record", 99, 0),
    "unconditional_navigation": ("browser.odin", FETCH_METADATA, "\treturn true",
                                 "consoleEntry", 3, "status", 404, 200),
    "refused_navigation": ("browser.odin", FETCH_METADATA, "\treturn false",
                          "consoleEntry", 4, "status", 200, 404),
}


def divergence_line(trace, row, field, want=None, got=None):
    values = "" if want is None else f" {want} -> {got}"
    return f"MISMATCH {trace} row {row} field {field}{values}"


def diverged(code, text, line):
    """A mutant is rejected only by exit 1 whose whole output is its first divergence."""
    return code == 1 and text == line + "\n"


def completed(code, text, record):
    """A clean replay prints its whole success record once and nothing else."""
    return code == 0 and text == record + "\n"


def ends_with_record(code, text, record):
    lines = text.split("\n")
    return code == 0 and lines[-2:] == [record, ""] and lines.count(record) == 1


PRIVATE_PROBE = "tests/local_web/probe_private/main.odin"
# line of the probe -> the private declaration it names
PRIVATE_NAMES = {8: "read_port", 9: "publish", 10: "unpublish", 11: "mint_token", 12: "parse_head"}
# The compiler prints each error as PATH(LINE:COLUMN) Error: TEXT with an
# absolute path. Source excerpts below it are indented.
DIAGNOSTIC = re.compile(r"(?m)^(\S[^\n]*\.odin)\((\d+):\d+\) ([^\n]*)$")


def private_refusal(code, text, path):
    """Exit 1 and exactly the five private-name errors of the probe: no other
    file, line, name or error, and none twice."""
    found = sorted((match[1], int(match[2]), match[3].rstrip()) for match in DIAGNOSTIC.finditer(text))
    wanted = sorted((path, line, f"Error: '{name}' is not exported by 'webhost'")
                    for line, name in PRIVATE_NAMES.items())
    return code == 1 and found == wanted and text.count("Error:") == len(wanted)


def same_names(found, listed):
    """Each listed name exactly once on both sides: no swap, repeat, gap or extra."""
    return sorted(found) == sorted(listed) and len(set(listed)) == len(listed)


def same_rows(found, expected):
    """Every row, its inputs and result, once and in the order of the proof."""
    return found == expected


def browser_mutations_match(source):
    actions = re.findall(r"(?m)^[ \t]*action[ \t]+(\w+Step)\b", source)
    invariants = re.findall(r"(?m)^[ \t]*val[ \t]+(\w+)[ \t]*:", source)
    if not same_names(actions, [action for _, action, _ in BROWSER_NEGATIVES]):
        return False
    return all(invariants.count(name) == 1 and re.search(
        rf"(?m)^[ \t]*action {action}: bool = any \{{\s*step,\s*{re.escape(transition)},\s*\}}[ \t]*$", source)
        for name, action, transition in BROWSER_NEGATIVES)


def read_log(path):
    """A log as it was written: CR and CRLF are not read as LF."""
    with path.open("r", encoding="utf-8", errors="replace", newline="") as log:
        return log.read()


def check_line_endings(work):
    """The verdict over bytes in a file, read as `run` reads a log."""
    cases = [(CONSUMER_RECORD, (CONSUMER_RECORD + "\n").encode(), True),
             (CONSUMER_RECORD, (CONSUMER_RECORD + "\r").encode(), False),
             (CONSUMER_RECORD, (CONSUMER_RECORD + "\r\n").encode(), False)]
    for modes in (["first"], ["first", "second"]):
        record = journey_record(modes)
        clean = (record + "\n").encode()
        cases.append((record, clean, True))
        for mode in modes:
            line = f"ok {mode} {CLI_CASES[0]}\n".encode()
            cases += [(record, clean.replace(line, line[:-1] + ending), False) for ending in (b"\r", b"\r\n")]
    path = work / "line-endings.log"
    for number, (record, data, good) in enumerate(cases):
        path.write_bytes(data)
        if completed(0, read_log(path), record) != good:
            sys.exit(f"the gate's own line ending control {number} failed")


def run_suite(run, work, label, directory, names):
    """One test build for each mode; `names` are selected at run time and must
    all finish."""
    for mode, option in MODES.items():
        binary = work / f"{label}-test-{mode}"
        test_build(run, f"test-build-{label}-{mode}", directory, binary, ["-vet", option, *MEMORY])
        text, _ = test_run(run, f"test-{label}-{mode}", binary, names, len(names))
        if not one_summary(text, len(names)):
            sys.exit(f"{label} {mode} did not finish {len(names)} tests")
        if directory == "odin/webhost":
            for single in DRAFT_RECOVERY:
                text, _ = test_run(run, f"test-{single}-{mode}", binary, [single], 1)
                if not one_summary(text, 1):
                    sys.exit(f"{single} {mode} did not finish successfully")


def check_suite_counts():
    """A suite is done only by one summary of its exact count. Nothing runs."""
    line = "Finished 2 tests in 1ms. All tests were successful.\n"
    nine = "Finished 9 tests in 1ms. All tests were successful.\n"
    for said, good in ((line, True), (line + nine, False), (line * 2, False),
                       ("Finished 2 tests in 1ms.\n", False), ("Finished 2 tests in 1ms. All tests failed.\n", False),
                       ("Finished 1 test in 1ms. The test was successful.\n", False), ("", False)):
        def run(label, command, expect=(0,), said=said):
            return "" if label.startswith("test-build-") else said

        try:
            run_suite(run, Path("/t"), "control", "odin/control", ["control.a", "control.b"])
        except SystemExit:
            passed = False
        else:
            passed = True
        if passed != good:
            sys.exit(f"the gate's suite count control failed on {said!r}")


    commands = []
    names = [f"webhost.{name}" for name in TESTS["webhost"]]

    def record(_label, command, expect=(0,)):
        commands.append(command)
        if command[0] == "odin":
            return ""
        if "," not in command[-1]:
            return "Finished 1 test in 1ms. The test was successful.\n"
        return f"Finished {len(names)} tests in 1ms. All tests were successful.\n"

    run_suite(record, Path("/t"), "webhost", "odin/webhost", names)
    expected = {("odin/webhost", option): sorted([
        tuple(names), ("webhost.editor_draft_launch_recovery",), ("webhost.editor_draft_save_recovery",),
    ]) for option in MODES.values()}
    launch = "-tests:webhost.editor_draft_launch_recovery"
    save = "-tests:webhost.editor_draft_save_recovery"
    if test_launches(commands) != expected:
        sys.exit("the draft recovery schedule must run both singletons")
    for altered in ([cmd for cmd in commands if launch not in cmd and save not in cmd],
                    [cmd for cmd in commands if launch not in cmd],
                    [[save if arg == launch else arg for arg in cmd] for cmd in commands]):
        if test_launches(altered) == expected:
            sys.exit("a missing or duplicate draft recovery selection passed")


def check_judgments():
    """The gate's own judgments on literal values, before anything is compiled."""
    check_suite_counts()
    trace = "/t/oversizedInput_run.itf.json"
    good = divergence_line(trace, 3, "status", 404, 413)
    bare = divergence_line(trace, 3, "status")
    accepted = [good == f"MISMATCH {trace} row 3 field status 404 -> 413",
                diverged(1, good + "\n", good), diverged(1, bare + "\n", bare),
                completed(0, "replayed 10\n", "replayed 10"), completed(0, "vectors 11\n", "vectors 11")]
    refused = [diverged(code, text, good) for code, text in (
        (0, good + "\n"), (2, good + "\n"), (-5, good + "\n"), (-9, good + "\n"), (1, ""),
        (1, "MISMATCH\n"), (1, bare + "\n"), (1, f"DECODE json\n{good}\n"),
        (1, divergence_line("/t/badAuthority_run.itf.json", 3, "status", 404, 413) + "\n"),
        (1, divergence_line(trace, 2, "status", 404, 413) + "\n"),
        (1, divergence_line(trace, 3, "code", 404, 413) + "\n"),
        (1, divergence_line(trace, 3, "status", 413, 404) + "\n"),
        (1, divergence_line(trace, 2, "phase", "bound", "stopped") + f"\n{good}\n"))]
    refused += [completed(code, text, record) for code, text, record in (
        (0, "", "replayed 10"), (0, "replayed 9\n", "replayed 10"), (0, "replayed 100\n", "replayed 10"),
        (0, "vectors 11\n", "replayed 11"), (0, "replayed 11\n", "vectors 11"),
        (0, "replayed 10\nreplayed 10\n", "replayed 10"), (1, "replayed 10\n", "replayed 10"),
        (-9, "replayed 10\n", "replayed 10"))]
    accepted.append(ends_with_record(0, f"details\n{BROWSER_REPLAY_RECORD}\n", BROWSER_REPLAY_RECORD))
    refused += [ends_with_record(code, text, BROWSER_REPLAY_RECORD) for code, text in (
        (1, BROWSER_REPLAY_RECORD + "\n"), (0, BROWSER_REPLAY_RECORD), (0, BROWSER_REPLAY_RECORD + "\r\n"),
        (0, (BROWSER_REPLAY_RECORD + "\n") * 2), (0, BROWSER_REPLAY_RECORD + "\nextra\n"),
        (0, BROWSER_REPLAY_RECORD.replace("61000", "60999") + "\n"))]
    mutations = '''  val ticketSafe: bool = true
  val blockedSafe: bool = true
  action droppedTicketStep: bool = any {
    step,
    completeWithTicket("obsolete", s.target, false),
  }
  action retainedRevokedDetailStep: bool = any {
    step,
    revokeWithErase(false),
  }
'''
    accepted.append(browser_mutations_match(mutations))
    refused += [browser_mutations_match(mutations.replace(old, new)) for old, new in (
        ("ticketSafe", "replacementSafe"), ("droppedTicketStep", "renamedStep"),
        ("revokeWithErase(false)", 'completeWithTicket("obsolete", s.target, false)'),
        ("    step,\n", ""))]
    names = ["a.x", "a.y"]
    accepted.append(same_names(["a.y", "a.x"], names))
    refused += [same_names(found, names) for found in (["a.x", "a.z"], ["a.x"], ["a.x", "a.y", "a.z"],
                                                       ["a.x", "a.x"], ["a.x", "a.y", "a.y"])]
    refused.append(same_names(["a.x", "a.x"], ["a.x", "a.x"]))
    probe = "/r/tests/local_web/probe_private/main.odin"
    errors = [f"{probe}({line}:6) Error: '{name}' is not exported by 'webhost'\n\t_ = webhost.{name}\n\t    ^~~^\n"
              for line, name in PRIVATE_NAMES.items()]
    valid = "".join(errors)
    accepted += [private_refusal(1, valid, probe), private_refusal(1, "".join(reversed(errors)), probe)]
    swapped = valid.replace("(8:6)", "(0:6)").replace("(9:6)", "(8:6)").replace("(0:6)", "(9:6)")
    refused += [private_refusal(code, text, probe) for code, text in (
        (0, valid), (-11, valid), (-9, valid), (2, valid),
        (1, valid.replace(probe, "/r/other/main.odin")),
        (1, swapped),
        (1, "".join(f"echo: {error}" for error in errors)),
        (1, " ".join(f"'{name}' is not exported by 'webhost'" for name in PRIVATE_NAMES.values())),
        (1, "".join(errors[1:])),
        (1, valid + errors[0]),
        (1, valid + f"{probe}(1:1) Error: Undeclared name: x\n"),
        (1, valid + "Error: out of memory\n"))]
    accepted.append(completed(0, CONSUMER_RECORD + "\n", CONSUMER_RECORD))
    refused += [completed(code, text, CONSUMER_RECORD) for code, text in (
        (0, ""), (0, CONSUMER_RECORD), (0, CONSUMER_RECORD + "\nx\n"), (1, CONSUMER_RECORD + "\n"))]
    for modes in (["first"], ["first", "second"]):
        record = journey_record(modes)
        lines = record.split("\n")
        accepted += [completed(0, record + "\n", record), len(lines) == 1 + 9 * len(modes)]
        refused += [completed(code, "".join(f"{line}\n" for line in found), record) for code, found in (
            (0, []), (0, lines[1:]), (0, lines[:-1]), (0, lines[:-9]), (0, [*lines, lines[-1]]),
            (0, [lines[0], lines[2], lines[1], *lines[3:]]), (0, [*lines, "x"]), (1, lines))]
    # An equal count with a repeated row, a changed boundary or a changed answer.
    for rows, answer, other in ((WEB_VECTORS, "true", "false"), (BOOTSTRAP_VECTORS, "=1,", "=0,")):
        repeated = [*rows[:-1], rows[0]]
        boundary = [rows[0].replace("0", "7", 1), *rows[1:]]
        changed = [rows[0].replace(answer, other, 1), *rows[1:]]
        accepted.append(same_rows(list(rows), rows))
        refused += [same_rows(found, rows) for found in (repeated, boundary, changed)]
    if not all(accepted) or any(refused):
        sys.exit(f"the gate's own judgments failed: {accepted} {refused}")


def journey_record(modes):
    """The whole output of cli.py over one binary for each of `modes`."""
    return "\n".join(["ok harness controls", *(f"ok {mode} {case}" for mode in modes for case in CLI_CASES)])


@contextmanager
def cli_fixtures():
    """Own the CLI fixture tree until all synthetic homes and children are done."""
    try:
        resolved = subprocess.run(["python3", "-B", "scripts/odin_paths.py"], cwd=ROOT,
                                  stdin=subprocess.DEVNULL, capture_output=True, text=True)
        if resolved.returncode:
            raise OSError(resolved.stderr.strip() or f"odin_paths.py exited {resolved.returncode}")
        parent = Path(resolved.stdout.removesuffix("\n"))
        # Service-key custody checks every ancestor below /, even above the 0700 run.
        for directory in (parent, *parent.parents[:-1]):
            entry = directory.lstat()
            if (not stat.S_ISDIR(entry.st_mode) or entry.st_uid not in (0, os.geteuid())
                    or entry.st_mode & 0o022):
                raise OSError(f"unsafe directory {directory} (uid {entry.st_uid}, "
                              f"mode {stat.S_IMODE(entry.st_mode):04o})")
        run_dir = tempfile.TemporaryDirectory(prefix="run.", dir=parent)
    except OSError as error:
        sys.exit(f"CLI fixtures require an ODIN_BUILD_ROOT with trusted, non-group/other-writable "
                 f"ancestors: {error}")

    with run_dir as directory:
        yield Path(directory)


def web_rows(proof):
    return [",".join(row) for row in re.findall(r"^#guard (\w+) (\d+) (\d+) (\d+) == (true|false)$", proof, re.M)]


def bootstrap_rows(proof):
    return [f"{','.join(inputs.split())}={expected.replace(' ', '')}" for inputs, expected in
            re.findall(r"^#guard row ([\d ]+) == \[([\d, ]+)\]$", proof, re.M)]


def omitted(run, label, replay, traces, vectors):
    """The same binary and inputs with one comparison left out: a short record
    with exit 0, which the full verdict refuses."""
    for kind, arguments, noun, count in (("trace", traces, "replayed", len(traces)),
                                         ("vector", ["vectors", *vectors], "vectors", len(vectors))):
        text = run(f"{label}-omitted-{kind}", [replay, "omit-one", *arguments], record=f"{noun} {count - 1}")
        if completed(0, text, f"{noun} {count}"):
            sys.exit(f"the full verdict accepts an omitted {kind} comparison of {label}")


def formal(run, label, command, inputs=(), *, prior_work=None, seconds=180):
    if prior_work is not None:
        if inputs:
            sys.exit("browser prior commands cannot have additional inputs")
        return run(label, ["python3", "-B", BROWSER_PRIOR, prior_work, "--seconds", str(seconds),
                           "--reuse-only", *command])
    extra = [arg for path in inputs for arg in ("--input", path)]
    return run(label, ["python3", "-B", FORMAL, *extra, *command])


def audit_induction(text):
    # The correspondence gate pins the proof's complete list of audit directives.
    names = re.findall(r"(?m)^#print axioms (\w+)$", Path(INDUCTION_PROOF).read_text())
    reports = re.findall(
        r"'WebInduction\.(\w+)' (?:does not depend on any axioms|depends on axioms: \[([^\[\]]+)\])(?=[ \t]*\n)",
        text)
    if (not same_names([name for name, _ in reports], names) or len(names) != 26
            or len(reports) != text.count("depends on axioms:") + text.count("does not depend on any axioms")):
        sys.exit("Lean induction proof did not report its exact axiom audit inventory")
    standard = {"propext", "Classical.choice", "Quot.sound"}
    for name, group in reports:
        if group and {axiom.strip() for axiom in group.split(",")} - standard:
            sys.exit(f"Lean induction theorem {name} depends on an unexpected axiom")


def named_traces(run, label, model, directory, *, prior_work=None):
    directory.mkdir(mode=0o700 if prior_work is not None else 0o777)
    formal(run, label, ["quint", "test", model, f"--main={Path(model).stem}", "--match=_run$",
                        "--backend", "rust", "--seed=12345", "--out-itf", directory / "{test}.itf.json"],
           prior_work=prior_work)


def simulate(run, label, model, invariant, steps, directory=None, *, prior_work=None):
    command = ["quint", "run", model, f"--main={Path(model).stem}", f"--invariant={invariant}",
               "--max-samples=1000", f"--max-steps={steps}", "--seed=12345", "--backend", "rust", "--verbosity=1"]
    if directory is not None:
        directory.mkdir(mode=0o700 if prior_work is not None else 0o777)
        command += ["--n-traces=1000", "--out-itf", directory / "{seq}.itf.json"]
    formal(run, label, command, prior_work=prior_work)


def trace_inventory(directory, names):
    paths = [directory / f"{name}.itf.json" for name in names]
    found = directory.rglob("*.itf.json")
    if not same_names(list(found), paths) or any(not path.is_file() or path.is_symlink() for path in paths):
        sys.exit(f"{directory}: witness traces differ from the required set")
    return paths


def count_trace_rows(paths, rows, *, each=None):
    total = 0
    for path in paths:
        states = json.loads(path.read_bytes())["states"]
        if type(states) is not list or not states or (each is not None and len(states) != each):
            sys.exit(f"{path}: unexpected ITF state count")
        total += len(states)
    if total != rows:
        sys.exit(f"expected {rows} states across {len(paths)} traces, found {total}")
    print(f"counted {len(paths)} traces and {total} states in {paths[0].parent}", flush=True)


def browser_formal_and_replay(run, work, prior_work):
    """Check the additive models and run the current packed reducer in system JSC."""
    if not browser_mutations_match(Path(BROWSER_MODEL).read_text()):
        sys.exit("browser mutation invariants or actions differ from the reviewed inventory")
    for model, stem, invariant, steps in ((STEP_MODEL, "web-step", "preserved", 30),
                                           (BROWSER_MODEL, "browser", "safe", 60)):
        prior = prior_work if model == BROWSER_MODEL else None
        formal(run, stem + "-check", [".raven/raven", "quint", "check", model], prior_work=prior)
        simulate(run, stem + "-simulation", model, invariant, steps, work / (stem + "-simulated"), prior_work=prior)
        named_traces(run, stem + "-runs", model, work / (stem + "-directed"), prior_work=prior)

    step_runs = re.findall(r"(?m)^  run (\w+_run) =", Path(STEP_MODEL).read_text())
    step_negatives = re.findall(r"(?m)^  val (never\w+):", Path(STEP_MODEL).read_text())
    if len(step_runs) != 48 or not same_names(step_negatives, STEP_NEGATIVES):
        sys.exit("web_step named runs or refutations differ from the reviewed inventory")
    count_trace_rows(trace_inventory(work / "web-step-directed", step_runs), 97)
    count_trace_rows(trace_inventory(work / "web-step-simulated", map(str, range(1000))), 31000, each=31)

    run("veil-ready", [".raven/raven", "veil", "install", "--check"], timeout=180,
        judged=lambda code, text: code == 0 and len(re.findall(r"(?m)^ready\b.*$", text)) == 1)
    step_inputs = (MODEL, CORRESPONDENCE, INDUCTION_PROOF)
    for model, invariant, states, negatives, inputs, prior in (
        (STEP_MODEL, "preserved", 2035, [(name, ()) for name in STEP_NEGATIVES], step_inputs, None),
        (BROWSER_MODEL, "safe", 2556, [(name, ("--step", action)) for name, action, _ in BROWSER_NEGATIVES],
         (), prior_work),
    ):
        # formal.py checks cached evidence and the named verdict. Also require the full Veil state count.
        stem = Path(model).stem
        text = formal(run, f"verify-{stem}-{invariant}",
                      [".raven/raven", "quint", "verify", model, "--invariant", invariant], inputs,
                      prior_work=prior, seconds=179 if prior is not None else 180)
        if f"holds {invariant}: veil, {states} states" not in text.splitlines():
            sys.exit(f"{model}: expected Veil to exhaust all {states} states")
        for name, step in negatives:
            formal(run, f"refute-{stem}-{name}",
                   [".raven/raven", "quint", "refute", model, name, *step], inputs,
                   prior_work=prior, seconds=179 if prior is not None else 180)

    # The replay checks both directories, every row, and the pinned first divergences.
    run("browser-jsc-replay", ["python3", "-B", BROWSER_REPLAY, "--directed", work / "browser-directed",
                              "--simulated", work / "browser-simulated", *BROWSER_EDITS],
        judged=lambda code, text: ends_with_record(code, text, BROWSER_REPLAY_RECORD))


def main():
    # The earlier 180s attempt failed during Raven's output directory migration,
    # before a solver started. The three completed browser searches used 179s.
    prior_budget = os.environ.get("NOKO_BROWSER_REUSE_SECONDS")
    if prior_budget not in (None, "179"):
        sys.exit("NOKO_BROWSER_REUSE_SECONDS must be unset or 179 for prior browser evidence")
    if prior_budget:
        from local_web.browser_prior import reviewed_mode
        try:
            reviewed_mode()
        except ValueError as error:
            sys.exit(f"browser prior: {error}")
    faults = fault_controls.wanted("verify:web-bootstrap", [
        *((name, "odin/localweb/bootstrap.odin", old) for name, (old, *_) in BOOTSTRAP_MUTANTS.items()),
        *((name, ROOT / "odin/localweb" / source, old) for name, (source, old, *_) in MUTANTS.items()),
    ])
    check_judgments()
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="web.", dir=run_dir))
    prior_work = work if prior_budget else None
    check_line_endings(work)
    logs = Path(tempfile.mkdtemp(prefix="web-bootstrap-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    counter = [0]

    def run(label, command, timeout=1800, expect=(0,), record=None, divergence=None, judged=None):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        try:
            with log.open("x") as output:
                result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                        stdin=subprocess.DEVNULL, timeout=timeout, cwd=ROOT)
        except subprocess.TimeoutExpired:
            sys.exit(f"FAIL {label}: timeout after {timeout}s, no verdict; incomplete log {log}")
        text = read_log(log)
        if judged is not None:
            good = judged(result.returncode, text)
        elif divergence is not None:
            good = diverged(result.returncode, text, divergence)
        elif record is not None:
            good = completed(result.returncode, text, record)
        else:
            good = result.returncode in expect
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {result.returncode} log {log}", flush=True)
        if not good:
            print(text[-6000:])
            sys.exit(1)
        return text

    run("browser-asset", ["python3", "-B", BROWSER_ASSET],
        judged=lambda code, text: ends_with_record(code, text, "PASS browser asset"))
    run("browser-asset-controls", ["python3", "-B", BROWSER_ASSET, "--negative"],
        record="PASS browser asset controls: 41 rejections and exact fit")
    run("web-correspondence", ["python3", "-B", CORRESPONDENCE], record=CORRESPONDENCE_RECORD)
    run("web-correspondence-controls", ["python3", "-B", CORRESPONDENCE, "--negative"],
        record=CORRESPONDENCE_RECORD + "; isolated negative controls rejected")

    def deps(label, entry, require=(), forbid=()):
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        run("deps-" + label, command)

    deps("localweb", "odin/localweb", forbid=["odin/webhost", "odin/webcli", "odin/webconfig", "odin/localconfig",
                                              "odin/cmd", "vendor"])
    deps("webconfig", "odin/webconfig", require=["odin/localconfig", "odin/localweb"],
         forbid=["odin/webhost", "odin/webcli", "odin/cmd", "vendor"])
    deps("webhost", "odin/webhost", require=["odin/localweb", "odin/webconfig"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("serviceclient", "odin/serviceclient", require=["odin/cliargs"],
         forbid=["odin/localconfig", "odin/operator", "odin/webhost", "odin/webcli",
                 "odin/runhost", "odin/flowapi", "odin/cmd", "vendor"])
    deps("webcli", "odin/webcli", require=["odin/webhost", "odin/localweb", "odin/serviceclient"],
         forbid=["odin/cmd", "odin/flowapi"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webhost", "odin/localweb", "odin/webconfig"])
    deps("bootstrap-replay", BOOTSTRAP_REPLAY, require=["odin/localweb"],
         forbid=["odin/webhost", "odin/webconfig", "vendor"])
    deps("consumer", "tests/local_web/consumer", require=["odin/localweb"], forbid=["odin/webhost", "vendor"])
    deps("replay", "odin/localweb/replay", require=["odin/localweb"], forbid=["odin/webhost", "vendor"])

    run("private-probe", ["odin", "check", str(Path(PRIVATE_PROBE).parent), "-vet", "-max-error-count:20"],
        judged=lambda code, text: private_refusal(code, text, str(ROOT / PRIVATE_PROBE)))

    for label, path in (("lean", PROOF), ("lean-bootstrap", BOOTSTRAP_PROOF)):
        formal(run, label, [".raven/raven", "lean", "prove", path])
        proof = re.sub(r"--[^\n]*", "", (ROOT / path).read_text())
        for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
            if re.search(rf"\b{hole}\b", proof):
                sys.exit(f"proof {path} mentions {hole}")
    audit_induction(formal(run, "lean-web-induction", [".raven/raven", "lean", "prove", INDUCTION_PROOF],
                           (MODEL, STEP_MODEL, CORRESPONDENCE, INDUCTION_DESIGN)))

    suites = [(package, f"odin/{package}", package, names) for package, names in TESTS.items()]
    suites.append(("bootstrap-replay", BOOTSTRAP_REPLAY, "main", REPLAY_TESTS))
    suites.append(("web-replay", "odin/localweb/replay", "main", WEB_REPLAY_TESTS))
    for label, directory, package, names in suites:
        sources = "".join(p.read_text() for p in (ROOT / directory).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        if not same_names(declared, names):
            sys.exit(f"test list of {label} differs from its sources")
        run_suite(run, work, label, directory, [f"{package}.{name}" for name in names])

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/local_web/consumer", "-vet", option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"], record=CONSUMER_RECORD)

    traces = work / "traces"
    formal(run, "quint-check", [".raven/raven", "quint", "check", MODEL], prior_work=prior_work)
    named_traces(run, "quint-runs", MODEL, traces, prior_work=prior_work)
    simulate(run, "quint-invariant", MODEL, "safe", 30, prior_work=prior_work)
    print("unbounded web.safe remains NO VERDICT (w-veil2.log, exit 124 at 180s)", flush=True)
    witnesses = trace_inventory(traces, (f"{name}_run" for name in RUNS))
    count_trace_rows(witnesses, WEB_TRACE_ROWS)

    replay = work / "replay"
    run("replay-build", ["odin", "build", "odin/localweb/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses], record=f"replayed {len(RUNS)}")
    vectors = web_rows((ROOT / PROOF).read_text())
    if not same_rows(vectors, WEB_VECTORS):
        sys.exit("Lean decision vectors differ from the boundary rows")
    run("replay-vectors", [replay, "vectors", *vectors], record=f"vectors {len(WEB_VECTORS)}")
    omitted(run, "replay", replay, witnesses, vectors)

    for name, (source, old, new, witness, row, field, want, got) in MUTANTS.items() if faults else ():
        package = work / f"mutant-{name}" / "localweb"
        (package / "replay").mkdir(parents=True)
        for path in (ROOT / "odin/localweb").glob("*.odin"):
            if not path.name.endswith("_test.odin"):
                shutil.copyfile(path, package / path.name)
        shutil.copyfile(ROOT / "odin/localweb/replay/main.odin", package / "replay/main.odin")
        text = (package / source).read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / source).write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", package / "replay", *check_modes.plain(), f"-out:{exe}"])
        trace = traces / f"{witness}_run.itf.json"
        run(f"mutant-{name}", [exe, trace], divergence=divergence_line(trace, row, field, want, got))

    live = work / "bootstrap-traces"
    formal(run, "bootstrap-quint-check", [".raven/raven", "quint", "check", BOOTSTRAP_MODEL])
    named_traces(run, "bootstrap-quint-runs", BOOTSTRAP_MODEL, live)
    simulate(run, "bootstrap-quint-invariant", BOOTSTRAP_MODEL, "safe", 30)
    documents = trace_inventory(live, (f"{name}_run" for name in BOOTSTRAP_RUNS))
    covered = {state["inp"]["op"] for path in documents for state in json.loads(path.read_text())["states"]}
    if covered != BOOTSTRAP_OPS:
        sys.exit(f"bootstrap witnesses cover {sorted(covered)}")
    bootstrap_replay = work / "bootstrap-replay"
    run("bootstrap-replay-build", ["odin", "build", BOOTSTRAP_REPLAY, *check_modes.plain(), "-vet", f"-out:{bootstrap_replay}"])
    run("bootstrap-replay", [bootstrap_replay, *documents], record=f"replayed {len(BOOTSTRAP_RUNS)}")
    rows = bootstrap_rows((ROOT / BOOTSTRAP_PROOF).read_text())
    if not same_rows(rows, BOOTSTRAP_VECTORS):
        sys.exit("Lean bootstrap vectors differ from the boundary rows")
    run("bootstrap-vectors", [bootstrap_replay, "vectors", *rows], record=f"vectors {len(BOOTSTRAP_VECTORS)}")
    omitted(run, "bootstrap", bootstrap_replay, documents, rows)
    mounts = json.loads((live / "mounts_run.itf.json").read_text())
    shown = [state["s"]["shown"]["capabilities"] for state in mounts["states"]]
    if shown[2] != THREE_LABELS or len(shown[5]) != 6:
        sys.exit(f"the mounts witness no longer reads three and six labels: {shown}")
    for name, labels in LABEL_CONTROLS.items():
        mounts["states"][2]["s"]["shown"]["capabilities"] = labels
        changed = work / f"labels-{name}.itf.json"
        changed.write_text(json.dumps(mounts))
        run(f"labels-{name}", [bootstrap_replay, changed],
            divergence=divergence_line(changed, 2, "capabilities"))

    for name, (old, new, witness, row, field) in BOOTSTRAP_MUTANTS.items() if faults else ():
        tree = work / f"mutant-{name}"
        (tree / BOOTSTRAP_REPLAY).mkdir(parents=True)
        for package_name in ("localweb", "configadmin"):
            (tree / "odin" / package_name).mkdir(parents=True)
            for path in (ROOT / "odin" / package_name).glob("*.odin"):
                if not path.name.endswith("_test.odin"):
                    shutil.copyfile(path, tree / "odin" / package_name / path.name)
        shutil.copyfile(ROOT / BOOTSTRAP_REPLAY / "main.odin", tree / BOOTSTRAP_REPLAY / "main.odin")
        source = tree / "odin/localweb/bootstrap.odin"
        text = source.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        source.write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / BOOTSTRAP_REPLAY, *check_modes.plain(), f"-out:{exe}"])
        trace = live / f"{witness}_run.itf.json"
        run(f"mutant-{name}", [exe, trace], divergence=divergence_line(trace, row, field))

    browser_formal_and_replay(run, work, prior_work)

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,operator,webcli,webhost,webconfig,localweb", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    with cli_fixtures() as fixtures:
        print(run("cli", ["python", "-B", "tests/local_web/cli.py", fixtures, *binaries],
                  record=journey_record(MODES)), end="")
    print("web-bootstrap gate ok; logs", logs)


if __name__ == "__main__":
    main()
