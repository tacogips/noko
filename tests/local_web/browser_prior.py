#!/usr/bin/env python3
"""Read-only admission for the nine reviewed commands in the retained checkout."""

from contextlib import ExitStack, contextmanager
from copy import deepcopy
from dataclasses import dataclass
import fcntl
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/migration"))
import formal
import formal_origin as origin
import formal_evidence as evidence


SOURCE_HASHES = {
    "odin/localweb/web.qnt": "2579955f8050a55355e1e2445e52a71f935afad19b7db86af73e8dc3cb5d41cd",
    "odin/localweb/browser.qnt": "35273297a1f3ee00473d4936d24ed5111e315c9b1df5958beab6348366d012fb",
}
SIBLING = "odin/localweb/web_step.qnt"
SIBLING_HASH = "8b38c040141514e8e8a8dec7ad29d8103327c017bad9caea16cfa603833ecf4d"
RAVEN = ".raven/raven"
RAVEN_HASH = "6dfcb23778358a2fa3c8edbe7ee96b3638016df957f896de544fe1acbafffbd9"
RAVEN_REVISION = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
ORIGIN_HASH = "1373a2534c67b399834e86c0d7bbc5a12af26874192734503d9c9c68d5d7beab"
WEB, BROWSER = SOURCE_HASHES
TEST = ("--match=_run$", "--backend", "rust", "--seed=12345", "--out-itf", "{test}.itf.json")
RUN = ("--invariant=safe", "--max-samples=1000")
RUST = ("--seed=12345", "--backend", "rust", "--verbosity=1")


@dataclass(frozen=True)
class Command:
    name: str
    argv: tuple
    predecessor: str
    current: str
    directory: str | None = None

    @property
    def seconds(self):
        return 179 if self.argv[2] in ("verify", "refute") else 180

    def tail(self, work):
        argv = list(self.argv)
        if self.directory is not None:
            argv[-1] = str(work / self.directory / argv[-1])
        return ["--seconds", str(self.seconds), "--reuse-only", *argv]


# Full keys from the reviewed inventory, predecessor first. They bind the
# resolved Raven location wherever it is absolute in either input record.
# The files at these keys still have to establish authority independently.
COMMANDS = (
    Command("quint-check", (RAVEN, "quint", "check", WEB),
            "68b514b76eb8b5a0b979c0042ee913f1d5a69a4f60c6e2138949af24cc21d0af",
            "ba808affc2a097c6a11e2dbec8946965979e933dad415552224455447a2b33b7"),
    Command("quint-runs", ("quint", "test", WEB, "--main=web", *TEST),
            "f1915c9b76dd66c1309d11588caec13e1ab746f6b13c7fb55ebb084784a7ad0b",
            "cbc043a816d7fd9a8f8b0ccbb71e5b204765e6b310110e3dbeb1695a9948be33", "traces"),
    Command("quint-invariant", ("quint", "run", WEB, "--main=web", *RUN, "--max-steps=30", *RUST),
            "b6ef02505fdd1d3851c01316442e7f6319692e13349fa43597e20a98854d1129",
            "5e304412dbdc5eb0134cc3c2e00e0e648822b64b2756011b03c31786b7493dae"),
    Command("browser-check", (RAVEN, "quint", "check", BROWSER),
            "06330d8d5e595bae61ee8545342b5af6c14977b8c81b0a1411393f09c4bb3da1",
            "438905e91108b4e7b9180c34ccceccd607bdb70f69e3df1c1fa7910b81270d41"),
    Command("browser-simulation", ("quint", "run", BROWSER, "--main=browser", *RUN, "--max-steps=60",
                                   *RUST, "--n-traces=1000", "--out-itf", "{seq}.itf.json"),
            "68d32aa63db4b1a924ac80f45ca1be053064a87eb47c97576c042d4504ee27db",
            "42fa0505c8c0e265003858f6c717da16456bf6217add228867b3878c0efcf238", "browser-simulated"),
    Command("browser-runs", ("quint", "test", BROWSER, "--main=browser", *TEST),
            "c1257d907b2e92fb2383d52365710ce4a9c8053c2f5e1f8c855dd74ba57d418d",
            "c4740f85436056f3084a395e6885b4d2175e92c277e688101587a500958e8c2a", "browser-directed"),
    Command("verify-browser-safe", (RAVEN, "quint", "verify", BROWSER, "--invariant", "safe"),
            "656cf0fcc5a8263de126265579146e46856a7318d30f11fe6feed194d62f7010",
            "a631d7d57863ee923982f83ad9ba05f34c1e7772aee9a427c9f1b104f956da7c"),
    Command("refute-browser-ticketSafe", (RAVEN, "quint", "refute", BROWSER, "ticketSafe",
                                         "--step", "droppedTicketStep"),
            "54dd3affdf050d13e03f1ba036efccb8ddef93c385ccb8c2e241f7f8f3720990",
            "2c457ecd0298c0914a5f5c816e7125ab8c21e39e795400e6ca0184c3ea655660"),
    Command("refute-browser-blockedSafe", (RAVEN, "quint", "refute", BROWSER, "blockedSafe",
                                          "--step", "retainedRevokedDetailStep"),
            "6d22ac6cce6dc63a266e095d25ed67f8364a81579f886fac4b5f4ed3d41bbb5f",
            "d57305e4f3a5f612ea2dc3494820e245469241bcd5178066f2cdd2bc5f9ae26a"),
)

require = origin.require


def reviewed_mode():
    require(os.environ.get("NOKO_BROWSER_REUSE_SECONDS") == "179" and not formal.mandatory_fresh(),
            "browser prior evidence requires the explicit non-fresh 179-second profile")
    require("NOKO_FORMAL_RAVEN" not in os.environ and "RAVEN_OUTPUT_DIR" not in os.environ,
            "browser prior evidence requires checkout .raven/raven without executable overrides")


def authorities(search):
    # formal.store_path may call slot_directory(), which creates the directory
    # if it is absent. Establish both authorities without calling that helper.
    slots = Path(os.environ.get("NOKO_CHECK_SLOTS", Path.home() / ".builds/noko-slices/slots"))
    slots = slots.resolve(strict=True)
    info = slots.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o022,
            f"expected an owned check slot directory: {slots}")
    folder = Path(os.environ.get("NOKO_FORMAL_CACHE") or slots / "evidence").resolve(strict=True)
    origin.private_directory(folder)
    origin.private_directory(folder / "installed-tools-v1")
    history_folder = slots / "formal-search"
    if search:
        origin.private_directory(history_folder)
    return folder, history_folder


def pinned_source(path, digest):
    full = formal.ROOT / path
    require(full.resolve(strict=True) == full and evidence.regular(full) and evidence.digest(full) == digest,
            f"changed or aliased model input: {path}")
    return full


def reviewed_checkout():
    require(Path.cwd() == formal.ROOT, "call browser prior reader from the checkout root")
    require(formal.drivers() == origin.PINS and evidence.digest(Path(origin.__file__)) == ORIGIN_HASH,
            "unreviewed formal readers")
    # Reject local previews before selected_raven could inspect a preview checkout.
    git_dir = Path(formal.git(formal.ROOT, "rev-parse", "--absolute-git-dir"))
    require(not os.path.lexists(git_dir / "noko-formal.json"), "browser prior evidence forbids Raven previews")
    raven = formal.ROOT / RAVEN
    require(raven.parent.is_symlink(), "retained checkout Raven build directory must be a symlink")
    resolved = raven.resolve(strict=True)
    require(not resolved.is_relative_to(formal.ROOT)
            and evidence.regular(resolved) and evidence.digest(resolved) == RAVEN_HASH,
            "retained checkout Raven binary or placement changed")
    require(formal.selected_revision(formal.ROOT / "vendor/raven") == RAVEN_REVISION,
            "retained checkout Raven revision changed")
    return resolved


def read_only_fingerprint(req, folder):
    # Even if the slot directory disappears after preflight, the read-only
    # scanner must never call the driver's mkdir-capable store resolver.
    pinned_store = SimpleNamespace(**dict(vars(formal), store_path=lambda: folder))
    scan = origin.bound(origin.fingerprint, dict(vars(origin), formal=pinned_store))
    return scan(req)


def fingerprint(command, tail, folder, history_folder):
    reviewed_mode()
    require(authorities(command.seconds == 179) == (folder, history_folder), "formal authorities changed")
    raven = reviewed_checkout()
    raven_input = {"resolved": str(raven), "sha256": RAVEN_HASH}
    source = command.argv[3] if command.argv[0] == RAVEN else command.argv[2]
    spec = pinned_source(source, SOURCE_HASHES[source])
    pinned_source(SIBLING, SIBLING_HASH)
    model = spec.read_text()
    modules = re.findall(r"\bmodule\s+(\w+)\s*\{", model)
    require(modules == [spec.stem] and len(re.findall(r"\bmodule\b", model)) == 1
            and not re.search(r"\b(?:import|include|export|require)\b|\bfrom\s*\"", model),
            "expected exactly one standalone module with no external loads")
    closure = {}
    formal.sources(spec, closure)
    require(origin.same(closure, {source: {"resolved": source, "sha256": SOURCE_HASHES[source]}}),
            "standalone source closure changed")
    req = origin.request(tail, None, None)
    require(req.raven == formal.ROOT / RAVEN and req.owner == formal.ROOT / "vendor/raven"
            and not req.fresh and not req.options.input, "unexpected formal request configuration")
    if command.argv[0] == RAVEN:
        require(origin.same(req.actual, raven_input), "unreviewed Raven request executable")
    key, inputs = read_only_fingerprint(req, folder)
    require(key == command.current and evidence.key(inputs) == key,
            f"unreviewed current fingerprint for {command.name}: {key} (expected {command.current})")
    require(origin.same(inputs["tools"]["raven"], raven_input) and inputs["raven"] == RAVEN_REVISION,
            "unreviewed Raven placement or revision")
    require(origin.same(inputs["executable"], req.actual), "unreviewed fingerprint executable")
    return req, inputs, raven


def predecessor(command, inputs, raven):
    before = deepcopy(inputs)
    require(origin.same(before["files"].pop(SIBLING, None), {"resolved": SIBLING, "sha256": SIBLING_HASH}),
            "reviewed sibling inventory entry changed")
    if command.seconds == 180:
        before["tools"]["raven"]["resolved"] = RAVEN
        if command.argv[:3] == (RAVEN, "quint", "check"):
            require(origin.same(before["executable"], {"resolved": str(raven), "sha256": RAVEN_HASH}),
                    "unreviewed Raven check executable")
            before["executable"]["resolved"] = RAVEN
    require(evidence.key(before) == command.predecessor, "unreviewed predecessor fingerprint")
    return before


@contextmanager
def existing_lock(path, *, missing_ok=False):
    if missing_ok and not os.path.lexists(path):
        yield
        require(not os.path.lexists(path), f"formal lock appeared during admission: {path}")
        return
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid(),
                f"invalid formal lock: {path}")
        fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
        require(os.path.samestat(info, path.lstat()), f"formal lock was replaced: {path}")
        yield
        require(os.path.samestat(info, path.lstat()), f"formal lock was replaced: {path}")


def original_products(req, row, attempt):
    if req.target is None:
        require(row["products"] == [] and not any(attempt.rglob("*.itf.json")), "unexpected formal products")
        return []
    products = formal.trace_products(attempt, req.target, row["argv"])
    require(origin.same(row["products"], products) and all(item["length"] > 0 for item in products),
            "immutable formal trace products differ")
    require({Path(item["path"]) for item in products} == set(attempt.rglob("*.itf.json")),
            "unexpected nested ITF products")
    if req.command[1] == "test":
        names = re.findall(r"(?m)^  run (\w+_run) =", req.source.read_text())
    else:
        names = list(map(str, range(1000)))
    require(sorted(Path(item["path"]).name for item in products) == sorted(f"{name}.itf.json" for name in names),
            "original ITF names differ from the required inventory")
    return products


# Keep the pinned pass validation, replacing only the step that expects a
# restored destination. A second validation uses passed() unmodified.
validate_before_restore = origin.bound(origin.passed, dict(vars(origin), outputs_at=original_products))


def check_attempt(req, manifest, folder, inputs, history, *, restored=False):
    validate = origin.passed if restored else validate_before_restore
    row, products = validate(req, manifest, folder, inputs)
    require(row["retry"] is False, "a retried attempt is outside the reviewed admission profile")
    if req.search is not None:
        status = origin.matching_history(history, row, manifest)
        require(status.get("retryUsed", False) is False, "search history has a consumed retry")
    if req.action == "verify":
        log = Path(row["streams"]["stdout"]["path"])
        require(log.read_text().splitlines().count("holds safe: veil, 2556 states") == 1,
                "browser safe did not exhaust the reviewed 2556 Veil states")
    return row, products


def restore_from_index(req, folder, key, inputs, snapshot, row):
    index = folder / f"{key}.json"
    attempt = Path(snapshot["manifest"]["path"]).parent

    def validated_origin(path, store):
        found = evidence.origin(path, store)
        require(found is not None and found[1] == attempt and origin.same(found[0], row),
                "indexed attempt changed before restoration")
        return found

    direct = origin.bound(formal.direct_origin,
                          dict(vars(formal), evidence=SimpleNamespace(origin=validated_origin, intact=evidence.intact)))
    require(origin.same(direct(folder, index, key, inputs, req.target, False), row),
            "indexed attempt lost direct authority or trace restoration failed")


@contextmanager
def admit(work, tail):
    reviewed_mode()
    command = next((item for item in COMMANDS if item.tail(work) == tail), None)
    require(command is not None, "command is outside the nine reviewed browser prior requests")
    run = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    require(work.parent == run and work.name.startswith("web."), "expected a private web gate work directory")
    origin.private_directory(work)
    folder, history_folder = authorities(command.seconds == 179)
    require(not any(work.is_relative_to(path) or path.is_relative_to(work) for path in (folder, history_folder)),
            "web work directory overlaps formal authority")
    receipt_path = work / f"{command.name}.prior.json"
    require(not os.path.lexists(receipt_path), f"receipt already exists: {receipt_path}")
    destination = work / command.directory if command.directory else None
    if destination is not None:
        origin.private_directory(destination)
        require(not list(destination.iterdir()), f"expected an empty ITF destination: {destination}")
        destination_info = destination.lstat()

    req, inputs, raven = fingerprint(command, tail, folder, history_folder)
    current = command.current
    history_path = history_folder / f"search-{req.search}.json" if req.search else None
    made = []
    try:
        with ExitStack() as locks:
            if history_path is not None:
                locks.enter_context(existing_lock(history_path.with_suffix(".lock")))
            exact = os.path.lexists(folder / f"{current}.json")
            # The coordinator serializes this profile against evidence writers.
            # A missing current lock stays absent and does not get created here.
            keys = [current] if exact else sorted((current, command.predecessor))
            for key in keys:
                locks.enter_context(existing_lock(folder / f"{key}.lock", missing_ok=key == current and not exact))
            current_index = origin.index_snapshot(folder, current)
            require((current_index is not None) == exact, "current index changed during selection")
            chosen = current if exact else command.predecessor
            chosen_inputs = inputs if exact else predecessor(command, inputs, raven)
            selected = current_index if exact else origin.index_snapshot(folder, chosen)
            require(selected is not None, f"no indexed pass for {command.name}: {chosen}")
            history = origin.history_snapshot(history_path, folder)
            manifest = selected["manifest"]
            row, originals = check_attempt(req, manifest, folder, chosen_inputs, history)
            if destination is not None:
                require(os.path.samestat(destination_info, destination.lstat()) and not list(destination.iterdir()),
                        "ITF destination changed before restore")
            restore_from_index(req, folder, chosen, chosen_inputs, selected, row)
            if destination is not None:
                made = [destination / Path(item["path"]).name for item in originals]
            again, again_inputs, again_raven = fingerprint(command, tail, folder, history_folder)
            require(again_raven == raven and again == req and origin.same(again_inputs, inputs),
                    "formal inputs changed during admission")
            require(origin.same(origin.index_snapshot(folder, current), current_index)
                    and (exact or origin.same(origin.index_snapshot(folder, chosen), selected))
                    and origin.same(origin.history_snapshot(history_path, folder), history),
                    "formal authority changed during admission")
            checked, restored = check_attempt(req, manifest, folder, chosen_inputs, history, restored=True)
            require(origin.same(checked, row), "immutable result changed during admission")
            require(origin.same(original_products(req, checked, Path(manifest["path"]).parent), originals),
                    "original ITF inventory changed during admission")
            if destination is not None:
                require(os.path.samestat(destination_info, destination.lstat()), "ITF destination was replaced")
        receipt = dict(command=command.name, argv=req.command, seconds=command.seconds,
                       currentKey=current, admittedKey=chosen, mode="exact" if exact else "predecessor",
                       removed=None if exact else dict(path=SIBLING, sha256=SIBLING_HASH),
                       ravenPlacement=None if exact or req.search else dict(current=str(raven), prior=RAVEN),
                       manifest=manifest, streams=row["streams"], processExit=row["processExit"],
                       gateExit=row["exit"], historyIdentity=req.search, history=history,
                       originalProducts=originals, restoredProducts=restored,
                       reader=evidence.describe(Path(__file__).resolve()),
                       originHelper=evidence.describe(Path(origin.__file__).resolve()))
        yield receipt_path, receipt, row
    except BaseException:
        # Only names produced by this restore in the original owned directory.
        if made and destination.is_dir() and os.path.samestat(destination_info, destination.lstat()):
            for path in made:
                path.unlink(missing_ok=True)
        raise


def main(argv):
    require(len(argv) >= 2, "provide the web gate work directory and exact formal argument tail")
    with admit(Path(argv[0]), argv[1:]) as (path, receipt, row):
        status = formal.report(row, True)
        evidence.write(path, receipt)
    print(f"reused {receipt['admittedKey']} for {receipt['currentKey']}; receipt {path}", file=sys.stderr)
    return status


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (ValueError, OSError, RuntimeError, TypeError, KeyError, AttributeError, subprocess.CalledProcessError) as error:
        sys.exit(f"browser prior: {error}")
