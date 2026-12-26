#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited."""
import importlib.util
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests" / "command_steps"))
from children import run_jobs  # noqa: E402

# The staging and test runners of the command controls.
_spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)


def stage(work, name):
    copy = cm.stage(work, name)
    shutil.copytree(ROOT / "tests" / "data_steps", copy / "tests" / "data_steps")
    # The staged check.py files import the check modes from scripts/.
    (copy / "scripts").mkdir()
    shutil.copy(ROOT / "scripts" / "check_modes.py", copy / "scripts" / "check_modes.py")
    return copy


def case(name, kind="driver"):
    """One group of check.py against a binary built from the staged sources."""
    def run(copy):
        out = copy / (kind + "-bin")
        if kind == "driver":
            build = ["odin", "build", "odin/runhost/tests/driver", *cm.check_modes.plain(), "-define:RUNHOST_DRIVER=true",
                     "-out:" + str(out)]
        else:
            build = ["odin", "build", "odin/cmd/noko", *cm.check_modes.plain(), "-out:" + str(out)]
        code, text = cm.sh(build, copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return cm.sh([sys.executable, "-B", "tests/data_steps/check.py", "case", name, str(out), str(copy / "scratch")],
                     copy)
    return run


def model(copy):
    # M9: the invariant must fail on the model's own named run.
    return cm.sh(["quint", "test", str(copy / "odin/runhost/data_step.qnt"), "--backend=rust",
                  "--match", "cancel_beats_due_run", "--seed=12345"], copy)


# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 no comma is counted", "odin/datastep/batch.odin",
     "bytes += item + (1 if count > 0 else 0)", "bytes += item",
     cm.unit("datastep", "batch_plan_counts_brackets_and_commas"), "batch_plan_counts_brackets_and_commas"),
    ("M2 rendered values are rendered again", "odin/datastep/template.odin",
     "return resolve_template(w, path, input)",
     "value, rr := resolve_template(w, path, input)\n\t\tif rr != .None {return nil, rr}\n\t\treturn render(w, value, input)",
     cm.unit("datastep", "templates_insert_once_and_refuse_other_syntax"), "templates_insert_once_and_refuse_other_syntax"),
    ("M3 the clock outranks a cancel", "odin/runhost/sleep_host_darwin.odin",
     "if fr.job_cancelled(job) {", "if fr.job_cancelled(job) && false {",
     cm.unit("runhost", "a_cancelled_sleep_never_succeeds"), "a_cancelled_sleep_never_succeeds"),
    ("M4 a data step never repeats", "odin/flowcore/kinds.odin",
     "case .Data:    return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Always, limit = MAX_RESULT_BYTES}",
     "case .Data:    return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Never, limit = MAX_RESULT_BYTES}",
     case("killed_data"), "resumes without options"),
    ("M5 the limit ignores the wave", "odin/flowcore/kinds.odin",
     "return min(limit, MAX_TEXT_BYTES) if wave != 0 else limit", "return limit",
     cm.unit("flowrun", "a_data_job_keeps_its_larger_result_only_outside_a_wave"),
     "a_data_job_keeps_its_larger_result_only_outside_a_wave"),
    ("M6 a failure shows its input", "odin/runhost/data_host_darwin.odin",
     "fr.job_command_done(job, evidence[:m], true)", "fr.job_command_done(job, transmute([]u8)job.eff.input, true)",
     case("failure"), "holds no input"),
    ("M7 gather skips the digest", "odin/datastep/gather.odin",
     "if digest.kind != .String || digest.text != actual {return nil, .Receipt}",
     "if digest.kind != .String || actual == \"\" {return nil, .Receipt}",
     case("gather"), "a changed item fails the receipt"),
    ("M8 every profile takes the new kinds", "odin/planhost/planhost.odin",
     "return {roles = {.Compute, .Assistant}, agent = check_agent}",
     "return {roles = {.Compute, .Assistant}, agent = check_agent, kinds = {.Sleep, .Data}}",
     case("validate", "noko"), "a run without a store refuses"),
    ("M9 the model's clock outranks a cancel", "odin/runhost/data_step.qnt",
     "result:if (cur.sleep) (if (cur.cause != 0) 3 else 1) else",
     "result:if (cur.sleep) (if (cur.due == 1) 1 else 3) else",
     model, "cancel_beats_due_run"),
    ("M10 a long number is paid at once", "odin/datastep/number.odin",
     "\tmeter := Scan{w = w}\n\tif w != nil {tick(w) or_return}\n\ti := 0",
     "\tif w != nil {tick_bytes(w, len(s)) or_return}\n\tmeter := Scan{}\n\ti := 0",
     cm.unit("datastep", "a_single_long_number_is_polled_as_it_is_read"), "a_single_long_number_is_polled_as_it_is_read"),
    ("M11 a comparison is not charged", "odin/datastep/number.odin",
     "scan_charge(&meter, 2*(limit-i)) or_return", "_ = meter",
     cm.unit("datastep", "a_long_comparison_is_charged_and_polled"), "a_long_comparison_is_charged_and_polled"),
]


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    work = cm.claim_work(sys.argv[1])

    def control(item):
        index, (name, path, old, new, check, reason) = item
        copy = stage(work, "m%d" % index)
        source = copy / path
        text = source.read_text()
        if text.count(old) != 1:
            return "%s: the edited text is found %d times" % (name, text.count(old))
        code, out = check(copy)
        if code != 0:
            return "%s: the unedited copy fails\n%s" % (name, out[-1500:])
        source.write_text(text.replace(old, new))
        code, out = check(copy)
        if code == 0 or "BUILD FAILED" in out or reason not in out:
            return "%s: not caught for its reason (rc=%d)\n%s" % (name, code, out[-1500:])
        print("caught " + name, flush=True)
        shutil.rmtree(copy, ignore_errors=True)
        return None

    problems = [p for p in run_jobs(control, enumerate(CONTROLS, 1)) if p]
    for p in problems:
        print("FAIL " + p)
    print("data_steps mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
