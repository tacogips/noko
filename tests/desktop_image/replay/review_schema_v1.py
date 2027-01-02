"""Draft shape checks for already-decoded review data. See review-schema-v1.md."""
from pathlib import Path
import re
import sys

# Schema can be imported before the replay drivers bootstrap their paths.
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "scripts"))
try:
    import check_modes
finally:
    del sys.path[0]

MODEL = "specs/desktopimage.qnt"
VECTOR_SHA = "ace3c6d0bd20ba3d3331b0d9e7a24af50c6f79080343da782fb397d715e1ed99"
RECORDS = ("diagnostic", "profile", "builds", "rosters", "transcripts", "comparisons")
BUILD_TARGETS = ("replay", "desktopimageTests", "replayTests")
LANES = ("directed", "random")
ORIGINS = ("held", "current")
VARIABLES = ["input", "op", "reply", "requested", "s"]
REPLAY_PACKAGE = "/tests/desktop_image/replay"
IMAGE_PACKAGE = "/odin/desktopimage"
GUARD_SOURCE = IMAGE_PACKAGE + "/mutants_test.odin"
FORMAL_COMMANDS = {
    "directed": ("quint", "test", MODEL, "--backend", "rust", "--match", "_run$",
                 "--seed", "12345", "--out-itf", "{test}.itf.json"),
    "random": ("quint", "run", MODEL, "--backend", "rust", "--invariant", "safe",
               "--max-samples", "1000", "--max-steps", "80", "--seed", "12345",
               "--n-traces", "1000", "--out-itf", "{seq}.itf.json"),
}
REFUSALS = ("malformed-json", "duplicate-key", "trace.states row count", "trace.vars",
            "row.#meta.index", "requested", "row")
REFUTATIONS = ("outerFirst", "skipAppTicket", "reuseAppAcceptance", "hashBeforeStaple",
               "acceptForeignManifest", "publishAfterFailure")
LOWERING = ("image-pos1", "image-pos2", "image-cmp1", "image-negcmp1", "img-lowering",
            "imgcmp4", "imgvariant")
REPLAY_TESTS = (
    "main.complete_trace_includes_initial_refusal_and_successor",
    "main.every_coordinate_detects_divergence",
    "main.strict_itf_rejects_extra_duplicate_missing_and_mistyped_fields",
)
GUARD_TEST = "desktopimage.six_negative_controls_break_independent_claims"
# Order and values from odin/desktopimage/mutants_test.odin.
GUARDS = (
    ("Sign_Outer", "Absent", False, "mutant_outer_first", "observation_matches", "ordered_prefix"),
    ("Create_Dmg", "Absent", False, "mutant_skip_app_ticket", "observation_matches", "ordered_prefix"),
    ("Dmg_Accept", "A", False, "eligible", "mutant_reuse_app_acceptance", "distinct_submission_ids"),
    ("Measure_Final", "Signed_Image", False, "eligible", "mutant_hash_before_staple", "final_measurement"),
    ("Review_Approval", "B", False, "eligible", "mutant_accept_foreign_manifest", "matching_approval"),
    ("Move", "Absent", True, "mutant_publish_after_failure", "observation_matches", "ordered_prefix"),
)
# name, count operand, process exit, refusal site, row, divergence field
CONTROLS = (
    ("clean", "4", 0, None, None, None),
    ("drop-row-3", "4", 2, "trace.states row count", None, None),
    ("valid-short-prefix", "4", 2, "trace.states row count", None, None),
    ("extra-row", "4", 2, "trace.states row count", None, None),
    ("leading-zero-count", "04", 2, "invalid expected row count", None, None),
    ("zero-count", "0", 2, "invalid expected row count", None, None),
    ("over-cap-count", "82", 2, "invalid expected row count", None, None),
    ("malformed-json", "4", 2, "malformed-json", None, None),
    ("duplicate-key", "4", 2, "duplicate-key", None, None),
    ("wrong-vars", "4", 2, "trace.vars", None, None),
    ("wrong-index", "4", 2, "row.#meta.index", 2, None),
    ("noncanonical-bigint", "4", 2, "requested", 2, None),
    ("over-cap-bigint", "4", 2, "requested", 2, None),
    ("unknown-row-field", "4", 2, "row", 2, None),
    ("invalid-operand", "4", 2, "invalid operation or operands", 2, None),
    ("init-op", "4", 1, None, 0, "op"),
    ("init-reply", "4", 1, None, 0, "reply"),
    ("init-input", "4", 1, None, 0, "input.observed"),
    ("init-state", "4", 1, None, 0, "s.origStage"),
    ("refused-request", "4", 1, None, 2, "requested"),
    ("first-of-two", "4", 1, None, 2, "requested"),
)

MAX_INTEGER = (1 << 63) - 1
MAX_LOG = 16 * 1024 * 1024
MAX_TIMESTAMP = 8_640_000_000_000_000
# The zone character class excludes ASCII "(" and ")".
DESCRIPTION = re.compile(
    r"Created by Quint on (?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) "
    r"(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) "
    r"(?:0[1-9]|[12][0-9]|3[01]) [0-9]{4} "
    r"(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] "
    r"GMT[+-](?:[01][0-9]|2[0-3])[0-5][0-9] \([ -'*-~]+\)"
)
EMPTY_SHA = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


class InvalidSchema(ValueError):
    pass


def require(condition, at):
    if not condition:
        raise InvalidSchema(at)


def fields(value, names, at):
    require(type(value) is dict and value.keys() == set(names), at)


def literal(value, expected, at):
    require(type(value) is type(expected) and value == expected, at)


def integer(value, low, high, at):
    require(type(value) is int and low <= value <= high, at)


def number_token(token):
    """The integer decoder hook. Float and constant hooks must reject every token."""
    require(re.fullmatch(r"(?:0|-?[1-9][0-9]{0,18})", token), "noncanonical number")
    value = int(token)
    integer(value, -MAX_INTEGER - 1, MAX_INTEGER, "number outside signed 64-bit range")
    return value


def text(value, at, cap=4096):
    require(type(value) is str and 0 < len(value) <= cap
            and not re.search(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]", value), at)


def absolute(value, at):
    text(value, at)
    require(value.startswith("/") and all(part not in ("", ".", "..")
                                          for part in value[1:].split("/")), at)


def hex_string(value, size, at):
    require(type(value) is str and re.fullmatch(rf"[0-9a-f]{{{size}}}", value), at)


def input_ref(value, at, *, stream=False):
    keys = ("path", "sha256", "length") if stream else ("path", "sha256")
    fields(value, keys, at)
    absolute(value["path"], f"{at}.path")
    hex_string(value["sha256"], 64, f"{at}.sha256")
    if stream:
        integer(value["length"], 0, MAX_LOG, f"{at}.length")
        require((value["length"] == 0) == (value["sha256"] == EMPTY_SHA), f"{at}: empty stream identity")


def array(value, low, high, at):
    require(type(value) is list and low <= len(value) <= high, at)


def literals(rows, keys, expected, at):
    array(rows, len(expected), len(expected), at)
    for index, (row, wanted) in enumerate(zip(rows, expected)):
        fields(row, keys, f"{at}[{index}]")
        for key, item in zip(keys, wanted):
            literal(row[key], item, f"{at}[{index}].{key}")


class Pins:
    """Check consistent path/digest pins across the supplied records."""
    def __init__(self):
        self.by_path = {}
        self.lengths = {}
        self.absent = set()

    def add(self, value, at, *, stream=False):
        input_ref(value, at, stream=stream)
        path, sha = value["path"], value["sha256"]
        require(self.by_path.setdefault(path, sha) == sha, f"{at}: conflicting pin for {path}")
        if stream:
            length = value["length"]
            require(self.lengths.setdefault(path, length) == length, f"{at}: conflicting length for {path}")

    def group(self, values, at, *, minimum=0):
        array(values, minimum, 4096, at)
        for index, value in enumerate(values):
            self.add(value, f"{at}[{index}]")
        paths = [item["path"] for item in values]
        require(len(set(paths)) == len(paths), f"{at}: repeated path")
        return set(paths)


def launch(value, lane, pins, at):
    fields(value, ("executable", "argv", "cwd", "environmentSha256", "attemptTimeoutSeconds",
                   "exit", "stdout", "stderr"), at)
    pins.add(value["executable"], f"{at}.executable")
    absolute(value["cwd"], f"{at}.cwd")
    command = FORMAL_COMMANDS[lane]
    argv = value["argv"]
    argc = 5 + len(command)
    array(argv, argc, argc, f"{at}.argv")
    for arg in argv:
        text(arg, f"{at}.argv")
    literal(argv[0], value["executable"]["path"], f"{at}.argv[0]")
    literal(argv[1:4], ["-B", value["cwd"] + "/scripts/migration/formal.py", "--reason"],
            f"{at}.argv: wrapper")
    require(re.fullmatch(r"formal-origin:[0-9a-f]{32}", argv[4]), f"{at}.argv: invocation reason")
    literal(argv[5:-1], list(command[:-1]), f"{at}.argv: {lane} producer command")
    absolute(argv[-1], f"{at}.argv: output template path")
    require(argv[-1].endswith("/" + command[-1]), f"{at}.argv: output template name")
    hex_string(value["environmentSha256"], 64, f"{at}.environmentSha256")
    literal(value["attemptTimeoutSeconds"], 180, f"{at}.attemptTimeoutSeconds")
    integer(value["exit"], 0, 255, f"{at}.exit")
    pins.add(value["stdout"], f"{at}.stdout", stream=True)
    pins.add(value["stderr"], f"{at}.stderr", stream=True)
    require(len({value[key]["path"] for key in ("executable", "stdout", "stderr")}) == 3,
            f"{at}: reused stream or executable path")


def diagnostic(value, modes, pins):
    # The existing ten-field review, still subject to check.load_review.
    fields(value, ("version", "revision", "vectorSha256", "archive", "custody", "source",
                   "refusal", "compiler", "toolFiles", "dependencies"), "diagnostic")
    literal(value["vectorSha256"], VECTOR_SHA, "diagnostic.vectorSha256")
    for key in ("archive", "custody", "compiler"):
        absolute(value[key], f"diagnostic.{key}")
    source = value["source"]
    fields(source, LANES, "diagnostic.source")
    literal(source["random"], MODEL, "diagnostic.source.random")
    require(type(source["directed"]) is str and source["directed"] in
            (MODEL, MODEL + "::{test}", MODEL + " {test}"), "diagnostic.source.directed")
    fields(value["refusal"], REFUSALS, "diagnostic.refusal")
    for key, message in value["refusal"].items():
        text(message, f"diagnostic.refusal.{key}")
    pin_map(value["toolFiles"], pins, "diagnostic.toolFiles")
    require(value["compiler"] in value["toolFiles"], "diagnostic.compiler pin")
    fields(value["dependencies"], modes, "diagnostic.dependencies")
    for mode in modes:
        dependencies(value["dependencies"][mode], pins, f"diagnostic.dependencies.{mode}")


def pin_map(values, pins, at, minimum=1):
    require(type(values) is dict and minimum <= len(values) <= 4096, at)
    for path, sha in values.items():
        pins.add({"path": path, "sha256": sha}, at)


def dependencies(value, pins, at):
    fields(value, ("source_files", "load_files"), at)
    pin_map(value["source_files"], pins, f"{at}.source_files")
    pin_map(value["load_files"], pins, f"{at}.load_files", minimum=0)


def metadata_value(value, at, depth=0):
    require(depth <= 16, at)
    if value is None or type(value) is bool:
        return
    if type(value) is int:
        integer(value, -MAX_INTEGER - 1, MAX_INTEGER, at)
    elif type(value) is list:
        array(value, 0, 256, at)
        for item in value:
            metadata_value(item, at, depth + 1)
    elif type(value) is dict:
        require(len(value) <= 256, at)
        for key, item in value.items():
            text(key, at, 256)
            metadata_value(item, at, depth + 1)
    else:
        if type(value) is not str or value:
            text(value, at)


def generated_value(key, value, at):
    if key == "timestamp":
        integer(value, 1, MAX_TIMESTAMP, at)
    else:
        text(value, at, 128)
        require(DESCRIPTION.fullmatch(value), at)


def same_metadata(value, expected, at):
    require(type(value) is type(expected), at)
    if type(expected) is dict:
        fields(value, expected, at)
        for key, item in expected.items():
            same_metadata(value[key], item, f"{at}.{key}")
    elif type(expected) is list:
        array(value, len(expected), len(expected), at)
        for index, (item, wanted) in enumerate(zip(value, expected)):
            same_metadata(item, wanted, f"{at}[{index}]")
    else:
        literal(value, expected, at)


def trace_metadata(record, meta, *, run, actual_sha256, expected_sha256):
    """Check metadata against a validated lane and the caller's per-file origin pin."""
    hex_string(expected_sha256, 64, "trace pin")
    literal(actual_sha256, expected_sha256, "trace hash differs from its origin pin")
    stable, generated = record["metadata"], record["generated"]
    fields(meta, stable.keys() | generated.keys(), "trace.#meta")
    for key, expected in stable.items():
        if key == "source" and "{test}" in expected:
            text(run, "trace declaration")
            expected = expected.replace("{test}", run, 1)
        same_metadata(meta[key], expected, f"trace.#meta.{key}")
    for key in generated:
        generated_value(key, meta[key], f"trace.#meta.{key}")


def profile(value, review, pins):
    literal(value["variables"], VARIABLES, "profile.variables")
    versions = value["versions"]
    fields(versions, ORIGINS, "profile.versions")
    for origin, tools in versions.items():
        fields(tools, ("raven", "quint", "evaluator"), f"profile.versions.{origin}")
        for tool, version in tools.items():
            if origin == "held" and tool in ("quint", "evaluator") and version is None:
                continue
            text(version, f"profile.versions.{origin}.{tool}")
    fields(value["lanes"], LANES, "profile.lanes")
    samples = set()
    for lane, record in value["lanes"].items():
        at = f"profile.lanes.{lane}"
        fields(record, ("metadata", "generated", "heldSample", "currentSample"), at)
        meta = record["metadata"]
        require(type(meta) is dict and {"format", "status", "source"} <= meta.keys(), f"{at}.metadata")
        metadata_value(meta, f"{at}.metadata")
        literal(meta["format"], "ITF", f"{at}.metadata.format")
        literal(meta["status"], "ok", f"{at}.metadata.status")
        literal(meta["source"], review["source"][lane], f"{at}.metadata.source")
        generated = record["generated"]
        require(type(generated) is dict and generated.keys() <= {"timestamp", "description"}
                and not generated.keys() & meta.keys(), f"{at}.generated")
        for sample in ("heldSample", "currentSample"):
            pins.add(record[sample], f"{at}.{sample}")
            path = record[sample]["path"]
            require(path not in samples, f"{at}.{sample}: reused sample path")
            samples.add(path)
        for key, observed in generated.items():
            fields(observed, ORIGINS, f"{at}.generated.{key}")
            for origin, example in observed.items():
                generated_value(key, example, f"{at}.generated.{key}.{origin}")
            if record["heldSample"]["sha256"] == record["currentSample"]["sha256"]:
                literal(observed["held"], observed["current"], f"{at}.generated.{key}: same sample bytes")


def builds(value, modes, review, guard, pins):
    pins.add(value["compiler"], "builds.compiler")
    literal(value["compiler"]["path"], review["compiler"], "builds.compiler.path")
    require(value["compiler"]["path"].endswith("/odin"), "builds.compiler.path")
    version = value["compilerVersion"]
    require(type(version) is str and re.fullmatch(r"dev-[0-9]{4}-[0-9]{2}", version),
            "builds.compilerVersion")
    paths = pins.group(value["toolchain"], "builds.toolchain", minimum=1)
    require(paths >= review["toolFiles"].keys(), "builds.toolchain roster")
    checkout = guard["path"].removesuffix(GUARD_SOURCE)
    require(checkout and checkout != guard["path"], "rosters.guardSource.path")
    replay_sources = tuple(REPLAY_PACKAGE + "/" + file for file in
                           ("main.odin", "wire.odin", "compare.odin"))
    required_sources = {
        "replay": replay_sources,
        "desktopimageTests": (GUARD_SOURCE, IMAGE_PACKAGE + "/transition.odin",
                              IMAGE_PACKAGE + "/types.odin"),
        "replayTests": (*replay_sources, REPLAY_PACKAGE + "/replay_test.odin"),
    }
    fields(value["byMode"], modes, "builds.byMode")
    for mode, targets in value["byMode"].items():
        fields(targets, BUILD_TARGETS, f"builds.{mode}")
        for target, record in targets.items():
            at = f"builds.{mode}.{target}"
            fields(record, ("dependencies", "link"), at)
            dependencies(record["dependencies"], pins, f"{at}.dependencies")
            sources = record["dependencies"]["source_files"]
            require(sources.keys() >= {checkout + path for path in required_sources[target]},
                    f"{at}: missing package source")
            if target == "replay":
                literal(record["dependencies"], review["dependencies"][mode], f"{at}.dependencies")
                require(not any(path.startswith((checkout + IMAGE_PACKAGE + "/",
                                                 checkout + REPLAY_PACKAGE + "/"))
                                and path.endswith("_test.odin") for path in sources),
                        f"{at}: test source in runtime closure")
            elif target == "desktopimageTests":
                require(not any(path.startswith(checkout + REPLAY_PACKAGE + "/") for path in sources),
                        f"{at}: replay package source")
            link(record["link"], paths, pins, f"{at}.link")


def path_list(values, at, minimum=0):
    array(values, minimum, 4096, at)
    for value in values:
        absolute(value, at)
    paths = set(values)
    require(len(paths) == len(values), f"{at}: repeated path")
    return paths


def link(value, toolchain, pins, at):
    fields(value, ("linker", "sdkAliases", "librarySearch", "absent", "objects", "inputs"), at)
    pins.add(value["linker"], f"{at}.linker")
    require(value["linker"]["path"] in toolchain, f"{at}.linker")
    aliases = value["sdkAliases"]
    require(type(aliases) is dict and 1 <= len(aliases) <= 4096, f"{at}.sdkAliases")
    for alias, target in aliases.items():
        absolute(alias, f"{at}.sdkAliases")
        absolute(target, f"{at}.sdkAliases")
        require(alias != target, f"{at}.sdkAliases")
    require(not aliases.keys() & aliases.values(), f"{at}: SDK targets must be physical")
    path_list(value["librarySearch"], f"{at}.librarySearch", minimum=1)
    absent = path_list(value["absent"], f"{at}.absent")
    # Build outputs are identified by their paths relative to the private build slot.
    objects = value["objects"]
    array(objects, 1, 4096, f"{at}.objects")
    for name in objects:
        text(name, f"{at}.objects")
        require(all(part not in ("", ".", "..") for part in name.split("/")),
                f"{at}.objects")
    require(len(set(objects)) == len(objects), f"{at}.objects: repeated object")
    inputs = pins.group(value["inputs"], f"{at}.inputs", minimum=1)
    require(not absent & (toolchain | inputs | aliases.keys() | set(aliases.values())),
            f"{at}: selected path marked absent")
    pins.absent.update(absent)


def rosters(value, modes, pins):
    pins.add(value["guardSource"], "rosters.guardSource")
    pins.add(value["probeSource"], "rosters.probeSource")
    pins.add(value["probeFixture"], "rosters.probeFixture")
    literals(value["guards"], ("effect", "observation", "afterFailure", "admit", "match", "claim"),
             GUARDS, "rosters.guards")
    literals(value["controls"], ("name", "count", "exit", "site", "row", "field"),
             CONTROLS, "rosters.controls")
    fields(value["byMode"], modes, "rosters.byMode")
    for mode, roster in value["byMode"].items():
        fields(roster, ("desktopimage", "replay"), f"rosters.{mode}")
        names = roster["desktopimage"]
        array(names, 1, 4096, f"rosters.{mode}.desktopimage")
        require(all(type(name) is str and re.fullmatch(r"desktopimage\.[A-Za-z_][A-Za-z_0-9]*", name)
                    for name in names) and len(names) == len(set(names)) and GUARD_TEST in names,
                f"rosters.{mode}.desktopimage")
        replay = roster["replay"]
        array(replay, len(REPLAY_TESTS), len(REPLAY_TESTS), f"rosters.{mode}.replay")
        require(all(type(name) is str for name in replay) and set(replay) == set(REPLAY_TESTS),
                f"rosters.{mode}.replay")


def transcripts(value, pins):
    literal(value["model"], MODEL, "transcripts.model")
    fields(value["samples"], LANES, "transcripts.samples")
    for lane, sample in value["samples"].items():
        at = f"transcripts.samples.{lane}"
        fields(sample, ("originKey", "origin", "launch"), at)
        hex_string(sample["originKey"], 64, f"{at}.originKey")
        pins.add(sample["origin"], f"{at}.origin")
        launch(sample["launch"], lane, pins, f"{at}.launch")
        literal(sample["launch"]["exit"], 0, f"{at}.launch.exit")
        require(sample["launch"]["stdout"]["length"] > 0, f"{at}.launch.stdout")


def comparisons(value, pins):
    pins.add(value["historicalAlias"], "comparisons.historicalAlias")
    pins.add(value["grouped"], "comparisons.grouped")
    fields(value["lowering"], LOWERING, "comparisons.lowering")
    for label, record in value["lowering"].items():
        pins.add(record, f"comparisons.lowering.{label}")
    fields(value["originals"], ("check", "safe", *REFUTATIONS), "comparisons.originals")
    for label, record in value["originals"].items():
        at = f"comparisons.originals.{label}"
        fields(record, ("originKey", "origin", "record"), at)
        hex_string(record["originKey"], 64, f"{at}.originKey")
        pins.add(record["origin"], f"{at}.origin")
        pins.add(record["record"], f"{at}.record")


def validate(index, records, *, modes):
    """Check the draft shapes and joins without resolving paths or opening files."""
    require(modes in (("none",), check_modes.given(("none", "speed"))), "selected modes")
    fields(index, ("version", "revision", "raven", "modes", *RECORDS), "index")
    literal(index["version"], 1, "index.version")
    hex_string(index["revision"], 40, "index.revision")
    hex_string(index["raven"], 40, "index.raven")
    literal(index["modes"], list(modes), "index.modes")
    fields(records, RECORDS, "records")
    pins = Pins()
    for name in RECORDS:
        pins.add(index[name], f"index.{name}")
    require(len(pins.by_path) == len(RECORDS), "index: repeated subordinate path")

    for name, keys in {
        "diagnostic": ("vectorSha256", "archive", "custody", "source", "refusal", "compiler",
                       "toolFiles", "dependencies"),
        "profile": ("variables", "versions", "lanes"),
        "builds": ("compiler", "compilerVersion", "toolchain", "byMode"),
        "rosters": ("guardSource", "probeSource", "probeFixture", "guards", "controls", "byMode"),
        "transcripts": ("model", "samples"),
        "comparisons": ("historicalAlias", "grouped", "lowering", "originals"),
    }.items():
        record = records[name]
        identity = ("version", "revision") if name == "diagnostic" else ("version", "revision", "raven")
        fields(record, (*identity, *keys), name)
        for key in identity:
            literal(record[key], index[key], f"{name}.{key}")

    review = records["diagnostic"]
    diagnostic(review, modes, pins)
    profile(records["profile"], review, pins)
    rosters(records["rosters"], modes, pins)
    builds(records["builds"], modes, review, records["rosters"]["guardSource"], pins)
    transcripts(records["transcripts"], pins)
    comparisons(records["comparisons"], pins)
    require(not pins.absent & pins.by_path.keys(), "pinned path marked absent")
