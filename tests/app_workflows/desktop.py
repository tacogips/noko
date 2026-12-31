"""Run the native Workflows Catalog journey with a private offline HOME."""

import json
import os
from pathlib import Path
import subprocess
import sys


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def private(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=False)
    return path


def invoke(env, exe, args, *, cwd, pass_fds=(), expected=0):
    result = subprocess.run(
        [str(exe), *map(str, args)],
        env=env,
        cwd=cwd,
        pass_fds=pass_fds,
        capture_output=True,
        timeout=180,
        check=False,
    )
    visible = ["<input>" if i > 0 and args[i - 1] == "--param" else str(arg)
               for i, arg in enumerate(args)]
    print(f"{exe.name} {visible!r} exit {result.returncode}", flush=True)
    if result.returncode != expected:
        diagnostic = result.stderr.decode(errors="replace").replace("one=two", "<input>")
        print(diagnostic, end="", file=sys.stderr, flush=True)
    require(result.returncode == expected, "unexpected native command exit")
    return result.stdout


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

    cli("workflow", "register", file)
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

            def catalog_cli(*args, expected=0):
                return invoke(catalog_env, noko, args, cwd=base, pass_fds=(cfd, sfd), expected=expected)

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
            catalog_cli(*cli_run, "--param", "p=", "--allow-dependency", "offline", expected=1)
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
            original = pin.read_bytes()
            pin.write_bytes(bytes([original[0] ^ 1]) + original[1:])
            try:
                invoke(env, driver, ("catalog-readback-refused", *expected), cwd=base)
            finally:
                pin.write_bytes(original)
            invoke(env, driver, ("catalog-readback", *expected), cwd=base)
        finally:
            os.close(sfd)
    finally:
        os.close(cfd)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit("usage: desktop.py DRIVER NOKO NEW_SCRATCH")
    run(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]))
