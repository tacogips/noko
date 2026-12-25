"""Mutation controls for the Workflows screen: each seeded defect makes exactly
its named tests fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

PROCESS_LIMIT = 1800
CANVAS = "appscreens/flows/canvas"
SCREEN = "appscreens/flows"

# define, value, package, the tests that must fail
MUTANTS = [
    ("FLOWCANVAS_MUTANT", "first_layer", CANVAS, ["longest_path", "layers_match_scan", "loops_go_back"]),
    ("FLOWCANVAS_MUTANT", "frame_free", CANVAS, ["map_frame_values"]),
    ("FLOWS_SCREEN_MUTANT", "reread", SCREEN,
     ["first_read_in_parts", "unchanged_costs_nothing", "stamp_reads_one_part", "failure_keeps_rows",
      "graph_refused", "activation_follows_catalog", "catalog_close_is_held", "one_show_at_a_time"]),
    ("FLOWS_SCREEN_MUTANT", "blind_install", SCREEN, ["install_checks_offer"]),
    ("FLOWS_SCREEN_MUTANT", "prefix_scan", SCREEN, ["cost_is_visible_rows"]),
]


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def failed_tests(directory, label, package, define):
    """The names of the failed tests; every test must have been built and run."""
    work = directory / label
    work.mkdir(mode=0o700)
    command = ["odin", "test", str(ROOT / "odin" / package), "-vet", check_modes.tool(),
               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
               f"-out:{work / 'tests'}", *([define] if define else [])]
    r = subprocess.run(command, cwd=work, capture_output=True, text=True, errors="replace",
                       timeout=PROCESS_LIMIT)
    output = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + r.stderr)
    require("Finished " in output, f"{label}: the tests did not run:\n{output[-4000:]}")
    failed = sorted(set(re.findall(r"^ - \w+\.(\w+)", output, re.MULTILINE)))
    require((r.returncode == 0) == (not failed), f"{label}: exit {r.returncode}:\n{output[-4000:]}")
    return failed


def clean(directory, when):
    def one(package):
        label = f"{when}-{package.replace('/', '-')}"
        failed = failed_tests(directory, label, package, None)
        require(not failed, f"clean run of {package} failed: {failed}")

    with ThreadPoolExecutor(2) as pool:
        list(pool.map(one, sorted({m[2] for m in MUTANTS})))


def mutant(directory, entry):
    define, value, package, expected = entry
    failed = failed_tests(directory, value, package, f"-define:{define}={value}")
    require(failed == sorted(expected), f"mutant {value}: failed {failed}, want {sorted(expected)}")
    print(f"mutant {value} failed {', '.join(expected)} only", flush=True)


def main():
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    clean(directory, "before")
    with ThreadPoolExecutor(3) as pool:
        list(pool.map(lambda entry: mutant(directory, entry), MUTANTS))
    clean(directory, "after")


if __name__ == "__main__":
    main()
