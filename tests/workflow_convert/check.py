#!/usr/bin/env python3
"""Gate for `noko workflow convert`.

Run by `mise run verify:workflow-convert` with the check binary as the argument.
It reuses the run directory, process and fixture helpers of the definition edit
gate. Expected values are written here, never taken from a second run of the
product. No network, private HOME, synthetic folders.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

_spec = importlib.util.spec_from_file_location(
    "definition_edit_gate", Path(__file__).resolve().parents[1] / "definition_edits" / "check.py")
edits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edits)

ROOT, RUN, require, run = edits.ROOT, edits.RUN, edits.require, edits.run
PACKAGE = "odin/workflowconvert"
FIXTURES = ROOT / "tests" / "workflow_convert" / "fixtures"
LIMIT = 1800
SENTINEL = "SENTINEL-OUTSIDE-9b1c"
ID = "worker-only-single-step"

GOLDEN = """{
  "entryStepId": "input",
  "format": "noko-plan-1",
  "id": "worker-only-single-step",
  "nodes": [
    {
      "id": "input",
      "kind": "literal",
      "text": {
        "param": "workflowInput"
      }
    },
    {
      "agentSandbox": "read-only",
      "id": "main-worker",
      "kind": "agent"
    }
  ],
  "parameters": [
    {
      "default": "{}",
      "name": "workflowInput",
      "type": "text"
    }
  ],
  "steps": [
    {
      "id": "input",
      "nodeId": "input"
    },
    {
      "id": "main-worker",
      "input": {
        "kind": "prefix",
        "value": "Work only on the current node responsibility and return concise business JSON.\\n\\nComplete the assigned workflow step for worker-only-single-step.\\n\\nSummarize the completion result as business JSON only.\\n\\nInput:\\n"
      },
      "nodeId": "main-worker"
    }
  ],
  "transitions": [
    {
      "fromStepId": "input",
      "target": {
        "kind": "local",
        "toStepId": "main-worker"
      }
    }
  ]
}
"""

NOTES = (
    ("description-not-kept", "workflow", "description"),
    ("limit-not-kept", "workflow", "defaults.maxLoopIterations"),
    ("limit-not-kept", "workflow", "defaults.nodeTimeoutMs"),
    ("system-prompt-joined", "workflow", "prompts.workerSystemPromptTemplate"),
    ("model-not-kept", "node main-worker", "executionBackend"),
    ("model-not-kept", "node main-worker", "model"),
    ("result-limit", "workflow", ""),
)


# -- static and unit gates ---------------------------------------------------

def boundaries():
    run("deps-convert", ["python", "-B", edits.DEPS, PACKAGE, "--require", "odin/flowplan", "--require",
                         "odin/workflowcli", "--forbid", "odin/catalog", "--forbid", "odin/cmd", "--forbid",
                         "odin/runhost", "--forbid", "vendor"])
    run("deps-workflowcli", ["python", "-B", edits.DEPS, "odin/workflowcli", "--forbid", "odin/catalog",
                             "--forbid", "odin/cmd", "--forbid", "odin/flowplan", "--forbid", "vendor"])
    run("deps-host", ["python", "-B", edits.DEPS, "odin/cmd/noko", "--require", PACKAGE])


def unit():
    count = sum(len(re.findall(r"^@\(test\)$", path.read_text(), re.M))
                for path in (ROOT / PACKAGE).glob("*_test.odin"))
    require(count >= 24, f"only {count} unit tests")
    for mode in check_modes.select(("none", "speed")):
        out = run(f"unit-{mode}", ["odin", "test", PACKAGE, "-vet", f"-o:{mode}", *edits.MEMORY,
                                   f"-out:{RUN}/unit-{mode}"])
        require(re.search(rf"Finished {count} tests", out), f"unit-{mode} did not run exactly {count} tests")


MUTANTS = (
    ("branch", "judge.odin", 'refuse(j, .Branch, where_, "transitions")', "", "each_refusal_has_its_name"),
    ("order", "derive.odin", "return len(a.source) > len(b.source)", "return len(a.source) < len(b.source)",
     "replacements_run_longest_first"),
    ("text", "types.odin", "MAX_TEXT         :: 4096", "MAX_TEXT         :: 4097", "prompt_limits"),
    ("placeholder", "prompt.odin", "refuse(j, .Prompt_Placeholder, where_, field, name[:min(len(name), MAX_NAME)])",
     "", "unknown_placeholder_is_refused_by_name"),
    ("failed", "emit.odin", "if watched.failed do return nil, false", "", "allocation_failure_publishes_nothing"),
)


def mutant(case):
    """Each mutant edits a private copy, so the checkout source never changes."""
    name, file, clean, broken, test = case
    copy = RUN / f"mutant-{name}"
    shutil.copytree(ROOT / PACKAGE, copy / PACKAGE)
    for part in ("odin/workflowcli", "odin/flowplan", "odin/agentaccess"):
        shutil.copytree(ROOT / part, copy / part, ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
    target = copy / PACKAGE / file
    text = target.read_text()
    require(text.count(clean) == 1, f"mutant {name} does not select exactly one site")
    target.write_text(text.replace(clean, broken))
    out = run(f"mutant-{name}", ["odin", "test", copy / PACKAGE, *check_modes.plain(), *edits.MEMORY,
                                 f"-define:ODIN_TEST_NAMES=workflowconvert.{test}", f"-out:{RUN}/test-{name}"],
              expect=(1,))
    require(test in out and "Finished 1 test" in out, f"mutant {name} did not fail {test}")


def mutants():
    with ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(mutant, MUTANTS))


# -- processes ---------------------------------------------------------------

def convert(f, *args, expect=0):
    p = subprocess.run([f.binary, "workflow", "convert", *args], cwd=f.job / "cwd", env=f.env, pass_fds=f.fds,
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
    require(p.returncode == expect, f"{args} exit {p.returncode} want {expect}: {p.stdout[:600]!r} {p.stderr[:600]!r}")
    require(SENTINEL.encode() not in p.stdout + p.stderr, f"{args} printed outside content")
    return p.stdout.decode(), p.stderr.decode()


def tree(path):
    """Names, types, modes, contents and link targets below path."""
    digest = hashlib.sha256()
    for entry in sorted(path.rglob("*")):
        info = os.lstat(entry)
        digest.update(f"{entry.relative_to(path)}\0{info.st_mode}\0".encode())
        if stat.S_ISLNK(info.st_mode):
            digest.update(os.readlink(entry).encode())
        elif stat.S_ISREG(info.st_mode):
            digest.update(entry.read_bytes())
        digest.update(b"\0")
    return digest.hexdigest()


def put(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)
    return path


def place(f, fixture, target):
    shutil.copytree(FIXTURES / fixture, f.job / "cwd" / target)
    return f.job / "cwd" / target


def job(binary, stack):
    return edits.Fixture(binary, None, stack)


def staged(path):
    return [name for name in os.listdir(path) if name.startswith(".noko-convert-")]


def report_and_publish(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    source = place(f, "worker", "src/worker")
    before = tree(cwd / "src")

    out, _ = convert(f, "src/worker", "--output", "json")
    notes = [{"code": c, "detail": "", "field": k, "where": w} for c, w, k in NOTES]
    expected = {"converted": [{"file": None, "id": ID, "notes": notes, "source": str(source)}], "refused": []}
    require(out == json.dumps(expected, separators=(",", ":"), sort_keys=True) + "\n", f"json report {out!r}")
    require(sorted(os.listdir(cwd)) == ["src"] and not os.listdir(f.job / "home"), "a report wrote a file")

    out, _ = convert(f, "src/worker", "--dir", "out")
    target = cwd / "out" / f"{ID}.json"
    lines = "".join(f"  note {c}: {w}{', ' + k if k else ''}\n" for c, w, k in NOTES)
    require(out == f"converted {ID} -> {target}\n{lines}", f"text report {out!r}")
    require(stat.S_IMODE(os.lstat(cwd / "out").st_mode) == 0o700, "directory mode")
    require(stat.S_IMODE(os.lstat(target).st_mode) == 0o600, "file mode")
    require(target.read_bytes() == GOLDEN.encode(), "published bytes")
    require(not staged(cwd / "out"), "a staged file was left behind")

    # The product accepts its own result through validate, import and show.
    p = subprocess.run([binary, "workflow", "validate", "--check-agent", "--file", f"out/{ID}.json"], cwd=cwd,
                       env=f.env, pass_fds=f.fds, stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
    require(p.returncode == 0, f"validate exit {p.returncode}: {p.stderr[:600]!r}")
    f.call("catalog", "init")
    require(f.call("import", "out") == f"{ID}\n".encode(), "import reply")
    require(json.loads(f.call("show", ID)) == json.loads(GOLDEN), "stored definition")

    stamp = os.lstat(target).st_mtime_ns
    out, _ = convert(f, "src/worker", "--dir", "out", expect=1)
    require(f"  refused output-exists: document: {ID}.json\n" in out, f"second run {out!r}")
    require(target.read_bytes() == GOLDEN.encode() and os.lstat(target).st_mtime_ns == stamp,
            "an existing file was replaced")
    require(not staged(cwd / "out"), "a staged file was left behind")

    (cwd / "sealed").mkdir(mode=0o500)
    out, _ = convert(f, "src/worker", "--dir", "sealed", expect=1)
    require("  refused write-failed: document" in out, f"read-only directory {out!r}")
    (cwd / "sealed").chmod(0o700)
    require(not os.listdir(cwd / "sealed"), "a read-only directory got a file")

    for inside in ("src/worker", "src/worker/out"):
        _, err = convert(f, "src/worker", "--dir", inside, expect=2)
        require(err == "workflow convert: --dir must be outside every source folder\n", f"inside {err!r}")

    reader, writer = os.pipe()
    os.close(reader)
    try:
        p = subprocess.run([binary, "workflow", "convert", "src/worker"], cwd=cwd, env=f.env, pass_fds=f.fds,
                           stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE, timeout=LIMIT)
    finally:
        os.close(writer)
    require(p.returncode == 1, f"closed stdout exit {p.returncode}")
    require(tree(cwd / "src") == before, "a source folder changed")


def refusals(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    place(f, "worker", "mixed/a-good")
    bad = place(f, "branching", "mixed/b-branch")
    before = tree(cwd / "mixed")
    out, _ = convert(f, "mixed", "--dir", "out", expect=1)
    require(os.listdir(cwd / "out") == [f"{ID}.json"], "one refusal stopped the others")
    require(f"refused review-loop ({bad})\n  note full-access: node n, agentSandbox\n"
            "  refused branch: step review, label\n" in out, f"branch report {out!r}")
    require(tree(cwd / "mixed") == before, "a source folder changed")

    put(cwd / "formats" / "w.yaml", "id: a\n")
    put(cwd / "formats" / "t" / "workflow.toml", "id = 'b'\n")
    out, _ = convert(f, "formats", expect=1)
    require(out.count("  refused yaml-or-toml: document\n") == 2, f"formats {out!r}")


def parents(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    place(f, "child", "child")
    place(f, "base", "base")
    before = tree(cwd)
    out, _ = convert(f, "child", "--base", "base", "--output", "json")
    report = json.loads(out)
    require([r["id"] for r in report["converted"]] == ["child"] and not report["refused"], f"base {out!r}")
    require(tree(cwd) == before, "a source folder changed")


def links(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    outside = f.job / "home"
    put(outside / "prompt.md", SENTINEL)
    put(outside / "nodes" / "node-main-worker.json", json.dumps({"prompt": SENTINEL}))
    put(cwd / "secret.json", json.dumps({"prompt": SENTINEL}))

    prompt = place(f, "worker", "linked-prompt")
    (prompt / "prompts" / "main-worker.md").unlink()
    (prompt / "prompts" / "main-worker.md").symlink_to(outside / "prompt.md")
    folder = place(f, "worker", "linked-folder")
    shutil.rmtree(folder / "nodes")
    (folder / "nodes").symlink_to(outside / "nodes")
    parent = place(f, "worker", "parent-path")
    text = (parent / "workflow.json").read_text()
    require(text.count("nodes/node-main-worker.json") == 1, "fixture changed")
    (parent / "workflow.json").write_text(text.replace("nodes/node-main-worker.json", "../secret.json"))
    before = tree(cwd)
    for name, field in (("linked-prompt", "promptTemplateFile"), ("linked-folder", "nodeFile"),
                        ("parent-path", "nodeFile")):
        out, _ = convert(f, name, "--dir", f"out-{name}", expect=1)
        require(f"  refused file-unreadable: node main-worker, {field}\n" in out, f"{name} {out!r}")
        require(not os.listdir(cwd / f"out-{name}"), f"{name} wrote a file")
        (cwd / f"out-{name}").rmdir()

    place(f, "worker", "real")
    (cwd / "link").symlink_to(cwd / "real")
    put(cwd / "scan" / "ok.json", '{"id":"ok","nodes":[{"id":"n","kind":"agent","prompt":"P"}]}')
    (cwd / "scan" / "z.json").symlink_to(cwd / "secret.json")
    before = tree(cwd)
    for name, message in (("link", f"convert path must not be a symlink: {cwd}/link\n"),
                          ("scan", f"convert directory contains symlink: {cwd}/scan/z.json\n")):
        out, err = convert(f, name, "--dir", "none", expect=1)
        require(out == "" and err == message, f"{name} {err!r}")
        require(not (cwd / "none").exists(), f"{name} created the directory")
    require(tree(cwd) == before, "a source folder changed")


def destinations(binary, stack):
    """A destination that cannot be verified gets no directory and no file."""
    f = job(binary, stack)
    cwd = f.job / "cwd"
    place(f, "worker", "src/worker")
    prefixes = [cwd / "d1", cwd / "d1" / "d2", cwd / "d1" / "d2" / "d3"]
    prefixes[-1].mkdir(parents=True)
    for prefix in prefixes:
        mode = stat.S_IMODE(os.lstat(prefix).st_mode)
        prefix.chmod(0o000)
        try:
            out, err = convert(f, "src/worker", "--dir", "d1/d2/d3/out", expect=1)
        finally:
            prefix.chmod(mode)
        require(out == "" and err == f"cannot create directory '{prefixes[-1] / 'out'}'\n", f"{prefix.name} {err!r}")
        require(not (prefixes[-1] / "out").exists(), f"{prefix.name}: the directory was made")
    # A missing leaf outside every source is still made, private.
    convert(f, "src/worker", "--dir", "d1/d2/d3/out")
    require(stat.S_IMODE(os.lstat(prefixes[-1] / "out").st_mode) == 0o700, "directory mode")

    # A closed standard output leaves the committed file.
    reader, writer = os.pipe()
    os.close(reader)
    try:
        p = subprocess.run([binary, "workflow", "convert", "src/worker", "--dir", "kept"], cwd=cwd, env=f.env,
                           pass_fds=f.fds, stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE,
                           timeout=LIMIT)
    finally:
        os.close(writer)
    require(p.returncode == 1, f"closed stdout exit {p.returncode}")
    require((cwd / "kept" / f"{ID}.json").read_bytes() == GOLDEN.encode(), "the committed file changed")
    require(not staged(cwd / "kept"), "a staged file was left behind")


def usage(binary, stack):
    f = job(binary, stack)
    _, err = convert(f, expect=2)
    require(err == "workflow convert: at least one PATH is required\n", f"usage {err!r}")
    out, _ = convert(f, "--help")
    require(out.startswith("usage: noko workflow convert PATH..."), f"help {out!r}")
    require(not os.listdir(f.job / "cwd") and not os.listdir(f.job / "home"), "usage wrote a file")


def processes(binary):
    with ExitStack() as stack:
        for case in (report_and_publish, refusals, parents, links, destinations, usage):
            case(binary, stack)
            print(f"{case.__name__}: ok", flush=True)


def main():
    require(len(sys.argv) == 2, "usage: check.py <noko binary>")
    binary = str(Path(sys.argv[1]).resolve(strict=True))
    os.chdir(ROOT)
    boundaries()
    unit()
    mutants()
    processes(binary)
    print(f"workflow convert gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
