set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
runstate_deps() {
  python -B - "$@" <<'PY_ARGS'
from collections import Counter
import sys

target, *args = sys.argv[1:]
wanted = Counter([("--require", "odin/flowcore")] + [
    ("--forbid", path) for path in (
        "odin/flowrun", "odin/adapter", "odin/runstore", "odin/runhost",
        "odin/flowapi", "odin/cmd", "vendor/raven",
    )
])
actual = Counter(zip(args[::2], args[1::2]))
if target != "odin/runstate" or len(args) % 2 or actual != wanted:
    sys.exit(f"runstate dependency arguments differ: missing {list((wanted - actual).elements())}, "
             f"unexpected {list((actual - wanted).elements())}")
PY_ARGS
  python -B "$deps" "$@"
}
runstate_deps odin/runstate --require odin/flowcore --forbid odin/flowrun --forbid odin/adapter --forbid odin/runstore --forbid odin/runhost --forbid odin/flowapi --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/runstate/wait_replay --require odin/runstate --require vendor/raven/quint-odin --forbid odin/runstore --forbid odin/runhost
for mode in $check_modes; do
  report="$work/flowcore-wait-$mode.json"
  if [ -e "$report" ] || [ -L "$report" ]; then
    echo "existing flowcore report: $report" >&2
    exit 1
  fi
  odin test odin/flowcore -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_JSON_REPORT="$report" -out:"$work/flowcore-wait-$mode"
  python -B - "$report" <<'PY_REPORT'
import json
from pathlib import Path
import sys


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate key {key}")
        result[key] = value
    return result


wanted = {
    "flowcore.test_question_accepts_only_the_durable_compiler",
    "flowcore.test_question_rejects_every_unsupported_form",
    "flowcore.test_question_rejects_multiple_declarations_and_other_targets",
}
try:
    report = json.loads(Path(sys.argv[1]).read_text(), object_pairs_hook=unique_object)
    names = set()
    for package, rows in report["packages"].items():
        if not isinstance(rows, list):
            raise ValueError(f"invalid rows for {package}")
        for row in rows:
            name = package + "." + row["name"]
            start, end = row["start_time"], row["end_time"]
            if (name in names or row["success"] is not True
                    or type(start) is not int or type(end) is not int or not 0 < start <= end):
                raise ValueError(f"invalid or duplicate execution {name}")
            names.add(name)
    if any(type(report[k]) is not int or report[k] != len(names) for k in ("total", "success")):
        raise ValueError("inconsistent success totals")
except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
    sys.exit(f"flowcore question report: {error}")
questions = {name for name in names if name.split(".", 1)[1].startswith("test_question_")}
if questions != wanted:
    sys.exit(f"flowcore question executions differ: missing {sorted(wanted - questions)}, "
             f"unexpected {sorted(questions - wanted)}")
PY_REPORT
  odin test odin/flowrun -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -custom-attribute:raven_checked,raven_wrap -out:"$work/flowrun-wait-$mode"
  cp "$1/production-$mode" "$work/noko-wait-$mode"
  cp "$1/driver-$mode" "$work/noko-wait-driver-$mode"
  python -B odin/runhost/tests/wait_check.py "$work/noko-wait-$mode" "$work/noko-wait-driver-$mode"
done
python -B odin/runstate/wait_check.py
