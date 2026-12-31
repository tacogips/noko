#!/usr/bin/env python3
"""Offline service-child acceptance. Run with a built CLI and Darwin host-test binary."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import fcntl
from hashlib import sha256
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "service_manifest"))
from process_check import Fx, Op, Src, all_rows, compact, hs, revision, u64, write_file

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "odin/cmd/noko-service-list/main.c"
CHILD = "shared/command/list"
HANDLER = "darwin-list-v1"


def digest(data):
    return sha256(data).hexdigest()


def fixture(data):
    graph = Fx([
        Src("pkg", "package", "packaged", "1.0.0", ["shared"]),
        Src("local", "local", "author", "1.0.0", ["shared"]),
        Src("shared", "package", "shared", "1.0.0", [], [
            Op("command", "list", "bin/list", args=("--fixed",), timeout=120,
               flags=[("verbose", False, True)]),
            Op("command", "tail", "other/list", args=("--unused",)),
        ]),
    ])
    graph.entry_data["shared", "bin/list"] = data
    graph.entry_data["shared", "other/list"] = b"#!/bin/sh\n: > mark-unbound\n"
    return graph


def policy_dir(home):
    target = home / ".noko" / "service"
    target.parent.mkdir(mode=0o700, exist_ok=True)
    target.mkdir(mode=0o700, exist_ok=True)
    return target


@contextmanager
def policy_lock(target):
    fd = os.open(target, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def approve(target, data):
    with policy_lock(target):
        if data is None:
            (target / "list.sha256").unlink(missing_ok=True)
        else:
            pending = target / "new.sha256"
            write_file(pending, (digest(data) + "\n").encode())
            pending.replace(target / "list.sha256")


def expected(graph, root, builtin_origins, approved, available=True):
    rows, origins = all_rows(graph, builtin_origins)
    rev = revision(graph, rows, origins)
    child = next(row for row in rows if row["id"] == CHILD)
    entry = sha256(graph.entry_data["shared", "bin/list"]).digest()
    st = root.stat()
    sm_commit = sha256(hs("service-selection-v1") + bytes.fromhex(rev) + bytes.fromhex(child["digest"]) + u64(3)).digest()
    selection = digest(b"".join(map(hs, [
        "noko-service-child-selection-v1", sm_commit, "reader",
        u64(st.st_dev & 0xffffffff), u64(st.st_ino),
        graph.package_root, graph.local_root, HANDLER,
        sha256(approved).digest() if approved is not None else bytes(32), entry,
    ])))
    return {
        "id": CHILD, "version": graph.get("shared").version,
        "input": child["input"], "output": child["output"],
        "package_parent": {"key": graph.package_root, "origin": origins[graph.package_root].hex()},
        "local_parent": {"key": graph.local_root, "origin": origins[graph.local_root].hex()},
        "child_origin": origins["shared"].hex(), "entry_sha256": entry.hex(),
        "revision": rev, "required_scopes": ["read"], "available": available,
        "selection": selection,
    }


def receipt(inspected, items):
    result = {"items": items}
    return {**inspected, "handler": HANDLER, "result": result,
            "result_sha256": digest(compact(result).encode())}


def repin(graph, root):
    write_file(root / "host-pins.json", compact(graph.pins_dict()).encode())


class Driver:
    def __init__(self, binary, base):
        self.bin = binary
        self.base = base
        self.cwd = base / "cwd"
        self.cwd.mkdir(mode=0o700)
        self.home = base / "home"
        self.home.mkdir(mode=0o700)
        self.policy = policy_dir(self.home)
        self.env = dict(HOME=str(self.home), TMPDIR=str(base), PATH="/usr/bin:/bin",
                        SERVICE_CHILD_SYNTHETIC="must-never-arrive-at-helper")
        old = self.run(["service", "discover", "--profile", "reader"])
        assert old.returncode == 0, old
        self.origins = {row["id"]: row["originDigest"] for row in json.loads(old.stdout)["rows"]}

    def run(self, args):
        argv = [str(self.bin), *map(str, args)]
        with subprocess.Popen(argv, env=self.env, cwd=self.cwd, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                stdout, stderr = child.communicate(timeout=15)
            except subprocess.TimeoutExpired:
                child.kill()
                # The supervisor owns the inherited diagnostic pipe until it
                # sees owner EOF, reaps the wrapper and discards its copy.
                child.communicate(timeout=10)
                raise
        proc = subprocess.CompletedProcess(argv, child.returncode, stdout, stderr)
        assert str(self.base).encode() not in proc.stdout + proc.stderr, proc
        assert b"must-never-arrive-at-helper" not in proc.stdout + proc.stderr, proc
        return proc

    @staticmethod
    def args(verb, root, profile="reader", child=CHILD):
        return ["service", "child", verb, "--root", str(root), "--profile", profile, "--id", child]

    def inspect(self, root):
        run = self.run(self.args("inspect", root))
        assert (run.returncode, run.stderr) == (0, b""), run
        return json.loads(run.stdout)

    def invoke(self, root, row, *extra, profile="reader", auth=True):
        return self.run(self.args("invoke", root, profile) + [
            "--selection", row["selection"], *(["--authorize-read"] if auth else []), *extra,
        ])

    @staticmethod
    def refused(run, reason):
        assert (run.returncode, run.stdout, run.stderr) == (
            1, b"", f"noko: refused: {reason}\n".encode()), run

    def success(self, root, row, items):
        run = self.invoke(root, row)
        assert (run.returncode, run.stderr) == (0, b""), run
        assert json.loads(run.stdout) == receipt(row, items), run
        self.clean()

    def clean(self):
        assert not list(self.policy.glob("child-*"))
        assert not list(self.cwd.iterdir())


def build(cc, target, source, *defines):
    subprocess.run([str(cc), "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-Wl,-adhoc_codesign", *defines, str(source), "-o", str(target)],
                   check=True, timeout=30)
    return target.read_bytes()


def shared_child_launch(d, original, alternate):
    root = d.base / "shared"
    graph = fixture(original)
    graph.render(str(root))

    for tail in ([], ["inspect"], ["invoke"]):
        help_result = d.run(["service", "child", *tail, "--help"])
        assert help_result.returncode == 0 and b"--authorize-read" in help_result.stdout, help_result
    guide = d.run(["help", "service"])
    assert guide.returncode == 0 and b"noko service child invoke" in guide.stdout, guide
    assert d.run(d.args("inspect", root) + ["--scope", "read"]).returncode == 2
    d.refused(d.run(d.args("inspect", root, "inspect")), "denied")
    d.refused(d.run(d.args("inspect", root, child="shared/command/tail")), "unavailable")

    without_approval = d.inspect(root)
    assert without_approval == expected(graph, root, d.origins, None, False)
    d.refused(d.invoke(root, without_approval), "denied")
    approve(d.policy, original)
    first = d.inspect(root)
    assert first == expected(graph, root, d.origins, original)
    d.refused(d.invoke(root, first, auth=False), "denied")
    d.refused(d.invoke(root, first, profile="inspect"), "denied")
    assert d.invoke(root, first, "--verbose").returncode == 2
    assert d.invoke(root, first, "--authorize-read").returncode == 2

    def discover():
        outcome = d.run(["service", "discover", "--root", root, "--profile", "reader"])
        assert outcome.returncode == 0, outcome
        return json.loads(outcome.stdout)["rows"]

    rows_before = discover()
    selected = [row for row in rows_before if row["id"] == CHILD]
    assert len(selected) == 1 and selected[0]["availability"] == "declared", selected
    d.success(root, first, ["list"])
    approve(d.policy, alternate)
    d.refused(d.invoke(root, first), "denied")
    approve(d.policy, original)

    child_path = root / "shared/bin/list"
    old_hash = digest(child_path.read_bytes())
    assert old_hash == first["entry_sha256"]
    assert len(alternate) == len(original) and alternate != original
    write_file(child_path, alternate, 0o700)
    d.refused(d.invoke(root, first), "stale_selection")
    approve(d.policy, None)
    d.refused(d.invoke(root, first), "denied")  # unreadable graph would otherwise be stale

    approve(d.policy, original)
    graph.entry_data["shared", "bin/list"] = alternate
    repin(graph, root)
    unapproved = d.inspect(root)
    assert unapproved == expected(graph, root, d.origins, original, False)
    d.refused(d.invoke(root, first), "stale_selection")
    d.refused(d.invoke(root, unapproved), "unavailable")

    approve(d.policy, alternate)
    next_row = d.inspect(root)
    assert next_row == expected(graph, root, d.origins, alternate)
    for field in ("package_parent", "local_parent", "child_origin", "entry_sha256", "selection", "revision"):
        assert next_row[field] != first[field], field
    d.success(root, next_row, ["next"])
    rows_after = discover()
    assert [r for r in rows_after if not r["id"].startswith("shared/")] == [
        r for r in rows_before if not r["id"].startswith("shared/")]
    assert child_path.read_bytes() == alternate

    # Same contents but different authoring root identity.
    duplicate = d.base / "new-root"
    graph.render(str(duplicate))
    d.refused(d.invoke(duplicate, next_row), "stale_selection")
    d.clean()
    print("shared_child_launch passed", flush=True)


def refusals(d, original):
    approve(d.policy, original)
    for i, modify in enumerate((
        lambda g: setattr(g.get("shared").ops[0], "args", ("--fixed", "--token=fixture")),
        lambda g: setattr(g.get("shared").ops[0], "aliases", ("alias",)),
        lambda g: setattr(g.get("shared"), "version", "1.0.1"),
        lambda g: setattr(g.get("shared").ops[0], "input", "other_request"),
        lambda g: setattr(g.get("shared").ops[0], "timeout", 119),
        lambda g: setattr(g.get("shared").ops[0], "flags", [("verbose", True, True)]),
        lambda g: g.get("local").children.clear(),
    )):
        graph = fixture(original)
        modify(graph)
        root = d.base / f"unbound-{i}"
        graph.render(str(root))
        row = d.inspect(root)
        assert row == expected(graph, root, d.origins, original, False)
        d.refused(d.invoke(root, row), "unavailable")
        d.clean()

    graph = fixture(original)
    root = d.base / "links-and-errors"
    graph.render(str(root))
    good = d.inspect(root)
    entry = root / "shared/bin/list"
    sibling = entry.with_name("real")
    entry.rename(sibling)
    entry.symlink_to(sibling)
    d.refused(d.invoke(root, good), "stale_selection")
    d.refused(d.run(d.args("inspect", root)), "source")
    entry.unlink()
    os.link(sibling, entry)
    d.refused(d.invoke(root, good), "stale_selection")
    entry.unlink()
    sibling.rename(entry)
    digest_path = d.policy / "list.sha256"
    digest_path.chmod(0o644)
    d.refused(d.invoke(root, good), "denied")
    digest_path.chmod(0o600)
    alias = d.base / "digest-alias"
    digest_path.rename(alias)
    digest_path.symlink_to(alias)
    d.refused(d.invoke(root, good), "denied")
    digest_path.unlink()
    alias.rename(digest_path)
    d.refused(d.run(d.args("inspect", d.home)), "denied")

    root_index = root / "index.json"
    write_file(root_index, b"{")
    d.refused(d.run(d.args("inspect", root)), "source")
    write_file(root_index, b" " * 65537)
    d.refused(d.run(d.args("inspect", root)), "budget")
    d.clean()
    print("child binding refusals passed", flush=True)


def host_fixtures(d, hosted, original, alternate, probe, hanging, dyld):
    base = d.base / "host"
    base.mkdir(mode=0o700)
    cases = {
        "baseline": original, "spawn-failure": original, "bad-profile": original,
        "source-swap": original, "revoke": original, "stop-before": original,
        "stop-running": hanging, "cleanup": original, "copy-swap": original,
        "probe-capture": probe, "unbound": original, "stale": original, "denied": original,
        "dyld-bad-profile": dyld,
    }
    for case, data in cases.items():
        case_dir = base / case
        case_dir.mkdir(mode=0o700)
        home = case_dir / "home"
        home.mkdir(mode=0o700)
        approve(policy_dir(home), data)
        graph = fixture(data)
        if case == "unbound":
            graph.get("shared").ops[0].args = ("--fixed", "--token=synthetic")
        root = case_dir / "root"
        graph.render(str(root))
        row = expected(graph, root, d.origins, data, case != "unbound")
        write_file(case_dir / "selection", row["selection"].encode())
        if case in ("stale", "denied"):
            write_file(root / "shared/bin/list", alternate, 0o700)
        if case == "denied":
            approve(policy_dir(home), None)
        if case in ("source-swap", "revoke"):
            write_file(case_dir / "alternate", alternate, 0o700)

    run = subprocess.run([str(hosted), "-tests:service_child_native_faults"],
                         env={**d.env, "NOKO_SERVICE_CHILD_HOST_FIXTURES": str(base)},
                         cwd=d.cwd, stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
    if run.returncode != 0:
        sys.stderr.buffer.write(run.stdout + run.stderr)
        raise AssertionError("Darwin service-child host tests failed")
    assert b"service_child_native_faults" in run.stdout + run.stderr, run
    assert (b"noko: refused: cleanup" in run.stderr and b"noko: refused: launch" in run.stderr
            and b"noko: refused: unknown" in run.stderr and b"noko: refused: denied" in run.stderr), run
    receipts = [json.loads(line) for line in run.stdout.splitlines() if line.startswith(b'{"id":')]
    assert len(receipts) == 3 and [r["result"]["items"] for r in receipts] == [
        ["list"], ["list"], probe_items(False)], receipts
    for case in cases:
        folder = base / case
        stage = list((folder / "home/.noko/service").glob("child-*"))
        if case in ("cleanup", "copy-swap"):
            assert len(stage) == 1 and (stage[0] / "list").read_bytes() == b"replacement"
            assert (stage[0] / "retained").read_bytes() == original
        else:
            assert not stage, case
    print("Darwin service-child host cuts passed", flush=True)


def probe_items(control):
    outcome = "allowed" if control else "denied"
    return ["env-empty", f"exec-{outcome}", f"fork-{outcome}", f"network-{outcome}",
            f"read-{outcome}", f"spawn-{outcome}", "stdin-eof", f"write-{outcome}"]


def confinement(d, cc, hosted, original, alternate, dyld):
    sibling = d.base / "otherwise-readable"
    write_file(sibling, b"safe")
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
        server.bind(("127.0.0.1", 0))
        server.listen(2)
        server.settimeout(0.2)
        probe_path = d.base / "probe-bin"
        probe = build(cc, probe_path, HERE / "service_child_probe.c",
                      "-DSYNTHETIC_SIBLING=" + json.dumps(str(sibling)),
                      f"-DLOOPBACK_PORT={server.getsockname()[1]}")
        standalone = d.base / "control-cwd"
        standalone.mkdir(mode=0o700)
        run = subprocess.run([str(probe_path), "--control"], env={}, cwd=standalone,
                             stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
        assert run.returncode == 0 and json.loads(run.stdout)["items"] == probe_items(True), run
        connection, _ = server.accept()
        connection.close()
        assert (standalone / "probe-created").is_file()

        graph = fixture(probe)
        root = d.base / "confinement"
        graph.render(str(root))
        approve(d.policy, probe)
        row = d.inspect(root)
        assert row == expected(graph, root, d.origins, probe)
        d.success(root, row, probe_items(False))

        fixtures = []
        for case in range(1, 5):
            image = build(cc, d.base / f"output-{case}", HERE / "service_child_output.c", f"-DCASE={case}")
            fixtures.append(image)
            if case == 4:  # the native harness closes the owner pipe at first output
                break
            fault = fixture(image)
            fault_root = d.base / f"result-{case}"
            fault.render(str(fault_root))
            approve(d.policy, image)
            d.refused(d.invoke(fault_root, d.inspect(fault_root)), "unknown")
            d.clean()

        host_fixtures(d, hosted, original, alternate, probe, fixtures[-1], dyld)
        try:
            connection, _ = server.accept()
        except TimeoutError:
            pass
        else:
            connection.close()
            raise AssertionError("confined probe connected to the loopback peer")
    assert sibling.read_bytes() == b"safe"
    print("Darwin confinement probes passed", flush=True)


def dyld_items(outcome):
    return [f"directory-{outcome}", "env-empty", f"getattrlistbulk-{outcome}",
            f"getdirentries-{outcome}", f"getdirentries64-{outcome}", "getdirentriesattr-unsupported" if outcome == "allowed" else f"getdirentriesattr-{outcome}",
            f"readdir-{outcome}",
            "root-open", f"sibling-{outcome}", "stdin-eof"]


def build_dyld_probe(d, cc):
    directory = d.base / "other-directory"
    directory.mkdir(mode=0o700)
    write_file(directory / "entry", b"synthetic")
    sibling = d.base / "dyld-sibling"
    write_file(sibling, b"synthetic")
    path = d.base / "dyld-bin"
    data = build(cc, path, HERE / "service_child_dyld.c",
                 "-DSYNTHETIC_DIRECTORY=" + json.dumps(str(directory)),
                 "-DSYNTHETIC_SIBLING=" + json.dumps(str(sibling)))
    return path, data


def dyld_confinement(d, path, data):
    control_cwd = d.base / "dyld-control-cwd"
    control_cwd.mkdir(mode=0o700)
    assert path.read_bytes() == data
    control = subprocess.run([str(path), "--fixed"], env={}, cwd=control_cwd,
                             stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
    expected_control = (compact({"items": dyld_items("allowed")}) + "\n").encode()
    assert (control.returncode, control.stdout, control.stderr) == (0, expected_control, b""), control

    graph = fixture(data)
    root = d.base / "dyld-confinement"
    graph.render(str(root))
    approve(d.policy, data)
    row = d.inspect(root)
    assert row == expected(graph, root, d.origins, data)
    d.success(root, row, dyld_items("denied"))
    print("Darwin dyld root open and enumeration controls passed", flush=True)


def unsupported_host(d, hosted, data):
    graph = fixture(data)
    base = d.base / "host"
    case = base / "unsupported"
    case.mkdir(mode=0o700, parents=True)
    home = case / "home"
    home.mkdir(mode=0o700)
    policy = policy_dir(home)
    approve(policy, data)
    root = case / "root"
    graph.render(str(root))
    row = expected(graph, root, d.origins, data, False)
    write_file(case / "selection", row["selection"].encode())
    run = subprocess.run([str(hosted), "-tests:service_child_native_unsupported"],
                         env={**d.env, "NOKO_SERVICE_CHILD_HOST_FIXTURES": str(base)},
                         cwd=d.cwd, stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
    assert run.returncode == 0 and b"service_child_native_unsupported" in run.stdout + run.stderr, run
    assert b"noko: refused: unavailable\n" in run.stderr, run
    assert not any(line.startswith(b'{"id":') for line in run.stdout.splitlines()), run
    assert not list(policy.glob("child-*"))

    approve(d.policy, data)
    assert d.inspect(root) == row
    d.refused(d.invoke(root, row), "unavailable")
    d.refused(d.invoke(root, row, auth=False), "denied")
    write_file(root / "shared/bin/list", data + b"changed", 0o700)
    d.refused(d.invoke(root, row), "stale_selection")
    approve(d.policy, None)
    d.refused(d.invoke(root, row), "denied")
    d.clean()
    print("Unsupported Darwin host refused with zero wrapper starts and zero helper entries", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("noko", type=Path)
    parser.add_argument("host_tests", type=Path)
    parser.add_argument("--cc", type=Path, default=Path("/usr/bin/cc"))
    parser.add_argument("--unsupported", action="store_true",
                        help="exercise the refusal on a Darwin build/architecture outside the reviewed set")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("the service-child execution gate requires Darwin")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="noko-service-child-") as scratch:
        base = Path(scratch).resolve()
        driver = Driver(args.noko.resolve(strict=True), base)
        hosted = args.host_tests.resolve(strict=True)
        path, dyld = build_dyld_probe(driver, args.cc)
        if args.unsupported:
            unsupported_host(driver, hosted, dyld)
            return
        original = build(args.cc, base / "shipped-list", SOURCE)
        variant_source = base / "variant.c"
        variant_source.write_text(SOURCE.read_text().replace(r'\"list\"', r'\"next\"'))
        alternate = build(args.cc, base / "alternate-list", variant_source)
        shared_child_launch(driver, original, alternate)
        refusals(driver, original)
        dyld_confinement(driver, path, dyld)
        confinement(driver, args.cc, hosted, original, alternate, dyld)


if __name__ == "__main__":
    main()
