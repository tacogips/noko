"""Check that repository consumers follow their recorded vendor revisions."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import importlib.util
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / "vendor"
HOST_LOCK = Path("odin/connectors/host/pins.lock")
MISE = Path("mise.toml")

sys.path.insert(0, str(ROOT / "tests/connectorhost"))
from cli_oracle import expected_lock  # noqa: E402

OLD_DIR = "." + "raven"
RETIRED = re.compile(
    rf'(?:vendor/hako|odin-http-client)/{re.escape(OLD_DIR)}'
    rf'|\bHAKO\s*/\s*["\x27]{re.escape(OLD_DIR)}(?:/|["\x27])'
    rf'|["\x27](?:hako|odin-http-client)["\x27]\s*/\s*["\x27]{re.escape(OLD_DIR)}(?:/|["\x27])'
)
FOREIGN_IMPORT = re.compile(
    r'(?m)^\s*foreign\s+import\s+(?:\w+\s+)?(".*?"|\{[^}]*\})'
)
LIBRARY_HEAD = re.compile(r"\bgit\s+-C\s+['\x22]?vendor/[^\s'\x22]+['\x22]?\s+rev-parse\s+HEAD\b")
REVISION_LITERAL = re.compile(r"(?<![0-9a-fA-F])[0-9a-fA-F]{40}(?![0-9a-fA-F])")

# Fixture pins use d5d9b11e9ece5194c26104c3a6a0b1c85aba59b7 as their baseline.
# Reviewed exceptions cover the frozen PDF oracle insertion and the Desk, Task,
# and Watch test files from the mode repair.
# Each pin binds the one-based (line, column) of every match and the SHA-256
# of the whole file. The surrounding code is part of the pin because it
# confines use of the retired path to an offline witness or a refusal case.
HISTORICAL_WITNESSES = {
    # Inert inputs to the historical desktop measurement and its offline reader.
    "tests/desktop_image/work_replay/measure_fixture_plan_darwin_test.odin": (
        ((28, 70), (29, 34), (30, 89), (31, 32), (32, 38)),
        "e9fe8c0937e9ceaa7de3a24c0413f8696f830e34051766120a9d543b98b292d3",
    ),
    "tests/desktop_image/work_replay/measure_fixture_plan_fixture_darwin_test.odin": (
        ((190, 86), (191, 19), (192, 26), (192, 75), (193, 26)),
        "118211f83e21e753df12e482de4dd9b602e1cccb58b4d94c070690180f1c5c90",
    ),
    "tests/desktop_image/work_replay/measure_plan_darwin_test.odin": (
        ((194, 4), (195, 11)),
        "89153e6ebc97aa3f218dda14c4b4e679d199b7c3e682355051c7e01ed0cff4a3",
    ),
    "tests/desktop_image_seed_v1/check.py": (
        ((35, 24), (36, 28)),
        "f9d1033e2eab03badcac3b73a058d510374204766f69d57e2ce1ad5d7a9d7927",
    ),
    "tests/desktop_image_seed_v1/test_offline_source_readers.py": (
        ((44, 6), (45, 13), (99, 29), (103, 71)),
        "8f994ab0ec8d67ad66875585ecb492995da24ef3753d1b8ad025e9b723d879be",
    ),
    # Rejection and stale-path controls confined to test fixtures.
    "odin/desktopdelivery/local/build_darwin_test.odin": (
        ((95, 28), (96, 34)),
        "2c1216dcb330e77b6c5542c427f787548ed66998f77b235e8a5c2728ec793f86",
    ),
    "tests/deskproof/test_check.py": (
        ((245, 32),),
        "24b30063208e26fdb07c9d6aee4ef88a0c31622c69b9d00fd741d526a7b4ae0d",
    ),
    "tests/desktop_image/test_offline_source_readers.py": (
        ((598, 20), (609, 27)),
        "08c23091938aa684801342c24c507d278b14e0d55119c32f9764795905eed56d",
    ),
    "tests/desktop_image/test_work_measure_seed.py": (
        ((187, 20),),
        "9145edcd741a0880e123cc7c8ee523b5f4ad0ee0b2b2bda6371185631c9ca95d",
    ),
    # The 275-line frozen PDF oracle insertion follows baseline line 491.
    "tests/native_completion/social/test_social.py": (
        ((1105, 32), (1116, 39)),
        "e1c205c14d6d7118022011044747c8c590ebf2a1578fcf4bc31a1315e2611389",
    ),
    "tests/native_completion/test_launch.py": (
        ((1115, 32), (1127, 39)),
        "b8b9103cce89a0c93be449de4b3207211b22f3ff6798a3c138e9bd68c5de8099",
    ),
    "tests/noko_artifact/check.py": (
        ((317, 31), (331, 38)),
        "f211da91fc990e44829276787068309d52640f4935bb6f28f17e904bdec75726",
    ),
    "tests/taskproof/test_check.py": (
        ((161, 36), (173, 36)),
        "cdb44bb05922e04eb72c83b8fe7d0c604bb18e1038582c66a72d6117de39881e",
    ),
    "tests/watchproof/test_check.py": (
        ((178, 27),),
        "d979a82358328917e0ea64fedf9b1dde4066d4906ffd18c1b16317d998b36f7d",
    ),
}


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True, timeout=1800)


def archive_path():
    spec = importlib.util.spec_from_file_location("hako_sqlite_recipe", VENDOR / "hako/scripts/sqlite.py")
    recipe = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(recipe)
    return recipe.archive.resolve()


def check_imports(path, source, archive):
    count = 0
    for statement in FOREIGN_IMPORT.findall(source):
        for name in re.findall(r'"([^"\n]+)"', statement):
            if ":" in name:
                continue
            imported = (ROOT / path.parent / name).resolve()
            if imported.is_relative_to(VENDOR):
                if imported != archive:
                    raise ValueError(f"{path}: foreign import {name} must name {archive.relative_to(ROOT)}")
                count += 1
    return count


def check_retired(path, source, raw):
    expected, digest = HISTORICAL_WITNESSES.get(path.as_posix(), ((), None))
    found = []
    for number, line in enumerate(source.splitlines(), 1):
        for match in RETIRED.finditer(line):
            column = match.start() + 1
            if (number, column) not in expected:
                raise ValueError(f"{path}:{number}:{column}: retired vendor build path")
            found.append((number, column))
    if tuple(found) != expected:
        raise ValueError(f"{path}: missing historical vendor path occurrence")
    if digest is not None and sha256(raw).hexdigest() != digest:
        raise ValueError(f"{path}: historical vendor witness bytes changed")


def check_lock(source, expected):
    actual = [line.strip() for line in source.splitlines() if line.strip() and not line.lstrip().startswith("#")]
    if actual != expected:
        raise ValueError(f"{HOST_LOCK}: expected entries computed from the PDF gitlink:\n" + "\n".join(expected))


def check_mise(source):
    for number, line in enumerate(source.splitlines(), 1):
        if LIBRARY_HEAD.search(line) and REVISION_LITERAL.search(line):
            raise ValueError(f"{MISE}:{number}: compare the library revision with its gitlink")


def require_refusal(label, check, *args):
    try:
        check(*args)
    except ValueError:
        print(f"control {label}: refused")
        return
    raise ValueError(f"control {label}: accepted")


def check_consumers():
    archive = archive_path()
    imports = 0
    missing = set(HISTORICAL_WITNESSES)
    for name in git("ls-files", "-z").split("\0"):
        if not name:
            continue
        path = Path(name)
        if path.parts[0] in {"vendor", "docs"} or path.suffix not in {".py", ".sh", ".toml", ".odin"}:
            continue
        file = ROOT / path
        if name in HISTORICAL_WITNESSES and file.resolve() != file:
            raise ValueError(f"{path}: historical vendor witness must remain at its pinned path")
        raw = file.read_bytes()
        source = raw.decode("utf-8")
        if path.suffix == ".odin":
            imports += check_imports(path, source, archive)
        check_retired(path, source, raw)
        missing.discard(name)
    if missing:
        raise ValueError("missing tracked historical vendor witnesses: " + ", ".join(sorted(missing)))
    if imports == 0:
        raise ValueError("no foreign imports of Hako's SQLite archive found")
    old_import = f'foreign import sqlite "vendor/hako/{OLD_DIR}/{archive.name}"'
    require_refusal("retired archive import", check_imports, Path("control.odin"), old_import, archive)
    return imports


def check_pdf():
    revision = git("rev-parse", "HEAD:vendor/odin-pdf").strip()
    expected = expected_lock(revision)
    lock = (ROOT / HOST_LOCK).read_text()
    check_lock(lock, expected)
    require_refusal("old vendor revision", check_lock, lock.replace(expected[0], "vendor odin-pdf " + "0" * 40), expected)
    require_refusal("missing superseded pin", check_lock, lock.replace(expected[-1] + "\n", ""), expected)
    return len(expected)


def check_tasks():
    mise = (ROOT / MISE).read_text()
    check_mise(mise)
    literal = f'test "$(git -C vendor/soko rev-parse HEAD)" = {"0" * 40}'
    require_refusal("literal Soko revision", check_mise, mise + "\n" + literal)


def main():
    with ThreadPoolExecutor(max_workers=3) as pool:
        consumers = pool.submit(check_consumers)
        pdf = pool.submit(check_pdf)
        tasks = pool.submit(check_tasks)
        imports, entries = consumers.result(), pdf.result()
        tasks.result()
    print(f"vendor adoption: {imports} archive imports, {entries} lock entries, four controls")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
