"""Check the shipped discovery routes and exercise real CLI acquisition offline."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tests/quotaquery"))
import discovery
import service


def check_discovery(cli, baseline):
    assert not cli.samefile(baseline), "discovery requires an independent baseline"
    transcript = json.loads(baseline.read_bytes())
    assert transcript["revision"] == "8d5ef35f4f758f8b0184662e18a1097ad68fc998"
    frozen = {tuple(row["argv"]): row["stdout"].encode() for row in transcript["responses"]}
    assert len(frozen) == len(transcript["responses"]) == 79
    assert all(data.endswith(b"\n") for data in frozen.values())
    fixture = discovery.fixture
    guide_split = b"\n## Public typed decisions and extractions\n"
    additions = b"noko ai decide --help\nnoko ai decide-public --help\n"
    guide = (ROOT / "odin/guides/text/ai.md").read_bytes()
    previous, separator, typed = guide.partition(guide_split)
    assert separator == guide_split and previous.endswith(b"\n") and typed.endswith(b"\n")
    old = fixture("ai-guide")
    header, marker, _ = old.partition(b"# noko ai\n")
    assert marker
    assert header + previous.replace(additions, b"", 1) == old
    assert previous.count(additions) == 1

    def merged_fixture(name):
        if name == "ai-guide":
            return header + guide
        if name == "ai-help":
            anchor = b"  noko ai quota --help  (separate offline command, never starts a model)\n"
            legacy = fixture(name)
            assert legacy.count(anchor) == 1
            return legacy.replace(anchor, anchor + b"  " + additions.replace(b"\nnoko", b"\n  noko"))
        return fixture(name)

    # Keep all of the original frozen byte, catalog and pipe-sentinel assertions.
    discovery.fixture = merged_fixture
    try:
        with tempfile.TemporaryDirectory(prefix="quota-discovery.") as directory:
            home = Path(directory).resolve()
            discovery.check_new_help(cli, home)
            discovery.check_leaf_parse(cli, home)
            discovery.check_failed_sinks(cli, home)
            discovery.check_frozen_help(cli, frozen, home)
            assert not frozen, "unexamined baseline paths"
    finally:
        discovery.fixture = fixture
    print("Matched quota discovery, legacy catalogs, typed help additions and pipe controls.")


def check_cli(work, cli, catalog):
    world, *data = service.fixture(work, cli, catalog, "legacy")
    root, _, _, cwd, executable = data
    payload_path = cwd / "sample.json"
    bridge = service.BRIDGE.rsplit("\n", 2)[0] + '\nexec /bin/cat "$PWD/sample.json"\n'
    executable.write_text(bridge)

    def invoke(grant, *extra, profile="blue"):
        with service.inherited_pipe(grant) as fd:
            args = ["ai", "subscription-usage", "--profile-dir", root, "--profile", profile,
                    "--vendor", "muse-acp", "--source", "allowance", "--quota-grant-fd", str(fd)]
            return subprocess.run([cli, *args, *extra], stdin=subprocess.DEVNULL,
                                  capture_output=True, cwd=world.base, env=world.env,
                                  pass_fds=(fd,), timeout=15)

    def frame(**options):
        return service.frame(*data, **options).replace(b"\tserve\t", b"\tcli\t", 1)

    def refusal(reply, reason, count):
        assert (reply.returncode, reply.stdout, reply.stderr) == (
            1, b"", f"noko ai subscription-usage: {reason}\n".encode(),
        ), reply
        assert len(service.launches(cwd)) == count

    refusal(invoke(service.frame(*data)), "denied", 0)
    refusal(invoke(frame(audience="other")), "denied", 0)
    refusal(invoke(frame(), profile="default"), "denied", 0)
    refusal(invoke(frame(), "--executable", str(world.base / "not-granted")), "denied", 0)
    refusal(invoke(frame(expiry=service.clock_ms() - 1)), "expired_grant", 0)

    for count in (1, 2):
        before = time.time_ns() // 1_000_000
        # The first account sample has crossed its old reset. A fresh grant
        # must retrieve the new window and headroom from the same account.
        reset = before - 1000 if count == 1 else before + 60_000
        weekly = 75 if count == 1 else 50
        payload_path.write_text(json.dumps({
            "allowance": {"fiveHour": {"usedPercent": 40},
                          "weekly": {"usedPercent": weekly, "resetsAtMs": reset}},
        }))
        reply = invoke(frame(), "--executable", str(executable))
        after = time.time_ns() // 1_000_000
        assert reply.returncode == 0 and reply.stderr == b"", reply
        stamp = json.loads(reply.stdout)["sample"]["received_ms"]
        assert before <= stamp <= after
        want = service.expected_reply(stamp)["data"]["subscriptionUsage"]
        if count == 1:
            want["status"] = want["sample"]["freshness"] = "stale"
        want["sample"]["earliest_reset_ms"] = reset
        want["sample"]["windows"][1].update(
            used_percent=weekly * 1_000_000, remaining_percent=(100 - weekly) * 1_000_000,
            reset_ms=reset, expired=count == 1,
        )
        want["headroom"].update(remaining_numerator=(100 - weekly) * 1_000_000, reset_ms=reset)
        assert reply.stdout == json.dumps(want, separators=(",", ":")).encode() + b"\n", reply
        pids = service.launches(cwd)
        assert len(pids) == count
        service.gone(pids[-1])
    service.host.private_file(cwd / "malformed", b"")
    refusal(invoke(frame()), "malformed", 3)
    service.gone(service.launches(cwd)[-1])
    assert not list(world.home.iterdir()), "quota CLI touched per-turn state in its private HOME"
    assert not world.record.exists(), "quota CLI published service discovery"
    print("Matched two independent CLI polls, six refusals, and exactly three joined bridges.")


def main():
    args = sys.argv[1:]
    if len(args) == 3 and args[0] == "discovery":
        check_discovery(*(Path(arg).resolve(strict=True) for arg in args[1:]))
    elif len(args) == 4 and args[0] == "cli":
        check_cli(*(Path(arg).resolve(strict=True) for arg in args[1:]))
    else:
        raise SystemExit("usage: quota.py discovery CLI BASELINE | cli WORK CLI CATALOG")


if __name__ == "__main__":
    main()
