"""Receiver and saved-selection acceptance through the shipped run command."""
from contextlib import ExitStack
import copy
import json
import os
from pathlib import Path
import secrets
import sys
from types import SimpleNamespace

import one_shot
from launch_values import cases as values
from . import peers

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "local_web"))
import selection


LITERAL = {
    "format": "noko-plan-1", "id": "demo", "entryStepId": "s0",
    "nodes": [{"id": "n", "kind": "literal", "text": "remote receipt"}],
    "steps": [{"id": "s0", "nodeId": "n"}], "transitions": [],
}


def receiver(case, *controls, bound=False):
    args = ["workflow", "serve", "--execute-workflow", "1", "--workflow-name", "demo",
            "--workflow-id", "demo-1", "--store", case.store, "--once", *controls,
            *(case.grant() if bound else ()), case.source]
    return one_shot.Host([str(case.binary), *map(str, args)], case.env, case.root)


def require_result(got, count, receipt, local_before, local_after):
    assert count == 1, "remote mutation count"
    assert got == (0, peers.json_line(peers.payload("1")), b""), "launch result"
    assert receipt["sessionId"] == "1" and receipt["terminal"]["cause"] == "succeeded", "independent receipt"
    assert local_before == local_after, "local fallback"


def oracle_controls(got, receipt, local):
    def reject(reason, *args):
        try:
            require_result(*args)
        except AssertionError as error:
            assert str(error) == reason, "unrelated observation rejected the control"
        else:
            raise AssertionError("oracle accepted " + reason)

    reject("launch result", (0, peers.json_line(peers.payload("7")), b""), 1, receipt, local, local)
    reject("remote mutation count", got, 2, receipt, local, local)
    reject("independent receipt", got, 1, dict(receipt, terminal={"cause": "cancelled"}), local, local)
    reject("local fallback", got, 1, receipt, local, {"extra": b"reservation"})


def independent_receipt(case):
    assert len(list(case.store.glob("h-*"))) == 1 and case.host().is_dir(), "exactly one remote run"
    checked = case.run(["session", "status", "1", "--store", case.store, "--output", "json"])
    assert checked.returncode == 0 and checked.stderr == b"", "inspect the remote session"
    return json.loads(checked.stdout)["session"]


def real_cases(binary, scratch, caller):
    local_before = values.tree(caller.home)
    case = values.Case(binary, scratch, LITERAL)
    with receiver(case) as host:
        assert host.port, "minimal launch listener"
        url = host.line.strip()
        got = peers.run_client(caller, peers.argv(["--endpoint", url], ["--output", "json"]),
                               peers.launch_frame(url, host.token, host.proc.pid, "1"), host.token)
        assert host.finish() == (0, "", ""), "minimal receiver settlement"
    receipt = independent_receipt(case)
    require_result(got, 1, receipt, local_before, values.tree(caller.home))
    assert not case.launches(), "literal workflow dispatched an agent"
    oracle_controls(got, receipt, local_before)

    case = values.Case(binary, scratch, LITERAL)
    with receiver(case) as host:
        assert host.port, "plain launch listener"
        url = host.line.strip()
        got = peers.run_client(caller, peers.argv(["--endpoint", url]),
                               peers.launch_frame(url, host.token, host.proc.pid, "1"), host.token)
        assert got == (0, b"completed\n", b"") and host.finish() == (0, "", "")
    assert independent_receipt(case)["sessionId"] == "1"

    case = values.Case(binary, scratch, LITERAL)
    with receiver(case) as host, peers.Peer(lambda *_: b"") as rebound:
        assert host.port, "live process for the mismatched socket"
        # Use a real, live pin, but the address belongs to another process.
        wrong = peers.launch_frame(rebound.url, host.token, host.proc.pid, "1")
        got = peers.run_client(caller, peers.argv(["--endpoint", rebound.url], ["--timeout-ms", "600"]),
                               wrong, host.token)
        assert got[:2] == (1, b"timed_out\n") and b"remote work may continue" not in got[2]
        assert rebound.connections == 1 and not rebound.requests and not list(case.store.iterdir())

    for negative in ("name", "token", "width", "values"):
        bound = negative == "values"
        case = values.Case(binary, scratch, values.typed_workflow() if bound else LITERAL)
        controls = values.launch_controls() if bound else []
        before = values.tree(case.store)
        with receiver(case, *controls, bound=bound) as host:
            assert host.port, ("denial receiver", negative)
            url = host.line.strip()
            supplied = values.launch_controls(variables=dict(values.VALUES, prefix="different"))[:-2] if bound else []
            if negative == "width":
                supplied = ["--max-concurrency", "2"]
            name = "other" if negative == "name" else "demo"
            token = secrets.token_hex(32) if negative == "token" else host.token
            got = peers.run_client(caller, peers.argv(["--endpoint", url], supplied, name),
                                   peers.launch_frame(url, token, host.proc.pid, "1", name), token)
            assert got[0:2] == (1, b""), ("receiver denials", negative, got[0:2])
            settled, _, _ = host.finish()
            assert settled is not None, ("receiver never consumed request", negative)
        assert values.tree(case.store) == before and not case.launches(), ("refusal changed store", negative)

    case = values.Case(binary, scratch, LITERAL)
    with receiver(case) as host:
        assert host.port, "lost response receiver"

        def discard(first, headers, body):
            status, response = peers.forward(first, headers, body, host.port)
            assert status == 200 and json.loads(response)["data"]["executeWorkflow"] == peers.payload("1")

        with peers.Peer(discard) as relay:
            got = peers.run_client(caller, peers.argv(["--endpoint", relay.url]),
                                   peers.launch_frame(relay.url, host.token, run="1"), host.token)
            assert got[0:2] == (1, b"") and b"remote work may continue" in got[2]
            assert len(relay.requests) == relay.connections == 1
        assert host.finish() == (0, "", "")
    assert independent_receipt(case)["terminal"]["cause"] == "succeeded"
    assert values.tree(caller.home) == local_before


def managed(j, stack, auth, name, steps, relay=None):
    runtime = selection.Runtime(j, "runtime-" + name, steps)
    stack.callback(runtime.close)
    port = relay(runtime).port if relay else None
    direct = runtime.direct(port)
    pair = j.device(auth)
    enrollment = j.enroll(runtime, auth, pair, direct=direct, pid=os.getpid() if relay else None)
    assert enrollment.returncode == 0 and not enrollment.stderr, ("enroll", name, enrollment.stderr)
    assert j.client("save", name, *direct).returncode == 0
    return runtime, pair


def show(j, name):
    got = j.client("show", name)
    assert got.returncode == 0 and not got.stderr
    return json.loads(got.stdout)


def saved_cases(binary, scratch):
    fixture = selection.device_flow.Fixture(scratch, binary)
    journey = selection.Journey(fixture)
    selection.device_flow.invite(fixture, "kim")
    with ExitStack() as stack:
        auth = selection.device_flow.Server(fixture)
        stack.callback(auth.kill)
        a, _ = managed(journey, stack, auth, "a", 1)
        assert journey.client("use", "a").returncode == 0
        saved = show(journey, "a")
        target = ["--profile-dir", journey.profile, "--selected"]
        local = values.tree(fixture.home)
        profile_before = values.tree(journey.profile)
        case = values.Case(binary, scratch, values.typed_workflow())
        with receiver(case, *values.launch_controls(), bound=True) as host:
            assert host.port, "effective launch listener"
            url = host.line.strip()
            grant = peers.launch_frame(url, host.token, host.proc.pid, "1", saved=saved)
            got = peers.run_client(fixture, peers.argv(target, [*values.launch_controls()[:-2], "--output", "json"]),
                                   grant, host.token)
            assert host.finish() == (0, "", ""), "effective receiver settlement"
        receipt = independent_receipt(case)
        require_result(got, 1, receipt, local, values.tree(fixture.home))
        assert values.tree(journey.profile) == profile_before, "submit mutated saved profile"
        state = values.dispatch_observations(case, "saved GraphQL submission")
        assert state["planInstance"] == case.host().joinpath("instance").read_bytes().hex()
        assert a.managed()[0] == 200, "status grant still belongs to the managed service"
        journey.no_leaks()


def client_home(fixture):
    # The real auth service may settle its own revoked session during status.
    return {key: value for key, value in values.tree(fixture.home).items()
            if key != ".noko/web-auth/sessions.db"}


def race_case(binary, scratch, variant):
    fixture = selection.device_flow.Fixture(scratch, binary)
    journey = selection.Journey(fixture)
    selection.device_flow.invite(fixture, "kim")
    gate = peers.Barrier()
    auth_codes, status_codes = [], []
    token_a, token_b = secrets.token_hex(32), secrets.token_hex(32)
    armed = False
    phase = None

    with ExitStack() as stack:
        auth_host = selection.device_flow.Server(fixture)
        stack.callback(auth_host.kill)

        def auth_response(first, headers, body):
            if first.startswith(b"GET "):
                assert b"cookie" in headers and b"authorization" not in headers and not body
                assert token_a.encode() not in headers[b"cookie"] and token_b.encode() not in headers[b"cookie"]
                if armed and phase == "auth":
                    gate.hold()
            status, response = peers.forward(first, headers, body, auth_host.port)
            auth_codes.append(status)
            return peers.http_reply(response, status)

        auth = stack.enter_context(peers.Peer(auth_response))
        auth.start, auth.process = auth_host.start, SimpleNamespace(pid=os.getpid())

        def managed_peer(runtime):
            def respond(first, headers, body):
                assert headers.get(b"authorization") == b"Bearer " + runtime.token and b"cookie" not in headers
                assert headers.get(b"x-noko-generation") == runtime.generation.encode()
                assert json.loads(body) == {"query": selection.QUERY}
                status, response = peers.forward(first, headers, body, runtime.port)
                status_codes.append(status)
                if phase == "status":
                    gate.hold()
                return peers.http_reply(response, status)
            return stack.enter_context(peers.Peer(respond))

        a, pair = managed(journey, stack, auth, "a", 1, managed_peer)
        managed_url = show(journey, "a")["entry"]["endpoint"]
        assert managed_url != a.direct()[1]
        b, _ = managed(journey, stack, auth, "b", 2)
        assert journey.client("use", "a").returncode == 0
        saved = show(journey, "a")

        def from_a(*_):
            nonlocal armed, phase
            armed = True
            if variant in ("managed-revoke", "human-revoke", "switch-revoke"):
                phase = "auth"
            elif variant != "before-send":
                phase = "status"
            return peers.http_reply(peers.result_body())

        launch_a = stack.enter_context(peers.Peer(from_a))
        b_result = peers.payload(status="cancelled", code=130)
        launch_b = stack.enter_context(peers.Peer(lambda *_: peers.http_reply(peers.result_body(b_result))))
        stack.callback(gate.release.set)
        target = ["--profile-dir", journey.profile, "--selected"]
        args = peers.argv(target, ["--output", "json", "--timeout-ms", "1800"] if variant == "timeout"
                          else ["--output", "json"])
        grant = peers.launch_frame(launch_a.url, token_a, saved=saved)
        local = client_home(fixture)
        status_codes.clear()
        auth_codes.clear()

        for change in ("revision", "generation", "instance", "status-port", "auth-port", "alias", "direct"):
            stale = copy.deepcopy(saved)
            launch_url = launch_a.url
            if change == "revision":
                stale["viewRevision"] = str(int(stale["viewRevision"]) + 1)
            elif change == "generation":
                stale["entry"]["generation"] = "3"
            elif change == "instance":
                stale["entry"]["instance"] = b.instance
            elif change == "status-port":
                launch_url = managed_url
            elif change == "auth-port":
                launch_url = auth.url
            elif change == "alias":
                stale["entry"]["name"] = "b"
            else:
                stale = None
            refused = peers.run_client(fixture, args, peers.launch_frame(launch_url, token_a, saved=stale), token_a)
            assert refused[0:2] == (1, b""), ("bad saved launch binding", change)
        assert not launch_a.connections and not status_codes and not auth_codes, "bad binding reached a channel"

        if variant == "before-send":
            phase = "status"
        with peers.child(fixture, args) as proc:
            peers.give_frame(proc, grant)
            try:
                gate.wait()
                assert len(launch_a.requests) == (0 if variant == "before-send" else 1), "wrong barrier stage"
                assert client_home(fixture) == local, "client changed local state before the observation"
                if variant in ("switch", "aba", "before-send", "switch-revoke"):
                    assert journey.client("use", "b").returncode == 0
                    if variant == "aba":
                        assert journey.client("use", "a").returncode == 0
                if variant == "remove":
                    assert journey.client("remove", "a").returncode == 0
                if variant == "replace":
                    original = a.delivery.read_bytes()
                    path = a.delivery.with_name("replacement")
                    path.write_bytes(original)
                    path.chmod(0o600)
                    path.replace(a.delivery)
                if variant in ("managed-revoke", "switch-revoke"):
                    a.revoke()
                if variant == "human-revoke":
                    assert fixture.auth("revoke-device", "--", pair["deviceID"])[0] == 0
                profile = values.tree(journey.profile)
                local = client_home(fixture)
                if variant == "timeout":
                    got = peers.finish(proc, token=token_a)
            finally:
                gate.release.set()
            if variant != "timeout":
                got = peers.finish(proc, token=token_a)
        assert got[0:2] == (1, b""), ("stale reply was published", variant, got[0:2])
        assert not launch_b.connections, "late reply was rerouted to B"
        assert len(launch_a.requests) == (0 if variant == "before-send" else 1), "launch repeated"
        if variant != "before-send":
            peers.request_contract(launch_a, launch_a.requests[0], token_a, {"input": {"workflowName": "demo"}})
        if variant == "timeout":
            assert b"timed_out" in got[2] and b"remote work may continue" in got[2]
        if variant == "managed-revoke":
            assert status_codes == [200, 401], ("did not observe managed revocation", status_codes)
        if variant == "human-revoke":
            assert len(auth_codes) == 2 and status_codes == [200], "human denial before final managed read"
            assert a.managed()[0] == 200, "human revoke changed managed grant"
        assert values.tree(journey.profile) == profile, "stale client wrote profile"
        after = client_home(fixture)
        assert after == local, ("stale client changed local state", variant,
                                sorted(str(key) for key in set(local) | set(after) if local.get(key) != after.get(key)))

        fresh = peers.launch_frame(launch_b.url, token_b, saved=show(journey, "b"))
        named = peers.argv(["--profile-dir", journey.profile, "--remote", "b"], ["--output", "json"])
        got = peers.run_client(fixture, named, fresh, token_b)
        assert got == (1, peers.json_line(b_result), b""), ("fresh B", variant, got[0:2])
        assert launch_b.connections == len(launch_b.requests) == 1
        peers.request_contract(launch_b, launch_b.requests[0], token_b, {"input": {"workflowName": "demo"}})
        journey.no_leaks()


def verify(binary, scratch, local):
    peers.wire_cases(local)
    peers.reply_cases(local)
    real_cases(binary, scratch, local)
    saved_cases(binary, scratch)
    for variant in ("switch", "aba", "before-send", "remove", "replace",
                    "managed-revoke", "human-revoke", "switch-revoke", "timeout"):
        race_case(binary, scratch, variant)
    print("service submit: offline receiver, wire refusals and saved authority accepted", flush=True)
