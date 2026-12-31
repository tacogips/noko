"""Validate Raven selections and attach executed origins to native parts."""
from collections import Counter
from contextlib import ExitStack
from dataclasses import dataclass
import os
from pathlib import Path
import re
import shlex
import shutil
import sys
import tempfile
import time
import tomllib

import formal_evidence as evidence
from formal_gates import GROUPS, MODELS


LIST_TOTAL = re.compile(r"raven verify: (\d+) parts?, (\d+) skipped, (\d+) unresolved")
RUN_TOTAL = re.compile(r"raven verify: (\d+) passed, (\d+) failed, (\d+) blocked, "
                       r"(\d+) unresolved, (\d+) skipped(?:, (\d+) ran, (\d+) reused)?")
REUSE_TOTAL = re.compile(r"(?:raven verify: )?(\d+) ran, (\d+) reused")
SIMULATION = re.compile(r'note: \d+ models? (?:was|were) simulated only; "verify" in raven\.json adds a model checker')
PART = re.compile(r"(proof|definitions|model|replay|build|bindings|codegen|extract|extraction|vectors|setup|tool) +(.+)")
TIME = re.compile(r" \((?:\d+(?:\.\d+)? s|reused)\)$")
HIT = re.compile(r" (?:\[(?:reuse|reused)\]|\((?:reuse|reused|would reuse)\))$")
MISS = re.compile(r" +(cannot be reused|would run)(?:: .+)?$")
SKIPPED = re.compile(r"skipped +(.+?): (.+)")
SEARCH = re.compile(r"\b(?:tlc|apalache|java|veil|refute|check)\b", re.I)
LEAN = {"proof", "definitions", "bindings"}
ODIN = {"build", "replay", "extract", "extraction", "vectors"}


@dataclass(frozen=True)
class Part:
    kind: str
    path: str
    detail: str = ""

    @property
    def label(self):
        return self.kind + " " + self.path + self.detail


@dataclass
class Plan:
    parts: dict
    skipped: dict
    hits: set

    def inventory(self):
        return {"parts": sorted(self.parts), "skipped": dict(sorted(self.skipped.items()))}


def path_name(path):
    operand = Path(path)
    if operand.is_absolute() or ".." in operand.parts or path != operand.as_posix() or path.startswith("-"):
        raise ValueError(f"unsupported Raven operand: {path}")
    return path


def words_without_modes(flags):
    if not isinstance(flags, list) or not all(isinstance(flag, str) for flag in flags):
        raise ValueError("expected an array of Odin flags")
    if any(flag.startswith("-o:") for flag in flags):
        raise ValueError("Raven builds already supply -o:none")
    return flags


def config_at(root, required):
    path = root / "raven.json"
    if not path.exists() and not required:
        return {"version": 1}
    config = evidence.read(path)
    if type(config.get("version")) is not int or config["version"] != 1:
        raise ValueError("expected Noko raven.json version 1")
    for path, choices in config.get("models", {}).items():
        path_name(path)
        variants = choices if isinstance(choices, list) else [choices]
        if not variants or any(not isinstance(v, dict) or {"verify", "refute", "engine"} & v.keys() for v in variants):
            raise ValueError(f"only simulation and named runs are admitted in models.{path}")
    words_without_modes(shlex.split(os.environ.get("RAVEN_ODIN_FLAGS", "")))
    words_without_modes(config.get("odin_flags", []))
    for path, replay in config.get("replays", {}).items():
        path_name(path)
        words_without_modes(replay.get("flags", []))
    return config


def parse_part(line):
    match = PART.fullmatch(line)
    if not match:
        raise ValueError(f"unsupported Raven part: {line}")
    kind, body = match.groups()
    path, sep, detail = body.partition(" (")
    if sep and not detail.endswith(")"):
        raise ValueError(f"invalid Raven part label: {line}")
    if kind in {"tool", "setup"}:
        if SEARCH.search(body) or body not in {"quint", "worker", "init", "raven init --check"}:
            raise ValueError(f"unsupported Raven setup: {line}")
    return Part(kind, path_name(path), " (" + detail if sep else "")


def parse_list(log):
    parts, skipped, hits = {}, {}, set()
    totals = None
    for line in log.read_text().splitlines():
        if not line or SIMULATION.fullmatch(line):
            continue
        match = LIST_TOTAL.fullmatch(line)
        if match and totals is None:
            totals = tuple(map(int, match.groups()))
            continue
        match = SKIPPED.fullmatch(line)
        if match:
            path, reason = match.groups()
            if path in skipped:
                raise ValueError(f"duplicate Raven skip: {path}")
            skipped[path_name(path)] = reason
            continue
        hit = bool(HIT.search(line))
        part = parse_part(MISS.sub("", HIT.sub("", line)))
        if part.label in parts:
            raise ValueError(f"ambiguous Raven part label: {part.label}")
        parts[part.label] = part
        if hit:
            hits.add(part.label)
    if not parts or totals != (len(parts), len(skipped), 0):
        raise ValueError("empty, unresolved or inconsistent Raven selection")
    return Plan(parts, skipped, hits)


def parse_run(log, plan, fresh):
    passed, explicit_hits = set(), set()
    totals = counts = None
    for line in log.read_text().splitlines():
        if not line or SIMULATION.fullmatch(line):
            continue
        match = RUN_TOTAL.fullmatch(line)
        if match and totals is None:
            totals = tuple(map(int, match.groups()[:5]))
            if match[6] is not None:
                if counts is not None:
                    raise ValueError("duplicate Raven reuse totals")
                counts = (int(match[6]), int(match[7]))
            continue
        match = REUSE_TOTAL.fullmatch(line)
        if match and counts is None:
            counts = tuple(map(int, match.groups()))
            continue
        match = SKIPPED.fullmatch(line)
        if match and plan.skipped.get(match[1]) == match[2]:
            continue
        match = re.fullmatch(r"(ok|reuse|reused) +(.+)", line)
        if not match:
            raise ValueError(f"unsupported Raven execution record: {line}")
        body = match[2]
        reused = match[1] != "ok" or body.endswith(" (reused)") or bool(HIT.search(body))
        label = parse_part(TIME.sub("", HIT.sub("", body))).label
        if label in passed or label not in plan.parts:
            raise ValueError(f"duplicate or unexpected Raven verdict: {label}")
        passed.add(label)
        if reused:
            explicit_hits.add(label)
    if totals != (len(plan.parts), 0, 0, 0, len(plan.skipped)):
        raise ValueError("Raven did not pass every listed part")
    if counts is None:
        # The pinned CLI omits the ran/reused line when nothing was reused.
        if explicit_hits or passed != plan.parts.keys():
            raise ValueError("Raven execution counts are missing")
        counts = (len(passed), 0)
    ran, reused = counts
    if ran + reused != len(plan.parts) or (fresh and reused) or len(explicit_hits) > reused:
        raise ValueError("inconsistent Raven reuse counts")
    if passed == plan.parts.keys() and len(explicit_hits) == reused:
        return counts, explicit_hits, passed - explicit_hits
    if passed == plan.parts.keys() or (not explicit_hits and len(passed) == ran):
        # Aggregate-only counts cannot identify the executed origins.
        return counts, set(plan.parts), set()
    raise ValueError("incomplete Raven execution rows")


def under(path, selector):
    return selector == "." or path == selector or Path(path).is_relative_to(selector)


def same_plan(first, second):
    return first.inventory() == second.inventory()


def validate_plan(root, config, plan, requirements, selectors, parent=None):
    if parent is not None:
        if not plan.parts.keys() <= parent.parts.keys() or not plan.skipped.items() <= parent.skipped.items():
            raise ValueError("fresh repair expands outside the reviewed selection")
        for part in parent.parts.values():
            if any(under(part.path, selector) for selector in selectors) and part.label not in plan.parts:
                raise ValueError(f"fresh repair omitted sibling variant: {part.label}")
    elif selectors != (".",):
        for kind, path in requirements:
            if not any(part.kind == kind and part.path == path for part in plan.parts.values()):
                raise ValueError(f"missing required Raven part: {kind} {path}")
            if kind == "model" and path in MODELS:
                original = MODELS[path]
                defaults = {name: original[name] for name in ("main", "init", "step", "samples")}
                selected = config.get("models", {}).get(path, {})
                if (not isinstance(selected, dict) or {**defaults, **selected} != original
                        or not any(part.path == path and part.detail == " (simulate 1000x24)"
                                   for part in plan.parts.values())):
                    raise ValueError(f"Raven model settings differ from the original gate: {path}")
        # Scoped selection admits known local Lean module dependencies
        # and their configured extraction checks only.
        wanted = {path for _, path in requirements}
        imports = set()
        pending = list(wanted)
        while pending:
            path = pending.pop()
            if not path.endswith(".lean"):
                continue
            source = (root / path).read_text()
            modules = re.findall(r"(?m)^\s*(?:public\s+)?import\s+([\w.]+)", source)
            for module in modules:
                name = module.replace(".", "/") + ".lean"
                for dependency in plan.parts.values():
                    if dependency.kind in LEAN | {"extract", "extraction"} and (
                            dependency.path == name or dependency.path.endswith("/" + name)):
                        if dependency.path not in imports:
                            imports.add(dependency.path)
                            pending.append(dependency.path)
        rust_setup = any(kind == "model" for kind, _ in requirements)
        if any(part.path not in wanted | imports and not (rust_setup and part.kind == "tool" and part.path == "quint")
               for part in plan.parts.values()) or plan.skipped:
            raise ValueError("unexpected dependency or exclusion in scoped Raven selection")

    tasks_path = root / "mise.toml"
    tasks = tomllib.loads(tasks_path.read_text())["tasks"] if plan.skipped else {}
    for path, reason in plan.skipped.items():
        if config.get("skip", {}).get(path) != reason:
            raise ValueError(f"unreviewed Raven exclusion: {path}: {reason}")
        owners = set(re.findall(r"(?:test|verify|replay):[\w-]+", reason))
        if not owners or not owners <= tasks.keys():
            raise ValueError(f"Raven exclusion requires an existing direct gate: {path}")
        if any(under(part.path, path) for part in plan.parts.values()):
            raise ValueError(f"Raven exclusion overlaps a grouped part: {path}")
    for part in plan.parts.values():
        if part.kind not in {"tool", "setup"} and not (root / part.path).exists():
            raise ValueError(f"missing Raven part input: {part.path}")
        if part.kind in {"replay", "build"}:
            replay = config.get("replays", {}).get(part.path, {})
            if "inputs" not in replay:
                raise ValueError(f"replay runtime inputs are unknown: {part.path}")

    counts = Counter(part.path for part in plan.parts.values() if part.kind == "model")
    for path, variants in config.get("models", {}).items():
        if selectors == (".",) or path in counts:
            if counts[path] != (len(variants) if isinstance(variants, list) else 1):
                raise ValueError(f"missing or unexpected model variant: {path}")


def model_settings(config, plan):
    """Match variant settings without using execution order or timings."""
    result = {}
    paths = {part.path for part in plan.parts.values() if part.kind == "model"}
    for path in paths:
        matching = [part for part in plan.parts.values() if part.kind == "model" and part.path == path]
        variants = config.get("models", {}).get(path, {})
        if isinstance(variants, dict):
            if len(matching) != 1:
                raise ValueError(f"unexpected variants for {path}")
            result[matching[0].label] = variants
            continue
        remaining = list(variants)
        for part in matching:
            simulation = re.search(r"\bsimulate (\d+)x(\d+)\b", part.detail)
            seed = re.search(r"\bseed[ =:]+(\d+)\b", part.detail)
            candidates = [variant for variant in remaining if (
                (simulation is None or (variant.get("samples", 1000), variant.get("steps", 60))
                 == tuple(map(int, simulation.groups()))) and
                (seed is None or variant.get("seed", 12345) == int(seed[1])))]
            named = [variant for variant in candidates if variant.get("runs") and variant["runs"] in part.detail]
            if named:
                candidates = named
            if len(candidates) != 1:
                raise ValueError(f"cannot reconcile variant with configuration: {part.label}")
            result[part.label] = candidates[0]
            remaining.remove(candidates[0])
        if remaining:
            raise ValueError(f"unlisted Raven variants: {path}")
    return result


def selected_config(config, part):
    path, kind = part.path, part.kind
    settings = {"version": 1}
    if kind in LEAN:
        settings["root"] = config.get("lean", {}).get(path, {}).get("root")
    section = {"model": "models", "replay": "replays", "build": "replays",
               "bindings": "bindings", "extraction": "extractions", "extract": "extractions"}.get(kind)
    if section:
        settings[section] = config.get(section, {}).get(path)
    if kind in ODIN:
        settings["odin_flags"] = config.get("odin_flags", [])
    if kind == "replay":
        settings["traces"] = {source: target for source, target in config.get("traces", {}).items() if target == path}
    times = config.get("time")
    if times is not None:
        variants = times.get("parts", {})
        settings["time"] = {
            "limit": times.get("limit"),
            "part": variants.get(part.label, variants.get(f"{kind} {path}")),
        }
    return settings


def model_steps(raven, part, model, source):
    """Describe the Rust-only model recipe checked by the project selector."""
    steps = [[str(raven), "quint", "check", part.path]]
    simulation = re.search(r"\bsimulate (\d+)x(\d+)\b", part.detail)
    runs = re.search(r"\b(\d+) runs?\b", part.detail)
    if simulation is None and runs is None and not model.get("runs"):
        # Raven may discover a model whose only obligation is type checking.
        return steps
    modules = re.findall(r"(?m)^\s*module\s+(\w+)\s*\{", source.read_text())
    main = model.get("main") or (modules[0] if len(modules) == 1 else None)
    if not main:
        raise ValueError(f"cannot reconcile the selected Quint main module: {part.label}")
    seed = str(model.get("seed", 12345))
    if simulation:
        samples, steps_count = simulation.groups()
        if int(samples) != model.get("samples", 1000) or int(steps_count) != model.get("steps", 60):
            raise ValueError(f"unexpected Raven simulation bounds: {part.label}")
        argv = ["quint", "run", part.path, "--main", main, "--init", model.get("init", "init"),
                "--step", model.get("step", "step"), "--invariant", model.get("invariant", "safe"),
                "--max-samples", samples, "--max-steps", steps_count, "--seed", seed,
                "--backend", "rust", "--verbosity", "1"]
        traces = model.get("traces")
        if traces is not None:
            argv.extend(["--n-traces", str(traces), "--out-itf", "<private>/random/{seq}.itf.json"])
        steps.append(argv)
    match = model.get("runs")
    if runs and not match:
        names = re.findall(r"(?m)^\s*run\s+(\w+)\s*=", source.read_text())
        if len(names) != int(runs[1]):
            raise ValueError(f"cannot reconcile named Quint runs: {part.label}")
        match = "^(" + "|".join(names) + ")$"
    if match:
        steps.append(["quint", "test", part.path, "--main", main, "--match", match, "--backend",
                      "rust", "--seed", seed, "--out-itf", "<private>/runs/{test}.itf.json"])
    return steps


def capture(formal, raven, owner, config, plan):
    root = formal.ROOT
    revision = formal.selected_revision(owner)
    code = formal.drivers(Path(__file__), Path(__file__).with_name("formal_gates.py"))
    common = dict(version=1, cwd=str(root.resolve()), ravenRevision=revision, raven=formal.file_input(raven),
                  stdin="devnull", stream="Raven stdout and stderr", settings=formal.raven_settings("verify", "lean"), driver=code)
    variants = model_settings(config, plan)
    tool_inputs = {}
    trees = {}
    digests = {}

    def tool(name):
        if name not in tool_inputs:
            tool_inputs[name] = formal.tool_input(name)
        return tool_inputs[name]

    def tree(path, suffixes=()):
        key = (path, suffixes)
        if key not in trees:
            trees[key] = formal.tree_inputs(path, suffixes)
        return trees[key]

    def tree_key(path, suffixes=()):
        key = path, suffixes
        if key not in digests:
            digests[key] = evidence.key(tree(path, suffixes))
        return digests[key]

    has_model = any(p.kind in {"model", "codegen", "tool"} for p in plan.parts.values())
    evaluator = formal.evaluator_inputs() if has_model else {}
    records = {}
    for label, part in sorted(plan.parts.items()):
        path = root / part.path
        config_slice = selected_config(config, part)
        kind = part.kind
        if kind == "model":
            config_slice["models"] = variants[label]
        files, tools, roots = {}, {}, {}
        argv = None
        prefixes = ()
        if kind in LEAN:
            source = config.get("bindings", {}).get(part.path, {}).get("lean", part.path)
            source_root = config.get("lean", {}).get(source, {}).get("root")
            bases = [root / source_root] if source_root else [root / Path(source).parent]
            files.update(formal.source_inputs(root / source, bases))
            if path.is_file():
                files.update(tree(path))
            action = {"proof": "prove", "definitions": "olean", "bindings": "bindings"}[kind]
            argv = [str(raven), "lean", action, *(["--check"] if kind == "bindings" else []), source]
            prefixes = ("LEAN_", "ELAN_", "RAVEN_LEAN_")
            tools["lean"] = tool("lean")
            if tools["lean"]:
                binary = root / tools["lean"]["resolved"]
                roots["lean modules"] = tree_key(binary.parents[1] / "lib/lean", formal.LEAN_INPUTS)
        if kind in {"model", "codegen", "tool"}:
            if kind == "model":
                files.update(formal.source_inputs(path))
            elif kind == "codegen":
                manifest = evidence.read(path)
                model = manifest.get("spec")
                if not isinstance(model, str):
                    raise ValueError(f"invalid decoder manifest: {path}")
                spec = root / model
                if not spec.is_file():
                    spec = path.parent / model
                files.update(formal.source_inputs(spec))
                files.update(tree(path.parent, (".gen.odin",)))
                files.update(tree(path))
            if kind == "model":
                argv = model_steps(raven, part, variants[label], path)
            if kind == "codegen":
                argv = [str(raven), "quint", "check-codegen", part.path]
            prefixes = ("QUINT_",)
            tools.update(quint=tool("quint"), node=tool("node"), evaluator=evaluator)
            if tools["quint"]:
                binary = root / tools["quint"]["resolved"]
                for parent in binary.parents:
                    if (parent / "package.json").is_file():
                        roots["quint distribution"] = tree_key(parent)
                        break
        if kind in ODIN:
            # Conservative over package imports and loads. Keep this separate
            # from model/proof keys so an Odin change requires consumer work.
            for directory in ("odin", "vendor"):
                roots[directory] = tree_key(root / directory)
            files.update(tree(path))
            for name in ("odin", "cc", "clang"):
                tools[name] = tool(name)
            if tools["odin"]:
                binary = root / tools["odin"]["resolved"]
                odin_root = Path(os.environ.get("ODIN_ROOT") or binary.parent)
                for directory in ("base", "core", "vendor"):
                    roots[f"odin {directory}"] = tree_key(odin_root / directory)
            prefixes = ("ODIN_", "RAVEN_ODIN_")
            flags = ["-o:none", "-custom-attribute:raven_checked,raven_wrap", *words_without_modes(shlex.split(
                os.environ.get("RAVEN_ODIN_FLAGS", ""))), *config.get("odin_flags", []),
                *config.get("replays", {}).get(part.path, {}).get("flags", [])]
            if kind == "build":
                argv = ["odin", "build", part.path, "-out:<private>/runner", *flags]
            if kind == "replay":
                for data in config["replays"][part.path]["inputs"]:
                    files.update(tree(root / path_name(data)))
                for source in config_slice["traces"]:
                    files.update(tree(root / path_name(source), (".itf.json",)))
                argv = ["<private>/runner", part.detail]
        env = formal.environment(prefixes)
        env.pop("QUINT_HOME", None)
        env.update(LANG="C.UTF-8", LC_ALL="C.UTF-8", TZ="UTC")
        records[label] = dict(common, part=label, argv=argv, options=config_slice,
                              files=files, roots=roots, tools=tools, env=env)

    resolved = {}
    active = set()

    def part_key(label):
        if label in resolved:
            return resolved[label][0]
        if label in active:
            raise ValueError(f"cyclic formal part dependency: {label}")
        active.add(label)
        part = plan.parts[label]
        record = records[label]
        needs = {}
        for candidate in plan.parts.values():
            if candidate.label == label:
                continue
            if candidate.kind == "tool" and candidate.path == "quint" and part.kind == "model":
                needs[candidate.label] = part_key(candidate.label)
            if candidate.kind in {"build", "model"} and part.kind == "replay":
                if candidate.path == part.path or candidate.path in part.detail:
                    needs[candidate.label] = part_key(candidate.label)
            if candidate.kind in {"codegen", "bindings", "extract", "extraction"} and part.kind in {"build", "model"}:
                if candidate.path in record["files"]:
                    needs[candidate.label] = part_key(candidate.label)
            if candidate.kind in LEAN and part.kind in LEAN and candidate.path != part.path:
                # Imports are included conservatively in the file snapshot.
                # An edge is recorded only for an explicit import of that module.
                path = root / part.path
                source = path.read_text() if path.suffix == ".lean" else ""
                modules = re.findall(r"(?m)^\s*(?:public\s+)?import\s+([\w.]+)", source)
                if any(candidate.path.endswith("/" + name.replace(".", "/") + ".lean")
                       or candidate.path == name.replace(".", "/") + ".lean" for name in modules):
                    needs[candidate.label] = part_key(candidate.label)
        record["dependencies"] = needs
        resolved[label] = evidence.key(record), record
        active.remove(label)
        return resolved[label][0]

    for label in records:
        part_key(label)
    return resolved


def manifest_ok(index, folder, key, label, inputs, validated, cache):
    found = evidence.origin(index, folder, cache)
    if not found:
        return False
    row, attempt = found
    try:
        record = row["parts"][label]
        listing = row["listing"]
        execution = row["execution"]
        if (row["version"] != 1 or row["exit"] != 0 or record != {"key": key, "inputs": inputs}
                or label not in row["executed"] or listing["exit"] != 0 or execution["exit"] != 0):
            return False
        if attempt not in validated:
            for name, command in (("list", listing), ("run", execution)):
                if set(command["streams"]) != {"stdout", "stderr"} or not all(
                        evidence.intact(entry, attempt / name) for entry in command["streams"].values()):
                    return False
            plan = parse_list(Path(listing["streams"]["stdout"]["path"]))
            counts, _, executed = parse_run(Path(execution["streams"]["stdout"]["path"]), plan, row["fresh"])
            if (plan.inventory() != row["inventory"] or sorted(executed) != row["executed"]
                    or list(counts) != row["counts"]):
                return False
            validated.add(attempt)
        return True
    except (KeyError, TypeError, ValueError, OSError):
        return False


def launch(formal, attempt, prefix, argv):
    # Use independent directories for the list and execution channels, then
    # retain the original stream paths in the immutable attempt.
    run_dir = attempt / prefix
    run_dir.mkdir()
    out = run_dir / "stdout.log"
    started = time.time()
    try:
        status = formal.run(argv, None, out, cwd=formal.ROOT, separate=True)
    except (SystemExit, KeyboardInterrupt, OSError) as error:
        streams = {name: evidence.describe(path) for name, path in
                   (("stdout", out), ("stderr", run_dir / "stderr.log")) if path.is_file()}
        evidence.write(run_dir / "result.json", dict(
            argv=argv, exit=None, started=started, finished=time.time(), streams=streams,
            cleanup="no completed verdict", error=str(error)))
        raise
    streams = {"stdout": evidence.describe(out), "stderr": evidence.describe(run_dir / "stderr.log")}
    command = dict(argv=argv, exit=status, started=started, finished=time.time(),
                   streams=streams, cleanup="complete")
    evidence.write(run_dir / "result.json", command)
    return command, out


def show(command):
    for name, stream in (("stdout", sys.stdout), ("stderr", sys.stderr)):
        with Path(command["streams"][name]["path"]).open("rb") as source:
            shutil.copyfileobj(source, stream.buffer)
        stream.flush()


def repair_selectors(plan, keys, gaps):
    """One path selects all its variants and their required dependencies."""
    depends = {label: set(inputs["dependencies"]) for label, (_, inputs) in keys.items()}
    selected = set(gaps)
    for path in sorted(gaps):
        if path not in selected:
            continue
        labels = [label for label, part in plan.parts.items()
                  if any(under(part.path, other) for other in selected - {path})]
        closure = set()
        while labels:
            label = labels.pop()
            if label not in closure:
                closure.add(label)
                labels.extend(depends[label])
        children = {label for label, part in plan.parts.items() if under(part.path, path)}
        if children and children <= closure:
            selected.remove(path)
    return tuple(sorted(selected))


def dispatch(formal, gate, groups=GROUPS):
    if gate not in groups:
        raise ValueError(f"unknown formal gate: {gate}")
    root = formal.ROOT
    requests = groups[gate]
    selectors = (".",) if requests == (".",) else tuple(dict.fromkeys(path for _, path in requests))
    if not selectors:
        raise ValueError(f"no reviewed parts for {gate}")
    fresh = formal.mandatory_fresh()
    raven, owner = formal.selected_raven()
    if not raven.is_file():
        raven = root / "bin/raven"
    folder = formal.store_path()
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    project = evidence.key({"project": str(root.resolve())})
    scope = evidence.key({"project": project, "paths": selectors})
    gaps_file = folder / f"group-gaps-{scope}.json"
    project_lock = formal.checks.slot_directory().resolve() / f"formal-project-{project}.lock"
    with formal.budget(False), formal.locked(project_lock):
        config = config_at(root, selectors == (".",))

        def listing(paths, parent=None):
            attempt = Path(tempfile.mkdtemp(prefix="group.", dir=folder))
            command, log = launch(formal, attempt, "list", [str(raven), "verify", "--list", *paths])
            if command["exit"]:
                show(command)
                raise ValueError(f"Raven list failed ({command['exit']}): {log}")
            try:
                plan = parse_list(log)
                validate_plan(root, config, plan, requests, paths, parent)
            except ValueError:
                show(command)
                raise
            return attempt, command, plan

        attempt, listed, plan = listing(selectors)
        keys = capture(formal, raven, owner, config, plan)
        with ExitStack() as locks:
            for key in sorted({key for key, _ in keys.values()}):
                locks.enter_context(formal.locked(folder / f"group-part-{key}.lock"))

            def check_drift():
                if config_at(root, selectors == (".",)) != config or capture(formal, raven, owner, config, plan) != keys:
                    raise ValueError("Raven inputs changed during group selection or execution")

            check_drift()

            def origins(current):
                known = {}
                validated = set()
                cache = {}
                for label in current.parts:
                    key, inputs = keys[label]
                    index = folder / f"group-pass-{key}.json"
                    if manifest_ok(index, folder, key, label, inputs, validated, cache):
                        known[label] = evidence.read(index)["manifest"]
                return known

            def execute(attempt, listed, current, paths, force, reason):
                command, log = launch(formal, attempt, "run",
                                      [str(raven), "verify", *(["--fresh"] if force else []),
                                       "--jobs", "1", *paths])
                show(command)
                row = dict(version=1, gate=gate, paths=paths, inventory=current.inventory(), listing=listed,
                           execution=command, exit=command["exit"], fresh=force, reason=reason, products=[],
                           parts={label: dict(key=keys[label][0], inputs=keys[label][1]) for label in current.parts})
                manifest = attempt / "result.json"
                try:
                    check_drift()
                    if command["exit"]:
                        return command["exit"]
                    counts, maybe_reused, executed = parse_run(log, current, force)
                    known = origins(current) if maybe_reused else {}
                    missing = maybe_reused - known.keys()
                    row.update(counts=list(counts), executed=sorted(executed),
                               origins={label: known[label] for label in sorted(maybe_reused - missing)})
                    if missing:
                        evidence.write(gaps_file, {"paths": sorted({current.parts[label].path for label in missing})},
                                       replace=True)
                        raise ValueError(f"Raven reused parts without executed origins: {', '.join(sorted(missing))}")
                except (OSError, ValueError) as error:
                    row.update(exit=1, error=str(error))
                    raise ValueError(f"{error}; group log {log}") from error
                finally:
                    evidence.write(manifest, row)
                origin = evidence.describe(manifest)
                for label in executed:
                    key, _ = keys[label]
                    evidence.write(folder / f"group-pass-{key}.json", {"manifest": origin}, replace=True)
                print(f"formal group {gate}: {counts[0]} ran, {counts[1]} reused, {log}", file=sys.stderr)
                return 0

            old_gaps = evidence.read_index(gaps_file) or {}
            known = origins(plan) if not fresh else {}
            gaps = set()
            if not fresh:
                missing = plan.parts.keys() - known.keys()
                if plan.hits and missing:
                    gaps.update(plan.parts[label].path for label in missing)
                gaps.update(part.path for part in plan.parts.values()
                            if part.path in old_gaps.get("paths", []) and part.label in missing)
            if gaps:
                # Only a source path can select an individual native part.
                # A setup part has no such path, so an ambiguous reused setup
                # must be diagnosed rather than broadening the repair.
                repair_paths = repair_selectors(plan, keys, gaps)
                if any(not (root / path).exists() for path in repair_paths):
                    raise ValueError("no safe source selection for Raven repair")
                repair, repair_list, repair_plan = listing(repair_paths, plan)
                check_drift()
                reason = "missing executed origin: " + ", ".join(repair_paths)
                if same_plan(repair_plan, plan):
                    status = execute(attempt, listed, plan, selectors, True, reason)
                    if status == 0:
                        evidence.write(gaps_file, {"paths": []}, replace=True)
                    return status
                status = execute(repair, repair_list, repair_plan, repair_paths, True, reason)
                if status:
                    return status
                attempt, listed, relisted = listing(selectors)
                if not same_plan(plan, relisted):
                    raise ValueError("Raven original selection changed after repair")
                plan = relisted
                check_drift()
            status = execute(attempt, listed, plan, selectors, fresh, "mandatory freshness" if fresh else "")
            if status == 0 and old_gaps:
                evidence.write(gaps_file, {"paths": []}, replace=True)
            return status
