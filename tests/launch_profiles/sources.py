"""Scratch copies of the production sources with exact, counted text edits.

Used to build the writer of earlier records and the targeted replay mutants.
The checkout is never modified. The copy keeps the repository layout so that
relative imports and `#load` paths resolve. `vendor` is linked because it is
only read.
"""
import os
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EARLIER = "claude-sonnet-5-5"
CURRENT = "claude-sonnet-5-6"

# Checked-in files outside the copied directories that odin/ sources `#load`.
LOADED_FILES = ("examples/workflows/fanout.json", "tests/task_reconcile/schema.sql",
                "tests/task_command/schema.sql")
# Packages outside odin/ that a test file under odin/ imports. The compiler
# resolves those imports even when it builds the product.
IMPORTED_PACKAGES = ("tests/web_auth_accounts/authenticator", "tests/graphql_loop_views/fixture")
# The one production line that names the active fixed Claude model.
MODEL_FILE = "odin/profilemodels/models.odin"
MODEL_LINE = f'CLAUDE_PROFILE_MODEL :: "{CURRENT}"'
# The one production line that frames the model into a launch fingerprint.
FINGERPRINT_FILE = "odin/runhost/profile.odin"
FINGERPRINT_LINE = "frame(&ctx, transmute([]u8)model)\n"


def writer_edits(sealed, fingerprinted):
    """A writer that seals `sealed` bytes under a `fingerprinted` model grant."""
    edits = [(MODEL_FILE, MODEL_LINE, f'CLAUDE_PROFILE_MODEL :: "{sealed}"')]
    if fingerprinted != sealed:
        edits.append((FINGERPRINT_FILE, FINGERPRINT_LINE,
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
    for rel, old, new in edits:
        path = dest / rel
        text = path.read_text(encoding="utf-8")
        if text.count(old) != 1:
            raise SystemExit(f"scratch edit target must occur once in {rel}: {old!r}")
        path.write_text(text.replace(old, new), encoding="utf-8")
    return dest


def build(package, out, *flags):
    """Build one package. A failed build is always fatal, never a rejection."""
    done = subprocess.run(["odin", "build", str(package), "-vet", f"-out:{out}", *flags],
                          capture_output=True, text=True, timeout=600)
    if done.returncode != 0:
        raise SystemExit(f"build of {package} failed:\n{done.stdout}{done.stderr}")
    return str(out)
