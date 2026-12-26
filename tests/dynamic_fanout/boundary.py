"""Enforce the flowgraph boundary using Odin's exported source closures."""
from collections import deque
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402

CONSUMERS = ("odin/flowrun", "odin/runstate")
GRAPH = Path("odin/flowgraph")
PLAN = Path("odin/flowplan")
HOST = Path("odin/planhost")
TOKENS = re.compile(r"""//[^\n]*|/\*|\*/|"(?:\\.|[^"\\])*"|`[^`]*`|'(?:\\.|[^'\\])*'|\w+|\S""", re.S)
BLOCK = re.compile(r"/\*|\*/")


def imports(source):
    """Read package imports, including aliases, outside comments and literals."""
    offset = 0
    previous = ""
    state = ""
    while match := TOKENS.search(source, offset):
        token, offset = match[0], match.end()
        if token == "/*":
            depth = 1
            while depth:
                end = BLOCK.search(source, offset)
                if end is None:
                    raise ValueError("unterminated Odin comment")
                offset = end.end()
                depth += 1 if end[0] == "/*" else -1
            continue
        if token.startswith("//"):
            continue
        if state:
            if token.startswith(('"', '`')):
                yield token[1:-1]
                state = ""
            elif state == "package" and token.isidentifier():
                state = "alias"
            else:
                raise ValueError(f"unrecognized Odin import near {token!r}")
        elif token == "import" and previous != "foreign":
            state = "package"
        previous = token
    if state:
        raise ValueError("incomplete Odin import")


def compiler_graph(tree, entry, work, tests):
    extension = "" if tests else ".o"
    artifact = work / ("entry" + extension)
    sources = work / "sources.json"
    mode = ["-build-mode:test"] if tests else ["-build-mode:obj", "-no-entry-point"]
    subprocess.run(["odin", "build", entry, *mode, *check_modes.plain(),
                    f"-out:{artifact}", "-export-dependencies:json",
                    f"-export-dependencies-file:{sources}"], cwd=tree, check=True, timeout=1800)

    # Vendor is linked in the staged mirrors. Map any physical vendor path
    # back to the same package name as the corresponding relative import.
    vendor = (tree / "vendor").resolve()
    generated = vendor / "odin-http-client/.raven"
    tls = generated.resolve()
    odin = Path(subprocess.check_output(["odin", "root"], text=True).strip()).resolve()

    def local(path):
        path = path.resolve()
        if path.is_relative_to(tls):
            return Path("vendor/odin-http-client/.raven") / path.relative_to(tls)
        if path.is_relative_to(tree):
            return path.relative_to(tree)
        if path.is_relative_to(vendor):
            return Path("vendor") / path.relative_to(vendor)
        if any(path.is_relative_to(odin / folder) for folder in ("base", "core", "vendor")):
            return None
        raise ValueError(f"unknown source root for {path}")

    files = [p for f in json.loads(sources.read_text())["source_files"] if (p := local(Path(f))) is not None]
    directories = {p.parent for p in files}
    graph = {directory: set() for directory in directories}
    for file in files:
        for spelling in imports((tree / file).read_text()):
            if ":" in spelling:
                if spelling.partition(":")[0] not in ("base", "core", "vendor"):
                    raise ValueError(f"{file}: unknown import collection {spelling!r}")
                continue
            target = local(tree / file.parent / spelling)
            if target not in directories:
                raise ValueError(f"{file}: import {spelling!r} missing from compiler source list")
            graph[file.parent].add(target)
    return graph


def paths(graph, entry, cut=None):
    seen = {entry: (entry,)}
    queue = deque([entry])
    while queue:
        node = queue.popleft()
        for target in sorted(graph[node]):
            if target != cut and target not in seen:
                seen[target] = (*seen[node], target)
                queue.append(target)
    return seen


def violation(graph, name):
    entry = Path(name)
    reachable = paths(graph, entry)
    if set(reachable) != set(graph):
        raise ValueError(f"{name}: import traversal disagrees with the compiler closure")
    if not {GRAPH, PLAN, HOST} <= set(reachable):
        raise ValueError(f"{name}: missing flowgraph, planhost or flowplan")
    if any(path != PLAN and path.is_relative_to(PLAN) for path in reachable):
        raise ValueError(f"{name}: unexpected flowplan subpackage")
    bypass = paths(graph, entry, GRAPH).get(PLAN)
    if bypass:
        return " -> ".join(map(str, bypass))
    return None


def check(tree, entry, work, tests, expected=None):
    work.mkdir()
    got = violation(compiler_graph(tree, entry, work, tests), entry)
    if got != expected:
        raise ValueError(f"{entry}: expected bypass {expected!r}, got {got!r}")
    print(f"{entry} {'test' if tests else 'production'}: {got or 'route goes through flowgraph'}", flush=True)


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / ".raven", prefix="fanout-boundary.") as scratch:
        work = Path(scratch).resolve()
        for entry in CONSUMERS:
            for tests in (False, True):
                check(ROOT, entry, work / (Path(entry).name + ("-tests" if tests else "")), tests)

        tree = work / "mirror"
        shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
        for name in ("examples", "vendor"):
            (tree / name).symlink_to(ROOT / name)
        for entry in CONSUMERS:
            source = tree / entry / "boundary_control.odin"
            source.write_text(f'package {Path(entry).name}\nimport direct "../flowplan"\n')
            check(tree, entry, work / ("direct-" + Path(entry).name), False, f"{entry} -> {PLAN}")
            source.unlink()
        helper = tree / "odin/boundary_helper"
        helper.mkdir()
        (helper / "helper.odin").write_text('package boundary_helper\nimport plan "../flowplan"\n')
        source = tree / CONSUMERS[0] / "boundary_control_test.odin"
        source.write_text('package flowrun\nimport helper "../boundary_helper"\n')
        check(tree, CONSUMERS[0], work / "helper", True, f"{CONSUMERS[0]} -> odin/boundary_helper -> {PLAN}")
        source.unlink()
        check(tree, CONSUMERS[0], work / "restored", True)


if __name__ == "__main__":
    main()
