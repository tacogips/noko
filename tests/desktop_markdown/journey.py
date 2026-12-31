"""Run the offscreen Timeline Markdown journey against prepared binaries.

Usage: journey.py RUN NOKO DRIVER
Set DESKTOP_MARKDOWN_EVIDENCE to a fresh directory outside RUN to retain logs.
"""
import copy
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]


def emit_fixture(path, ledger, args):
    """Offline stream-json process. No model or provider is selected here."""
    model = args[args.index("--model") + 1]
    prompt = json.loads(sys.stdin.buffer.readline())
    require(prompt["type"] == "user", "fixture did not receive a user message")
    sys.stdin.buffer.read()
    with ledger.open("a", encoding="utf-8") as stream:
        stream.write(json.dumps({"pid": os.getpid()}) + "\n")
    text = path.read_bytes().decode("utf-8")
    usage = {"input_tokens": 3, "output_tokens": 2}
    init = {"type": "system", "subtype": "init", "session_id": "s", "model": model}
    if "--permission-mode" in args:
        init["permissionMode"] = args[args.index("--permission-mode") + 1]
    records = (
        init,
        {"type": "stream_event", "session_id": "s", "event": {
            "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}},
        {"type": "assistant", "session_id": "s", "message": {
            "role": "assistant", "content": [{"type": "text", "text": text}], "usage": usage}},
        {"type": "result", "subtype": "success", "is_error": False, "session_id": "s",
         "result": text, "total_cost_usd": 0.0, "usage": usage, "stop_reason": "end_turn",
         "modelUsage": {model: {"contextWindow": 200000}}},
    )
    for record in records:
        print(json.dumps(record, ensure_ascii=False), flush=True)


def require(ok, message):
    if not ok:
        raise AssertionError(message)


def fixture(image, file):
    # The token after a long prefix crosses the wrap boundary in unredacted
    # text. The registered synthetic literal below also crosses a CRLF.
    short = (
        "# Timeline heading", "Plain e\u0301 日本語", "", "  - Indented item",
        "> Quoted text", "```text", "    [literal](file:///no-code)", "```",
        "[Web label](https://127.0.0.1:9/destination-canary)",
        f"![Image alt]({image.as_uri()})", f"[File label]({file.as_uri()})",
        "[Script label](javascript:destination-canary)", "<b>HTML literal</b>",
        "x" * 800, "p" * 77 + " sk-offline_token_123456789",
        "sk-offline_token_987654321",
        "日" * 39 + "e\u0301語",
        "Registered fixture-long line-secret", "continued",
    )
    return "\r\n".join((*short, *("pad" for _ in range(240)), "````text",
                        "```", "    LAST [broken](file:///kept")).encode()


def record(stream, event):
    stream.write(json.dumps(event, ensure_ascii=False) + "\n")
    stream.flush()


def invoke(logs, manifest, case, binary, env, cwd, args, public_argv):
    logfile = logs / (case + ".log")
    errorfile = logs / (case + ".stderr.log")
    try:
        with logfile.open("xb") as stdout, errorfile.open("xb") as stderr:
            process = subprocess.run([str(binary), *args], env=env, cwd=cwd,
                                     stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
                                     timeout=90, check=False)
    except subprocess.TimeoutExpired:
        record(manifest, {"case": case, "argv": public_argv, "exit": None, "timeout": True,
                          "log": str(logfile), "stderr": str(errorfile)})
        raise
    record(manifest, {"case": case, "argv": public_argv, "exit": process.returncode,
                      "log": str(logfile), "stderr": str(errorfile)})
    require(process.returncode == 0, f"{case} exited {process.returncode}; see {errorfile}")
    return logfile.read_bytes()


def value_of(path):
    st = path.stat()
    return {"inode": st.st_ino, "mode": st.st_mode, "size": st.st_size,
            "mtime_ns": st.st_mtime_ns, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}


def durable(home):
    runs = home / ".noko/nokoapp/runs"
    out = {}
    for number in ("1", "2"):
        folder = runs / number
        files = {str(p.relative_to(folder)): value_of(p) for p in sorted(folder.rglob("*")) if p.is_file()}
        require(any(p.endswith("/journal") for p in files), f"run {number} has no journal")
        require(any(Path(p).name == "owner.lock" for p in files), f"run {number} has no owner lock")
        out[number] = files
    return out


def exercise(run, noko, driver, logs):
    # Reuse the existing named-run fixture and its offline launch grant.
    sys.path.insert(0, str(ROOT / "tests/app_shell"))
    import check as shell

    box = shell.Box(run, "timeline-markdown")
    for name in ("tmp", "xdg", "cache", "data"):
        (box.base / name).mkdir(mode=0o700)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(box.home),
           "XDG_CONFIG_HOME": str(box.base / "xdg"), "XDG_CACHE_HOME": str(box.base / "cache"),
           "XDG_DATA_HOME": str(box.base / "data")}
    env.update({name: str(box.base / "tmp") for name in ("TMPDIR", "TMP", "TEMP")})
    revision = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, check=True,
                              stdout=subprocess.PIPE, timeout=5, text=True).stdout.strip()
    with (logs / "manifest.jsonl").open("x", encoding="utf-8") as manifest:
        record(manifest, {"revision": revision, "fixture": "shell_restore_redaction"})

        def cli(case, args, public_argv, home=box.home):
            return invoke(logs, manifest, case, noko, {**env, "HOME": str(home)}, box.base,
                          args, ["noko", *public_argv])

        def offscreen(case, mode, home=box.home, *extra):
            local_env = {**env, "HOME": str(home)}
            raw = invoke(logs, manifest, case, driver, local_env, box.base,
                         [mode, str(home), *map(str, extra)], ["driver", mode, "<private home>"])
            require(raw.endswith(b"\n") and bool(raw.strip()), f"{case} did not write complete observations")
            return [json.loads(line) for line in raw.splitlines()]

        docs = [copy.deepcopy(shell.DAILY), copy.deepcopy(shell.AGENT)]
        docs[1]["id"] = "timeline-markdown"
        for document in docs:
            plan = box.base / (document["id"] + ".json")
            plan.write_text(json.dumps(document), encoding="utf-8")
            cli("register-" + document["id"], ["workflow", "register", plan.name],
                ["workflow", "register", plan.name])
        cli("neighbor", ["run", "daily"], ["run", "daily"])

        grant = shell.offline_agent(box)
        image, file = box.base / "destination-canary-image", box.base / "destination-canary-file"
        for target in (image, file):
            target.write_bytes(b"Never a Timeline label or a rendered resource.\n")
        canaries = {str(p): value_of(p) for p in (image, file)}
        body = fixture(image, file)
        require(len(body) < 4096, "fixture is outside the stored agent result bound")
        source = box.base / "fixture.md"
        source.write_bytes(body)
        ledger = box.base / "record" / "timeline-launches"
        producer = box.base / "claude"
        argv = [sys.executable, "-IB", str(Path(__file__).resolve()), "--emit", str(source), str(ledger)]
        producer.write_text("#!/bin/sh\nexec " + shlex.join(argv) + ' "$@"\n', encoding="utf-8")
        cli("produce", ["run", "timeline-markdown", *grant],
            ["run", "timeline-markdown", "--authorize-launch", "<offline fixture grant>"])
        fixture_launches = ledger.read_text().splitlines()
        require(len(fixture_launches) == 1 and json.loads(fixture_launches[0])["pid"] > 1,
                "expected one output-producing launch")
        fixture_pid = json.loads(fixture_launches[0])["pid"]
        try:
            os.kill(fixture_pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("output-producing fixture was not reaped")

        catalog = ["session", "list", "--output", "json", "--limit", "64"]
        expected = [shell.row(2, "timeline-markdown", "completed"), shell.row(1, "daily", "completed")]
        require(json.loads(cli("readback-before", catalog, catalog)) == expected, "CLI readback before Timeline")
        target = box.home / shell.APP / "runs/2"
        # This is the same runstore/host directory layout used by timelinefixture.
        stored = list(target.glob("h-0000000000000002/r-*"))
        require(len(stored) == 1 and stored[0].read_bytes() == body, "CLI did not commit the exact Markdown result")
        (output,) = stored
        before = durable(box.home)
        record(manifest, {"fixture_sha256": hashlib.sha256(body).hexdigest(), "before": before,
                          "fixture_launches": len(fixture_launches)})

        for case in ("shell-restore-redaction", "fresh-process-reopen"):
            clean = offscreen(case, "clean")
            frames = [(r["phase"], r["width"], r["scale"], r["clicks"], r["dispatches"]) for r in clean[:-1]]
            require(frames == [("normal", 1120, 1, 5, 0), ("retina", 1120, 2, 5, 0),
                               ("resize", 670, 1, 0, 0), ("display", 670, 2, 0, 0)], "frame observations")
            require(clean[-1]["phase"] == "quit" and clean[-1]["dispatches"] >= 6, "no settled quit")
            require(durable(box.home) == before, f"native journey changed run state in {case}")

        # Redaction registration and bound refusal use the real native reader
        # separately from the normal screen composition.
        require([r["phase"] for r in offscreen("literal-redactions", "literals")] == ["literals"],
                "literal redaction observations")

        # Status rebuilds the run with all result blobs. The intact journal
        # still lets Timeline show the attempts and refuse just the damaged one.
        unreadable = [shell.row(2, "timeline-markdown", "unreadable"), expected[1]]
        for mode, raw in (("digest", b"!" + body[1:]), ("invalid-utf8", b"\xff" + body[1:]),
                          ("over-limit", b"x" * 4097), ("short-result", body[:-1]),
                          ("missing-result", None)):
            scratch = box.base / mode
            shutil.copytree(box.home, scratch)
            artifact = scratch / output.relative_to(box.home)
            if raw is None:
                artifact.unlink()
            else:
                artifact.write_bytes(raw)
            damaged_before = durable(scratch)
            require(json.loads(cli(mode + "-status", catalog, catalog, scratch)) == unreadable,
                    f"CLI readback of {mode} did not report the target unreadable and the neighbor completed")
            require([r["phase"] for r in offscreen(mode, mode, scratch)] == [mode, "quit"],
                    f"no completed {mode} probe")
            require(durable(scratch) == damaged_before, f"{mode} probe changed a journal or lock")

        scratch = box.base / "refresh-fault"
        shutil.copytree(box.home, scratch)
        refresh_before = durable(scratch)
        journal = scratch / shell.APP / "runs/2/0000000000000002/journal"
        backup, damage = box.base / "held-journal", box.base / "truncated-journal"
        damage.write_bytes(journal.read_bytes()[:1])
        require([r["phase"] for r in offscreen("failed-refresh", "refresh", scratch, journal, backup, damage)]
                == ["refresh", "quit"], "failed refresh did not settle")
        require(durable(scratch) == refresh_before and not backup.exists(), "refresh probe changed durable state")
        require(json.loads(cli("readback-after", catalog, catalog)) == expected, "CLI readback after Timeline")
        after = durable(box.home)
        require(after == before and ledger.read_text().splitlines() == fixture_launches,
                "desktop changed durable run state or launched a fixture")
        require({str(p): value_of(p) for p in (image, file)} == canaries, "a destination file changed")
        record(manifest, {"after": after, "additional_fixture_launches": 0, "destination_file_changes": 0})


def main():
    os.umask(0o077)
    run, noko, driver = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    logs = Path(os.environ.get("DESKTOP_MARKDOWN_EVIDENCE", driver.parent / "markdown-evidence")).resolve()
    require(run.is_dir() and not logs.is_relative_to(run), "use a private scratch directory and retained evidence")
    logs.mkdir(mode=0o700)
    exercise(run, noko, driver, logs)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--emit"]:
        emit_fixture(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4:])
    else:
        main()
