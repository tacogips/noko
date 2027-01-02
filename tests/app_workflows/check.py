"""Gate for the Workflows screen (docs/migration/noko-app-workflows.md, section 10).

usage: check.py source
       check.py run <driver> <noko-app> <noko> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, noko-app is only started with --help, and no
network is used: a registry URL is never opened.
"""
import fcntl
import importlib.util
import json
import os
import re
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
PROCESS_LIMIT = 1800
FLOWS = ROOT / "odin/appscreens/flows"

sys.path.append(str(ROOT / "tests/app_shell"))
import harness  # noqa: E402
from harness import close_to, require, require_contained, require_sessions, run_parts, snapshot  # noqa: E402
from harness import exact as equal  # noqa: E402
from held import strict_object  # noqa: E402

SPEC = importlib.util.spec_from_file_location("package_store_cli", ROOT / "tests/package_store/cli.py")
store_cli = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(store_cli)
package, literal, compact = store_cli.package, store_cli.literal, store_cli.compact

DAILY = {"format": "noko-plan-1", "id": "daily", "entryStepId": "a",
         "nodes": [{"id": "seed", "kind": "literal", "text": "q"}], "steps": [{"id": "a", "nodeId": "seed"}],
         "transitions": []}
WAVE = {"format": "noko-local-v1", "id": "wave", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "worker", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "worker"},
                  {"id": "end", "nodeId": "worker"}],
        "transitions": [{"fromStepId": "start", "target": {
            "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
            "fanoutDecl": {"items": ["a", "b"], "concurrency": 1}}}]}


def package_fields(text):
    blocks = re.findall(r"(?ms)^Package\s*::\s*struct\s*\{(.*?)^\}", text)
    require(len(blocks) == 1, "expected one Package struct")
    body = re.sub(r"//[^\n]*", "", blocks[0]).strip()
    fields = []
    names = set()
    while body:
        field = re.match(r"((?:\w+\s*,\s*)*\w+)\s*:\s*(\w+)\s*,", body)
        require(field is not None, "malformed Package field")
        for name in map(str.strip, field[1].split(",")):
            require(name not in names, f"duplicate Package field {name}")
            names.add(name)
            fields.append((name, field[2]))
        body = body[field.end():].lstrip()
    return fields


def require_package(source_text, example):
    want, got = package_fields(source_text), package_fields(example)
    require(want == got, f"Package fields differ: source {want!r}, example {got!r}")


def package_documentation():
    source_text = (FLOWS / "flows.odin").read_text()
    doc = (ROOT / "docs/migration/noko-app-workflows.md").read_text()
    example = "\n".join(re.findall(r"(?ms)^```[^\n]*\n(.*?)^```\s*$", doc))
    require_package(source_text, example)
    require_package(source_text, example.replace("offer:", "offer :").replace("registry, root:", "registry, root: // source\n"))
    before = re.sub(r"(?m)^\s*(offer|offers):[^\n]+\n", "", example).replace("Package :: struct {", "Package :: struct {\n typed: bool,")
    for changed in (before, re.sub(r"(?m)^\s*offer:[^\n]+\n", "", example),
                    re.sub(r"(?m)^\s*offers:[^\n]+\n", "", example),
                    re.sub(r"(?m)(offer:\s*)u64", r"\g<1>bool", example),
                    example.replace("registry, root:", "registry:")):
        try:
            require_package(source_text, changed)
        except AssertionError as error:
            require(str(error).startswith("Package fields differ:"), str(error))
        else:
            raise AssertionError("Package fields differ: drift control passed")


def source():
    """The drawing files do no IO."""
    forbidden = ("catalog", "pkgcli", "pkgstore", "core:os", "core:sys/posix", "approot")
    for name in ("view.odin", "canvas_view.odin"):
        imports = [line for line in (FLOWS / name).read_text().splitlines() if line.startswith("import ")]
        require(len(imports) > 0, f"{name} has no imports")
        for line in imports:
            path = line.split('"')[1]
            parts = path.replace("../", "").split("/")
            for word in forbidden:
                require(path != word and word not in parts, f"{name} imports {path!r}")
    package_documentation()
    print("source: Package fields agree, view.odin and canvas_view.odin import no IO package", flush=True)


def private(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


class Box:
    """One part with private HOMEs below its own folder."""

    def __init__(self, directory, name):
        self.base = private(directory / name)

    def home(self, name="home"):
        return private(self.base / name)

    def env(self, home):
        return {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(self.base)}

    def run(self, home, binary, *args, code=0):
        r = subprocess.run([str(binary), *args], env=self.env(home), cwd=self.base, stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=PROCESS_LIMIT)
        require(code is None or r.returncode == code,
                f"{Path(binary).name} {args}: exit {r.returncode}: {(r.stdout + r.stderr)[-2000:]!r}")
        return r

    def driver(self, home, driver, mode):
        return harness.read_objects(self.run(home, driver, mode, str(self.base)).stdout)


def registries(home, registry, root=".noko"):
    """A registry file of the user below root, naming one local folder."""
    private(home / root)
    folder = private(home / root / "workflow-packages")
    row = {"id": "one", "url": "https://github.com/owner/repo", "defaultBranch": "main", "localPath": str(registry)}
    path = folder / "registries.json"
    path.write_text(compact({"registries": [row]}))
    path.chmod(0o600)


def make_registry(path, names, dependencies=("lib",), versions=None):
    """A registry folder with an index, which lists every package as 1.0.0.
    app depends on dependencies. versions: what a package's own tree says.
    Returns the digest of each tree."""
    rows, digests = [], {}
    for name in names:
        needs = dependencies if name == "app" else ()
        workflow = {"app": "app", "lib": "lib-flow"}.get(name, name)
        digests[name] = package(path / name, name, literal(workflow, "marker-" + name), dependencies=needs,
                                version=(versions or {}).get(name, "1.0.0"))
        rows.append({"name": name, "directory": name, "kind": "workflow", "version": "1.0.0"})
    (path / "registry-index.json").write_text(compact({"packages": rows}))
    return digests


def tree(root):
    """path -> (mode, size, mtime, bytes or link target) below root, which must exist."""
    return {name: (st.st_mode, st.st_size, st.st_mtime_ns, data) for name, (st, data) in snapshot(root).items()}


def listing(workflows, packages, problems=("", "", "")):
    return {"workflows": workflows, "problems": list(problems), "packages": packages}


def register(box, home, noko, document):
    path = box.base / (document["id"] + ".json")
    path.write_text(json.dumps(document, separators=(",", ":")))
    path.chmod(0o600)
    box.run(home, noko, "workflow", "register", path.name)


def empty_home(box, driver):
    home = box.home("empty")
    got = box.driver(home, driver, "real")
    equal(got, [listing([], [])], "a HOME without .noko")
    equal(list(home.iterdir()), [], "the HOME after reading")


def legacy_registries(box, driver):
    """~/.riela names registries while no ~/.noko file does; a ~/.noko file wins.
    The offers are not "app", which the driver would install."""
    old, new = box.base / "old", box.base / "new"
    make_registry(old, ["other"])
    make_registry(new, ["modern"])
    home = box.home("home")
    registries(home, old, ".riela")
    before = tree(home)
    equal(box.driver(home, driver, "real"), [listing([], ["other Offered"])], "only ~/.riela names a registry")
    equal(tree(home), before, "the HOME after reading")
    registries(home, new)
    equal(box.driver(home, driver, "real"), [listing([], ["modern Offered"])], "~/.noko takes precedence")


def browse_and_install(box, driver, noko):
    registry = box.base / "registry"
    digests = make_registry(registry, ["app", "lib"])
    home = box.home("home")
    registries(home, registry)
    register(box, home, noko, DAILY)
    register(box, home, noko, WAVE)
    # A folder in HOME with the name of the offer must not be installed.
    package(home / "app", "app", literal("app", "decoy"), version="9.9.9")
    catalog = home / ".noko/nokoapp/catalog"
    before = tree(catalog)
    require(len(before) > 0, "no catalog")

    got = box.driver(home, driver, "real")
    equal(tree(catalog), before, "the catalog files after the driver")
    equal(got[0], listing(["daily", "wave"], ["app Offered", "lib Offered"]), "the first read")
    equal(got[1], {"graph": "wave", "layers": [0, 1, 2]}, "the graph of wave")
    equal(got[2], {"code": "Done", "text": "Installed app 1.0.0 and 1 package it needs."}, "the install")
    equal(got[3], listing(["daily", "wave"], ["app Installed", "lib Installed"]), "after the install")
    equal(len(got), 4, "driver lines")

    out = box.run(home, noko, "package", "list", "--scope", "user").stdout
    equal(out, b"app\t1.0.0\nlib\t1.0.0\n", "noko package list")
    box.run(home, noko, "package", "run", "app", "--scope", "user")

    second = box.home("second")
    registries(second, registry)
    box.run(second, noko, "package", "install", "app", "--scope", "user")
    require_pinned([lock_entries(h) for h in (home, second)], registry, digests)


def require_pinned(locks, registry, digests):
    """The lock entries of the app's HOME and of the CLI's: each holds app and
    lib as the fixture made them, and then the two are the same. The one
    installer made both, so their equality alone shows nothing."""
    for who, packages in zip(("the app", "the CLI"), locks):
        require(type(packages) is dict and sorted(packages) == ["app", "lib"],
                f"the packages locked by {who}: {packages!r}")
        for name, needs in (("app", ["lib"]), ("lib", [])):
            entry = packages[name]
            integrity = entry.get("integrity") if type(entry) is dict else None
            require(type(integrity) is dict, f"{name} locked by {who}: {entry!r}")
            got = [entry.get(key)
                   for key in ("name", "version", "kind", "registry", "source", "dependencies", "plugins")]
            pinned = [integrity.get(key) for key in ("algorithm", "format", "digest")]
            source = {"kind": "Registry", "reference": str(registry / name)}
            equal(got + pinned,
                  [name, "1.0.0", "workflow", "one", source, needs, [], "sha256", store_cli.FORMAT, digests[name]],
                  f"{name} locked by {who}")
    equal(locks[0], locks[1], "the lock entries of the CLI and the app")


# The whole transcripts of the installs: the listing, the answer and the listing
# after it, which a refused install leaves as it was.
def transcript(before, code, text, after):
    return [listing([], before), {"code": code, "text": text}, listing([], after)]


WITHOUT_LIB = ["app Offered", "other Installed"]
MISSING = transcript(WITHOUT_LIB, "Failed", "missing dependency: lib", WITHOUT_LIB)
OFFERED = ["app Offered", "lib Offered", "other Installed"]
DIFFERS = transcript(OFFERED, "Failed", "package version differs from the one offered", OFFERED)
# The dependency keeps a version of its own, which the index does not list.
MATCHING = transcript(OFFERED, "Done", "Installed app 1.0.0 and 1 package it needs.",
                      ["app Installed", "lib Other_Version", "other Installed"])


def lock_entries(home):
    """The packages of the lockfile of one HOME."""
    return strict_object((home / ".noko/noko-lock.json").read_bytes())["packages"]


def missing_dependency(box, driver, noko):
    registry = box.base / "registry"
    make_registry(registry, ["app", "other"])
    home = box.home("home")
    registries(home, registry)
    box.run(home, noko, "package", "install", "other", "--scope", "user")
    lock = (home / ".noko/noko-lock.json").read_bytes()
    stored = tree(home / ".noko/packages")
    equal(box.driver(home, driver, "real"), MISSING, "the refused install")
    equal((home / ".noko/noko-lock.json").read_bytes(), lock, "the lockfile")
    after = tree(home / ".noko/packages")
    equal({k: v[3] for k, v in after.items()}, {k: v[3] for k, v in stored.items()}, "the store")


def other_version(box, driver, noko):
    """The index offers app 1.0.0 and the tree behind it is 2.0.0."""
    registry = box.base / "registry"
    make_registry(registry, ["app", "lib", "other"], versions={"app": "2.0.0", "lib": "3.0.0"})
    home = box.home("home")
    registries(home, registry)
    box.run(home, noko, "package", "install", "other", "--scope", "user")
    lock = (home / ".noko/noko-lock.json").read_bytes()
    stored = {k: v[3] for k, v in tree(home / ".noko/packages").items()}
    equal(box.driver(home, driver, "real"), DIFFERS, "the refused install")
    equal((home / ".noko/noko-lock.json").read_bytes(), lock, "the lockfile")
    equal({k: v[3] for k, v in tree(home / ".noko/packages").items()}, stored, "the store")

    # The offer matches again. The dependency keeps a version of its own.
    make_registry(registry, ["app", "lib", "other"], versions={"lib": "3.0.0"})
    equal(box.driver(home, driver, "real"), MATCHING, "the matching offer")
    out = box.run(home, noko, "package", "list", "--scope", "user").stdout
    equal(out, b"app\t1.0.0\nlib\t3.0.0\nother\t1.0.0\n", "noko package list")


def require_unsynced(result):
    """The one refusal of an installed package that the database lacks. The hint
    is the literal of tests/package_store/cli.py."""
    equal((result.returncode, result.stdout, result.stderr), (1, b"", store_cli.HINT.encode()),
          "the run of an unsynced package")


# What the driver's records mode prints: of a graph of another workflow and of
# an older version, nothing; then each builder's refused requests for memory and
# its whole record.
RECORDS = [
    {"case": "another graph", "shown": False},
    {"case": "a stale version", "shown": False},
    {"case": "the asked graph", "shown": True},
    {"builder": "graph", "refused": 1},
    {"graph": "wave", "layers": [0, 1, 2]},
    {"builder": "listing", "refused": 4},
    {"workflows": ["daily", "wave"], "problems": ["", "", ""], "packages": ["app Offered", "lib Installed"]},
    {"builder": "empty listing", "refused": 0},
    {"workflows": [], "problems": ["", "", ""], "packages": []},
    {"builder": "serialization", "refused": 1},
    # The wait for an install ends only when both listings were tried again.
    {"case": "offered held back", "shown": False},
    {"case": "offered after installed", "shown": True},
    # A refused name, the last and off the screen, publishes nothing.
    {"family": "workflow", "published": False},
    {"family": "package", "published": False},
    {"family": "step", "published": False},
    {"workflows": 4096, "last_workflow": "flow4095", "packages": 2048, "last_package": "pkg2047",
     "steps": 7, "last_step": "step06"},
]


# Then follow's two steps on a session with fake effects. A refused place writes
# no byte of its line and makes no request that depends on it; the worker is
# stopped before the model and then the hub are released.
def steps_expected():
    listed = {"workflows": ["daily", "wave"], "problems": ["", "", ""], "packages": ["app Offered", "lib Installed"]}
    graph = {"graph": "wave", "layers": [0, 1, 2]}
    show, install = ("show", 2), ("install", 9)

    def ended(name, code, *asked):
        return harness.trace(name, code, asked, 30_000, True)

    return [ended("listing array", 1), ended("second package text", 1), ended("listing line", 1),
            listed, ended("graph layers", 1, show), listed, ended("graph line", 1, show),
            listed, graph, ended("nothing refused", 0, show, install),
            # A line that is not written whole stops the steps before the request.
            ended("listing cut", 1), ended("listing unended", 1), ended("listing stalled", 1),
            listed, ended("graph cut", 1, show), listed, ended("graph unended", 1, show),
            listed, graph, ended("short writes", 0, show, install),
            # An interrupted write goes on; past the adapter's limit it has
            # failed, and nothing that depends on the line is requested.
            listed, graph, ended("interrupted once", 0, show, install),
            listed, graph, ended("interrupted to the limit", 0, show, install),
            ended("listing interrupted past the limit", 1), ended("listing end interrupted past the limit", 1),
            listed, ended("graph interrupted past the limit", 1, show),
            listed, ended("graph end interrupted past the limit", 1, show)]


def records(box, driver):
    equal(box.driver(box.home(), driver, "records"), RECORDS + steps_expected(),
          "graphs shown, records and steps under refused memory")


MISMATCH = "package digest mismatch"
# Installed never had good rows, so its problem stands before and after and
# nothing shows as installed. The install is committed and not synced.
DAMAGED = [
    listing([], ["app Offered", "lib Offered", "other Offered"], ("", MISMATCH, "")),
    {"code": "Done", "text": "Installed app 1.0.0 and 1 package it needs. store committed; "
                             "database not synced: " + MISMATCH},
    listing([], ["app Offered", "lib Offered", "other Offered"], ("", MISMATCH, "")),
]


def require_damaged(got):
    equal(got, DAMAGED, "the install beside a damaged package")


def damaged_neighbour(box, driver, noko):
    registry = box.base / "registry"
    make_registry(registry, ["app", "lib", "other"])
    home = box.home("home")
    registries(home, registry)
    box.run(home, noko, "package", "install", "other", "--scope", "user")
    found = [p for p in (home / ".noko/packages").rglob("workflow.json") if b"marker-other" in p.read_bytes()]
    equal(len(found), 1, "the installed workflow of other")
    found[0].write_bytes(found[0].read_bytes() + b" ")

    require_damaged(box.driver(home, driver, "real"))
    require_unsynced(box.run(home, noko, "package", "run", "app", "--scope", "user", code=None))


LOCKED = "The workflow catalog is in use by another noko command."


def follow_busy(child, unlock, limit=PROCESS_LIMIT):
    """The busy driver says exactly the locked listing, asks to unlock and, once
    unlock has released the lock, says the recovered one; then it exits 0."""
    with harness.owned_child(child, "the busy driver"):
        said = harness.ChildOutput(child, limit)
        equal(said.record(), listing([], [], (LOCKED, "", "")), "while locked")
        equal(said.record(), {"unlock": True}, "the driver asks to unlock")
        said.require_quiet()  # the recovered listing must not precede the release
        unlock()
        equal(said.record(), listing(["daily"], []), "after the lock is gone")
        said.finish()
        equal(child.wait(harness.REAP_LIMIT), 0, "the driver: " + said.said())


def busy(box, driver, noko, flock=fcntl.flock, popen=subprocess.Popen):
    home = box.home("home")
    register(box, home, noko, DAILY)
    with open(home / ".noko/nokoapp/catalog/store/catalog.lock", "rb+") as guard:
        # Nothing else holds the lock of a new HOME. A wait here would have no
        # limit, as no child and no deadline exist yet.
        try:
            flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise AssertionError(f"the catalog is already locked: {error}") from error
        child = popen([str(driver), "busy", str(box.base)], env=box.env(home), cwd=box.base,
                      stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        follow_busy(child, lambda: flock(guard, fcntl.LOCK_UN))


def pixels(box, driver):
    shots = box.driver(box.home(), driver, "pixels")
    equal([(s["shot"], s["scale"]) for s in shots],
          [("list", 1), ("graph", 1), ("graph", 2), ("dark", 1), ("dark", 2), ("hundred", 1), ("again", 1),
           ("tall", 1), ("tall", 2), ("packages", 1)], "shots")
    for s in shots:
        what = f"{s['shot']} at scale {s['scale']}"
        equal((s["width"], s["height"]), (1380 * s["scale"], 840 * s["scale"]), what + " size")
        # The list is 776 points high: 776 / 44 = 17.6, so 18 rows meet it.
        equal(s["rows"], 18, what + " row targets")
        harness.require_drawn(s, what, s["rows"])
        # BGRA.
        dark = s["shot"] == "dark"
        close_to(s["canvas"], [0x14, 0x0f, 0x0c, 0xff] if dark else [0xf9, 0xf6, 0xf4, 0xff], what + " canvas")
        if s["shot"] in ("graph", "dark"):
            close_to(s["bar"], [0xf8, 0xbd, 0x38, 0xff] if dark else [0xfa, 0x90, 0x2e, 0xff], what + " step bar")
        if s["shot"] in ("graph", "dark", "tall"):
            equal(s["strip_ink"], 0, what + " ink in the map strip")
    by_name = {s["shot"]: s for s in shots}
    # Equal costs say nothing unless the two captures drew different inputs.
    equal((by_name["hundred"].get("held_workflows"), by_name["again"].get("held_workflows")), (100, 4096),
          "the workflows held at capture")
    # 18 rows are drawn of any long list, so the rows alone say nothing about it.
    equal(by_name["packages"].get("held_packages"), 2048, "the packages held at capture")
    equal(by_name["hundred"]["commands"], by_name["again"]["commands"], "100 and 4096 workflows cost the same")


def entry(box, app):
    home = box.home()
    r = box.run(home, app, "--help")
    equal((r.stdout, r.stderr), (b"usage: noko-app [--help]\n", b""), "--help")
    equal(list(home.iterdir()), [], "HOME after --help")


def run(driver, app, noko, directory):
    driver, app, noko = (Path(p).resolve() for p in (driver, app, noko))
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    parts = {
        "pixels": lambda: pixels(Box(directory, "pixels"), driver),
        "empty": lambda: empty_home(Box(directory, "empty"), driver),
        "legacy": lambda: legacy_registries(Box(directory, "legacy"), driver),
        "browse": lambda: browse_and_install(Box(directory, "browse"), driver, noko),
        "missing": lambda: missing_dependency(Box(directory, "missing"), driver, noko),
        "version": lambda: other_version(Box(directory, "version"), driver, noko),
        "damaged": lambda: damaged_neighbour(Box(directory, "damaged"), driver, noko),
        "busy": lambda: busy(Box(directory, "busy"), driver, noko),
        "entry": lambda: entry(Box(directory, "entry"), app),
        "records": lambda: records(Box(directory, "records"), driver),
        "session": lambda: require_sessions(require_contained(driver, "real", directory), [(30_000, True)]),
    }
    run_parts("app workflows", parts)


def main():
    mode, *args = sys.argv[1:]
    {"source": source, "run": run}[mode](*args)


if __name__ == "__main__":
    main()
