"""Check that repository consumers follow their recorded vendor revisions."""
from concurrent.futures import ThreadPoolExecutor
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


def check_retired(path, source):
    for number, line in enumerate(source.splitlines(), 1):
        if RETIRED.search(line):
            raise ValueError(f"{path}:{number}: retired vendor build path")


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
    for name in git("ls-files", "-z").split("\0"):
        if not name:
            continue
        path = Path(name)
        if path.parts[0] in {"vendor", "docs"} or path.suffix not in {".py", ".sh", ".toml", ".odin"}:
            continue
        source = (ROOT / path).read_text(encoding="utf-8")
        if path.suffix == ".odin":
            imports += check_imports(path, source, archive)
        check_retired(path, source)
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
