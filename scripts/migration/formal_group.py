"""Validate Raven selections and attach executed origins to native parts."""
from collections import Counter
from contextlib import ExitStack
from dataclasses import dataclass
import json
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
from formal_gates import DIRECT_ROUTES, GROUPS, LIBRARY_REASON, LIBRARY_ROUTES, MODELS, RUNTIME_REPLAYS


LIST_TOTAL = re.compile(r"raven verify: (\d+) parts?, (\d+) skipped, (\d+) unresolved")
RUN_TOTAL = re.compile(r"raven verify: (\d+) passed, (\d+) failed, (\d+) blocked, "
                       r"(\d+) unresolved, (\d+) skipped(?:, (\d+) ran, (\d+) reused)?")
REUSE_TOTAL = re.compile(r"(?:raven verify: )?(\d+) ran, (\d+) reused")
PREDICTION_TOTAL = re.compile(r"raven verify: (\d+) would run, (\d+) would be reused")
SIMULATION = re.compile(r'note: (\d+) (model was|models were) simulated only; "verify" in raven\.json adds a model checker')
PART = re.compile(r"(proof|definitions|model|check|refute|replay|build|bindings|codegen|extract|extraction|vectors|setup|tool) +(.+)")
TIME = re.compile(r" \(\d+(?:\.\d+)? s\)$")
HIT = re.compile(r" (?:\[(?:reuse|reused)\]|\((?:reuse|reused|would reuse)\))$")
MISS = re.compile(r" +(cannot be reused|would run)(?:: .+)?$")
SKIPPED = re.compile(r"skipped +(.+?): (.+)")
OUTSIDE = re.compile(r"not searched +(.+?): another checkout; run raven verify there")
DOT_SKIP = "formal files in a dot directory"
INPUT_ADVICE = "  if it reads only its traces, add (otherwise put its files and directories in the list):"
MISS_REASON = " cannot be reused: "
PASSED_IN = " (passed in "
CHECKOUT_REASON = "; its pass stays with its checkout: "
SHARING_NOTE = "note: passes are not shared: "
LIST_SHARING_REASONS = {
    "the output directory is outside the build policy",
    "git is unavailable",
    "cannot read the git environment",
    "cannot allocate the git environment",
    "cannot identify a git worktree",
    "cannot identify the git common directory",
    "cannot read the git worktree prefix",
    "cannot resolve the git common directory",
    "cannot allocate the project identity",
    "cannot allocate the shared store path",
}
SEARCH = re.compile(r"\b(?:tlc|apalache|java|veil|refute|check)\b", re.I)
LEAN = {"proof", "definitions", "bindings"}
SHAREABLE = LEAN | {"model", "codegen"}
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
    outside: frozenset = frozenset()
    native: bool = False

    def inventory(self):
        return {"parts": sorted(self.parts), "skipped": dict(sorted(self.skipped.items()))}


def path_name(path):
    operand = Path(path)
    if operand.is_absolute() or ".." in operand.parts or path != operand.as_posix() or path.startswith("-"):
        raise ValueError(f"unsupported Raven operand: {path}")
    return path


def group_jobs():
    raw = os.environ.get("NOKO_FORMAL_JOBS", "1").strip()
    if not raw.isdigit() or not (1 <= int(raw) <= 64):
        raise ValueError(f"NOKO_FORMAL_JOBS must be an integer 1..64, got {raw!r}")
    return str(int(raw))


def valid_jobs_argv(argv, fresh, paths):
    prefix = ["verify", *(["--fresh"] if fresh else []), "--jobs"]
    if len(argv) != len(prefix) + 1 + len(paths) + 1:
        return False
    return (argv[1:1 + len(prefix)] == prefix
            and argv[1 + len(prefix)].isdigit()
            and 1 <= int(argv[1 + len(prefix)]) <= 64
            and argv[2 + len(prefix):] == paths)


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
        if not variants or any(not isinstance(v, dict) or "engine" in v for v in variants):
            raise ValueError(f"only simulation and Veil/Rust checks are admitted in models.{path}")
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
    if (not path or path.strip() != path or any(ord(c) < 32 or ord(c) == 127 for c in body)
            or (sep and not detail.endswith(")"))):
        raise ValueError(f"invalid Raven part label: {line}")
    if kind in {"tool", "setup"}:
        allowed = {"quint", "worker", "init", "veil"}
        if kind == "setup":
            allowed.add("quint-odin")
        if body not in allowed:
            raise ValueError(f"unsupported Raven setup: {line}")
    return Part(kind, path_name(path), " (" + detail if sep else "")


def transcript_lines(log):
    return [line for line in log.read_text().split("\n") if line]


def read_inventory(lines, *, legacy):
    parts, skipped, hits, outside = {}, {}, set(), set()
    annotations = False
    notes = []
    for line in lines:
        match = LIST_TOTAL.fullmatch(line)
        if match:
            total, exclusions, unresolved = map(int, match.groups())
            # Findings outside the discovery plan appear in the inventory
            # but do not contribute to Raven's skipped total.
            if not parts or unresolved or total != len(parts) or exclusions != sum(
                    reason != DOT_SKIP for reason in skipped.values()):
                raise ValueError("empty, unresolved or inconsistent Raven selection")
            return Plan(parts, skipped, hits, frozenset(outside)), annotations, notes
        if legacy and SIMULATION.fullmatch(line):
            notes.append(line)
            continue
        match = OUTSIDE.fullmatch(line)
        if match:
            path = path_name(match[1])
            if path in outside or path in skipped:
                raise ValueError(f"duplicate Raven checkout notice: {path}")
            outside.add(path)
            continue
        match = SKIPPED.fullmatch(line)
        if match:
            path, reason = match.groups()
            path = path_name(path)
            if path in skipped or path in outside:
                raise ValueError(f"duplicate Raven skip: {path}")
            skipped[path] = reason
            continue
        hit = legacy and HIT.search(line)
        miss = legacy and MISS.search(line)
        marker = hit or miss
        part = parse_part(line[:marker.start()] if marker else line)
        if marker and (HIT.search(part.label) or MISS.search(part.label)):
            raise ValueError(f"conflicting Raven list markers: {line}")
        annotations |= bool(marker)
        if part.label in parts:
            raise ValueError(f"ambiguous Raven part label: {part.label}")
        parts[part.label] = part
        if hit:
            hits.add(part.label)
    raise ValueError("missing Raven inventory total")


def transcript_labels(plan):
    """Raven omits details from runtime labels unless kind and path repeat."""
    counts = Counter((part.kind, part.path) for part in plan.parts.values())
    labels = dict(plan.parts)
    for part in plan.parts.values():
        short = f"{part.kind} {part.path}"
        if counts[part.kind, part.path] == 1:
            labels[short] = part
        elif not part.detail:
            labels.pop(short)
            labels[short + " ()"] = part
    return labels


def labeled_reason(line, delimiter, labels):
    # A variant's detail and a diagnostic reason can both contain colons.
    rows = []
    for separator in re.finditer(re.escape(delimiter), line):
        label = line[:separator.start()]
        reason = line[separator.end():]
        if label in labels and reason.strip():
            rows.append((labels[label], reason))
    if len(rows) != 1:
        raise ValueError(f"unknown or ambiguous Raven diagnostic label: {line}")
    return rows[0]


def _has_controls(text: str) -> bool:
    return any(ord(c) < 32 or ord(c) == 127 for c in text)


def _reuse_prediction(body: str, labels: dict[str, Part]) -> Part:
    readings = [labels[body]] if body in labels else []
    if body.endswith(")"):
        for label, part in labels.items():
            prefix = label + PASSED_IN
            if part.kind not in SHAREABLE or not body.startswith(prefix):
                continue
            path = body[len(prefix):-1]
            if (path.startswith("/") and not {"", ".", ".."}.intersection(path[1:].split("/"))
                    and not _has_controls(path) and PASSED_IN not in path and CHECKOUT_REASON not in path):
                readings.append(part)
    if len(readings) != 1:
        raise ValueError(f"unexpected or ambiguous Raven reuse prediction: {body}")
    return readings[0]


def _checkout_reason(part: Part, reason: str, labels: dict[str, Part]) -> bool:
    need_prefix = "it needs "
    need = labels.get(reason.removeprefix(need_prefix)) if reason.startswith(need_prefix) else None
    matches = int(need is not None and need != part and need.kind != "tool")
    for ending in (" is outside the project", " is behind a symbolic link",
                   " runs Lean code that can name its file"):
        if not reason.endswith(ending):
            continue
        path = reason.removesuffix(ending)
        if not path or path.startswith("/") or _has_controls(path):
            continue
        outside = ".." in path.split("/")
        if (ending == " is outside the project" and outside
                or ending == " is behind a symbolic link" and not outside
                or ending == " runs Lean code that can name its file" and part.kind in LEAN):
            matches += 1
    return matches == 1


def _prediction_reason(part: Part, reason: str, labels: dict[str, Part]) -> str:
    base, marker, locality = reason.partition(CHECKOUT_REASON)
    if marker and (CHECKOUT_REASON in locality or part.kind not in SHAREABLE
                   or not _checkout_reason(part, locality, labels)):
        raise ValueError(f"unsupported Raven checkout reason: {part.label}: {reason}")
    if base.startswith("cannot be reused: ") and base.removeprefix("cannot be reused: ").strip():
        return base
    if (base in {"--fresh", "a replay that runs needs it", "no stored pass for these inputs"}
            or re.fullmatch(r"no stored pass for these inputs; changed since the last pass: .+", base)):
        return base
    raise ValueError(f"unsupported Raven prediction reason: {part.label}: {reason}")


def _sharing_note(line: str, *, listing: bool) -> bool:
    if not line.startswith(SHARING_NOTE):
        return False
    reason = line.removeprefix(SHARING_NOTE)
    if listing and reason in LIST_SHARING_REASONS:
        return True
    ending = " is not a private directory"
    if reason.endswith(ending):
        path = reason.removesuffix(ending)
        if (path.startswith("/") and not _has_controls(path)
                and re.search(r"/shared(?:/[0-9a-f]{64}(?:/v1)?)?\Z", path)):
            return True
    raise ValueError(f"unsupported Raven sharing note: {line}")


def unique_json_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate Raven advice key: {key}")
        result[key] = value
    return result


def input_advice_path(part, reason):
    if part.kind == "replay" and reason.endswith(
            f"; list what the replay reads under replays.{part.path}.inputs in raven.json"):
        return part.path
    return None


def read_input_advice(line, path):
    if path is None or not line.startswith("  {"):
        raise ValueError("unexpected Raven replay-input advice")
    suggestion = json.loads(line, object_pairs_hook=unique_json_object)
    if (set(suggestion) != {"version", "replays"} or type(suggestion["version"]) is not int
            or suggestion["version"] != 1 or not isinstance(suggestion["replays"], dict)
            or set(suggestion["replays"]) != {path}):
        raise ValueError("invalid Raven replay-input advice")
    options = suggestion["replays"][path]
    if (not isinstance(options, dict) or options.keys() - {"inputs", "models", "flags"}
            or options.get("inputs") != [] or any(
                not isinstance(values, list) or any(not isinstance(value, str) for value in values)
                for values in options.values())):
        raise ValueError("invalid Raven replay-input advice")


def check_simulation_note(plan, notes):
    if not notes:
        return
    verified = {p.path for p in plan.parts.values() if p.kind in {"check", "refute"}}
    count = sum(p.kind == "model" and p.detail.startswith(" (simulate ") and p.path not in verified
                for p in plan.parts.values())
    note = SIMULATION.fullmatch(notes[0])
    if (len(notes) != 1 or not count or int(note[1]) != count
            or note[2] != ("model was" if count == 1 else "models were")):
        raise ValueError("inconsistent Raven simulation note")


def parse_list(log):
    lines = iter(transcript_lines(log))
    plan, annotations, notes = read_inventory(lines, legacy=True)
    labels = transcript_labels(plan)
    predictions = {}
    totals = None
    advice = None
    unshared = False
    for position, line in enumerate(lines):
        if _sharing_note(line, listing=True):
            if position != 0:
                raise ValueError(f"misplaced Raven sharing note: {line}")
            unshared = True
            continue
        if line == INPUT_ADVICE:
            read_input_advice(next(lines, ""), advice)
            advice = None
            continue
        advice = None
        if SIMULATION.fullmatch(line) and (not predictions or totals is not None):
            notes.append(line)
            continue
        match = PREDICTION_TOTAL.fullmatch(line)
        if match and totals is None:
            totals = tuple(map(int, match.groups()))
            continue
        if totals is not None or notes or annotations:
            raise ValueError(f"unexpected Raven list record: {line}")
        match = re.fullmatch(r"would (run|reuse) +(.+)", line)
        if not match:
            raise ValueError(f"unsupported Raven list record: {line}")
        reuse = match[1] == "reuse"
        body = match[2]
        if reuse:
            part = _reuse_prediction(body, labels)
            decorated = body not in labels
            prefix = "would reuse  "
        else:
            part, reason = labeled_reason(body, ": ", labels)
            base = _prediction_reason(part, reason, labels)
            decorated = base != reason
            prefix = "would run    "
            if base.startswith("cannot be reused: "):
                advice = input_advice_path(part, base)
        if decorated and (unshared or line != prefix + body):
            raise ValueError(f"unexpected decorated Raven prediction: {line}")
        if part.label in predictions:
            raise ValueError(f"duplicate Raven prediction: {part.label}")
        predictions[part.label] = reuse
    if unshared or predictions or totals is not None:
        hits = {label for label, reused in predictions.items() if reused}
        if (annotations or predictions.keys() != plan.parts.keys()
                or totals != (len(predictions) - len(hits), len(hits))):
            raise ValueError("incomplete or inconsistent Raven predictions")
        plan.hits.update(hits)
        plan.native = True
    check_simulation_note(plan, notes)
    return plan


def parse_run(log, plan, fresh):
    records = transcript_lines(log)
    native = plan.native or any(LIST_TOTAL.fullmatch(line) for line in records)
    lines = iter(records)
    if native:
        inventory, _, _ = read_inventory(lines, legacy=False)
        if inventory.inventory() != plan.inventory() or inventory.outside != plan.outside:
            raise ValueError("Raven execution inventory differs from the listing")
    labels = transcript_labels(plan)
    passed, explicit_hits = set(), set()
    skipped, misses = set(), set()
    notes = []
    totals = counts = None
    advice = None
    for position, line in enumerate(lines):
        if native and _sharing_note(line, listing=False):
            if position != 0:
                raise ValueError(f"misplaced Raven sharing note: {line}")
            continue
        if line == INPUT_ADVICE:
            read_input_advice(next(lines, ""), advice)
            advice = None
            continue
        advice = None
        if SIMULATION.fullmatch(line) and (not native or counts is not None):
            notes.append(line)
            continue
        if native and line.startswith("note model ") and ": " in line:
            model_path = line[len("note model "):].partition(": ")[0]
            if any(part.kind == "model" and part.path == model_path for part in plan.parts.values()):
                continue
        match = RUN_TOTAL.fullmatch(line)
        if match and totals is None:
            totals = tuple(map(int, match.groups()[:5]))
            if match[6] is not None:
                if native or counts is not None:
                    raise ValueError("duplicate Raven reuse totals")
                counts = (int(match[6]), int(match[7]))
            continue
        match = REUSE_TOTAL.fullmatch(line)
        if match and counts is None and (not native or (totals is not None and line.startswith("raven verify: "))):
            counts = tuple(map(int, match.groups()))
            continue
        if native and totals is not None:
            raise ValueError(f"unexpected Raven record after verdict totals: {line}")
        if native and line.startswith("note: ") and MISS_REASON in line:
            part, reason = labeled_reason(line[len("note: "):], MISS_REASON, labels)
            if part.label in misses or part.label in passed:
                raise ValueError(f"duplicate or misplaced Raven reuse diagnostic: {line}")
            misses.add(part.label)
            advice = input_advice_path(part, reason)
            continue
        match = SKIPPED.fullmatch(line)
        if match and not native and match[1] not in skipped and plan.skipped.get(match[1]) == match[2]:
            skipped.add(match[1])
            continue
        match = re.fullmatch(r"(ok|reuse|reused) +(.+)", line)
        if not match:
            raise ValueError(f"unsupported Raven execution record: {line}")
        body = match[2]
        reused = match[1] != "ok"
        if native:
            if (reused and match[1] != "reused") or (not reused and not TIME.search(body)):
                raise ValueError(f"unsupported Raven execution record: {line}")
            body = body if reused else TIME.sub("", body)
        else:
            reused = reused or bool(HIT.search(body))
            body = TIME.sub("", HIT.sub("", body))
        part = labels.get(parse_part(body).label)
        if part is None or part.label in passed:
            raise ValueError(f"duplicate or unexpected Raven verdict: {body}")
        label = part.label
        passed.add(label)
        if reused:
            explicit_hits.add(label)
    check_simulation_note(plan, notes)
    if totals != (len(plan.parts), 0, 0, 0, sum(reason != DOT_SKIP for reason in plan.skipped.values())):
        raise ValueError("Raven did not pass every listed part")
    if counts is None:
        if native or explicit_hits or passed != plan.parts.keys():
            raise ValueError("Raven execution counts are missing")
        counts = (len(passed), 0)
    ran, reused = counts
    if (ran + reused != len(plan.parts) or (fresh and reused) or len(explicit_hits) > reused
            or not misses <= passed - explicit_hits):
        raise ValueError("inconsistent Raven reuse counts")
    if passed == plan.parts.keys() and len(explicit_hits) == reused:
        return counts, explicit_hits, passed - explicit_hits
    if not native and (passed == plan.parts.keys() or (not explicit_hits and len(passed) == ran)):
        # Aggregate-only counts cannot identify the executed origins.
        return counts, set(plan.parts), set()
    raise ValueError("incomplete Raven execution rows")


def under(path, selector):
    return selector == "." or path == selector or Path(path).is_relative_to(selector)


def same_plan(first, second):
    return first.inventory() == second.inventory()


def validate_flowproof(config, plan):
    """Both trace bundles are mandatory, even if Raven can reuse the producers."""
    recorder = "tests/flowproof/corpus"
    models = [f"tests/flowproof/{name}.qnt" for name in ("selection", "publication")]
    if config.get("replays", {}).get(recorder) != {"models": models}:
        raise ValueError("flowproof needs the runtime recorder for both models")
    required = [("build", recorder, "")]
    for path in models:
        name = Path(path).stem
        expected = dict(main=name, init="init", step="step", invariant="safe",
                        runs="_run$", seed=12345, samples=1000, steps=60, traces=100)
        if config.get("models", {}).get(path) != expected:
            raise ValueError(f"unexpected flowproof simulation recipe: {path}")
        required.append(("model", path, f" (simulate 1000x60, runs matching _run$, main {name}, init init, step step)"))
        required.append(("replay", recorder, f" ({path})"))
    observed = [(part.kind, part.path, part.detail) for part in plan.parts.values()
                if not (part.kind == "tool" and part.path == "quint")]
    if sorted(observed) != sorted(required):
        raise ValueError("flowproof requires one build, both simulations and both replay labels")


def validate_plan(root, config, plan, requirements, selectors, parent=None):
    if parent is not None:
        if not plan.parts.keys() <= parent.parts.keys() or not plan.skipped.items() <= parent.skipped.items():
            raise ValueError("fresh repair expands outside the reviewed selection")
        for part in parent.parts.values():
            if any(under(part.path, selector) for selector in selectors) and part.label not in plan.parts:
                raise ValueError(f"fresh repair omitted sibling variant: {part.label}")
    elif selectors != (".",):
        if requirements == GROUPS["verify:flowproof"]:
            validate_flowproof(config, plan)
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
    mandatory = set(tasks.get("test", {}).get("depends", ()))
    for path, reason in plan.skipped.items():
        if path in LIBRARY_ROUTES and reason == LIBRARY_REASON and path not in config.get("skip", {}):
            owner = LIBRARY_ROUTES[path]
        elif (path in DIRECT_ROUTES and config.get("skip", {}).get(path) == reason
              and reason.startswith(DIRECT_ROUTES[path] + " ")):
            owner = DIRECT_ROUTES[path]
        else:
            raise ValueError(f"unreviewed Raven exclusion: {path}: {reason}")
        if owner not in mandatory or not tasks.get(owner, {}).get("run"):
            raise ValueError(f"Raven exclusion requires a mandatory direct gate: {path}: {owner}")
        # Library notices describe the package itself. Its model and its
        # nested Lean proofs still have to run in the group.
        if any((part.path == path if path in LIBRARY_ROUTES else under(part.path, path))
               for part in plan.parts.values()):
            raise ValueError(f"Raven exclusion overlaps a grouped part: {path}")
    for part in plan.parts.values():
        if part.kind not in {"tool", "setup"} and not (root / part.path).exists():
            raise ValueError(f"missing Raven part input: {part.path}")
        if part.kind in {"replay", "build"}:
            replay = config.get("replays", {}).get(part.path, {})
            if "inputs" not in replay and not (plan.native and part.path in RUNTIME_REPLAYS):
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
            init_m = re.search(r"\binit ([A-Za-z0-9_]+)\b", part.detail)
            step_m = re.search(r"\bstep ([A-Za-z0-9_]+)\b", part.detail)
            candidates = [variant for variant in remaining if (
                (simulation is None or (variant.get("samples", 1000), variant.get("steps", 60))
                 == tuple(map(int, simulation.groups()))) and
                (seed is None or variant.get("seed", 12345) == int(seed[1])) and
                (init_m is None or variant.get("init", "init") == init_m[1]) and
                (step_m is None or variant.get("step", "step") == step_m[1]))]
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
    section = {"model": "models", "check": "models", "refute": "models", "replay": "replays", "build": "replays",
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
    common = dict(version=2, cwd=str(root.resolve()), ravenRevision=formal.selected_revision(owner),
                  raven=formal.file_input(raven), stdin="devnull", stream="Raven stdout and stderr",
                  settings=formal.raven_settings("verify", "lean"),
                  driver=formal.drivers(Path(__file__), Path(__file__).with_name("formal_gates.py")))
    variants = model_settings(config, plan)
    by_kind = {}
    for part in plan.parts.values():
        by_kind.setdefault(part.kind, {})[part.label] = part

    files, trees, tools, sources = {}, {}, {}, {}

    def tool(name):
        if name not in tools:
            tools[name] = formal.tool_input(name)
        return tools[name]

    def file(path):
        if path not in files:
            files[path] = formal.file_input(path)
        return files[path]

    def tree(path, suffixes=()):
        key = path, suffixes
        if key not in trees:
            trees[key] = formal.tree_inputs(path, suffixes)
        return trees[key]

    def quint(path):
        if path not in sources:
            inputs = {}
            formal.sources(path, inputs)
            sources[path] = inputs
        return sources[path]

    def relative(path):
        return formal.label(path.absolute())

    lean_modules = {}

    def module_paths(path):
        if path not in lean_modules:
            source = path.read_text()
            # Lean's header imports one module per command, with optional
            # visibility and phase modifiers.
            lean_modules[path] = [
                Path(module.replace(".", "/") + ".lean") for module in re.findall(
                    r"(?m)^\s*(?:(?:public|private|meta)\s+)*import\s+(?:all\s+)?([\w.]+)", source)]
        return lean_modules[path]

    def lean_inputs(source):
        path = root / source
        configured = config.get("lean", {}).get(source, {}).get("root")
        if configured:
            base = root / configured
        else:
            local = [module for module in module_paths(path)
                     if module.parts[0].removesuffix(".lean") not in {"Init", "Std", "Lean", "Lake"}]
            choices = (parent for parent in path.parents if parent.is_relative_to(root))
            base = next((parent for parent in choices if all((parent / name).is_file() for name in local)),
                        path.parent)
        inputs, seen = {}, set()
        pending = [path]
        while pending:
            operand = pending.pop()
            if operand in seen:
                continue
            seen.add(operand)
            inputs[relative(operand)] = file(operand) if operand.is_file() else None
            if operand.is_file():
                pending.extend(base / name for name in module_paths(operand))
        if any(os.environ.get(name) for name in ("LEAN_PATH", "RAVEN_LEAN_SRC", "RAVEN_LEAN_OLEAN")):
            inputs.update(formal.source_inputs(path, [base]))
        return base, inputs

    def trace_files():
        """Collect candidate fixtures once, leaving unrelated checkouts alone."""
        traces = config.get("traces", {})
        if not any(checked_replay(part) for part in by_kind.get("replay", {}).values()):
            return {}
        directories = {part.path for part in by_kind["replay"].values()}
        skipped = set(config.get("skip", {})) | set(plan.outside)
        replay_targets = {}
        for part in by_kind["replay"].values():
            model = replay_model(part)
            if model:
                replay_targets.setdefault(model, set()).add(part.path)
        assigned = {}
        for base, dirs, names in os.walk(root):
            base = Path(base)
            dirs[:] = [name for name in dirs if not name.startswith(".")
                       and not (base / name).is_symlink() and not (base / name / ".git").exists()
                       and relative(base / name) not in skipped]
            for name in names:
                if not name.endswith(".itf.json") or name.startswith("."):
                    continue
                path = relative(base / name)
                if any(under(path, exclusion) for exclusion in skipped):
                    continue
                mappings = [source for source in traces if under(path, source)]
                if mappings:
                    target = traces[max(mappings, key=len)]
                else:
                    targets = [directory for directory in directories if under(path, directory)]
                    target = max(targets, key=len, default=None)
                    if target is None:
                        # A trace may name its model in the ITF metadata.
                        source = evidence.read(root / path).get("#meta", {}).get("source")
                        targets = replay_targets.get(source, ())
                        target = next(iter(targets)) if len(targets) == 1 else None
                if target in directories:
                    assigned.setdefault(target, []).append(path)
        return {target: sorted(paths) for target, paths in assigned.items()}

    odin = tool("odin") if ODIN & by_kind.keys() else None
    odin_root = Path(os.environ.get("ODIN_ROOT") or (root / odin["resolved"]).parent) if odin else None
    packages = {}
    odin_env = words_without_modes(shlex.split(os.environ.get("RAVEN_ODIN_FLAGS", "")))

    def odin_inputs(path, flags):
        collections = {}
        if odin_root:
            collections.update({name: odin_root / name for name in ("base", "core", "vendor", "shared")})
        for flag in flags:
            if flag.startswith("-collection:"):
                name, sep, directory = flag[len("-collection:"):].partition("=")
                if sep:
                    collections[name] = root / directory
        signature = tuple(sorted(collections.items()))
        pending = [path]
        result = {}
        visited = set()
        while pending:
            operand = Path(os.path.normpath(pending.pop()))
            if operand in visited:
                continue
            visited.add(operand)
            cache_key = operand, signature
            if cache_key not in packages:
                dependencies, inputs = [], {}
                members = [operand] if operand.is_file() else sorted(operand.glob("*.odin"))
                for member in members:
                    if member.name.endswith("_test.odin"):
                        continue
                    inputs[relative(member)] = file(member)
                    for kind, name in odin_references(member.read_text()):
                        collection, colon, tail = name.partition(":")
                        if colon and collection not in collections:
                            # Native capture decides whether the unknown collection is reusable.
                            continue
                        target = collections[collection] / tail if colon else member.parent / name
                        if kind == "import":
                            dependencies.append(target)
                        elif kind == "load_directory":
                            inputs.update(tree(target))
                        elif target.is_file():
                            inputs[relative(target)] = file(target)
                        else:
                            inputs[relative(target)] = None
                packages[cache_key] = dependencies, inputs
            dependencies, inputs = packages[cache_key]
            result.update(inputs)
            pending.extend(dependencies)
        return result

    quint_needed = bool({"model", "codegen", "tool"} & by_kind.keys())
    evaluator = formal.evaluator_inputs() if quint_needed else {}
    fixtures = trace_files()
    replay_sections = config.get("replays", {})
    records = {}
    imports = {}
    lean_results = {}
    for label, part in sorted(plan.parts.items()):
        path = root / part.path
        options = selected_config(config, part)
        kind = part.kind
        inputs, used_tools, roots = {}, {}, {}
        argv = None
        prefixes = ()
        runtime = None
        if kind in LEAN:
            source = part.path
            if kind == "bindings":
                match = re.fullmatch(r" \(from (.+)\)", part.detail)
                source = config.get("bindings", {}).get(part.path, {}).get("lean") or (
                    path_name(match[1]) if match else None)
                if not source or (match and source != match[1]):
                    raise ValueError(f"cannot reconcile binding source: {label}")
            if source not in lean_results:
                lean_results[source] = lean_inputs(source)
            base, source_files = lean_results[source]
            inputs.update(source_files)
            inputs[part.path] = file(path)
            options["root"] = relative(base)
            options["localImports"] = sorted(relative(base / name) for name in module_paths(root / source)
                                             if (base / name).is_file())
            action = {"proof": "prove", "definitions": "olean", "bindings": "bindings"}[kind]
            argv = [str(raven), "lean", action, *(["--check"] if kind == "bindings" else []), source]
            prefixes = ("LEAN_", "ELAN_", "RAVEN_LEAN_")
            used_tools["lean"] = tool("lean")
            if used_tools["lean"]:
                directory = (root / used_tools["lean"]["resolved"]).parents[1] / "lib/lean"
                if "lean modules" not in imports:
                    imports["lean modules"] = evidence.key(tree(directory, formal.LEAN_INPUTS))
                roots["lean modules"] = imports["lean modules"]
        if kind in {"model", "codegen", "tool"}:
            if kind == "model":
                inputs.update(quint(path))
                model = variants[label]
                options["models"] = model
                argv, recipe = model_recipe(raven, part, model, path)
                options["recipe"] = recipe
            elif kind == "codegen":
                manifest = evidence.read(path)
                spec = path_name(manifest["spec"])
                if part.detail and part.detail != f" ({spec})":
                    # Native inventory reports the resolved manifest operand.
                    resolved = path_name(part.detail[2:-1])
                    if resolved != relative(path.parent / spec):
                        raise ValueError(f"cannot reconcile codegen model: {label}")
                    spec = resolved
                inputs.update(quint(root / spec))
                prefix = manifest.get("prefix", "")
                for generated in sorted(path.parent.glob("*.gen.odin")):
                    if generated.name.startswith(prefix):
                        inputs[relative(generated)] = file(generated)
                inputs[part.path] = file(path)
                argv = [str(raven), "quint", "check-codegen", part.path]
            prefixes = ("QUINT_",)
            used_tools.update(quint=tool("quint"), node=tool("node"), evaluator=evaluator)
            if used_tools["quint"]:
                if "quint distribution" not in imports:
                    binary = root / used_tools["quint"]["resolved"]
                    distribution = next((parent for parent in binary.parents
                                         if (parent / "package.json").is_file()), None)
                    imports["quint distribution"] = evidence.key(tree(distribution)) if distribution else None
                roots["quint distribution"] = imports["quint distribution"]
        if kind in ODIN:
            used_tools.update({name: tool(name) for name in ("odin", "cc", "clang")})
            prefixes = ("ODIN_", "RAVEN_ODIN_")
            replay = replay_sections.get(part.path, {})
            flags = ["-o:none", "-custom-attribute:raven_checked,raven_wrap", *odin_env,
                     *config.get("odin_flags", []), *replay.get("flags", [])]
            if kind in {"build", "replay"}:
                # Store the build closure once. The consumer owns the native
                # reuse decision and the replay record links to the build key.
                if kind == "build":
                    inputs.update(odin_inputs(path, flags))
                    argv = ["odin", "build", part.path, "-out:<private>/runner", *flags]
                else:
                    runtime = "declared" if "inputs" in replay else "native-classification-required"
                    for name in replay.get("inputs", []):
                        operand = root / path_name(name)
                        if not operand.exists():
                            raise ValueError(f"missing replay runtime input: {name}")
                        inputs.update(tree(operand))
                    traces = fixtures.get(part.path, []) if checked_replay(part) else []
                    if checked_replay(part) and len(traces) != checked_replay(part):
                        raise ValueError(f"cannot reconcile checked-in replay traces: {label}")
                    inputs.update({name: file(root / name) for name in traces})
                    argv = ["<private>/runner", *(traces or ["<model trace products>", replay_model(part)])]
            else:
                inputs[part.path] = file(path)
                # The native extraction/vector recipe and tool options are
                # authoritative. The source path appears in its inventory.
                operand = re.search(r"(?:from |source )([^,)]+)", part.detail)
                if operand and (root / path_name(operand[1])).exists():
                    inputs.update(odin_inputs(root / operand[1], flags))
        env = formal.environment(prefixes)
        env.pop("QUINT_HOME", None)
        env.update(LANG="C.UTF-8", LC_ALL="C.UTF-8", TZ="UTC")
        records[label] = dict(common, part=label, argv=argv, options=options, files=inputs,
                              roots=roots, tools=used_tools, env=env, runtime=runtime)

    resolved = {}
    kind_paths = {(p.kind, p.path): p.label for p in plan.parts.values() if p.kind != "model"}
    first_models = {}
    for p in by_kind.get("model", {}).values():
        model = config.get("models", {}).get(p.path, {})
        first = model[0] if isinstance(model, list) else model
        if variants[p.label] == first:
            first_models[p.path] = p.label

    def part_key(label):
        if label not in resolved:
            part = plan.parts[label]
            record = records[label]
            dependencies = []
            if part.kind == "replay":
                dependencies = [kind_paths.get(("build", part.path)), first_models.get(replay_model(part))]
                if plan.native and (not dependencies[0] or (replay_model(part) and not dependencies[1])):
                    raise ValueError(f"missing replay dependency: {label}")
            elif part.kind == "model":
                dependencies = [kind_paths.get(("tool", "quint"))]
            elif part.kind == "build":
                dependencies = [candidate.label for kind in ("bindings", "codegen")
                                for candidate in by_kind.get(kind, {}).values()
                                if str(Path(candidate.path).parent) == part.path]
            record["dependencies"] = {name: part_key(name) for name in dependencies if name}
            resolved[label] = evidence.key(record), record
        return resolved[label][0]

    for label in records:
        part_key(label)
    return resolved


def checked_replay(part):
    match = re.fullmatch(r" \(([1-9]\d*) checked-in traces?\)", part.detail)
    return int(match[1]) if match else 0


def replay_model(part):
    return path_name(part.detail[2:-1]) if part.detail and not checked_replay(part) else None


def source_tokens(source):
    # Keep quoted operands intact and ignore commented-out declarations.
    return [match[0] for match in re.finditer(
        r'//[^\n]*|/\*[\s\S]*?\*/|"(?:[^"\\]|\\.)*"|`[^`]*`|[A-Za-z_]\w*|#\w+|[^\s]', source)
        if not match[0].startswith(("//", "/*"))]


def odin_references(source):
    tokens = source_tokens(source)
    for index, token in enumerate(tokens):
        if token not in {"import", "#load", "#load_directory"}:
            continue
        kind = token.removeprefix("#")
        if index and tokens[index - 1] == "foreign":
            kind = "foreign"
        for operand in tokens[index + 1:index + 4]:
            if operand.startswith(('"', "`")):
                yield kind, operand[1:-1] if operand.startswith("`") else json.loads(operand)
                break
            if not (re.fullmatch(r"\w+", operand) or operand in {"(", "{"}):
                break


def model_recipe(raven, part, model, path):
    tokens = source_tokens(path.read_text())
    names = {}
    depth = 0
    active = None
    for index, token in enumerate(tokens):
        tail = tokens[index + 1:index + 3]
        if depth == 0 and token == "module" and len(tail) == 2 and tail[1] == "{":
            active = tail[0]
            names[active] = []
        # A parameterized run is a helper, not an independently runnable
        # witness. Match the declaration test in Raven's formal/scan.odin.
        if depth == 1 and token == "run" and tail and tail[1:] != ["("] and active in names:
            names[active].append(tail[0])
        if token == "{":
            depth += 1
        elif token == "}":
            depth -= 1
    discovered = model.get("main") or (path.stem if path.stem in names else
                                       next(iter(names)) if len(names) == 1 else None)
    simulation = re.match(r" \(simulate (\d+)x(\d+)", part.detail)
    runs = re.search(r"(?:\(|, )(\d+) runs?(?=,|\)$)", part.detail)
    match = model.get("runs")
    recipe = {"checkMain": next(reversed(names), None), "main": discovered}
    argv = [[str(raven), "quint", "check", part.path]]
    if not (simulation or runs or match):
        return argv, recipe
    if discovered not in names:
        raise ValueError(f"cannot reconcile the selected Quint main module: {part.label}")
    seed = str(model.get("seed") or 12345)
    if simulation:
        samples, steps = simulation.groups()
        if (int(samples), int(steps)) != (model.get("samples") or 1000, model.get("steps") or 60):
            raise ValueError(f"unexpected Raven simulation bounds: {part.label}")
        job = ["quint", "run", part.path, "--main", discovered, "--init", model.get("init") or "init",
               "--step", model.get("step") or "step", "--invariant", model.get("invariant") or "safe",
               "--max-samples", samples, "--max-steps", steps, "--seed", seed, "--backend", "rust",
               "--verbosity", "1"]
        # Configured counts are inputs even in a model-only scope. Raven
        # controls whether a particular selection needs the generated product.
        traces = model.get("traces") or 100
        recipe.update(samples=int(samples), steps=int(steps), traces=traces)
        argv.append(job)
    if runs and not match:
        matched = names[discovered]
        if len(matched) != int(runs[1]):
            raise ValueError(f"cannot reconcile named Quint runs: {part.label}")
        match = "^(" + "|".join(matched) + ")$"
    if match:
        recipe["namedRunTraces"] = -1 if model.get("runs") else int(runs[1])
        argv.append(["quint", "test", part.path, "--main", discovered, "--match", match, "--backend",
                     "rust", "--seed", seed, "--out-itf", "<private>/runs/{test}.itf.json"])
    return argv, recipe


def native_replay_refusals(log, plan, *, listing):
    labels = transcript_labels(plan)
    refusals = set()
    for line in transcript_lines(log):
        if listing and line.startswith("would run    ") and ": cannot be reused: " in line:
            part, reason = labeled_reason(line[len("would run    "):], ": ", labels)
            if not _prediction_reason(part, reason, labels).startswith("cannot be reused: "):
                continue
        elif not listing and line.startswith("note: ") and MISS_REASON in line:
            if _sharing_note(line, listing=False):
                continue
            part, _ = labeled_reason(line[len("note: "):], MISS_REASON, labels)
        else:
            continue
        if part.kind == "replay":
            refusals.add(part.label)
    return refusals


def historic_inputs(inputs):
    # The pre-wrapper command could not have captured the wrapper's own hash.
    return {name: value for name, value in inputs.items() if name != "driver"}


def read_historic(receipt, log, snapshot):
    """Read a coordinator-supplied, completed historical invocation as-is."""
    if not all(evidence.regular(path) for path in (receipt, log, snapshot)):
        raise ValueError("historical evidence needs private regular files")
    old = evidence.read(receipt)
    inputs = evidence.read(snapshot)
    if (set(inputs) != {"receiptHash", "logHash", "parts"}
            or inputs["receiptHash"] != evidence.digest(receipt) or inputs["logHash"] != old["logHash"]
            or not isinstance(inputs["parts"], dict)):
        raise ValueError("historical input snapshot does not identify the recorded invocation")
    if (type(old["exit"]) is not int or old["exit"] != 0
            or not 0 < old["started"] <= old["ended"]
            or old["logHash"] != evidence.digest(log)):
        raise ValueError("historical invocation has no intact successful verdict")
    if old["cmd"][1:4] != ["verify", "--jobs", "1"] or not old["cmd"][4:]:
        raise ValueError("unsupported historical verification options")
    selectors = [path_name(path) for path in old["cmd"][4:]]
    plan, _, _ = read_inventory(iter(transcript_lines(log)), legacy=False)
    if any(not any(under(part.path, path) or part.path == path for part in plan.parts.values())
           for path in selectors):
        raise ValueError("historical selector is absent from its inventory")
    _, _, ran = parse_run(log, plan, False)
    if not inputs["parts"].keys() <= plan.parts.keys():
        raise ValueError("historical input snapshot names parts outside the recorded invocation")
    rows = {}
    labels = transcript_labels(plan)
    for line in transcript_lines(log):
        if not line.startswith("ok ") or not TIME.search(line):
            continue
        part = labels[parse_part(TIME.sub("", line.split(maxsplit=1)[1])).label]
        if part.label in ran:
            rows[part.label] = line
    return {**old, "originInputs": inputs["parts"]}, plan, rows


def historic_matches(old, history, rows, label, inputs):
    part = history.parts.get(label)
    if part is None or label not in rows or old.get("originInputs", {}).get(label) != historic_inputs(inputs):
        return False
    entry = old["entries"].get(part.path)
    if (entry is None or entry["opts"] != old["cmd"][1:4] or entry["source"] != part.path
            or entry["raven"] != inputs["ravenRevision"] or entry["tool"] != inputs["raven"]["sha256"]
            or entry["platform"] != os.uname().machine or rows[label] not in entry["verdict"]):
        return False
    for name, saved in entry["inputs"].items():
        actual = inputs["files"].get(name)
        if not isinstance(actual, dict) or (saved != actual and saved != actual["sha256"]):
            return False
    return bool(entry["inputs"])


def historical_candidates(paths, keys, hits):
    candidates = {}
    for receipt in paths:
        log = receipt.with_suffix(".log")
        snapshot = receipt.with_suffix(".inputs.json")
        try:
            inputs = tuple(evidence.describe(path) for path in (receipt, log, snapshot))
            old, history, rows = read_historic(receipt, log, snapshot)
            for label in (hits & rows.keys()) - candidates.keys():
                if historic_matches(old, history, rows, label, keys[label][1]):
                    candidates[label] = inputs
        except (KeyError, TypeError, ValueError, OSError) as error:
            print(f"formal historical evidence {receipt}: {error}", file=sys.stderr)
    return candidates


def check_streams(command, directory):
    streams = command["streams"]
    return (command["exit"] == 0 and command["cleanup"] == "complete"
            and set(streams) == {"stdout", "stderr"}
            and all(evidence.intact(entry, directory) for entry in streams.values()))


def manifest_ok(index, folder, key, label, inputs, validated, cache):
    found = evidence.origin(index, folder, cache)
    if not found:
        return None
    row, attempt = found
    try:
        if row["version"] != 2 or row["exit"] != 0 or row["parts"][label] != {"key": key, "inputs": inputs}:
            return None
        if attempt not in validated:
            listing, execution = row["listing"], row["execution"]
            paths = row["paths"]
            if (not check_streams(listing, attempt / "list") or not check_streams(execution, attempt / "run")
                    or listing["argv"][1:] != ["verify", "--list", *paths]
                    or not valid_jobs_argv(execution["argv"], row["fresh"], paths)
                    or listing["argv"][0] != execution["argv"][0]):
                return None
            plan = parse_list(Path(listing["streams"]["stdout"]["path"]))
            counts, hits, executed = parse_run(Path(execution["streams"]["stdout"]["path"]), plan, row["fresh"])
            refusals = native_replay_refusals(Path(execution["streams"]["stdout"]["path"]), plan, listing=False)
            if (plan.inventory() != row["inventory"] or sorted(executed) != row["executed"]
                    or list(counts) != row["counts"] or not row["imports"].keys() <= hits
                    or sorted(refusals) != row["nonreusableReplays"]):
                return None
            validated[attempt] = {}
        if label in row["executed"] and label not in row["nonreusableReplays"]:
            return evidence.read(index)["manifest"]
        if label in row["imports"]:
            metadata, stream, snapshot = row["imports"][label]
            archive = Path(metadata["path"]).parent
            histories = validated[attempt]
            if archive not in histories:
                if archive.parent != attempt or not all(evidence.intact(item, archive)
                                                        for item in (metadata, stream, snapshot)):
                    return None
                histories[archive] = read_historic(*(Path(item["path"]) for item in (metadata, stream, snapshot)))
            old, history, rows = histories[archive]
            if historic_matches(old, history, rows, label, inputs):
                return evidence.read(index)["manifest"]
    except (KeyError, TypeError, ValueError, OSError):
        return None
    return None


def archive_historical(attempt, candidates, reused, keys):
    imports = {}
    archives = {}
    for label in sorted(reused & candidates.keys()):
        pair = candidates[label]
        metadata = pair[0]
        if metadata["path"] not in archives:
            directory = Path(tempfile.mkdtemp(prefix="historical.", dir=attempt))
            copy = []
            for item, name in zip(pair, ("receipt.json", "recorded.log", "inputs.json"), strict=True):
                with Path(item["path"]).open("rb") as source, (directory / name).open("xb") as target:
                    shutil.copyfileobj(source, target)
                    target.flush()
                    os.fsync(target.fileno())
                entry = evidence.describe(directory / name)
                if any(entry[field] != item[field] for field in ("length", "sha256")):
                    raise ValueError("historical evidence changed during import")
                copy.append(entry)
            evidence.sync_dir(directory)
            old, history, rows = read_historic(*(Path(item["path"]) for item in copy))
            archives[metadata["path"]] = copy, old, history, rows
        copy, old, history, rows = archives[metadata["path"]]
        if not historic_matches(old, history, rows, label, keys[label][1]):
            raise ValueError(f"historical replay of evidence no longer matches {label}")
        imports[label] = copy
    return imports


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
    lean = {}
    if not plan.native:
        for part in plan.parts.values():
            if part.kind in {"proof", "definitions"}:
                lean.setdefault(part.path, set()).add(part.label)
    depends = {}
    for label, (_, inputs) in keys.items():
        needs = set(inputs["dependencies"])
        for path in inputs["options"].get("localImports", ()):
            needs.update(lean.get(path, ()))
        depends[label] = needs

    by_path = {path: set() for path in gaps}
    for part in plan.parts.values():
        path = Path(part.path)
        for parent in (path, *path.parents):
            selector = parent.as_posix()
            if selector in by_path:
                by_path[selector].add(part.label)
    closures = {}
    coverage = Counter()
    for path, children in by_path.items():
        closure = set()
        pending = list(children)
        while pending:
            label = pending.pop()
            if label not in closure:
                closure.add(label)
                pending.extend(depends[label] - closure)
        closures[path] = closure
        coverage.update(closure)
    selected = set(gaps)
    for path, children in sorted(by_path.items()):
        if children and all(coverage[label] > 1 for label in children):
            selected.remove(path)
            coverage.subtract(closures[path])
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

            # Only an explicit coordinator handoff enables historical intake.
            # It must carry the independently recorded operation inputs.
            historical_paths = tuple(Path(path).resolve() for path in
                                     os.environ.get("NOKO_FORMAL_GROUP_HISTORY", "").split(os.pathsep) if path)
            validated, cache, known = {}, {}, {}

            def origins(labels):
                for label in labels - known.keys():
                    key, inputs = keys[label]
                    index = folder / f"group-pass-{key}.json"
                    known[label] = manifest_ok(index, folder, key, label, inputs, validated, cache)
                return {label: known[label] for label in labels if known[label]}

            def execute(attempt, listed, current, paths, force, reason, candidates=None):
                command, log = launch(formal, attempt, "run",
                                      [str(raven), "verify", *(["--fresh"] if force else []),
                                       "--jobs", group_jobs(), *paths])
                show(command)
                row = dict(version=2, gate=gate, paths=paths, inventory=current.inventory(), listing=listed,
                           execution=command, exit=command["exit"], fresh=force, reason=reason, products=[],
                           parts={label: dict(key=keys[label][0], inputs=keys[label][1]) for label in current.parts})
                manifest = attempt / "result.json"
                try:
                    check_drift()
                    if command["exit"]:
                        return command["exit"]
                    counts, maybe_reused, executed = parse_run(log, current, force)
                    refusal = native_replay_refusals(log, current, listing=False) if current.native else set()
                    listed_log = Path(listed["streams"]["stdout"]["path"])
                    prior_refusal = native_replay_refusals(listed_log, current, listing=True) if current.native else set()
                    if maybe_reused & prior_refusal:
                        raise ValueError("Raven reused a replay whose inputs it could not classify")
                    if not current.native and any(keys[label][1]["runtime"] == "native-classification-required"
                                                  for label in maybe_reused):
                        raise ValueError("replay lacks declared inputs and a native reuse verdict")
                    # The invocation ran after preflight validation. Check
                    # the durable artifacts again at the point of use.
                    if maybe_reused:
                        validated.clear()
                        cache.clear()
                        for label in maybe_reused:
                            known.pop(label, None)
                    matched = origins(maybe_reused)
                    candidates = candidates or {}
                    missing = maybe_reused - matched.keys() - candidates.keys()
                    row.update(counts=list(counts), executed=sorted(executed), nonreusableReplays=sorted(refusal),
                               origins={label: matched[label] for label in sorted(matched)})
                    if missing:
                        evidence.write(gaps_file, {"keys": {label: keys[label][0] for label in sorted(missing)}},
                                       replace=True)
                        raise ValueError(f"Raven reused parts without executed origins: {', '.join(sorted(missing))}")
                    row["imports"] = archive_historical(attempt, candidates, maybe_reused - matched.keys(), keys)
                except (OSError, ValueError) as error:
                    row.update(exit=1, error=str(error))
                    raise ValueError(f"{error}; group log {log}") from error
                finally:
                    evidence.write(manifest, row)
                origin = evidence.describe(manifest)
                for label in (executed - refusal) | row["imports"].keys():
                    key, _ = keys[label]
                    evidence.write(folder / f"group-pass-{key}.json", {"manifest": origin}, replace=True)
                    known[label] = origin
                print(f"formal group {gate}: {counts[0]} ran, {counts[1]} reused, {log}", file=sys.stderr)
                return 0

            old_gaps = evidence.read_index(gaps_file) or {}
            candidates = {}
            gaps = set()
            if not fresh:
                predicted = set(plan.hits)
                if not plan.native:
                    # Old aggregate-only transcripts can leave an ambiguous
                    # set. A native listing supplies fresh per-label decisions.
                    previous = old_gaps.get("keys", {})
                    if isinstance(previous, dict):
                        predicted.update(label for label, (key, _) in keys.items() if previous.get(label) == key)
                missing = predicted - origins(predicted).keys()
                if plan.native and historical_paths:
                    candidates = historical_candidates(historical_paths, keys, missing)
                gaps = missing - candidates.keys()
            if gaps:
                # A source selector also selects its siblings and its
                # dependency closure. Let the validated native list show it.
                gap_paths = {plan.parts[label].path for label in gaps}
                repair_paths = repair_selectors(plan, keys, gap_paths)
                if not repair_paths or any(not (root / path).exists() for path in repair_paths):
                    raise ValueError("no safe source selection for Raven repair")
                repair, repair_list, repair_plan = listing(repair_paths, plan)
                if not gaps <= repair_plan.parts.keys():
                    raise ValueError("fresh repair omitted a part without an executed origin")
                check_drift()
                reason = "missing executed origin: " + ", ".join(sorted(gaps))
                if same_plan(repair_plan, plan):
                    status = execute(attempt, listed, plan, selectors, True, reason)
                    if status == 0:
                        evidence.write(gaps_file, {"keys": {}}, replace=True)
                    return status
                status = execute(repair, repair_list, repair_plan, repair_paths, True, reason)
                if status:
                    return status
                attempt, listed, relisted = listing(selectors)
                if not same_plan(plan, relisted) or plan.outside != relisted.outside:
                    raise ValueError("Raven original selection changed after repair")
                plan = relisted
                check_drift()
            status = execute(attempt, listed, plan, selectors, fresh, "mandatory freshness" if fresh else "", candidates)
            if status == 0 and old_gaps:
                evidence.write(gaps_file, {"keys": {}}, replace=True)
            return status
