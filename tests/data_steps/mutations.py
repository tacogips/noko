#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited.
The runner, its verdicts and the logs are those of
tests/command_steps/mutations.py."""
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
    return cm.judged_by_case(run, "data_steps", name)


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
     "\t\tif fr.job_cancelled(job) {", "\t\tif fr.job_cancelled(job) && false {",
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
     cm.quint_run("odin/runhost/data_step.qnt", "cancel_beats_due_run"), "cancel_beats_due_run"),
    ("M10 a long number is paid at once", "odin/datastep/number.odin",
     "\tmeter := Scan{w = w}\n\tif w != nil {tick(w) or_return}\n\ti := 0",
     "\tif w != nil {tick_bytes(w, len(s)) or_return}\n\tmeter := Scan{}\n\ti := 0",
     cm.unit("datastep", "a_single_long_number_is_polled_as_it_is_read"), "a_single_long_number_is_polled_as_it_is_read"),
    ("M11 a comparison is not charged", "odin/datastep/number.odin",
     "scan_charge(&meter, 2*(limit-i)) or_return", "_ = meter",
     cm.unit("datastep", "a_long_comparison_is_charged_and_polled"), "a_long_comparison_is_charged_and_polled"),
    ("M12 gather reverses validated results", "odin/datastep/gather.odin",
     "items_value := mk_array(w, out[:]) or_return",
     "for i in 0 ..< len(out) / 2 {out[i], out[len(out)-1-i] = out[len(out)-1-i], out[i]}\n\titems_value := mk_array(w, out[:]) or_return",
     case("gather"), "gather returns the items in batch order"),
]


def main():
    cm.run_suite("data_steps", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
