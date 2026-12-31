"""Full stored-workflow journey for the coordinator's native registration."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys

from peer import API_KEY, Response, email, fixture, writer_policy

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds


def exercise(case):
    case.login(writer_policy(case), API_KEY)
    case.api.reply = lambda req: Response.json({"id": "workflow-message"}, 202)
    for part in ("config", "store", "project", "runs"):
        (case.home / part).mkdir(mode=0o700)
    payload = case.file("workflow-mail.json", email())
    native = {
        "op": "resend.emails.send", "version": 1, "account": "writer",
        "input": str(payload), "inputSha256": hashlib.sha256(payload.read_bytes()).hexdigest(),
    }
    source = {
        "format": "noko-plan-2", "id": "send-mail", "entryStepId": "start",
        "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                  {"id": "send", "kind": "native", "native": native}],
        "steps": [{"id": "start", "nodeId": "start"}, {"id": "effect", "nodeId": "send"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "effect"}}],
    }
    definition = case.home / "project" / "send-mail.json"
    definition.write_text(json.dumps(source) + "\n")
    definition.chmod(0o600)

    def command(*args, fds=(), expected=(0,)):
        result = subprocess.run(
            [case.exe, *map(str, args)], capture_output=True, check=False, timeout=45,
            cwd=case.home, env=fd_env(case.env.copy(), fds) if fds else case.env,
            pass_fds=fds,
        )
        assert result.returncode in expected, (result.returncode, result.stderr)
        assert API_KEY.encode() not in result.stdout + result.stderr
        return result.stdout

    with fixture_fds(case.home) as fds:
        command("workflow", "catalog", "init", fds=fds)
        command("workflow", "register", definition.name, fds=fds)
        snapshot = json.loads(command("workflow", "catalog", "show", "send-mail", fds=fds))["snapshot"]
        approval = json.loads(command(
            "connector", "resend", "emails.send", "--account", "writer", "--grant", "emails.send",
            "--input", payload, "--read-grant", payload, "--paid-send",
            "--plan", "--snapshot", snapshot, "--step", "effect", fds=fds,
        ))
        assert not case.all_requests()
        authority = ["--authorize-launch", "--connector-grant", "resend.emails.send@writer",
                     "--connector-read-grant", payload, "--connector-paid-send",
                     "--connector-apply", approval["intent"], "--connector-confirm", approval["confirmation"]]
        command("workflow", "run", "--store", case.home / "runs", "--run-id", 1, "--catalog-snapshot", snapshot,
                *authority, fds=fds)
    assert [request.target for request in case.api.requests()] == ["/emails"]
    assert case.api.requests()[0].body == payload.read_bytes()
    assert json.loads(case.operation("emails.send", "writer", "--status", approval["intent"]))["ids"] == [
        "workflow-message",
    ]
    command("workflow", "resume", "--store", case.home / "runs", "--run-id", 1, *authority)
    assert len(case.api.requests()) == 1


if __name__ == "__main__":
    with fixture(sys.argv[1]) as active:
        exercise(active)
