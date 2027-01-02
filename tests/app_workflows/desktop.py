"""Run the native Workflows Catalog journey with a private offline HOME."""

import json
import os
import hashlib
import shutil
from pathlib import Path
import subprocess
import sys


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def private(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=False)
    return path


def invoke(env, exe, args, *, cwd, pass_fds=(), expected=0, expected_stderr=None):
    timed_out = False
    with subprocess.Popen(
        [str(exe), *map(str, args)], env=env, cwd=cwd, pass_fds=pass_fds,
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ) as child:
        try:
            stdout, stderr = child.communicate(timeout=180)
        except subprocess.TimeoutExpired:
            timed_out = True
            child.kill()
            stdout, stderr = child.communicate(timeout=10)
        status = child.returncode
    visible = ["<input>" if i > 0 and args[i - 1] == "--param" else str(arg)
               for i, arg in enumerate(args)]
    log = next(path for i in range(1000) if not (path := cwd / f"command-{i:03d}.log").exists())
    log.write_bytes((f"{exe.name} {visible!r}\n").encode()
                    + stdout.replace(b"one=two", b"<input>")
                    + stderr.replace(b"one=two", b"<input>")
                    + f"\n[exit {status}, timeout {timed_out}]\n".encode())
    print(f"{exe.name} {visible!r} exit {status} {log}", flush=True)
    if status != expected:
        diagnostic = stderr.decode(errors="replace").replace("one=two", "<input>")
        print(diagnostic, end="", file=sys.stderr, flush=True)
    require(not timed_out and status == expected, "unexpected native command exit")
    if expected_stderr is not None:
        require(stderr == expected_stderr, f"unexpected native command diagnostic, see {log}")
    return stdout


def run(driver, noko, scratch):
    base = private(scratch).resolve()
    home = private(base / "home")
    tmp = private(base / "tmp")
    env = {"HOME": str(home), "TMPDIR": str(tmp), "PATH": "/usr/bin:/bin"}
    seed = {
        "format": "noko-local-v1",
        "id": "seed",
        "entryStepId": "s",
        "nodes": [{"id": "n", "kind": "literal", "text": "seed fixture"}],
        "steps": [{"id": "s", "nodeId": "n"}],
        "transitions": [],
    }
    file = base / "seed.json"
    file.write_text(json.dumps(seed), encoding="utf-8")
    file.chmod(0o600)

    def cli(*args, **opts):
        return invoke(env, noko, args, cwd=base, **opts)

    cli("workflow", "register", file.name)
    require(b"seed" in cli("workflow", "list"), "CLI seed was not listed")
    cli("workflow", "deactivate", "seed")
    seeded = invoke(env, driver, ("catalog-seed", base), cwd=base)
    bound = json.loads(seeded)["snapshot"]
    reviewed = invoke(env, driver, ("catalog-desktop", base), cwd=base)
    require(json.loads(reviewed) == {"case_name": "desktop catalog", "prompts": 18}, "incomplete Desk script")

    root = home / ".noko" / "nokoapp"
    cfd = os.open(root / "catalog" / "config", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        sfd = os.open(root / "catalog" / "store", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            catalog_env = dict(env, NOKO_CATALOG_CONFIG_FD=str(cfd), NOKO_CATALOG_STORE_FD=str(sfd))

            def catalog_cli(*args, **opts):
                return invoke(catalog_env, noko, args, cwd=base, pass_fds=(cfd, sfd), **opts)

            def catalog_call(*args):
                return catalog_cli("workflow", "catalog", *args)

            copied = json.loads(catalog_call("export", "desktop-revision"))
            require(copied == dict(seed, id="desktop-revision"), "exact revision copy differs")
            imported = json.loads(catalog_call("export", "desktop-file"))
            require(imported["id"] == "desktop-file", "file ID rewrite differs")
            require(imported["nodes"][0]["text"] == "changed after preview", "confirmed file bytes differ")
            current = json.loads(catalog_call("show", "seed"))
            require(current["snapshot"].endswith("/seed/1"), "activation changed catalog sequence")

            runs = private(root / "runs")
            direct = private(runs / "7")
            param = ("--param", "p=one=two", "--allow-dependency", "offline")
            cli_run = ("workflow", "run", "--store", direct, "--run-id", "7", "--catalog-snapshot", bound)
            malformed = catalog_cli(*cli_run, "--param", "p", "--allow-dependency", "offline", expected=2)
            require(malformed == b"" and not list(direct.iterdir()), "malformed parameter produced output or run data")
            empty = catalog_cli(*cli_run, "--param", "p=", "--allow-dependency", "offline",
                                expected=1, expected_stderr=b"noko: workflow run: denied\n")
            require(empty == b"", "empty value produced run output")
            require(not list(direct.iterdir()), "empty value created run data")
            result = json.loads(catalog_cli(*cli_run, *param))
            require(result["terminal"]["cause"] == "succeeded", "direct snapshot run did not finish")
            independent = json.loads(cli("session", "show", "7", "--output", "json"))
            require(independent["workflowId"] == "bound" and independent["status"] == "completed",
                    "independent reopen did not find the pinned run")
            require((direct / "0000000000000007" / "journal").is_file(), "missing committed journal")
            pin = direct / "h-0000000000000007" / "instance"
            require(pin.read_bytes().hex() == result["planInstance"], "wrong resolved instance pin")
            expected = (base, bound, result["planRevision"], result["planInstance"])
            invoke(env, driver, ("catalog-readback", *expected), cwd=base)
            installation = private(base / "bin")
            native_driver = Path(shutil.copy2(driver, installation / "desktop-catalog-driver"))
            companion = Path(shutil.copy2(noko, installation / "noko"))
            (base / "images.json").write_text(json.dumps({
                binary.name: {"sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
                              "mode": oct(binary.stat().st_mode)}
                for binary in (native_driver, companion)
            }) + "\n")
            live = invoke(env, native_driver, ("catalog-live", base), cwd=base)
            lines = live.decode().splitlines()
            require(lines[-1] == "joined desktop services", "integrated desktop did not join")
            number = json.loads(lines[0])["run"]
            require(number != 7, "desktop collided with the CLI oracle")
            desktop_status = json.loads(cli("session", "show", number, "--output", "json"))
            require(desktop_status["workflowId"] == "bound" and desktop_status["status"] == "completed",
                    "integrated desktop run cannot be independently reopened")
            desktop_root = runs / str(number)
            desktop_pin = desktop_root / f"h-{number:016x}" / "instance"
            require(desktop_pin.read_bytes() == pin.read_bytes(), "desktop resolved other input bytes")
            require(len(list(runs.iterdir())) >= 2, "desktop and oracle should have separate stores")
            wave = dict(seed, id="wave")
            wave["nodes"] = seed["nodes"] + [{"id": "worker", "kind": "pass"}, {"id": "join", "kind": "pass"}]
            wave["steps"] = seed["steps"] + [{"id": "worker", "nodeId": "worker"}, {"id": "join", "nodeId": "join"}]
            wave["transitions"] = [{"fromStepId": "s", "target": {
                "kind": "fanout", "targetStepId": "worker", "joinStepId": "join",
                "fanoutDecl": {"items": ["left", "right"], "concurrency": 2},
            }}]
            wave_path = base / "wave.json"
            wave_path.write_text(json.dumps(wave), encoding="utf-8")
            wave_path.chmod(0o600)
            # Register resolves SOURCE relative to the project descriptor (cwd here).
            refused = cli("workflow", "register", wave_path, expected=1,
                          expected_stderr=b"Invalid_Input_File\n")
            require(refused == b"", "absolute registration path produced output")
            cli("workflow", "register", wave_path.name)
            require(catalog_call("export", "wave") == wave_path.read_bytes(), "stored wave differs from its source")
            output = invoke(env, native_driver, ("catalog-fanout", base), cwd=base).decode().splitlines()
            require(output[-1] == "joined desktop services", "fanout driver did not join")
            fanout = json.loads(output[0])["run"]
            require(fanout not in (number, 7), "fanout reused a default number")
            result = json.loads(cli("workflow", "status", "--store", runs / str(fanout), "--run-id", fanout))
            require(result["terminal"]["cause"] == "succeeded" and len(result["receipts"]) == 4,
                    "real fanout did not dispatch two workers and a join")
            require(all(receipt["disposition"] == "success" for receipt in result["receipts"]),
                    "fanout did not record four successful receipts")
            require(result["terminal"]["sink"]["hash"] == hashlib.sha256(b'["left","right"]').hexdigest(),
                    "fanout join did not preserve authored item order")
            wave_status = json.loads(cli("session", "show", fanout, "--output", "json"))
            require(wave_status["workflowId"] == "wave" and wave_status["status"] == "completed",
                    "fanout session cannot be independently reopened")
            original = pin.read_bytes()
            pin.write_bytes(bytes([original[0] ^ 1]) + original[1:])
            try:
                invoke(env, driver, ("catalog-readback-refused", *expected), cwd=base)
            finally:
                pin.write_bytes(original)
            invoke(env, driver, ("catalog-readback", *expected), cwd=base)
            receipt = pin.with_name("receipt")
            original_receipt = receipt.read_bytes()
            receipt.write_bytes(bytes([original_receipt[0] ^ 1]) + original_receipt[1:])
            try:
                invoke(env, driver, ("catalog-readback-unconfirmed", *expected), cwd=base)
            finally:
                receipt.write_bytes(original_receipt)
            invoke(env, driver, ("catalog-readback", *expected), cwd=base)
        finally:
            os.close(sfd)
    finally:
        os.close(cfd)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit("usage: desktop.py DRIVER NOKO NEW_SCRATCH")
    run(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]))
