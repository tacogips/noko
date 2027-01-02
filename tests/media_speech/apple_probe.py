"""Run the shipped CLI composition against confined Apple subprocess doubles."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import speech_fixture

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import odin_paths

SUITE = Path(__file__).parent


def run(argv, env, log, expected=None, *, umask=-1):
    print(*argv, file=log, flush=True)
    result = subprocess.run(argv, env=env, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, umask=umask)
    print(f"exit {result.returncode}", file=log, flush=True)
    if expected is not None and result.returncode not in expected:
        raise AssertionError(f"expected {expected}, got {result.returncode}")
    return result.returncode


def setup(home):
    home.mkdir(mode=0o700)
    speech_fixture.write(home)
    speech_fixture.write_tools(home)
    (home / "apple-events.jsonl").touch(mode=0o600)
    prefix = home / "apple-prefix"
    programs = prefix / "libexec"
    share = prefix / "share" / "noko-media"
    programs.mkdir(parents=True)
    share.mkdir(parents=True)
    cli = programs / "container"
    helper = programs / "noko-media-apple"
    for executable in (cli, helper):
        executable.write_bytes((SUITE / "apple_boundary.py").read_bytes() + f"\n# {executable.name}\n".encode())
        executable.chmod(0o755)
    (share / "kernel").write_bytes(b"fixture kernel")
    (share / "init.ext4").write_bytes(b"fixture init")
    root = b"fixture root"
    image = hashlib.sha256(root).hexdigest()
    (share / f"root-{image}.ext4").write_bytes(root)
    table = home / ".noko" / "containers.toml"
    source = table.read_text()
    table.write_text(source.replace("/trusted/libexec/container", str(cli)).replace("0123456789abcdef" * 4, image))
    conf = home / ".config" / "noko" / "config.toml"
    rendered = conf.read_text().replace("/trusted/libexec/container", str(cli)).replace('"1.2.3"', '"1.8.0"')
    pins = {"cli": cli, "helper": helper, "kernel": share / "kernel", "init": share / "init.ext4"}
    rendered += "\n[media.apple_local]\nenabled = true\n"
    for key, path in pins.items():
        rendered += f'{key}_sha256 = "{hashlib.sha256(path.read_bytes()).hexdigest()}"\n'
    conf.write_text(rendered)
    return conf, cli, pins, share / f"root-{image}.ext4"


def events(home):
    path = home / "apple-events.jsonl"
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def argv(binary, home, verb="run"):
    args = [binary, "workflow", verb, "--store", home / "runs", "--run-id", "1", "--media-grant", "tools"]
    return args + (["--deadline-ms", "300000", home / "tool-plan.json"] if verb == "run" else [])


def with_home(env, home):
    return dict(env, HOME=str(home), XDG_CONFIG_HOME="")


def artifacts(home):
    products = sorted((home / "runs" / "h-0000000000000001" / "media-products").iterdir())
    assert len(products) == 2
    product_bytes = sorted(path.read_bytes() for path in products)
    assert product_bytes[0][:4] == b"\xff\xd8\xff\xdb"
    assert product_bytes[1][:3] == b"\xff\xf3\x64"
    assert len(product_bytes[0]) == 119 and len(product_bytes[1]) == 144
    for path in products:
        assert path.stat().st_mode & 0o777 == 0o600
    return [(p.name, hashlib.sha256(p.read_bytes()).hexdigest()) for p in products]


def verify(binary, scratch, env, log):
    home = scratch / "positive"
    conf, _, _, _ = setup(home)
    run(argv(binary, home), with_home(env, home), log, (0,), umask=0o077)
    observed = events(home)
    launches = [row["op"] for row in observed if row["kind"] == "started"]
    assert [op for op in launches if op < 6] == [1, 2, 3, 1, 4, 5], launches
    assert [op for op in launches if op >= 6] == list(range(6, 13)) * 3, launches
    assert [row["argv"] for row in observed if row["kind"] == "version"] == [["--version"]] * 3
    assert [row["op"] for row in observed if row["kind"] == "stopped"] == launches
    assert sorted(p.name for p in (home / ".noko" / "media-apple").iterdir()) == [".lock"]
    products = artifacts(home)
    (home / ".config" / "noko" / "media-inputs" / "original").unlink()
    run(argv(binary, home, "resume"), with_home(env, home), log, (0,))
    assert artifacts(home) == products
    assert [row["op"] for row in events(home) if row["kind"] == "started" and row["op"] < 6] == [1, 2, 3, 1, 4, 5]
    conf.write_text(conf.read_text().replace('profile = "synthetic"', 'profile = "missing"'))
    run(argv(binary, home, "resume"), with_home(env, home), log, (1, 2))

    for mutation in ("opt-in", "registry", "cli", "version", "helper", "signature", "kernel", "init", "root", "stock", "alias",
                     "nonce", "protocol", "nproc", "lost", "overflow"):
        home = scratch / mutation
        conf, cli, pins, root = setup(home)
        if mutation == "opt-in":
            conf.write_text(conf.read_text().replace("[media.apple_local]\nenabled = true", "[media.apple_local]\nenabled = false"))
        elif mutation == "registry":
            table = home / ".noko" / "containers.toml"
            table.write_text(table.read_text().replace("[profiles.synthetic]", "[profiles.changed]"))
        elif mutation == "version":
            original = hashlib.sha256(cli.read_bytes()).hexdigest()
            cli.write_bytes(cli.read_bytes().replace(b"commit: 762220b", b"commit: 762220c"))
            conf.write_text(conf.read_text().replace(original, hashlib.sha256(cli.read_bytes()).hexdigest()))
        elif mutation == "signature":
            run(["/usr/bin/xattr", "-w", "org.noko.fixture.unsigned", "1", pins["helper"]],
                with_home(env, home), log, (0,))
        elif mutation in pins or mutation == "root":
            path = pins.get(mutation, root)
            path.write_bytes(path.read_bytes() + b"changed")
        elif mutation == "stock":
            cli.unlink()
            cli.mkdir()
        elif mutation == "alias":
            target = cli.with_name("original")
            cli.rename(target)
            cli.symlink_to(target)
        else:
            (home / "apple-fault").write_text(mutation)
        run(argv(binary, home), with_home(env, home), log, (1, 2))
        observed = events(home)
        if mutation != "overflow":
            assert all(row.get("op", 6) >= 6 for row in observed), observed
        if mutation in {"opt-in", "registry", "cli", "helper", "signature", "kernel", "init", "root", "stock", "alias"}:
            assert observed == [], observed
        if mutation == "version":
            assert observed == [{"kind": "version", "argv": ["--version"]}], observed
        if mutation == "lost":
            pending = home / ".noko" / "media-apple"
            assert any(p.is_dir() for p in pending.iterdir())
            (home / "apple-fault").unlink()
            run(argv(binary, home), with_home(env, home), log, (1, 2))
            assert len([row for row in events(home) if row["kind"] == "started"]) == 1



def extra_faults(binary, scratch, env, log):
    for fault in ("init-disappears", "root-disappears", "signal", "swap", "cleanup",
                  "truncated", "tail", "cancel", "wedged"):
        home = scratch / fault
        setup(home)
        (home / "apple-fault").write_text(fault)
        run(argv(binary, home), with_home(env, home), log, (1, 2, 130))
        launches = [row for row in events(home) if row["kind"] == "started"]
        attempts = home / ".noko" / "media-apple"
        retained = [path for path in attempts.iterdir() if path.is_dir()] if attempts.exists() else []
        if fault in {"init-disappears", "root-disappears"}:
            assert not launches and not retained
        elif fault == "cancel":
            assert [row["op"] for row in launches if row["op"] < 6] == [1]
            assert not retained
        else:
            assert len(retained) == 1, (fault, retained)
            if fault == "wedged":
                assert [row["op"] for row in launches if row["op"] < 6] == [1]
                assert (retained[0] / "manifest").read_bytes()[4] == 2
            else:
                assert [row["op"] for row in launches] == [6]
        for row in launches:
            try:
                os.kill(row["pid"], 0)
            except ProcessLookupError:
                continue
            raise AssertionError(f"fixture helper {row['pid']} survived the CLI")

def main(log_name, binary):
    directory = odin_paths.build_dir(ROOT)
    binary = Path(binary).absolute()
    with tempfile.TemporaryDirectory(prefix="run.", dir=directory) as folder, open(log_name, "w") as log:
        scratch = Path(folder)
        build_home = scratch / "build-home"
        build_home.mkdir(mode=0o700)
        env = dict(os.environ, HOME=str(build_home), TMPDIR=folder, TMP=folder, TEMP=folder)
        for key in ("NOKO_OTEL_ENDPOINT", "OTEL_EXPORTER_OTLP_ENDPOINT"):
            env.pop(key, None)
        status = run(["odin", "build", "odin/cmd/noko", check_modes.tool(),
                      "-vet", "-vet-packages:main,mediatool,configtoml,runhost",
                      "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
                      "-define:NOKO_APPLE_LOCAL_FIXTURES=true", f"-out:{binary}"], env, log)
        if not status:
            try:
                verify(binary, scratch, env, log)
                extra_faults(binary, scratch, env, log)
            except (AssertionError, OSError, ValueError) as exc:
                import traceback
                traceback.print_exception(exc, file=log)
                for home in scratch.iterdir():
                    if home.is_dir() and (home / "apple-events.jsonl").exists():
                        print(f"events {home.name}: {events(home)}", file=log)
                        attempts = home / ".noko" / "media-apple"
                        if attempts.exists():
                            print(f"custody entries: {sorted(p.name for p in attempts.iterdir())}", file=log)
                status = 1
        print(f"overall exit {status}", file=log, flush=True)
    print(f"{Path(log_name).resolve()} exit {status}", flush=True)
    return status


if __name__ == "__main__":
    raise SystemExit(main(*sys.argv[1:]))
