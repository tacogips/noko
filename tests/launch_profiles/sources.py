"""Scratch copies of the production sources with exact, counted text edits.

Used to build the writer of earlier records and the targeted replay mutants.
The checkout is never modified. The copy keeps the repository layout so that
relative imports and `#load` paths resolve. `vendor` is linked because it is
only read.
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
EARLIER = "claude-sonnet-5-5"
# Production spells no model name. The harness passes this one with --grant-model.
CURRENT = "fixture-current-a"

# Checked-in files outside the copied directories that odin/ sources `#load`.
LOADED_FILES = ("examples/workflows/fanout.json", "tests/task_reconcile/schema.sql",
                "tests/task_command/schema.sql")
# Packages outside odin/ that a test file under odin/ imports. The compiler
# resolves those imports even when it builds the product.
IMPORTED_PACKAGES = ("tests/web_auth_accounts/authenticator", "tests/graphql_loop_views/fixture")
PROFILE_FILE = "odin/runhost/profile.odin"
# The one production line that picks the version of a new manifest.
VERSION_LINE = "\tm.version = PROFILE_MANIFEST_VERSION\n"
# The one decoder rule that treats an earlier version 1 model as history.
HISTORY_LINE = "if m.version == 1 && id == .Claude && historical_claude_model(data[n:n + ml]) {"
# The one production line that frames the model into a launch fingerprint.
FINGERPRINT_LINE = "frame(&ctx, transmute([]u8)model)\n"


def writer_edits(sealed, fingerprinted):
    """A writer of version 1 records without the digest rule.

    The caller passes `sealed` with --grant-model. `fingerprinted` is the model
    framed into the claude launch fingerprint when it differs.
    """
    edits = [(PROFILE_FILE, VERSION_LINE, "\tm.version = 1\n"),
             (PROFILE_FILE, HISTORY_LINE, "if false && historical_claude_model(data[n:n + ml]) {")]
    if fingerprinted != sealed:
        edits.append((PROFILE_FILE, FINGERPRINT_LINE,
                      f'frame(&ctx, transmute([]u8)(string("{fingerprinted}") if g.id == .Claude else model))\n'))
    return edits


def scratch_tree(dest, edits, extra=()):
    """Copy odin/, each `extra` directory and LOADED_FILES into dest, then apply the edits."""
    dest = Path(dest)
    dest.mkdir(parents=True)
    for rel in ("odin", *IMPORTED_PACKAGES, *extra):
        shutil.copytree(ROOT / rel, dest / rel, ignore=shutil.ignore_patterns(".raven", "__pycache__"))
    for rel in LOADED_FILES:
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / rel, dest / rel)
    os.symlink(ROOT / "vendor", dest / "vendor")
    # Test files under odin/ import and `#load` other fixtures, and the parser
    # reads them. Link every directory that was not copied; none is written.
    (dest / "tests").mkdir(exist_ok=True)
    for child in (ROOT / "tests").iterdir():
        if child.is_dir() and not (dest / "tests" / child.name).exists():
            os.symlink(child, dest / "tests" / child.name)
    for rel, old, new in edits:
        path = dest / rel
        text = path.read_text(encoding="utf-8")
        if text.count(old) != 1:
            raise SystemExit(f"scratch edit target must occur once in {rel}: {old!r}")
        path.write_text(text.replace(old, new), encoding="utf-8")
    return dest


def build(package, out, *flags):
    """Build one package. A failed build is always fatal, never a rejection."""
    # A caller that names its mode keeps it: odin refuses a second -o flag.
    default = [] if any(flag.startswith("-o:") for flag in flags) else check_modes.plain()
    done = subprocess.run(["odin", "build", str(package), "-vet", f"-out:{out}", *default, *flags],
                          capture_output=True, text=True, timeout=600)
    if done.returncode != 0:
        raise SystemExit(f"build of {package} failed:\n{done.stdout}{done.stderr}")
    return str(out)
