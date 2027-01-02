"""Watch route planning and observation checks for the coordinator's driver.

Planning has no filesystem writes or child execution. The public observer is
an explicit foreground callable for a planned command. This module has no
gate entry point and publishes no owner completion.
"""

from dataclasses import dataclass
import os
from pathlib import Path
import re
import subprocess
import sys

OWNER = Path(__file__).resolve().parent
sys.path.insert(0, str(OWNER.parent))
import proof_dispatch as dispatch
import check_modes
import native_tests
from watchproof import inventory as ledger


DELIVERY_TEST = "runhost.watchproof_delivery_witness"
REFILL_TEST = "runhost.watchproof_refill_witness"
TAKE_TEST = "runhost.watchproof_delivery_take_witness"
ITF_KEYS = {
    DELIVERY_TEST: "NOKO_WATCHPROOF_DELIVERY_ITF",
    REFILL_TEST: "NOKO_WATCHPROOF_REFILL_ITF",
    TAKE_TEST: "NOKO_WATCHPROOF_DELIVERY_TAKE_ITF",
}
PUBLIC_LINE = "watchproof public Delivery checked"
PUBLIC_CHILD = (
    "import sys; from pathlib import Path; "
    "sys.path.insert(0, sys.argv[1]); from watchproof.check import observe_public; "
    "observe_public(sys.argv[2], *(Path(arg) for arg in sys.argv[3:]))"
)
TIMEOUT = 180
RUNHOST_FIXTURES = (
    "watchproof_darwin_test.odin",
    "watchproof_delivery_darwin_test.odin",
    "watchproof_refill_limits_darwin_test.odin",
    "watchproof_refill_replay_darwin_test.odin",
)
FULL_DELIVERY_FIXTURES = (
    "watchproof_delivery_replay_darwin_test.odin",
    "watchproof_delivery_observe_darwin_test.odin",
)


@dataclass(frozen=True)
class Route:
    checkout: Path
    directory: Path  # Future Dispatch root, owned by the coordinator.
    fixture: Path  # Fresh private cwd containing home, tmp/scratch and public.
    python: Path
    public: Path
    runhost: Path
    mode: str
    seeded_take: tuple[str, ...] | None  # Independently reviewed seeded selection.


@dataclass(frozen=True)
class Plan:
    producers: tuple[dispatch.Producer, ...]
    commands: tuple[dispatch.Command, ...]
    mutations: tuple[tuple[str, str, str], ...]


def require(condition, message):
    if not condition:
        raise dispatch.Rejected(message)


def _path(path):
    require(isinstance(path, Path) and path.is_absolute() and ".." not in path.parts,
            f"expected absolute Watch path: {path}")


def _lane_names(producer):
    return tuple(case[0] for case in dispatch._trace_plan(producer)[2])


def make_plan(route: Route) -> Plan:
    """Construct frozen Dispatch values, including one public call per Delivery path."""
    for path in (route.checkout, route.directory, route.fixture, route.python, route.public, route.runhost):
        _path(path)
    require(route.mode in check_modes.select(("none", "speed")), "invalid Watch mode")
    require(len({route.public, route.runhost, route.python}) == 3, "reused Watch executable")
    require(not route.fixture.is_relative_to(route.directory) and not route.directory.is_relative_to(route.fixture),
            "Watch fixtures and Dispatch products require separate roots")
    producers = ledger.producers()
    seeded = _lane_names(next(p for p in producers if p.label == "delivery-sim"))
    require(route.seeded_take is not None, "missing independently reviewed Delivery seeded Take selection")
    require(type(route.seeded_take) is tuple and
            route.seeded_take == tuple(name for name in seeded if name in route.seeded_take),
            "unknown, duplicate or misordered Delivery seeded Take selection")
    tmp = route.fixture / "tmp"
    env = (
        ("HOME", str(route.fixture / "home")), ("TMPDIR", str(tmp)),
        ("TMP", str(tmp)), ("TEMP", str(tmp)), ("PATH", os.defpath),
        ("LC_ALL", "C"), ("NO_COLOR", "1"), ("OTEL_SDK_DISABLED", "true"),
        ("NOKO_WATCHPROOF_SCRATCH", str(tmp / "scratch")),
        ("NOKO_WATCHPROOF_PYTHON", str(route.python)),
    )

    def native(label, tests, path=None, products=()):
        selection = "-tests:" + ",".join(tests)
        variables = ((ITF_KEYS[tests[0]], str(path)),) if path is not None else ()
        return dispatch.Command(label, (str(route.runhost), selection), route.fixture, env + variables,
                                (route.runhost, route.python), TIMEOUT, products=products,
                                mode=route.mode, tests=tests)

    commands = [
        native("original-static", ledger.ORIGINAL_TESTS),
        native("added-static", ledger.ADDED_TESTS),
    ]
    for producer in producers:
        if producer.traces is None:
            continue
        lane = producer.label
        delivery = lane.startswith("delivery-")
        take = (tuple(f"{name}.itf.json" for name in ledger.DIRECTED_TAKE)
                if lane == "delivery-named" else route.seeded_take if lane == "delivery-sim" else ())
        for name in _lane_names(producer):
            path = route.directory / "products" / lane / name
            products = (dispatch.Use(lane, (name,)),)
            identity = f"{lane}-{name.removesuffix('.itf.json')}"
            if delivery:
                label = f"public-{identity}"
                receipt = route.fixture / "public" / f"{label}.json"
                adapter = route.checkout / "tests/watchproof"
                argv = (str(route.python), "-IB", "-c", PUBLIC_CHILD, str(adapter.parent), route.mode,
                        str(route.public), str(path), str(receipt))
                inputs = (route.public, adapter / "check.py", adapter / "inventory.py")
                commands.append(dispatch.Command(label, argv, route.fixture, env, inputs, TIMEOUT,
                                                 products=products, outputs=(receipt,), mode=route.mode,
                                                 select=re.escape(PUBLIC_LINE), lines=(PUBLIC_LINE,)))
            test = DELIVERY_TEST if delivery else REFILL_TEST
            commands.append(native(f"private-{identity}", (test,), path, products))
            if name in take:
                commands.append(native(f"take-{identity}", (TAKE_TEST,), path, products))
    return Plan(producers, tuple(commands), ledger.MUTATION_CONSUMERS)


def validate_plan(route: Route, candidate: Plan):
    """Compare the whole plan. Shared Dispatch alone allows either Delivery call to be omitted."""
    expected = make_plan(route)
    require(type(candidate) is Plan, "invalid Watch plan")
    require(candidate.producers == expected.producers, "Watch producer inventory or recipe changed")
    require(candidate.mutations == expected.mutations, "Watch mutation inventory changed")
    require(type(candidate.commands) is tuple, "mutable Watch command roster")
    for position, (want, got) in enumerate(zip(expected.commands, candidate.commands)):
        require(want == got, f"Watch command {position} changed: expected {want.label}, got {got!r}")
        require(type(got.exit) is int and type(got.unfiltered) is bool,
                f"Watch command has an invalid verdict type: {want.label}")
    if len(candidate.commands) < len(expected.commands):
        raise dispatch.Rejected(f"missing Watch command: {expected.commands[len(candidate.commands)].label}")
    require(len(candidate.commands) == len(expected.commands), "unexpected extra Watch command")
    # Reconcile the required calls against the source inventory independently
    # of the producer filename expansion and the command builder.
    roster = ["original-static", "added-static"]
    directed_take = set(ledger.DIRECTED_TAKE)
    seeded_take = {name.removesuffix(".itf.json") for name in route.seeded_take}
    seeded = tuple(str(index) for index in range(ledger.TRACE_COUNT))
    for lane, names in (
        ("delivery-named", tuple(name for name, _ in ledger.DELIVERY)),
        ("delivery-sim", seeded),
        ("refill-named", tuple(name for name, _ in ledger.REFILL)),
        ("refill-sim", seeded),
    ):
        for name in names:
            identity = f"{lane}-{name}"
            if lane.startswith("delivery-"):
                roster.append(f"public-{identity}")
            roster.append(f"private-{identity}")
            if ((lane == "delivery-named" and name in directed_take)
                    or (lane == "delivery-sim" and name in seeded_take)):
                roster.append(f"take-{identity}")
    require(tuple(command.label for command in candidate.commands) == tuple(roster),
            "Watch commands do not match the independent Delivery/Refill call roster")


def check_take_lane(route: Route, lane: str):
    """Check the reviewed selection against a complete produced Delivery lane.

    Inspect only action kind through the take probe's defined retirement
    boundary. Both full Delivery consumers still use the entire trace.
    """
    require(lane in ("delivery-named", "delivery-sim"), f"not a Delivery lane: {lane}")
    producer = next(p for p in ledger.producers() if p.label == lane)
    _, source, cases = dispatch._trace_plan(producer)
    directory = route.directory / "products" / lane
    dispatch._directory(directory, _lane_names(producer))
    observed = []
    for name, run, low, high in cases:
        path = directory / name
        _, data = dispatch._read(path, data=True, private=True, limit=producer.traces.max_bytes)
        dispatch._trace(data, source, run, producer.traces.variables, low, high)
        take = False
        for row in dispatch._decode(data)["states"]:
            action = row["inp"]
            require(type(action) is dict and type(action.get("op")) is str, f"missing action kind: {path}")
            if action["op"] == "Nudge_Result":
                break
            if action["op"] == "Take":
                take = True
        if take:
            observed.append(name)
    expected = (tuple(f"{name}.itf.json" for name in ledger.DIRECTED_TAKE)
                if lane == "delivery-named" else route.seeded_take)
    require(expected is not None, "missing independently reviewed Delivery seeded Take selection")
    require(tuple(observed) == expected, f"Take selection differs: expected {expected}, observed {tuple(observed)}")


def _seal(path):
    try:
        return dispatch._resolved(path)
    except (OSError, dispatch.Rejected) as error:
        raise dispatch.Rejected(f"missing or changed Watch input: {dispatch._operand(path)}") from error


def native_preflight(route: Route):
    """Validate the private execution paths and require the full Delivery witness."""
    dispatch._directory(route.fixture, ("home", "tmp", "public"))
    dispatch._directory(route.fixture / "tmp", ("scratch",))
    for directory in (route.fixture / "home", route.fixture / "tmp/scratch", route.fixture / "public"):
        dispatch._directory(directory, ())
    dispatch._canonical(route.python)
    require(os.access(route.python, os.X_OK)
            and route.python != Path("/usr/bin/python3")
            and not route.python.is_relative_to("/Library/Developer/CommandLineTools")
            and not route.python.is_relative_to("/Applications/Xcode"),
            f"expected resolved project Python: {route.python}")
    fixtures = tuple(route.checkout / "odin/runhost" / name for name in FULL_DELIVERY_FIXTURES)
    require(all(path.is_file() for path in fixtures),
            f"missing full Delivery witness {DELIVERY_TEST}: "
            + ", ".join(str(path) for path in fixtures if not path.is_file()))
    declaration = r"(?m)^\s*watchproof_delivery_witness\s*::\s*proc\b"
    require(re.search(declaration, fixtures[0].read_text()) is not None,
            f"missing full Delivery witness {DELIVERY_TEST} in {fixtures[0]}")


def seal_build(checkout: Path, graph: dispatch.Input, binary: dispatch.Input, *, consumer: str,
               link_inputs: tuple[dispatch.Input, ...]):
    """Seal a retained compiler graph, binary and independently captured link inputs."""
    require(consumer in ("public", "runhost"), f"unknown Watch build consumer: {consumer}")
    require(isinstance(graph, dispatch.Input) and isinstance(binary, dispatch.Input),
            "missing independently pinned Watch binary or dependency graph")
    require(type(link_inputs) is tuple and all(isinstance(item, dispatch.Input) for item in link_inputs),
            "missing independently pinned Watch link inputs")
    sqlite = checkout / ledger.SQLITE
    _seal(sqlite)  # Exists at the actual foreign import even when an old archive is present.
    require(sqlite in {item.path for item in link_inputs}, f"missing linked SQLite archive in capture: {sqlite}")
    graph_record = _seal(graph)
    raw = dispatch._intact(graph_record["file"], data=True)
    data = dispatch._decode(raw)
    require(type(data) is dict, f"invalid Watch dependency graph: {graph.path}")
    paths = set()
    for key in ("source_files", "load_files"):
        require(type(data.get(key)) is list, f"missing compiler dependency vector: {key}")
        for value in data[key]:
            require(type(value) is str and "\0" not in value, f"invalid compiler input: {value!r}")
            path = Path(value)
            _path(path)
            paths.add(path)
    required = (("tests/watchproof/replay/main.odin",) if consumer == "public" else
                tuple(f"odin/runhost/{name}" for name in (*RUNHOST_FIXTURES, *FULL_DELIVERY_FIXTURES)))
    for name in (*required, "tests/watchproof/witness/input.odin", "tests/watchproof/witness/plan.odin"):
        require(checkout / name in paths, f"missing {consumer} compiler input: {name}")
    return (graph_record, _seal(binary), *(_seal(item) for item in link_inputs),
            *(_seal(path) for path in sorted(paths)))


def revalidate_inputs(records):
    for record in records:
        item = Path(record["operand"])
        if record["pinned"]:
            item = dispatch.Input(item, record["file"]["sha256"])
        require(_seal(item) == record, f"changed Watch input: {item}")


def mutation_controls(checkout: Path):
    """Return the exact anchored edits and their planned consumers without applying them."""
    # Read the literals only. The helper's main would modify an isolated tree.
    import ast

    helper = dispatch.Input(checkout / "tests/watchproof/mutations.py", ledger.MUTATIONS_SHA256)
    data = dispatch._intact(_seal(helper)["file"], data=True)
    expressions = [node.value for node in ast.parse(data).body if isinstance(node, ast.Assign)
                   and any(isinstance(target, ast.Name) and target.id == "CONTROLS" for target in node.targets)]
    require(len(expressions) == 1, "missing pinned Watch mutation anchors")
    controls = ast.literal_eval(expressions[0])
    roster = tuple((name, entry[3], entry[4]) for name, entry in controls.items())
    require(roster == ledger.MUTATION_CONSUMERS, "Watch mutation consumers or first differences changed")
    return tuple(controls.items())


def mutation_verdict(control: str, phase: str, status: int, stdout: bytes, stderr: bytes,
                     *, trace: Path | None = None):
    """Judge an isolated baseline, mutant or restored consumer's captured exit and streams."""
    consumers = {name: (consumer, first) for name, consumer, first in ledger.MUTATION_CONSUMERS}
    require(control in consumers and phase in ("baseline", "mutant", "restored"),
            "unknown Watch mutation or phase")
    consumer, first = consumers[control]
    mutant = phase == "mutant"
    if control == "epoch-generation":
        require(isinstance(trace, Path) and trace.is_absolute() and trace.name == consumer,
                f"wrong mutation trace: {trace}")
        diagnostic = f"{trace} step 21 {first}\n".encode() if mutant else b""
        require(type(status) is int and status == int(mutant) and stdout == b"" and stderr == diagnostic,
                f"{control} {phase}: wrong public exit or first difference")
        return
    require(trace is None, f"{control} takes a static test selection")
    # The native runner and test diagnostics can use either stream. Match the
    # live assertion exactly so its repetition in the summary gives no credit.
    output = (stdout + b"\n" + stderr).decode()
    output = re.sub(r"\x1b\[[0-9;]*m", "", output)
    errors = re.findall(r"(?m)^\[ERROR\] --- (.*)$", output)
    procedure = consumer.removeprefix("runhost.") + "_case"
    site = rf"\[watchproof_darwin_test\.odin:[1-9][0-9]*:{re.escape(procedure)}\(\)\]"
    timestamp = r"\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\]"
    exact = (len(errors) == 1 and re.fullmatch(rf"{timestamp} {site} {re.escape(first)}", errors[0])
             if mutant else not errors)
    require(type(status) is int and exact,
            f"{control} {phase}: wrong native first difference")
    if mutant:
        native_tests.failed_only(consumer, status, output)
    else:
        native_tests.clean((consumer,), status, output)


def _public_inputs(binary, path):
    require(path.parent.name in ("delivery-named", "delivery-sim") and path.parent.parent.name == "products",
            f"public replay accepts Delivery paths only: {path}")
    producer = next(p for p in ledger.producers() if p.label == path.parent.name)
    _, source, cases = dispatch._trace_plan(producer)
    lengths = {name: (run, low, high) for name, run, low, high in cases}
    require(path.name in lengths, f"unknown Delivery product: {path}")
    run, low, high = lengths[path.name]
    mark, raw = dispatch._read(path, data=True, private=True, limit=producer.traces.max_bytes)
    dispatch._trace(raw, source, run, producer.traces.variables, low, high)
    return dispatch._describe(binary), mark


def _public_record(mode, binary, path, receipt, marks, status):
    require(mode in check_modes.given(("none", "speed")), f"invalid public Delivery receipt mode: {mode}")
    stdout = dispatch._describe(receipt.with_suffix(".stdout"), private=True, empty=True)
    stderr = dispatch._describe(receipt.with_suffix(".stderr"), private=True, empty=True)
    return {"argv": [str(binary), str(path)], "mode": mode, "exit": status,
            "binary": marks[0], "trace": marks[1], "stdout": stdout, "stderr": stderr}


def _silent(record):
    require(type(record["exit"]) is int and record["exit"] == 0,
            f"public Delivery exit {record['exit']}: {record['trace']['path']}")
    require(record["stdout"]["length"] == record["stderr"]["length"] == 0,
            f"public Delivery was not silent: {record['trace']['path']}")


def observe_public(mode: str, binary: Path, path: Path, receipt: Path):
    """Foreground callable for Dispatch. The parent owns the group and timeout."""
    require(mode in check_modes.given(("none", "speed")), f"invalid public Delivery command mode: {mode}")
    dispatch._directory(receipt.parent)
    outcome = receipt.with_suffix(".outcome")
    stdout, stderr = receipt.with_suffix(".stdout"), receipt.with_suffix(".stderr")
    for output in (receipt, outcome, stdout, stderr):
        require(not os.path.lexists(output), f"stale public observation: {output}")
    marks = _public_inputs(binary, path)
    with dispatch._open_new(stdout) as out, dispatch._open_new(stderr) as err:
        child = subprocess.run((str(binary), str(path)), stdin=subprocess.DEVNULL, stdout=out, stderr=err)
        dispatch._sync(out)
        dispatch._sync(err)
    record = _public_record(mode, binary, path, receipt, marks, child.returncode)
    dispatch._write(outcome, dispatch._json(record))
    _silent(record)
    require(_public_inputs(binary, path) == marks, f"public Delivery inputs changed: {path}")
    dispatch._write(receipt, dispatch._json(record))
    revalidate_public(mode, binary, path, receipt)
    print(PUBLIC_LINE, flush=True)


def revalidate_public(mode: str, binary: Path, path: Path, receipt: Path):
    """Reopen both journals and both records before accepting any public result."""
    dispatch._directory(receipt.parent)
    expected = _public_record(mode, binary, path, receipt, _public_inputs(binary, path), 0)
    _silent(expected)
    for path in (receipt, receipt.with_suffix(".outcome")):
        _, raw = dispatch._read(path, data=True, private=True, limit=64 * 1024)
        require(raw == dispatch._json(expected), f"public Delivery record changed: {path}")


def revalidate_public_plan(route: Route, plan: Plan):
    """Read back the exact public output tree for a completed Watch plan."""
    validate_plan(route, plan)
    calls = tuple(command.argv[-4:] for command in plan.commands if command.label.startswith("public-"))
    names = tuple(Path(receipt).with_suffix(suffix).name for _, _, _, receipt in calls
                  for suffix in (".json", ".outcome", ".stdout", ".stderr"))
    dispatch._directory(route.fixture / "public", names)
    for mode, binary, trace, receipt in calls:
        revalidate_public(mode, Path(binary), Path(trace), Path(receipt))
