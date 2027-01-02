"""Compile one disabled predicate at a time and require its native discriminator."""
from pathlib import Path
import shutil
import sys
import tempfile

from .model import ROOT, FIXTURES
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

CONTROLS = {
    "live": (
        "odin/turnproposal/decision.odin",
        "now >= lease || now >= grant || service",
        "now >= lease || service",
        "live expiry was ignored",
    ),
    "token": (
        "odin/workboard/store/proposal_darwin.odin",
        "WHERE t.grant_id=?1 AND c.idempotency_key=?2",
        "WHERE ?1 IS NOT NULL AND c.idempotency_key=?2",
        "a different token authorized publication",
    ),
    "delivery": (
        "odin/cmd/noko/turn_proposal_darwin.odin",
        "result, edit_err := catalog.edit_definition(owner,caller,req,context.allocator)",
        "result, edit_err := catalog.Definition_Result{}, catalog.Error.None",
        "prepared command did not publish",
    ),
    "receipt": (
        "odin/cmd/noko/turn_proposal_darwin.odin",
        "case .Reconcile:\n\t}",
        "case .Reconcile: call.err = .None; return true\n\t}",
        "an immutable receipt stayed unresolved",
    ),
}


def check(run, evidence, work, probe, forge, consumer):
    faults = fault_controls.wanted("verify:topic-delegation", [
        (name, source, before) for name, (source, before, _, _) in CONTROLS.items()
    ])
    for name in ('live', 'token', 'delivery', 'receipt'):
        args = ["-B", FIXTURES / "check.py", name, evidence]
        run(f"turn-control-{name}-clean", [sys.executable, *args, probe, forge, consumer])
        if not faults:
            continue
        source, before, after, marker = CONTROLS[name]
        with tempfile.TemporaryDirectory(prefix=f"turn-{name}-", dir=work) as path:
            checkout = Path(path)
            shutil.copytree(ROOT / "odin", checkout / "odin")
            for link in ("vendor", ".raven"):
                (checkout / link).symlink_to(ROOT / link, target_is_directory=True)
            target = checkout / source
            text = target.read_text()
            assert text.count(before) == 1, f"turn proposal {name} control needs exactly one predicate"
            target.write_text(text.replace(before, after))
            binary = checkout / "noko"
            run(f"turn-control-{name}-build", ["odin", "build", checkout / "odin/cmd/noko", "-vet", "-vet-packages:main",
                                              check_modes.tool(), "-define:NOKO_CATALOG_DURABILITY_PROBE=true",
                                              f"-out:{binary}"])
            out = run(f"turn-control-{name}", [sys.executable, *args, binary, forge, consumer], expect_fail=True)
            assert f"detected mutation: {marker}" in out, f"{name} failed before its discriminator"
