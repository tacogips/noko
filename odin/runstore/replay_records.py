"""Judge the output of one runstore replay runner (vendor/raven/quint-odin,
run_cli). replay_control.py and tests/mutations.py share this reader.

The runner prints one `Replayed` record and nothing else when every trace
passes. A failed trace prints one header naming the file, step, action and kind,
indented details, and a footer naming the runner and the same file."""
import re

ANSI = re.compile(r"\x1b\[[0-9;]*m")
HEADER = re.compile(r" step \d+ action \S+ kind \S+$")


def passed(status, output, count):
    """Exit 0 and one complete record of `count` traces with clean memory."""
    return status == 0 and ANSI.sub("", output).rstrip("\n") == \
        f"Replayed {count} traces (runstore) leaks=0 bad_frees=0"


def failed(status, output, runner, trace, step, action, kind, field=None):
    """Exit 1 and exactly one failure, of `trace` at this step, action and kind,
    with its replay footer. `field` names the one state field that differs; None
    requires that no field is reported."""
    lines = ANSI.sub("", output).rstrip("\n").split("\n")
    header = f"{trace} step {step} action {action} kind {kind}"
    footer = f"  replay: {runner} {trace}"
    if status != 1 or lines[0] != header or lines[-1] != footer:
        return False
    # Everything between is indented detail: no second failure, success record
    # or memory report.
    details = lines[1:-1]
    if any(not line.startswith("  ") or HEADER.search(line) or line.startswith("  replay: ") or
           line.startswith("  leak ") for line in details):
        return False
    fields = [line for line in details if line.startswith("  field ")]
    if field is None:
        return not fields
    return len(fields) == 1 and fields[0].startswith(f"  field {field}: expected ")


def controls():
    """The reader refuses what a weaker one would credit."""
    record = "Replayed 1 traces (runstore) leaks=0 bad_frees=0"
    trace, runner = "/a dir/finish.itf.json", "/a dir/runner"

    def failure(path=trace, step=10, field="cur", extra=""):
        return (f"{path} step {step} action inspect kind STATE_MISMATCH\n"
                "  action: Input{}\n  detail: implementation state differs from the model\n"
                f"  field {field}: expected a actual b\n{extra}  replay: {runner} {path}\n")

    def refuses(text, status=1):
        return not failed(status, text, runner, trace, 10, "inspect", "STATE_MISMATCH", "cur")

    six = record.replace("1 traces", "6 traces") + "\n"
    if not passed(0, record + "\n", 1) or not passed(0, six, 6) or refuses(failure()):
        raise ValueError("the replay reader refuses a good run")
    dirty = six.replace("leaks=0", "leaks=1")
    for status, text in ((0, six + six), (0, six + dirty), (0, dirty + six),
                         (0, six + six.replace("6 traces", "5 traces")), (0, ""), (1, six)):
        if passed(status, text, 6):
            raise ValueError("the replay reader credits a bad directed replay %r" % text)
    for status, text in ((0, ""), (0, record.replace("1 traces", "2 traces")), (0, record + "\n" + record),
                         (0, record + "\nmemory error: 1 leaked allocations, 0 bad frees\n"),
                         (0, f'note "{record}"'), (3, record)):
        if passed(status, text, 1):
            raise ValueError("the replay reader credits a bad success %r" % text)
    for text in ("", failure(path="/other.itf.json"), failure(step=8), failure(field="prev"),
                 failure() + failure(), failure(extra="  field prev: expected a actual b\n"),
                 failure() + record + "\n", "memory error: 1 leaked allocations, 0 bad frees\n" + failure(),
                 failure().replace("  replay: ", "  again: ")):
        if not refuses(text):
            raise ValueError("the replay reader credits a bad failure %r" % text)
    if not refuses(failure(), status=0):
        raise ValueError("the replay reader credits a failure that exited 0")
