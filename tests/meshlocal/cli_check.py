"""Real `noko mesh` child processes against one composed binary.

usage: cli_check.py NOKO CONSUMER SCRATCH

NOKO is a debug or -o:speed build. SCRATCH is an empty private directory with a
resolved path. Every root and fake home lives under it. Expected output is
computed here, independent of the renderer. Rows the CLI cannot write are seeded
with the standard SQLite module. No network, provider or user data.
"""
import itertools
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time

NOKO = CONSUMER = SCRATCH = ENV = None
SOCKET = "/synthetic/tailscaled.sock"
LISTEN = "100.64.0.1:4444"
TABLES = ["mesh_config", "peers", "mesh_peer_addrs", "peer_bindings", "delegate_policy",
          "telemetry_cache", "outbox", "dead_letters"]


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def environment(root):
    env = dict(ENV)
    if root is not None:
        env["NOKO_MESH_ROOT"] = str(root)
    return env


def mesh(root, *args):
    return subprocess.run([NOKO, "mesh", *args], env=environment(root), cwd=SCRATCH / "cwd",
                          capture_output=True, stdin=subprocess.DEVNULL, timeout=60)


def fresh():
    path = Path(tempfile.mkdtemp(prefix="root.", dir=SCRATCH))
    os.chmod(path, 0o700)
    return path


def silent(root, *args):
    result = mesh(root, *args)
    require(result.returncode == 0 and result.stdout == b"" and result.stderr == b"", (args, result))


def output(root, *args):
    result = mesh(root, *args)
    require(result.returncode == 0 and result.stderr == b"", (args, result))
    return result.stdout


def refused(root, message, *args):
    result = mesh(root, *args)
    require(result.returncode == 1 and result.stdout == b"", (args, result))
    require(result.stderr == ("noko: error: " + message + "\n").encode(), (args, result.stderr))


def init_args(env="local", role="main", listen=None):
    args = ["init", "--env-id", env, "--role", role, "--tailscale-socket", SOCKET]
    if listen is None and role == "sub":
        listen = LISTEN
    if listen is not None:
        args += ["--listen", listen]
    return args


def add_args(env="remote", peer="nodekey:abc", role="sub", addr="100.64.0.2:4444"):
    args = ["peer", "add", env, "--peer-id", peer, "--role", role]
    if addr is not None:
        args += ["--addr", addr]
    return args


def database(root):
    return sqlite3.connect(root / "mesh" / "mesh.sqlite", timeout=10, isolation_level=None)


def dump(root):
    db = database(root)
    try:
        return {t: sorted(db.execute(f"SELECT * FROM {t}").fetchall(), key=repr) for t in TABLES}
    finally:
        db.close()


def seed(root, sql, *values):
    db = database(root)
    try:
        db.execute(sql, values)
    finally:
        db.close()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def usage_cases():
    base = init_args()
    valid_add = add_args()
    cases = [
        [], ["frob"], ["--reset"], ["init"], ["init", "extra", *base[1:]], ["peer"], ["peer", "add"],
        ["peer", "drop", "a"], ["peer", "list", "extra"], ["serve", "now"], ["nodes", "a"],
        ["telemetry", "a", "b"], ["delegate-policy", "show"], ["delegate-policy", "set", "a"],
        [*base, "--reset", "--reset"], [*base, "--env-id", "other"], [*base, "--env-id=other"],
        [*base, "--bogus", "1"], [*base, "--output", "json"], [*base, "--reset=yes"], [*base, "--listen"],
        [*base, "--listen="], [*base, "--listen", "--reset"],
        ["nodes", "--reset"], ["nodes", "--output", "yaml"], ["nodes", "--output", "JSON"],
        ["peer", "remove", "a", "--output", "json"], ["peer", "list", "--role", "sub"],
        init_args(role="admin"), init_args(role="Main"), init_args(env="."), init_args(env=".."),
        init_args(env="a/b"), init_args(env="a:b"), init_args(env="a b"), init_args(env="é"),
        ["init", "--env-id", "local", "--role", "main", "--tailscale-socket", "relative.sock"],
        ["init", "--env-id", "local", "--role", "sub", "--tailscale-socket", SOCKET],
        add_args(peer="a::b"), add_args(peer=":a"), add_args(peer="a b"), add_args(env="a/b"),
        add_args(role="other"), add_args(addr="host:1"), add_args(addr="100.64.0.2"),
        add_args(addr="100.64.0.2:65536"), [*valid_add[:3], "--role", "sub"],
        ["delegate-policy", "show", "a/b"], ["telemetry", "a b"],
    ]
    for listen in ["127.0.0.1:443", "0.0.0.0:443", "[::]:443", "100.63.255.255:1", "100.128.0.0:1",
                   "[fd7a:115c:a1df::1]:1", "[fd7a:115c:a1e1::1]:1", "[::ffff:100.63.0.1]:1", "nope:1",
                   "100.64.0.1:65536", "100.64.0.1:1x"]:
        cases.append(init_args(role="sub", listen=listen))
    for tags in ["", "Rust", "a,,b", "a, b", "a,", "x" * 65, ",".join(["a"] * 65)]:
        cases.append(["delegate-policy", "set", "a", "--allow-tags", tags])
    return cases


def check_usage():
    for args in usage_cases():
        root = fresh()
        result = mesh(root, *args)
        require(result.returncode == 2 and result.stdout == b"", (args, result))
        require(result.stderr.startswith(b"noko: error: "), (args, result.stderr))
        require(list(root.iterdir()) == [], (args, "usage error touched storage"))
    result = mesh(fresh(), "nodes", "--output", "synthetic-private-value")
    require(b"synthetic-private-value" not in result.stderr, "invalid data was repeated")


def check_admission():
    root = fresh()
    refused(root, "mesh is not configured", "serve")
    require(list(root.iterdir()) == [], "serve touched storage")
    message = "NOKO_MESH_ROOT must name a private absolute directory"
    refused(None, message, "peer", "list")
    refused("relative", message, "peer", "list")
    public = fresh()
    os.chmod(public, 0o755)
    refused(public, "mesh store directory or files are not private", *init_args())
    require(list(public.iterdir()) == [], "public root was written")
    target = fresh()
    alias = SCRATCH / "alias"
    alias.symlink_to(target)
    refused(alias, "mesh store directory or files are not private", *init_args())
    require(list(target.iterdir()) == [], "symlinked root was written")
    for listen in ["100.64.0.0:0", "100.127.255.255:65535", "[fd7a:115c:a1e0::1]:1", "[::ffff:100.64.0.1]:1"]:
        silent(fresh(), *init_args(role="sub", listen=listen))
    # A main node may record a tailnet listen address too.
    silent(fresh(), *init_args(role="main", listen=LISTEN))
    edge = fresh()
    silent(edge, *init_args())
    silent(edge, *add_args(addr="127.0.0.1:1"))
    silent(edge, "delegate-policy", "set", "remote", "--allow-tags", ",".join(["x" * 64] * 64))


def check_lifecycle():
    root = fresh()
    require(output(root, "peer", "list") == b"", "missing store is not empty")
    require(output(root, "nodes", "--output", "json") == b'{"nodes":[]}\n', "empty nodes")
    require(output(root, "telemetry", "--output=json") == b'{"telemetry":[]}\n', "empty telemetry")
    require(output(root, "delegate-policy", "show", "remote") == b"\n", "empty policy")
    silent(root, "peer", "remove", "remote")
    refused(root, "mesh is not initialized", *add_args())
    refused(root, "node is not an enrolled peer", "delegate-policy", "set", "remote", "--allow-tags", "rust")
    require(list(root.iterdir()) == [], "a read or refusal created the store")

    # Options may come anywhere after the action, with either value form.
    silent(root, "init", "--tailscale-socket=" + SOCKET, "--role=main", "--env-id", "local")
    require((root / "mesh").stat().st_mode & 0o777 == 0o700, "directory mode")
    require((root / "mesh" / "mesh.sqlite").stat().st_mode & 0o777 == 0o600, "file mode")
    silent(root, "peer", "--peer-id", "nodekey:abc", "add", "--role=sub", "remote", "--addr", "100.64.0.2:4444")
    row = {"active_drones": None, "addr": "100.64.0.2:4444", "dead_letters": 0, "env_id": "remote",
           "health": "unknown", "peer_id": "nodekey:abc", "role": "sub", "telemetry_age_ms": None}
    require(output(root, "peer", "list") == (canonical(row) + "\n").encode(), "text list")
    require(output(root, "peer", "list", "--output", "text") == (canonical(row) + "\n").encode(), "explicit text")
    require(output(root, "peer", "list", "--output", "json") == (canonical({"peers": [row]}) + "\n").encode(), "json list")
    require(output(root, "nodes", "--output=json") == (canonical({"nodes": [row]}) + "\n").encode(), "json nodes")
    silent(root, "delegate-policy", "set", "remote", "--allow-tags", "rust,auth:cursor")
    require(output(root, "delegate-policy", "show", "remote") == b"rust,auth:cursor\n", "policy round trip")

    before = dump(root)
    refused(root, "changing mesh role requires --reset", *init_args(role="sub"))
    refused(root, "changing mesh env-id requires --reset", *init_args(env="other"))
    refused(root, "peer environment must differ from the local environment", *add_args(env="local", peer="p"))
    refused(root, "peer role must be opposite the local role", *add_args(env="second", peer="p", role="main"))
    refused(root, "a main node requires the sub address", *add_args(env="second", peer="p", addr=None))
    refused(root, "peer environment is enrolled with another identity", *add_args(peer="p"))
    refused(root, "peer id is already enrolled", *add_args(env="second"))
    refused(root, "node is not an enrolled peer", "delegate-policy", "set", "second", "--allow-tags", "a")
    # A main node never serves as a sub node.
    refused(root, "mesh serve requires the Sub role", "serve")
    require(dump(root) == before, "a refusal changed rows")

    # Every order of the option pairs, with the positionals at every split.
    pairs = [["--peer-id", "nodekey:abc"], ["--role=sub"], ["--addr", "100.64.0.2:4444"]]
    for order in itertools.permutations(pairs):
        for first in range(len(pairs) + 1):
            for second in range(first, len(pairs) + 1):
                args = sum(order[:first], []) + ["add"] + sum(order[first:second], []) + ["remote"]
                silent(root, "peer", *args, *sum(order[second:], []))
    require(dump(root) == before, "a reordered repeat changed rows")

    silent(root, *add_args())
    require(dump(root) == before, "a repeat changed rows")
    silent(root, *init_args(listen=LISTEN))
    after = dump(root)
    require(after["peers"] == before["peers"] and after["mesh_config"][0][3] == LISTEN, "replacement lost peers")

    silent(root, "peer", "remove", "remote")
    silent(root, "peer", "remove", "remote")
    gone = dump(root)
    require(all(gone[t] == [] for t in ["peers", "mesh_peer_addrs", "delegate_policy"]), "remove left rows")

    silent(root, *add_args())
    refused(root, "changing mesh env-id requires --reset", *init_args(env="other"))
    silent(root, *init_args(env="other"), "--reset")
    reset = dump(root)
    require(reset["mesh_config"][0][1] == "other" and all(reset[t] == [] for t in TABLES[1:]), "reset left rows")

    # A sub node enrolls a main peer without an address.
    sub = fresh()
    silent(sub, *init_args(role="sub"))
    silent(sub, *add_args(env="primary", role="main", addr=None))
    require(json.loads(output(sub, "peer", "list"))["addr"] is None, "missing address is null")
    enrolled = dump(sub)
    refused(sub, "peer role must be opposite the local role", *add_args(env="second", peer="p", role="sub"))
    refused(sub, "changing mesh role requires --reset", *init_args(role="main"))
    require(dump(sub) == enrolled, "a sub node refusal changed rows")


def snapshot(node, drones, role="sub", **changes):
    value = {"node_id": node, "role": role, "cpu_utilization": 0.5, "memory_free_mib": 256,
             "disk_free_mib": 1024, "active_drones": drones, "max_drones": 8,
             "delegatable_tags": ["rust"], "capability_tags": ["auth:cursor"], "toolchains": [],
             "ai_quotas": [], "workflow_catalog_digest": "digest \"q\" \\ \u0001 é", "active_tasks": [], "epoch": 7}
    value.update(changes)
    return value


def check_reports():
    root = fresh()
    silent(root, *init_args())
    suffix = os.urandom(3).hex()
    zeta, alpha, lost = "z-" + suffix, "A-" + suffix, "cache-only-" + suffix
    silent(root, *add_args(env=zeta, peer="id:z", addr="100.64.0.3:1"))
    silent(root, *add_args(env=alpha, peer="id:a"))
    drones = 3 + os.urandom(1)[0]
    now = time.time_ns() // 1_000_000
    for node, count in [(zeta, drones), (lost, 0)]:
        seed(root, "INSERT INTO telemetry_cache VALUES(?,?,?)", node, json.dumps(snapshot(node, count)), now)
    for index in range(3):
        seed(root, "INSERT INTO dead_letters VALUES(?,?,x'00')", f"d{index}", zeta)
    seed(root, "CREATE TABLE unrelated(v TEXT)")
    seed(root, "INSERT INTO unrelated VALUES(?)", "synthetic-excluded-marker")

    for age, health in [(0, "online"), (26_000, "suspected"), (36_000, "offline")]:
        received = time.time_ns() // 1_000_000 - age
        seed(root, "UPDATE telemetry_cache SET received_at=? WHERE env=?", received, zeta)
        raw = output(root, "nodes", "--output", "json")
        rows = json.loads(raw)["nodes"]
        elapsed = time.time_ns() // 1_000_000 - received
        require([r["env_id"] for r in rows] == [alpha, zeta], "binary order")
        measured = rows[1]["telemetry_age_ms"]
        require(age <= measured <= elapsed and elapsed < age + 8000, ("age", age, measured, elapsed))
        expected = [
            {"active_drones": None, "addr": "100.64.0.2:4444", "dead_letters": 0, "env_id": alpha,
             "health": "unknown", "peer_id": "id:a", "role": "sub", "telemetry_age_ms": None},
            {"active_drones": drones, "addr": "100.64.0.3:1", "dead_letters": 3, "env_id": zeta,
             "health": health, "peer_id": "id:z", "role": "sub", "telemetry_age_ms": measured},
        ]
        require(raw == (canonical({"nodes": expected}) + "\n").encode(), ("nodes bytes", raw))

    received = dict((r[0], r[2]) for r in dump(root)["telemetry_cache"])
    entries = [{"node": node, "received_at_ms": received[node], "telemetry": snapshot(node, count)}
               for node, count in sorted([(zeta, drones), (lost, 0)])]
    require(output(root, "telemetry", "--output", "json") == (canonical({"telemetry": entries}) + "\n").encode(), "telemetry json")
    require(output(root, "telemetry") == "".join(canonical(e) + "\n" for e in entries).encode(), "telemetry text")
    only = [e for e in entries if e["node"] == lost]
    require(output(root, "telemetry", lost) == (canonical(only[0]) + "\n").encode(), "filter")
    require(output(root, "telemetry", "absent") == b"", "absent filter")
    for args in [("telemetry",), ("nodes",), ("peer", "list")]:
        require(b"synthetic-excluded-marker" not in output(root, *args), "unrelated data escaped")

    env = environment(root)
    consumer = subprocess.run([CONSUMER, str(root)], env=env, capture_output=True, timeout=60)
    require(consumer.returncode == 0, consumer)
    lines = consumer.stdout.decode().splitlines()
    require(lines[0] == "config local main" and f"peer {zeta} id:z suspected tags=0" in lines
            and f"telemetry {lost} drones=0" in lines, lines)

    # A filtered report does not decode other rows. A whole report prints nothing partial.
    seed(root, "UPDATE telemetry_cache SET snapshot=? WHERE env=?", "synthetic-opaque-marker", zeta)
    require(output(root, "telemetry", lost) == (canonical(only[0]) + "\n").encode(), "filter decoded another row")
    for args in [("telemetry",), ("nodes",), ("peer", "list")]:
        refused(root, "mesh store data is invalid", *args)
    quota = json.dumps(snapshot(zeta, 1, ai_quotas=[{"vendor": "synthetic-opaque-marker"}]))
    seed(root, "UPDATE telemetry_cache SET snapshot=? WHERE env=?", quota, zeta)
    refused(root, "telemetry holds quota or task records this build cannot read", "telemetry", zeta)

    closed_read, closed_write = os.pipe()
    os.close(closed_read)
    try:
        result = subprocess.run([NOKO, "mesh", "telemetry", lost], env=env, stdout=closed_write,
                                stderr=subprocess.PIPE, timeout=60)
    finally:
        os.close(closed_write)
    require(result.returncode == 1 and result.stderr == b"noko: error: writing the result failed\n", result)


def parallel(root, commands):
    children = [subprocess.Popen([NOKO, "mesh", *c], env=environment(root), stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE) for c in commands]
    results = []
    for child in children:
        out, err = child.communicate(timeout=60)
        results.append((child.returncode, out, err))
    return results


def check_concurrency_and_versions():
    root = fresh()
    results = parallel(root, [init_args()] * 6)
    require(all(r == (0, b"", b"") for r in results), results)
    distinct = [add_args(env=f"n{i}", peer=f"id:{i}") for i in range(6)]
    require(all(r == (0, b"", b"") for r in parallel(root, distinct)), "distinct adds")
    require(len(dump(root)["peers"]) == 6, "a concurrent add was lost")
    same = [add_args(env="same", peer="id:same")] * 6
    require(all(r == (0, b"", b"") for r in parallel(root, same)), "identical adds")
    results = parallel(root, [add_args(env=f"race{i}", peer="id:race") for i in range(6)])
    require(sorted(r[0] for r in results) == [0, 1, 1, 1, 1, 1], results)
    require(all(r[2] == b"noko: error: peer id is already enrolled\n" for r in results if r[0]), results)

    holder = database(root)
    holder.execute("BEGIN EXCLUSIVE")
    started = time.monotonic()
    refused(root, "mesh store is busy", "peer", "list")
    require(4.0 <= time.monotonic() - started < 30.0, "busy wait is not bounded")
    holder.execute("ROLLBACK")
    holder.close()

    for pragma in ["PRAGMA user_version=8", "PRAGMA user_version=2", "PRAGMA application_id=0"]:
        old = fresh()
        silent(old, *init_args())
        seed(old, pragma)
        before = (old / "mesh" / "mesh.sqlite").read_bytes()
        refused(old, "mesh store layout or version is unsupported", *init_args(), "--reset")
        require((old / "mesh" / "mesh.sqlite").read_bytes() == before, "unknown store was changed")


def main():
    global NOKO, CONSUMER, SCRATCH, ENV
    NOKO, CONSUMER, scratch = sys.argv[1:4]
    SCRATCH = Path(scratch).resolve()
    for name in ["home", "cwd", "xdg", "tmp"]:
        (SCRATCH / name).mkdir(mode=0o700)
    ENV = {"HOME": str(SCRATCH / "home"), "PATH": "/usr/bin:/bin", "TMPDIR": str(SCRATCH / "tmp"),
           "XDG_CONFIG_HOME": str(SCRATCH / "xdg"), "XDG_DATA_HOME": str(SCRATCH / "xdg"),
           "XDG_STATE_HOME": str(SCRATCH / "xdg"), "XDG_CACHE_HOME": str(SCRATCH / "xdg")}
    checks = [check_usage, check_admission, check_lifecycle, check_reports, check_concurrency_and_versions]
    for check in checks:
        check()
        print("ok", check.__name__, flush=True)
    require(list((SCRATCH / "home").iterdir()) == [] and list((SCRATCH / "cwd").iterdir()) == [], "home or cwd was written")
    print(f"mesh CLI checks ok ({len(checks)} groups)")


if __name__ == "__main__":
    main()
