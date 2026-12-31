"""Foreground independent X scenarios against the connector entrances."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from email import policy
from email.parser import BytesParser
import json
import os
import re
import stat
from urllib.parse import parse_qs, urlsplit

from oauth1_oracle import check_reference_vector, verify_fixture_header
from writer_vectors import (
    RULES_FALSE, RULES_OMITTED, RULES_SENT, RULES_SENT_BOOLEAN_MUTATION,
    VECTORS, compact, framed, old,
)


ACTOR = ("GET", "/2/users/me?user.fields=id", b"")
APPLY = ("--apply", "11" * 16, "--confirm", "22" * 32)
NOW = 1767441600  # 2026-01-03T12:00:00Z


class Journey:
    def __init__(self, driver, session, cert, peer, call, clock=NOW):
        session.mkdir(mode=0o700)
        self.driver, self.session, self.cert = driver, session, cert
        self.peer, self.call, self.clock = peer, call, clock

    def invoke(self, *args, data=None, cut=None, digest_variant=None, closed=False, raw=False):
        return self.call(self.driver, self.session, self.cert, self.peer, *args,
                         data=None if data is None else compact(data).encode(),
                         now=self.clock, fault=cut, digest_variant=digest_variant, closed=closed, raw=raw)

    def provision(self, account, role, rights, targets=("",), roots=("",)):
        got = self.invoke("provision", account, role, ",".join(sorted(set(targets))),
                          ",".join(sorted(set(roots))), *(f"{i}:{name}" for i, name in rights))
        assert got == [], ("fixture provisioning output", account)

    def script(self, *replies):
        with self.peer.lock:
            assert not self.peer.requests and not self.peer.unexpected and not self.peer.script
            self.peer.script = list(replies)

    def take(self, *, authority="api.x.com", oauth_nonces=None):
        with self.peer.lock:
            assert not self.peer.unexpected, "unplanned provider request"
            assert not self.peer.script, "expected provider request missing"
            requests, content = self.peer.requests[:], self.peer.content_types[:]
            self.peer.requests.clear()
            self.peer.content_types.clear()
        hosts = [authority] * len(requests) if isinstance(authority, str) else authority
        for (method, host, path, body, token), expected, content_type in zip(
            requests, hosts, content, strict=True
        ):
            assert host == expected, "incorrectly bound provider authority"
            if oauth_nonces is not None:
                assert token, "expected one OAuth Authorization field"
                assert token.startswith("OAuth ") and 'oauth_consumer_key="fixture"' in token
                assert 'oauth_token="synthetic-user-token"' in token and 'oauth_signature="' in token
                assert "synthetic-consumer-secret" not in token and "synthetic-user-secret" not in token
                verify_fixture_header(method, host, path, body, content_type, token, oauth_nonces)
            else:
                assert token == "Bearer synthetic-x", "incorrectly bound provider credential"
        return [(method, path, body, header)
                for (method, _, path, body, _), header in zip(requests, content, strict=True)]

    def empty(self):
        assert not self.take(), "provider request on a zero-send path"


def outcome(lines, code, category, *, phases=None, durable=None):
    assert lines, (code, category, "missing native outcome")
    fields = lines[0].split()
    assert len(fields) == 4 and fields[:2] == [str(code), category], (fields, code, category)
    if phases is not None:
        assert fields[2] == str(phases), (fields, phases)
    if durable is not None:
        assert fields[3] == str(durable).lower(), (fields, durable)
    return [json.loads(line) for line in lines[1:]]


def approval(lines):
    plan = outcome(lines, 0, "Complete", phases=0, durable=True)
    assert re.fullmatch(r"[0-9a-f]{32}", plan[0]["intent"])
    assert re.fullmatch(r"[0-9a-f]{64}", plan[0]["confirm"])
    assert plan[0]["expires"] - plan[0]["issued"] == 300
    return ("--apply", plan[0]["intent"], "--confirm", plan[0]["confirm"])


def write_wire(request, case):
    method, path, data, content = request
    assert (method, path) == (case.method, case.path), (case.name, method, path)
    if case.body is None:
        assert data == b"", (case.name, "unexpected body")
    else:
        assert content == "application/json", (case.name, content)
        assert compact_sorted(json.loads(data, object_pairs_hook=unique_object)) == compact_sorted(case.body), (case.name, "wrong request body")


def unique_object(members):
    result = dict(members)
    assert len(result) == len(members), "duplicate JSON keys on the wire"
    return result


def compact_sorted(value):
    # Canonical comparison preserves JSON number and boolean types.
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)


def run_write(j, case, *, response=None, controls=True, correlation=None):
    label = case.name
    args = case.argv()
    if correlation:
        args += ["--correlation", correlation]
    if controls:
        for bad in (case.argv(grant="account_me"), case.argv(selection="notASelection"),
                    case.argv(arguments=case.arguments | {"unexpected": "canary"}),
                    *(case.argv(arguments={k: v for k, v in case.arguments.items() if k != missing})
                      for missing in case.arguments if missing not in case.optional)):
            outcome(j.invoke(*bad, "--plan"), 2, "Invalid", phases=0)
            j.empty()
        outcome(j.invoke(*args, *APPLY), 2, "Denied", phases=0)
        j.empty()
    actor = ({"data": {"id": "9"}},) if case.actor else ()
    j.script(*actor)
    approve = approval(j.invoke(*args, "--plan"))
    assert [r[:3] for r in j.take()] == ([ACTOR] if case.actor else []), (label, "effect during preview")
    wrong = (*approve[:3], ("0" if approve[3][0] != "0" else "1") + approve[3][1:])
    outcome(j.invoke(*args, *wrong), 2, "Denied", phases=0)
    j.empty()

    j.script(*actor, case.provider if response is None else response)
    result = outcome(j.invoke(*args, *approve), 0, "Complete", phases=1, durable=True)
    assert len(result) == 2 and result[1] == case.selected, (label, "selected response")
    *observed_actor, observed = j.take()
    assert [r[:3] for r in observed_actor] == ([ACTOR] if case.actor else []), label
    write_wire(observed, case)
    status = (*args[:5], "--status", approve[1])
    reopened = outcome(j.invoke(*status), 0, "Complete", phases=1, durable=True)
    assert reopened == result[:1], (label, "different durable receipt")
    j.empty()
    outcome(j.invoke(*args, *approve), 0, "Complete", phases=1, durable=True)
    j.empty()


def writer_matrix(j):
    # Secret-bearing chat input requires the protected ingress fixture.
    cases = [case for case in VECTORS if case.id != 70]
    j.provision("xr", "reader", [(1, "account_me")])
    j.provision("xw", "writer", [(case.id, case.name) for case in cases],
                ("", *(case.target for case in cases)))
    # The unapproved apply controls need an initialized workspace before the first preview.
    assert j.invoke("init-writer-journal") == []
    j.empty()
    for case in cases:
        try:
            run_write(j, case)
        except AssertionError as error:
            raise AssertionError(f"writer vector {case.id} {case.name}") from error
    chat = VECTORS[-2]
    outcome(j.invoke(*chat.argv(), "--plan"), 2, "Invalid", phases=0)
    j.empty()

    article = next(case for case in cases if case.id == 42)
    block = {"key": "fixed", "text": "🟢", "type": "unstyled", "data": {},
             "inline_style_ranges": [{"offset": 0, "length": 2, "style": "BOLD"}],
             "entity_ranges": []}
    rich = replace(article, arguments={"title": "Rich", "contentStateJSON": compact({"blocks": [block]})},
                   body={"title": "Rich", "content_state": {"blocks": [block], "entities": []}},
                   provider={"data": {"id": "81", "title": "Rich"}})
    bad_range = block | {"inline_style_ranges": [{"offset": 1, "length": 2, "style": "BOLD"}]}
    duplicate = {"blocks": [block, block]}
    for state in ({"blocks": [bad_range]}, duplicate):
        outcome(j.invoke(*rich.argv(arguments={"title": "Rich", "contentStateJSON": compact(state)}),
                         "--plan"), 2, "Invalid", phases=0)
        j.empty()
    # Correlation identifies this as a different logical article.
    run_write(j, rich, controls=False, correlation="rich-article")


def writer_graphql(j):
    dm = next(case for case in VECTORS if case.id == 44)
    hidden = next(case for case in VECTORS if case.id == 48)
    j.provision("xw", "writer", [(dm.id, dm.name), (hidden.id, hidden.name)],
                ("", dm.target, hidden.target))
    for case, document in (
        (dm, 'mutation { chosen: createDirectMessage(participantId:"42",text:"Hi") { id eventType } }'),
        (hidden, compact({
            "query": "mutation Check($subject: ID!, $flag: Boolean!) { chosen: hideReply(postId:$subject,hidden:$flag) { ok } }",
            "variables": {"subject": "42", "flag": False},
        })),
    ):
        argv = case.argv()
        invalid = document.replace("chosen:", "duplicate: chosen:")
        outcome(j.invoke("writer-graphql", invalid, *argv, "--plan"), 2, "Invalid")
        j.empty()
        if case.id == 48:
            wrong_type = document.replace("$subject: ID!", "$subject: String!")
            outcome(j.invoke("writer-graphql", wrong_type, *argv, "--plan"),
                    2, "Invalid", phases=0, durable=False)
            j.empty()
        pair = approval(j.invoke("writer-graphql", document, *argv, "--plan"))
        j.empty()
        changed = document.replace('"42"', '"43"') if case.id == 44 else document.replace("false", "true")
        outcome(j.invoke("writer-graphql", changed, *argv, *pair), 2, "Denied")
        j.empty()
        j.script(case.provider)
        seen = outcome(j.invoke("writer-graphql", document, *argv, *pair), 0, "Complete",
                       phases=1, durable=True)
        assert seen[-1] == {"chosen": case.selected}
        request, = j.take()
        write_wire(request, case)


def serious_outcomes(j, reply):
    case = next(v for v in VECTORS if v.id == 18)
    j.provision("xw", "writer", [(case.id, case.name)])
    args = case.argv()
    for index, (provider, fault) in enumerate((
        (None, None),
        (reply(429, {"detail": "synthetic-x provider-only-canary"}), None),
        (reply(200, {"data": {"id": 81, "text": "Hi"}}), None),
        (reply(307, {}, "https://fixture.invalid/forbidden"), None),
        (case.provider, "After_Wire@1"),
    ), 1):
        action = (*args, "--correlation", f"irreversible-{index}")
        pair = approval(j.invoke(*action, "--plan"))
        j.empty()
        j.script(provider)
        rows = j.invoke(*action, *pair, cut=fault)
        outcome(rows, 1, "Unknown", phases=0)
        assert "provider-only-canary" not in "\n".join(rows)
        observed, = j.take()
        write_wire(observed, case)
        status = (*args[:5], "--status", pair[1])
        outcome(j.invoke(*status), 1, "Unknown", phases=0)
        j.empty()
        changed = (*case.argv(arguments={"text": "different private text"}), "--correlation", f"irreversible-{index}")
        replacement = approval(j.invoke(*changed, "--plan"))
        j.empty()
        outcome(j.invoke(*changed, *replacement), 1, "Unknown", phases=0)
        j.empty()

    expiry = (*args, "--correlation", "expiry")
    pair = approval(j.invoke(*expiry, "--plan"))
    j.empty()
    j.clock += 301
    outcome(j.invoke(*expiry, *pair), 2, "Denied", phases=0)
    j.empty()
    stale = (*args, "--correlation", "stale-login")
    pair = approval(j.invoke(*stale, "--plan"))
    j.empty()
    assert j.invoke("relogin-stale-fixture") == []
    j.empty()
    outcome(j.invoke(*stale, *pair), 2, "Denied", phases=0)
    j.empty()
    ungranted = next(v for v in VECTORS if v.id == 19)
    outcome(j.invoke(*ungranted.argv(), "--plan"), 2, "Denied", phases=0, durable=False)
    j.empty()

    competing = (*args, "--correlation", "concurrent")
    pair = approval(j.invoke(*competing, "--plan"))
    j.empty()
    j.script(case.provider)
    with ThreadPoolExecutor(max_workers=2) as workers:
        contenders = [workers.submit(j.invoke, *competing, *pair) for _ in range(2)]
        results = [future.result() for future in contenders]
    assert any(lines[0] == "0 Complete 1 true" for lines in results)
    assert all(lines[0] in ("0 Complete 1 true", "2 Denied 0 false") for lines in results)
    request, = j.take()
    write_wire(request, case)


def rule_validation(j, reply, oauth_nonces):
    name = RULES_OMITTED.name
    a = RULES_OMITTED.arguments | {"dryRun": True, "deleteAll": True}
    case = old(41, name, a, "POST", "tweets/search/stream/rules?dry_run=true&delete_all=true",
               {"add": [{"value": "synthetic"}]}, {"summary": {}})
    counts = {"created": 1, "not_created": 2, "deleted": 3, "not_deleted": 4}
    projected = {"created": 1, "notCreated": 2, "deleted": 3, "notDeleted": 4}
    zeroes = RULES_OMITTED.provider
    j.provision("xw", "writer", [(76, "rules.validate")])
    good = case.argv(grant="rules.validate")
    for invalid in (case.argv(), [*good, "--plan"], [*good, *APPLY],
                    [*good, "--related-grant", f"{name}@xw"],
                    case.argv(grant="rules.validate", arguments=a | {"dryRun": False}),
                    case.argv(grant="rules.validate", arguments=RULES_OMITTED.arguments)):
        outcome(j.invoke(*invalid), 2, "Invalid", phases=0, durable=False)
        j.empty()
    check_rule_read(j, good, case, {"meta": {"summary": counts}}, 0, "Complete",
                    [{"summary": projected}])
    assert not any("intent" in path.name or "claim" in path.name for path in j.session.iterdir())

    j.provision("xa", "application", [(76, "rules.validate")])
    app = (*case.argv(account="xa", grant="rules.validate"), "--credential", "application")
    expected_zeroes = {"summary": {"created": 1, "notCreated": 0, "deleted": 0, "notDeleted": 0}}
    check_rule_read(j, app, case, zeroes, 0, "Complete", [expected_zeroes])

    j.provision("xl", "writer", [(41, name)])
    j.provision("xb", "writer", [(41, name), (76, "rules.validate")])
    outcome(j.invoke(*case.argv(account="xl", grant="rules.validate")), 2, "Denied", phases=0, durable=False)
    j.empty()
    outcome(j.invoke(*RULES_FALSE.argv(), "--plan"), 2, "Denied", phases=0, durable=False)
    j.empty()
    both = case.argv(account="xb", grant="rules.validate")
    check_rule_read(j, both, case, zeroes, 0, "Complete", [expected_zeroes])
    # Preserve the original false/drop path as an independent delivery case.
    check_live_rule(j, RULES_FALSE, "rules-live-false", None, 1, "Unknown", [])

    for invalid in (case.argv(account="xb"), [*both, "--correlation", "read-correlation"],
                    [*both, "--confirm", APPLY[3]], [*both[:5], "--status", APPLY[1]],
                    ["rules.validate", *both[1:]], [*both, "--related-grant", f"{name}@xb"],
                    [*RULES_FALSE.argv(account="xb", grant="rules.validate"), "--plan"],
                    [*RULES_OMITTED.argv(account="xb", grant="rules.validate"), "--plan"],
                    [*RULES_FALSE.argv(account="xb"), "--related-grant", "rules.validate@xb", "--plan"]):
        outcome(j.invoke(*invalid), 2, "Invalid", phases=0, durable=False)
        j.empty()
    outcome(j.invoke(*RULES_OMITTED.argv(), "--plan"), 2, "Denied", phases=0, durable=False)
    j.empty()

    combined_args = {"addJSON": '[{"value":"cats","tag":"t"}]',
                     "deleteJSON": '{"ids":["1"]}', "dryRun": True, "deleteAll": False}
    combined = replace(case, arguments=combined_args, path="/2/tweets/search/stream/rules?dry_run=true&delete_all=false",
                       body={"add": [{"value": "cats", "tag": "t"}], "delete": {"ids": ["1"]}})
    partial = {
        "data": [{"id": "2", "value": "cats", "tag": "t", "hidden": "unselected"}],
        "meta": {"sent": "now", "summary": counts, "result_count": 1},
        "errors": [{"status": 400, "detail": "provider-only-canary"}],
    }
    aliased = (
        'mutation Check($add: String, $delete: String, $dry: Boolean, $all: Boolean) {'
        ' result: updateStreamRules(addJSON:$add,deleteJSON:$delete,dryRun:$dry,deleteAll:$all) {'
        ' when:sent rows:rules { key:id value tag } page:pageInfo { resultCount nextToken }'
        ' counters:summary { created notCreated deleted notDeleted } issues:errors { status detail } } }'
    )
    variables = {
        "add": combined_args["addJSON"], "delete": combined_args["deleteJSON"], "dry": True, "all": False,
    }
    document = compact({"query": aliased, "variables": variables})
    graph_selected = {"result": {
        "when": "now", "rows": [{"key": "2", "value": "cats", "tag": "t"}],
        "page": {"resultCount": 1, "nextToken": None}, "counters": projected,
        "issues": [{"status": 400, "detail": None}],
    }}
    grant = "rules.validate"
    argv = combined.argv(account="xb", grant=grant, selection="sent,errors")
    check_rule_read(j, argv, combined, partial, 1, "Partial", [{"sent": "now", "errors": {"count": 1}}])
    check_rule_read(j, ("writer-graphql", document, *argv), combined, partial, 1, "Partial", [graph_selected])
    check_rule_read(j, combined.argv(account="xb", grant=grant), combined, partial, 1, "Partial",
                    [{"summary": projected}])
    check_rule_read(j, argv, combined, partial | {"errors": []}, 0, "Complete",
                    [{"sent": "now", "errors": None}])
    check_rule_read(j, argv, combined, {"data": partial["data"]}, 1, "Partial", [])
    check_rule_read(j, argv, combined, reply(500, {}), 1, "Partial", [])

    check_live_rule(j, RULES_OMITTED, "rules-omission-complete", zeroes, 0, "Complete",
                    [RULES_OMITTED.selected], account="xl", check_substitutions=True)
    check_live_rule(j, RULES_OMITTED, "rules-omission-drop", None, 1, "Unknown", [])
    check_live_rule(j, RULES_FALSE, "rules-false-complete", zeroes, 0, "Complete",
                    [RULES_FALSE.selected], check_substitutions=True)
    j.provision("xo", "writer-x-oauth1", [(41, name)])
    outcome(j.invoke(*RULES_FALSE.argv(account="xo"), "--plan"), 2, "Denied", phases=0, durable=False)
    j.empty()
    check_live_rule(j, RULES_FALSE, "rules-false-oauth1", zeroes, 0, "Complete",
                    [RULES_FALSE.selected], account="xo", credential="oauth1", oauth_nonces=oauth_nonces)
    j.provision("xal", "application", [(41, name)])
    outcome(j.invoke(*RULES_FALSE.argv(account="xal"), "--plan"), 2, "Denied", phases=0, durable=False)
    j.empty()
    check_live_rule(j, RULES_FALSE, "rules-false-application", zeroes, 0, "Complete",
                    [RULES_FALSE.selected], account="xal", credential="application")
    check_live_rule(j, RULES_SENT, "rules-omission-sent", RULES_SENT.provider, 0, "Complete",
                    [RULES_SENT.selected])
    check_live_rule(j, RULES_FALSE, "rules-false-malformed", {"data": []}, 1, "Unknown", [])
    all_rules = replace(RULES_FALSE, arguments={"addJSON": "[]", "dryRun": False, "deleteAll": True},
                        path="/2/tweets/search/stream/rules?dry_run=false&delete_all=true", body={"add": []})
    check_live_rule(j, all_rules, "rules-false-500", reply(500, {}), 1, "Unknown", [])
    check_live_rule(j, RULES_FALSE, "rules-false-claimed", None, 1, "Unknown", [], cut="Before_Wire@1")
    check_live_rule(j, RULES_FALSE, "rules-false-torn", zeroes, 1, "Unknown", [], cut="After_Wire@1")

    combined_live = replace(combined, arguments=combined_args | {"dryRun": False, "deleteAll": True},
                            path="/2/tweets/search/stream/rules?dry_run=false&delete_all=true")
    live_doc = compact({"query": aliased, "variables": variables | {"dry": False, "all": True}})
    check_live_rule(j, combined_live, "rules-false-aliased-partial", partial, 1, "Partial",
                    [graph_selected], document=live_doc)
    check_live_rule(j, combined_live, "rules-false-partial-hidden-errors", partial, 1, "Partial",
                    [{"summary": projected}])

    sent_meta = zeroes["meta"]
    for label, response, expected in (
        ("other-text", {"meta": sent_meta | {"sent": "later"}}, "later"),
        ("empty-text", {"meta": sent_meta | {"sent": ""}}, ""),
        ("null", {"meta": sent_meta | {"sent": None}}, None),
        ("boolean", {"meta": sent_meta | RULES_SENT_BOOLEAN_MUTATION}, None),
        ("number", {"meta": sent_meta | {"sent": 1}}, None),
        ("top-level-decoy", zeroes | {"sent": "outside meta"}, None),
    ):
        check_live_rule(j, RULES_FALSE, f"rules-sent-{label}", response, 0, "Complete", [{"sent": expected}])


def rule_journal(j):
    return {path.name: path.read_bytes() for path in j.session.glob("social-*") if path.is_file()}


def check_rule_read(j, argv, case, provider, code, category, expected):
    before = rule_journal(j)
    j.script(provider)
    rows = j.invoke(*argv)
    actual = outcome(rows, code, category, phases=0, durable=False)
    assert compact_sorted(actual) == compact_sorted(expected), (rows, expected)
    observed, = j.take()
    write_wire(observed, case)
    assert rule_journal(j) == before


def check_live_rule(j, case, correlation, provider, code, category, expected, *,
                    account="xb", credential=None, document=None, check_substitutions=False, cut=None,
                    oauth_nonces=None):
    flags = case.argv(account=account)
    selector = ("--credential", credential) if credential else ()
    action = (*flags, *selector, "--correlation", correlation)
    if document is not None:
        action = ("writer-graphql", document, *action)
    pair = approval(j.invoke(*action, "--plan"))
    j.empty()
    wrong = (*pair[:3], ("0" if pair[3][0] != "0" else "1") + pair[3][1:])
    outcome(j.invoke(*action, *wrong), 2, "Denied", phases=0, durable=False)
    j.empty()

    if check_substitutions:
        other = RULES_OMITTED if case is RULES_FALSE else RULES_FALSE
        for replacement, key in (
            (other.argv(account=account), correlation),
            (case.argv(account=account, arguments=case.arguments | {"addJSON": "[]"}), correlation),
            (case.argv(account=account, selection="summary"), correlation),
            (case.argv(account="xb" if account == "xl" else "xl"), correlation),
            (flags, correlation + "-changed"),
        ):
            outcome(j.invoke(*replacement, "--correlation", key, *pair), 2, "Denied", phases=0, durable=False)
            j.empty()
        outcome(j.invoke(*case.argv(account=account, grant="rules.validate"), "--correlation", correlation, *pair),
                2, "Invalid", phases=0, durable=False)
        j.empty()
        issued = j.clock
        try:
            for now in (issued - 1, issued + 301):
                j.clock = now
                outcome(j.invoke(*action, *pair), 2, "Denied", phases=0, durable=False)
                j.empty()
        finally:
            j.clock = issued

    assert f"social-v1-{pair[1]}-2" not in rule_journal(j)
    before_wire = cut == "Before_Wire@1"
    if not before_wire:
        j.script(provider)
    rows = j.invoke(*action, *pair, cut=cut)
    confirmed = int(category == "Complete")
    durable = cut is None
    actual = outcome(rows, code, category, phases=confirmed, durable=durable)
    receipt = {"category": category, "phase": 1, "confirmed": confirmed, "acknowledged": 0, "durable": durable}
    assert compact_sorted(actual) == compact_sorted([receipt, *expected]), (correlation, rows, receipt, expected)
    if before_wire:
        j.empty()
    else:
        assert (credential == "oauth1") == (oauth_nonces is not None)
        sent, = j.take(oauth_nonces=oauth_nonces)
        write_wire(sent, case)
    journal = rule_journal(j)
    for suffix in ("2", "400000001"):
        assert journal.get(f"social-v1-{pair[1]}-{suffix}"), (correlation, suffix)
    assert (f"social-v1-{pair[1]}-500000001" in journal) == durable, correlation
    status = (*flags[:5], *selector, "--status", pair[1])
    for reopen in (status, (*action, *pair)):
        reopened = j.invoke(*reopen)
        assert reopened == rows[:2], (correlation, reopened, rows[:2])
        j.empty()
        assert rule_journal(j) == journal


def flat_posts_coverage(j):
    first = {"id": "42", "text": "unselected"}
    second = {"id": "43", "text": "unselected second"}
    problems = [{"resource_id": "43", "title": "Not Found"}]
    pair, single, reversed_pair = ("42", "43"), ("42",), ("43", "42")

    def page(*rows):
        return {"data": list(rows), "meta": {"result_count": len(rows)}}

    failures = []
    for name, ids, reply, header, selected in (
        ("full", pair, page(first, second), "0 Complete 1 false", pair),
        ("singleton", single, page(first), "0 Complete 1 false", single),
        ("historical-clean-omission", pair, page(first), "1 Partial 1 false", single),
        ("only-second", pair, page(second), "1 Partial 1 false", ("43",)),
        ("reversed-request", reversed_pair, page(first), "1 Partial 1 false", single),
        ("omission-with-error", pair, page(first) | {"errors": problems}, "1 Partial 1 false", single),
        ("full-with-error", pair, page(first, second) | {"errors": problems}, "1 Partial 1 false", pair),
        ("duplicate-id", pair, page(first, first), "1 Partial 0 false", ()),
        ("foreign-id", pair, page(first, {"id": "44", "text": "unselected foreign"}), "1 Partial 0 false", ()),
        ("malformed-json", pair, b'{"data":', "1 Partial 0 false", ()),
        ("nonobject-root", pair, [first], "1 Partial 0 false", ()),
        ("nonarray-data", pair, {"data": first, "meta": {"result_count": 1}}, "1 Partial 0 false", ()),
    ):
        case = Journey(j.driver, j.session / name, j.cert, j.peer, j.call, j.clock)
        raw = None
        try:
            case.provision("xr", "reader", [(2, "posts")], (framed("noko.x.policy-target.v1", 2, *ids),))
            case.empty()
            before = sorted(p.name for p in case.session.iterdir())
            case.script(reply)
            raw = case.invoke("posts", "--account", "xr", "--grant", "posts",
                              "--arguments", compact({"ids": ids}), "--select", "id", raw=True)
            after = sorted(p.name for p in case.session.iterdir())
            with case.peer.lock:
                wire = case.peer.requests[:]
                pending, unexpected = len(case.peer.script), case.peer.unexpected
            target = "/2/tweets?ids=" + ",".join(ids) + COLLECTION_PAGE_FIELDS
            lines = raw.split(b"\n")
            assert pending == unexpected == 0, (pending, unexpected)
            assert wire == [("GET", "api.x.com", target, b"", "Bearer synthetic-x")], wire
            assert before == after == ["credentials"], (before, after)
            assert lines[-1] == b"" and lines[0] == header.encode(), (raw, header)
            expected = [{
                "posts": [{"id": post_id} for post_id in selected],
                "pageInfo": {"resultCount": len(selected), "nextToken": None, "previousToken": None,
                             "newestId": None, "oldestId": None},
                "complete": header == "0 Complete 1 false",
            }] if selected else []
            actual = [json.loads(line, object_pairs_hook=unique_object) for line in lines[1:-1]]
            assert compact_sorted(actual) == compact_sorted(expected), (actual, expected)
            if name == "historical-clean-omission":
                # Preserve the exact old category predicate on the original input as a refuted control.
                assert lines[0].split()[:2] != [b"0", b"Complete"], ("e70b2738", raw)
            case.take()
        except Exception as error:
            error.add_note(f"flat posts coverage row {name}, stdout={raw!r}")
            failures.append(error)
            # Preserve the failed transcript in the error before clearing the
            # script so the next independent synthetic case can still run.
            with case.peer.lock:
                error.add_note(f"peer requests={case.peer.requests!r}, "
                               f"unused replies={case.peer.script!r}, unexpected={case.peer.unexpected}")
                case.peer.requests.clear()
                case.peer.content_types.clear()
                case.peer.script = []
                case.peer.unexpected = 0
    if failures:
        raise ExceptionGroup("flat posts coverage", failures)


def read_and_local(j):
    def read(name, args, select="id", **kw):
        return (name, "--account", "xr", "--grant", kw.get("grant", name),
                "--arguments", compact(args), "--select", select)

    search = "from:owner x+y"
    j.provision("xr", "reader", [(1, "account_me"), (2, "posts"), (3, "search_posts"),
                                 (10, "collect"), (17, "stream.filtered")],
                ("", framed("noko.x.policy-target.v1", 2, "42", "43"),
                 framed("noko.x.policy-target.v1", 2, "42"),
                 framed("noko.x.policy-target.v1", 3, search)))
    flat_posts_coverage(j)
    query = {"query": [search], "max_results": ["10"], "next_token": ["+/="]}
    j.script({"data": [{"id": "42", "text": "unselected"}], "meta": {"result_count": 1}})
    selected, = outcome(j.invoke(*read("search_posts", {"query": search, "nextToken": "+/="})), 0, "Complete")
    assert selected["posts"] == [{"id": "42"}], "search_posts"
    method, target, body, _ = j.take()[0]
    parsed = urlsplit(target)
    actual = parse_qs(parsed.query, strict_parsing=True)
    assert (method, parsed.path, body) == ("GET", "/2/tweets/search/recent", b"")
    assert {k: actual[k] for k in query} == query, "search_posts"

    digest = ("digest", "--account", "xr", "--grant", "digest", "--select", "payload",
              "--related-grant", "digest.no-digest-output@xr")
    source = {"operation": "no-digest-output",
              "upstream": [{"output": {"payload": {"persisted": True, "maxFetchedPostId": "42"}}}]}

    collect = ("collect", "--account", "xr", "--grant", "collect", "--select", "payload")
    empty = {"version": "1", "context": {"n": 1}, "options": LOOKUP_OPTIONS | {"ids": []}}

    # Command-line grants and the provider login do not supply local authority.
    for args, data in ((digest, source), (collect, empty)):
        assert outcome(j.invoke(*args, data=data), 2, "Denied", phases=0, durable=False) == []
        j.empty()

    policy_file = j.session / "x-local-xr.json"
    policy_file.touch(mode=0o600, exist_ok=False)
    policy_file.write_text(compact({"version": "1", "rights": ["digest", "digest.no-digest-output", "collect"],
                                    "inputBytes": 4096, "outputBytes": 4096, "seconds": 30}))

    selected, = outcome(j.invoke(*digest, data=source), 0, "Complete", phases=0, durable=False)
    result = selected.get("payload", selected)
    assert result["status"] == "no_digest" and result["persisted"] is True
    assert result["shouldSendTelegram"] is False
    assert result["maxFetchedPostId"] == "42"
    j.empty()
    for invalid in (source | {"operation": "persist-state"}, source | {"nowIso": "bad-date"}):
        assert outcome(j.invoke(*digest, data=invalid), 2, "Invalid", phases=0, durable=False) == []
        j.empty()

    selected, = outcome(j.invoke(*collect, data=empty), 0, "Complete", phases=0, durable=False)
    assert selected["ok"] is True
    payload = selected["data"]
    assert payload["accountId"] == "9" and payload["context"] == {"n": 1}
    assert payload["complete"] is True
    for field in ("posts", "requestedIds", "returnedIds", "deferredIds", "pendingIds", "failures"):
        assert payload[field] == [], field
    j.empty()

    # The foreground stream emits selected frames on stdout without a file grant.
    stream = {"maxEvents": 1}
    assert outcome(j.invoke(*read("stream.filtered", stream, grant="stream.sample")),
                   2, "Invalid", phases=0, durable=False) == []
    j.empty()
    before = set(j.session.iterdir())
    j.script(b'\r\n{"data":{"id":"42","text":"ok"}}\r\n')
    lines = j.invoke(*read("stream.filtered", stream))
    assert len(lines) == 2 and lines[-1] == "0 1 Exhausted" and json.loads(lines[0]) == {"id": "42"}
    request, = j.take()
    assert request[:3] == (
        "GET",
        "/2/tweets/search/stream?tweet.fields=id%2Ctext%2Cauthor_id%2Ccreated_at%2Clang%2Cpublic_metrics"
        "%2Centities%2Cattachments%2Creferenced_tweets",
        b"",
    )
    assert set(j.session.iterdir()) == before


def legacy_reader(j, reply):
    j.provision("xr", "reader", [(1, "account_me"), (16, "stream.sample")])
    fixed = ("--account", "xr", "--grant", "account_me")
    graphql = ("graphql", "query", "query { owner: accountMe { identifier: id } }", *fixed)
    sdk = ("sdk-query", *fixed)
    config = {"version": "1", "operation": "accountMe", "selection": ["id"]}
    account = {"data": {"id": "9", "username": "owner", "privateFixture": "unselected"}}
    for args, data, expected_root in ((graphql, None, "owner"), (sdk, config, "accountMe")):
        j.script(account)
        selected, = outcome(j.invoke(*args, data=data), 0, "Complete")
        projected = selected["data"][expected_root]
        assert projected == ({"identifier": "9"} if expected_root == "owner" else {"id": "9"})
        method, path, body, _ = j.take()[0]
        assert (method, urlsplit(path).path, body) == ("GET", "/2/users/me", b"")
    for invalid in (
        config | {"version": 1}, config | {"selection": ["id", "id"]},
        config | {"queryTemplate": "{ accountMe { id } }"}, config | {"nowVariables": {}},
    ):
        outcome(j.invoke(*sdk, data=invalid), 2, "Invalid")
        j.empty()
    denial = reply(200, {"errors": [{"detail": "provider-only-canary"}]})
    j.script(denial)
    outcome(j.invoke(*sdk, data=config), 1, "Partial")
    assert len(j.take()) == 1
    j.script(denial)
    result, = outcome(j.invoke(*sdk, data=config | {"providerFailure": "output"}), 0, "Complete")
    assert result["data"] is None and result["providerFailure"] == {"kind": "provider_error"}
    assert result["usage"]["requests"] == 1 and result["retry"]["retries"] == 0
    assert "provider-only-canary" not in compact(result)
    assert len(j.take()) == 1


COLLECTION_OWNER = ("GET", "/2/users/me?user.fields=id%2Cname%2Cusername", b"")
COLLECTION_PAGE_FIELDS = (
    "&tweet.fields=id%2Ctext%2Cauthor_id%2Ccreated_at%2Clang%2Cpublic_metrics%2Centities"
    "%2Cattachments%2Creferenced_tweets"
    "&expansions=author_id%2Cattachments.media_keys%2Creferenced_tweets.id%2Creferenced_tweets.id.author_id"
    "&user.fields=id%2Cname%2Cusername%2Ccreated_at%2Cdescription%2Clocation%2Curl%2Cverified"
    "%2Cprofile_image_url%2Cpublic_metrics"
    "&media.fields=media_key%2Ctype%2Curl%2Cpreview_image_url%2Calt_text%2Cwidth%2Cheight%2Cduration_ms"
)
LOOKUP_OPTIONS = {"mode": "lookup", "expectedAccount": "9", "expectedHandle": "owner",
                  "ids": ["42", "43"], "maxPosts": 1}


def collection_args(account, page):
    return ("collect", "--account", account, "--grant", "collect", "--select", "payload",
            "--related-grant", f"account_me@{account}", "--related-grant", f"{page}@{account}")


def provision_lookup(j):
    rights = [(10, "collect"), (1, "account_me"), (2, "posts")]
    page_targets = ("", framed("noko.x.policy-target.v1", 2, "42"),
                    framed("noko.x.policy-target.v1", 2, "42", "43"))
    j.provision("xm", "reader", rights, page_targets)
    j.provision("xr", "reader", rights, (*page_targets,
                framed("noko.x.collection-target.v1", 1, "42", 0),
                framed("noko.x.collection-target.v1", 2, "42", "43", 0)))


def owner_refusal(j, args, data, *, subject="9", handle="other"):
    j.script({"data": {"id": subject, "username": handle}})
    lines = j.invoke(*args, data=data)
    assert [request[:3] for request in j.take()] == [COLLECTION_OWNER]
    output = outcome(lines, 2, "Denied", phases=0, durable=False)
    for selected in output:
        assert selected["ok"] is False
        assert set(selected["data"]) == {"cacheStatus"}


def lookup_collection(j):
    provision_lookup(j)
    args = collection_args("xr", "posts")
    data = {"version": "1", "context": {"n": 1}, "options": LOOKUP_OPTIONS}

    outcome(j.invoke(*collection_args("xm", "posts"), data=data), 2, "Denied", phases=0, durable=False)
    j.empty()
    duplicate = data | {"options": LOOKUP_OPTIONS | {"ids": ["42", "42"]}}
    outcome(j.invoke(*args, data=duplicate), 2, "Invalid")
    j.empty()
    policy_file = j.session / "x-local-xr.json"
    policy_file.touch(mode=0o600, exist_ok=False)
    policy_file.write_text(compact({"version": "1", "rights": ["collect"], "inputBytes": 4096,
                                    "outputBytes": 4096, "seconds": 30}))
    empty = data | {"options": LOOKUP_OPTIONS | {"ids": []}}
    outcome(j.invoke(*args[:7], data=empty), 0, "Complete")
    j.empty()
    owner_refusal(j, args, data)

    posts = [{"id": "42", "text": "Hi", "created_at": "2026-01-02T12:00:00Z"},
             {"id": "43", "text": "Second", "created_at": "2026-01-02T12:01:00Z"}]
    for maximum, ids, rows in ((1, "42", posts[:1]), (2, "42,43", posts[::-1])):
        j.script({"data": {"id": "9", "username": "Owner"}}, {"data": rows})
        selected, = outcome(j.invoke(*args, data=data | {"options": LOOKUP_OPTIONS | {"maxPosts": maximum}}),
                            0, "Complete", phases=0, durable=False)
        requests = j.take()
        assert [request[:3] for request in requests] == [
            COLLECTION_OWNER, ("GET", "/2/tweets?ids=" + ids + COLLECTION_PAGE_FIELDS, b"")]
        assert parse_qs(urlsplit(requests[1][1]).query, strict_parsing=True)["ids"] == [ids]
        assert selected["ok"] is True
        payload = selected["data"]
        assert payload["context"] == {"n": 1}
        deferred = ["43"] if maximum == 1 else []
        assert payload["accountId"] == "9" and payload["complete"] is (maximum == 2)
        assert payload["requestedIds"] == payload["returnedIds"] == ids.split(",")
        assert payload["deferredIds"] == payload["pendingIds"] == deferred
        assert payload["failures"] == []
        assert payload["posts"] == [
            {"id": row["id"], "text": row["text"], "createdAt": row["created_at"],
             "_fetched_at": "2026-01-03T12:00:00Z", "_account_id": "9"} for row in rows]


def lookup_owner_subject(j):
    provision_lookup(j)
    owner_refusal(j, collection_args("xr", "posts"), {"version": "1", "options": LOOKUP_OPTIONS},
                  subject="8", handle="Owner")


def author_checkpoint(j):
    query = "from:a OR from:b"
    rights = [(1, "account_me"), (3, "search_posts"), (10, "collect")]
    page_targets = ("", framed("noko.x.policy-target.v1", 3, query))
    collection_target = framed("noko.x.collection-target.v1", 0, 2, "a", "b")
    j.provision("xr", "reader", rights,
                (*page_targets, collection_target, framed("noko.x.policy-target.v1", 3, "from:a")))
    j.provision("xm", "reader", rights, page_targets)

    opts = {"expectedHandle": "owner", "authorHandles": ["a", "b"],
            "earliest": "2026-01-01T00:00:00Z",
            "start": "2026-01-02T00:00:00Z", "end": "2026-01-03T00:00:00Z", "maxPages": 1}
    outcome(j.invoke(*collection_args("xm", "search_posts"), data={"version": "1", "options": opts}),
            2, "Denied", phases=0, durable=False)
    j.empty()

    args = collection_args("xr", "search_posts")
    owner_refusal(j, args, {"version": "1", "options": opts})
    owner = {"data": {"id": "9", "username": "Owner"}}
    includes = {"users": [{"id": "7", "username": "a"}, {"id": "8", "username": "b"}]}
    rows = [{"id": "42", "text": "kept", "author_id": "7", "created_at": "2026-01-02T12:00:00Z"},
            {"id": "43", "text": "draw-zero", "author_id": "8", "created_at": "2026-01-02T12:01:00Z"}]
    cursor = "page+/="
    page = {"data": rows, "includes": includes, "meta": {"result_count": 2, "next_token": cursor}}

    def turn(options, response, expected_cursor=None, *, expected_query=query):
        j.script(owner, response)
        selected, = outcome(j.invoke(*args, data={"version": "1", "options": options}),
                            0, "Complete", phases=0, durable=False)
        requests = j.take()
        encoded_query = "from%3Aa%20OR%20from%3Ab" if expected_query == query else "from%3Aa"
        target = "/2/tweets/search/recent?query=" + encoded_query + "&max_results=25"
        if expected_cursor is not None:
            target += "&next_token=page%2B%2F%3D"
        target += "&start_time=2026-01-02T00%3A00%3A00Z&end_time=2026-01-03T00%3A00%3A00Z"
        assert [request[:3] for request in requests] == [
            COLLECTION_OWNER, ("GET", target + COLLECTION_PAGE_FIELDS, b"")]
        actual = parse_qs(urlsplit(requests[1][1]).query, strict_parsing=True)
        assert actual["query"] == [expected_query]
        assert actual.get("next_token") == (None if expected_cursor is None else [expected_cursor])
        assert selected["ok"] is True
        assert selected["data"]["checkpoint"]["account_id"] == "9"
        assert selected["data"]["checkpoint"]["expected_handle"] == options["expectedHandle"]
        return selected["data"]

    first = turn(opts, page)
    checkpoint = first["checkpoint"]
    assert checkpoint["page_count"] == 1 and first["failures"] == []
    assert sorted((post["id"], post["author"]["username"], post["createdAt"])
                  for post in first["posts"]) == [
                      ("42", "a", "2026-01-02T12:00:00Z"), ("43", "b", "2026-01-02T12:01:00Z")]
    assert all("created_at" not in post for post in first["posts"])
    assert checkpoint["pending_scan"]["next_token"] == cursor and first["complete"] is False
    resumed = opts | {"previous": checkpoint}
    cycle = turn(resumed, page, cursor)
    assert cycle["checkpoint"]["scan_stop_reason"] == "gateway-failure"
    assert cycle["checkpoint"]["pending_scan"]["next_token"] == cursor
    done = turn(resumed, {"data": [], "meta": {"result_count": 0}}, cursor)
    assert done["complete"] is True and not done["checkpoint"].get("pending_scan")

    sampled = turn(opts | {"authorSampling": {"a": 1, "b": 0}},
                   {"data": rows[:1], "includes": includes, "meta": {"result_count": 1}},
                   expected_query="from:a")
    assert [post["id"] for post in sampled["posts"]] == ["42"]
    assert [(entry["handle"], entry["probability"], entry["status"])
            for entry in sampled["sampling"]["handles"]] == [("a", 1, "drawn"), ("b", 0, "skipped")]


def stream_controls(j, reply):
    j.provision("xr", "reader", [(16, "stream.sample"), (17, "stream.filtered")])
    def args(name):
        return (name, "--account", "xr", "--grant", name, "--arguments",
                '{"maxEvents":1,"durationSeconds":5}', "--select", "id,text")

    valid = b'{"data":{"id":"42","text":"safe"}}\r\n'
    for name, endpoint in (("stream.sample", "/2/tweets/sample/stream"),
                           ("stream.filtered", "/2/tweets/search/stream")):
        for payload, closed, expected in (
            (b"\r\n" + valid, False, "0 1 Exhausted"),
            (b'{"data":{"id":"nonnumeric"}}\n', False, "1 0 Invalid"),
            (reply(200, b"x" * (1024 * 1024 + 1) + b"\n"), False, "1 0 Invalid"),
            (valid, True, "1 0 Refused"),
        ):
            j.script(payload)
            got = j.invoke(*args(name), closed=closed)
            assert got[-1] == expected, (name, got[-1])
            if expected.startswith("0 "):
                assert json.loads(got[0]) == {"id": "42", "text": "safe"}
            else:
                assert len(got) == 1
            request, = j.take()
            assert (request[0], urlsplit(request[1]).path, request[2]) == ("GET", endpoint, b"")


    # An unfinished frame on the first connection cannot prefix a valid
    # event delivered on the next connection.
    j.script(b'{"data":{"id":"99"', valid)
    result = j.invoke(*args("stream.sample"))
    assert result[-1] == "0 1 Exhausted" and json.loads(result[0]) == {"id": "42", "text": "safe"}
    assert [urlsplit(request[1]).path for request in j.take()] == ["/2/tweets/sample/stream"] * 2


def multipart(request, target, fields, png, filename="fixture.png"):
    method, actual, body, content = request
    assert (method, actual) == ("POST", target)
    assert content.startswith("multipart/form-data;") and "\r" not in content and "\n" not in content
    message = BytesParser(policy=policy.default).parsebytes(
        b"Content-Type: " + content.encode("ascii") + b"\r\n\r\n" + body
    )
    assert message.is_multipart() and not message.defects
    parts = list(message.iter_parts())
    assert all(not part.defects for part in parts)
    assert [(p.get_param("name", header="content-disposition"), p.get_payload(decode=True))
            for p in parts] == [(key, value.encode()) for key, value in fields] + [("media", png)]
    assert parts[-1].get_filename() == filename
    assert parts[-1].get_content_type() == "image/png"
    boundary = message.get_boundary().encode("ascii")
    assert body.startswith(b"--" + boundary + b"\r\n")
    assert body.endswith(b"\r\n--" + boundary + b"--\r\n")
    assert body.count(b"\r\n--" + boundary) == len(parts)


def uploads(j):
    # A fixed synthetic one-pixel PNG. Compare transmitted bytes, not a hash from the driver.
    png = bytes.fromhex("89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489"
                        "0000000d4944415408d763f8cfc0f01f00050001ff89993d1d0000000049454e44ae426082")
    local = j.session / "fixture.png"
    local.touch(mode=0o600, exist_ok=False)
    local.write_bytes(png)
    chat = framed("noko.x.chat-upload-target.v1", "71", "9-42")
    names = [(72, "upload_media"), (73, "append_media_upload"), (74, "append_chat_media_upload")]
    j.provision("xw", "writer", names, ("", "71", chat), ("", str(j.session)))
    cases = (
        (names[0][1], {"mediaCategory": "tweet_image", "mediaType": "image/png", "shared": False,
                        "additionalOwners": ["42"]}, "/2/media/upload",
         [("media_category", "tweet_image"), ("media_type", "image/png"), ("shared", "false"), ("additional_owners", "42")]),
        (names[1][1], {"mediaId": "71", "segmentIndex": 0}, "/2/media/upload/71/append", [("segment_index", "0")]),
        (names[2][1], {"id": "71", "segmentIndex": 0, "conversationId": "9-42", "mediaHashKey": "synthetic"},
         "/2/chat/media/upload/71/append", [("conversation_id", "9-42"), ("media_hash_key", "synthetic"), ("segment_index", "0")]),
    )
    for name, arguments, path, fields in cases:
        base = (name, "--account", "xw", "--grant", name, "--arguments",
                compact(arguments | {"filePath": str(local)}), "--select", "ok")
        outcome(j.invoke(*base, "--plan"), 2, "Invalid")
        j.empty()
        full = (*base, "--read-grant", str(local))
        pair = approval(j.invoke(*full, "--plan"))
        j.empty()
        local.write_bytes(png + b"changed")
        outcome(j.invoke(*full, *pair), 2, "Denied")
        j.empty()
        local.write_bytes(png)
        pair = approval(j.invoke(*full, "--plan"))
        j.empty()
        j.script({"data": {"id": "71"}})
        result = outcome(j.invoke(*full, *pair), 0, "Complete", phases=1, durable=True)
        assert result[-1] == {"ok": True}
        request, = j.take()
        multipart(request, path, fields, png)
        outcome(j.invoke(*base[:5], "--status", pair[1]), 0, "Complete", phases=1, durable=True)
        j.empty()
        outcome(j.invoke(*full, *pair), 0, "Complete", phases=1, durable=True)
        j.empty()


def attached(j, reply):
    chunk = 4 * 1024 * 1024
    data = (bytes(range(251)) * ((chunk + 97) // 251 + 1))[:chunk + 97]
    path = j.session / "fixture.png"
    path.touch(mode=0o600, exist_ok=False)
    path.write_bytes(data)
    j.provision("xr", "reader", [(78, "media.status")], ("", "123"))
    rights = [(18, "create_post"), (54, "finalize_media_upload"),
              (72, "upload_media"), (73, "append_media_upload"), (77, "media.initialize")]
    j.provision("xw", "writer", rights, ("", "123"), ("", str(j.session)))
    args = ("create_post", "--account", "xw", "--grant", "create_post", "--select", "id",
            "--arguments", compact({"text": "hello", "attachments": [
                {"kind": "image", "filePath": str(path)}]}), "--read-grant", str(path))
    for right in ("upload_media", "media.initialize", "append_media_upload", "finalize_media_upload"):
        args += ("--related-grant", f"{right}@xw")
    outcome(j.invoke(*args, "--plan"), 2, "Invalid")
    j.empty()
    args += ("--reader-account", "xr", "--reader-grant", "media.status")

    def inspect(requests):
        init, first, tail, finalize, publish = requests
        assert init[:2] == ("POST", "/2/media/upload/initialize")
        assert json.loads(init[2]) == {"media_type": "image/png", "total_bytes": len(data),
                                       "media_category": "tweet_image"}
        for index, segment in enumerate((first, tail)):
            multipart(segment, "/2/media/upload/123/append", [("segment_index", str(index))],
                      data[index * chunk:(index + 1) * chunk], "media")
        assert finalize[:3] == ("POST", "/2/media/upload/123/finalize", b"")
        assert publish[:2] == ("POST", "/2/tweets")
        assert json.loads(publish[2]) == {"text": "hello", "media": {"media_ids": ["123"]}}

    pair = approval(j.invoke(*args, "--plan"))
    j.empty()
    plan_replies = ({"data": {"id": "123"}}, reply(204, None), reply(204, None),
                    {"data": {"id": "123"}}, {"data": {"id": "81", "text": "hello"}})
    j.script(*plan_replies)
    done = outcome(j.invoke(*args, *pair), 0, "Complete", phases=5, durable=True)
    assert done[-1] == {"id": "81"}
    inspect(j.take())

    pending = {"data": {"id": "123", "processing_info": {"state": "pending", "check_after_secs": 1}}}
    settled = {"data": {"id": "123", "processing_info": {"state": "succeeded"}}}
    for cut, expected, count, polls, sends in (
        ("Before_Resolution@4", "Pending", 3, 1, 0),
        ("After_Resolution@4", "Partial", 4, 1, 0),
        ("After_Receipt@5", "Complete", 5, 1, 1),
    ):
        separate = (*args, "--correlation", cut.replace("@", "-"))
        pair = approval(j.invoke(*separate, "--plan"))
        j.empty()
        j.script(*plan_replies[:3], pending, settled, *plan_replies[4:4+sends])
        # The apply return is interrupted by the test seam. Reopened durable
        # evidence, not the interrupted response, supplies the terminal verdict.
        rows = j.invoke(*separate, *pair, cut=cut)
        assert rows and int(rows[0].split()[0]) in (0, 1)
        requests = j.take()
        assert len(requests) == 4 + polls + sends
        assert requests[4][:3] == ("GET", "/2/media/upload?media_id=123", b"")
        status = (*args[:5], "--status", pair[1])
        receipt, = outcome(j.invoke(*status), 0 if expected == "Complete" else 1, expected,
                           phases=count, durable=True)
        assert receipt["acknowledged"] == len(data)
        j.empty()


def attached_oauth1(j, reply, oauth_nonces):
    check_reference_vector()
    chunk = 1024 * 1024
    data = (bytes(range(251)) * ((chunk + 97) // 251 + 1))[:chunk + 97]
    path = j.session / "fixture.png"
    path.touch(mode=0o600, exist_ok=False)
    path.write_bytes(data)
    j.provision("xw", "writer-x-oauth1", [(18, "create_post")], ("",), ("", str(j.session)))
    j.provision("xu", "legacy-upload", [(54, "finalize_media_upload"), (72, "upload_media"),
                                        (73, "append_media_upload"), (77, "media.initialize")],
                ("", "123"), ("", str(j.session)))
    j.provision("xs", "legacy-status", [(78, "media.status")], ("", "123"))
    args = ("create_post", "--account", "xw", "--grant", "create_post", "--credential", "oauth1",
            "--select", "id", "--arguments", compact({"text": "hello", "attachments": [
                {"kind": "image", "filePath": str(path)}]}), "--read-grant", str(path),
            "--related-grant", "media.initialize@xu", "--related-grant", "append_media_upload@xu",
            "--related-grant", "finalize_media_upload@xu")
    upload_right = ("--related-grant", "upload_media@xu")
    status_reader = ("--reader-account", "xs", "--reader-grant", "media.status")
    for incomplete in ((*args, *status_reader), (*args, *upload_right)):
        outcome(j.invoke(*incomplete, "--plan"), 2, "Invalid", phases=0, durable=False)
        j.empty()
    args += (*upload_right, *status_reader)
    pair = approval(j.invoke(*args, "--plan"))
    j.empty()
    j.script({"media_id_string": "123"}, reply(204, None), reply(204, None),
             {"media_id_string": "123"}, {"data": {"id": "81", "text": "hello"}})
    done = outcome(j.invoke(*args, *pair), 0, "Complete", phases=5, durable=True)
    assert done[-1] == {"id": "81"}
    init, first, tail, finalize, publish = j.take(
        authority=["upload.twitter.com"] * 4 + ["api.x.com"], oauth_nonces=oauth_nonces)
    endpoint = "/1.1/media/upload.json"
    assert init[:2] == ("POST", endpoint)
    assert parse_qs(init[2].decode(), strict_parsing=True) == {
        "command": ["INIT"], "total_bytes": [str(len(data))], "media_type": ["image/png"],
        "media_category": ["TweetImage"],
    }
    for index, segment in enumerate((first, tail)):
        multipart(segment, endpoint, [("command", "APPEND"), ("media_id", "123"),
                  ("segment_index", str(index))], data[index * chunk:(index + 1) * chunk], "media")
    assert finalize[:3] == ("POST", endpoint, b"command=FINALIZE&media_id=123")
    assert init[3] == finalize[3] == "application/x-www-form-urlencoded"
    assert publish[:2] == ("POST", "/2/tweets")
    assert publish[3] == "application/json"
    assert json.loads(publish[2]) == {"text": "hello", "media": {"media_ids": ["123"]}}


def digest_backends(j):
    def call(action, backend, data, *tail, variant=None):
        argv = ("digest-fixture", action, backend, "digest", "--account", "xr", "--grant", "digest",
                "--related-grant", f'digest.{data["operation"]}@xr', "--select", "payload")
        return j.invoke(*argv, *tail, data=data, digest_variant=variant)

    def upstream(*values):
        return [{"output": {"payload": value}} for value in values]

    posts = [
        {"id": "9", "createdAt": "2026-01-03T11:15:00Z"},
        {"id": "42", "createdAt": "2026-01-03T11:30:00Z", "text": "selected",
         "author": {"username": "alice"}, "metrics": {"impressionCount": 50}},
        {"id": "43", "createdAt": "2026-01-03T12:01:00Z"},
    ]
    raw = {"operation": "normalize-fetched-posts", "upstream": upstream(
        {"sinceId": "8", "windowStartIso": "2026-01-03T11:00:00Z", "requestedAt": "2026-01-03T12:00:00Z"},
        {"xGateway": {"data": {"data": {"followingTimeline": {"posts": posts}}}}})}
    normalized, = outcome(call("normalize", "file", raw), 0, "Complete")
    assert normalized["maxFetchedPostId"] == "43"
    assert [p["id"] for p in normalized["selectedPosts"]] == ["42", "9"]
    topics = [
        {"topic": "Views", "sourcePostIds": ["42", "42", "404"], "totalViewCount": 99999},
    ]
    proposal = {"operation": "validate-summary-output",
                "upstream": upstream(normalized, {"topicDigests": topics, "shouldSendTelegram": False})}
    validated, = outcome(call("validate", "file", proposal), 0, "Complete")
    topic, = validated["topicDigests"]
    assert topic["totalViewCount"] == 50 and topic["sourcePostIds"] == ["42"]
    assert validated["droppedInvalidSourcePostIdCount"] == 1
    assert validated["shouldSendTelegram"] is True and validated["when"]["should_send_telegram"] is True
    incomplete = proposal | {"upstream": upstream(normalized, {"topicDigests": topics})}
    ignored, = outcome(call("validate", "file", incomplete), 0, "Complete", phases=0, durable=False)
    assert ignored["topicDigests"] == [] and ignored["replyText"] == ""
    assert ignored["shouldSendTelegram"] is False and ignored["when"]["should_send_telegram"] is False
    outcome(call("no-output", "file", proposal), 2, "Denied")
    j.empty()

    for backend, leaf in (("file", "state.json"), ("kv", "kv/x-digest.sqlite")):
        path = str(j.session / leaf)
        read = {"operation": "read-state", "nowIso": "2026-01-03T12:00:00Z"}
        put = {"operation": "persist-state", "upstream": upstream({"maxFetchedPostId": "42"})}
        next_state = put | {"upstream": upstream({"maxFetchedPostId": "43"})}
        read_grant = ("--read-grant", path)
        grants = (*read_grant, "--create-grant", path)
        empty, = outcome(call("read", backend, read, *read_grant), 0, "Complete")
        assert empty["sinceId"] == ""
        first = approval(call("persist", backend, put, *grants, "--plan"))
        stale = approval(call("persist", backend, next_state, *grants, "--plan"))
        done, = outcome(call("persist", backend, put, *grants, *first), 0, "Complete", durable=True)
        assert done["persisted"] is True
        outcome(call("persist", backend, next_state, *grants, *stale), 2, "Denied")
        outcome(call("persist", backend, put, *grants, *first), 2, "Denied")
        outcome(call("persist", backend, put, *grants, *first, variant="status"),
                0, "Complete", phases=1, durable=True)
        reopen, = outcome(call("read", backend, read, *read_grant), 0, "Complete")
        assert reopen["sinceId"] == "42"
        fresh = approval(call("persist", backend, next_state, *grants, "--plan"))
        outcome(call("persist", backend, next_state, *grants, *fresh, variant="sync-cut"),
                1, "Unknown")
        outcome(call("persist", backend, next_state, *grants, *fresh, variant="status"),
                0, "Complete", durable=True)
        reopened, = outcome(call("read", backend, read, *read_grant), 0, "Complete")
        assert reopened["sinceId"] == "43"
        j.empty()


def saved_definition(name, native):
    return {
        "format": "noko-plan-2", "id": name, "entryStepId": "start",
        "nodes": [{"id": "literal", "kind": "literal", "text": "ready"},
                  {"id": "native", "kind": "native", "native": native}],
        "steps": [{"id": "start", "nodeId": "literal"}, {"id": "effect", "nodeId": "native"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "effect"}}],
    }


def private_definition(root, name, native):
    path = root / (name + ".json")
    path.touch(mode=0o600, exist_ok=False)
    data = (compact(saved_definition(name, native)) + "\n").encode()
    path.write_bytes(data)
    return path, data


def saved_peer(j):
    case = next(case for case in VECTORS if case.id == 48)
    j.provision("xw", "writer", [(case.id, case.name)], ("", case.target))
    j.provision("xr", "reader", [(1, "account_me"), (16, "stream.sample")])
    native = {"op": "x.hide_reply", "version": 1, "account": "xw",
              "operands": case.arguments | {"select": "ok"}}
    path, _ = private_definition(j.session, "stored-write", native)
    changed, _ = private_definition(j.session, "changed-write", native | {
        "operands": native["operands"] | {"hidden": True}})
    reader, _ = private_definition(j.session, "stored-read", {
        "op": "x.account_me", "version": 1, "account": "xr", "operands": {"select": "id"}})
    assert j.invoke("saved", "preview", reader.name, 1, 11, "xr", "account_me") == ["saved Refused"]
    j.empty()
    j.script({"data": {"id": "9", "username": "unselected"}})
    read = j.invoke("saved", "fresh", reader.name, 1, 11, "xr", "account_me")
    assert read[0] == "saved Ok" and json.loads(read[1]) == {"id": "9"}
    method, path_read, body, _ = j.take()[0]
    assert (method, urlsplit(path_read).path, body) == ("GET", "/2/users/me", b"")
    pair = approval(j.invoke("saved", "preview", path.name, 1, 12, "xw", case.name))
    j.empty()
    token, confirm = pair[1], pair[3]
    for coordinates in (
        (path.name, 1, 12, "xw", case.name),
        (path.name, 1, 12, "xw", case.name, token),
        (path.name, 1, 12, "xr", case.name, token, confirm),
        (path.name, 1, 12, "xw", "create_post", token, confirm),
        (path.name, 2, 12, "xw", case.name, token, confirm),
        (changed.name, 1, 12, "xw", case.name, token, confirm),
    ):
        assert j.invoke("saved", "fresh", *coordinates) == ["saved Refused"]
        j.empty()
    exact = (path.name, 1, 12, "xw", case.name, token, confirm)
    j.script(case.provider)
    finished = j.invoke("saved", "fresh", *exact)
    assert finished[0] == "saved Ok" and json.loads(finished[-1]) == {"ok": True}
    request, = j.take()
    write_wire(request, case)
    # No host publication was recorded in this fixture. A family receipt
    # alone cannot make a saved resume report completed host output.
    assert j.invoke("saved", "resume", *exact) == ["saved Lost"]
    j.empty()
    assert j.invoke("saved", "resume", *exact[:2], 13, *exact[3:]) == ["saved Refused"]
    j.empty()


def saved_oauth_and_stream(j, reply, oauth_nonces):
    case = next(case for case in VECTORS if case.id == 48)
    j.provision("xt", "writer-twitter", [(48, "hide_reply")], ("", case.target))
    j.provision("xr", "reader", [(16, "stream.sample")])
    path, _ = private_definition(j.session, "twitter-oauth", {
        "op": "x.hide_reply", "version": 1, "account": "xt", "operands": case.arguments | {
            "select": "ok", "origin": "api.twitter.com", "credential": "oauth1"}})
    base = (path.name, 1, 12, "xt", "hide_reply")
    choices = ("--selectors", "api.twitter.com", "oauth1")
    for wrong in ((), ("--selectors", "-", "oauth1"), ("--selectors", "api.twitter.com", "-"),
                  ("--selectors", "api.x.com", "oauth1"), ("--selectors", "api.twitter.com", "bearer")):
        assert j.invoke("saved", "preview", *base, *wrong) == ["saved Refused"]
        j.empty()
    pair = approval(j.invoke("saved", "preview", *base, *choices))
    j.empty()
    for wrong in ((), ("--selectors", "-", "oauth1"), ("--selectors", "api.twitter.com", "-")):
        assert j.invoke("saved", "fresh", *base, pair[1], pair[3], *wrong) == ["saved Refused"]
        j.empty()
    j.script(case.provider)
    done = j.invoke("saved", "fresh", *base, pair[1], pair[3], *choices)
    assert done[0] == "saved Ok" and json.loads(done[-1]) == {"ok": True}
    request, = j.take(authority="api.twitter.com", oauth_nonces=oauth_nonces)
    write_wire(request, case)
    assert j.invoke("saved", "resume", *base, pair[1], pair[3], *choices) == ["saved Lost"]
    j.empty()

    def sample_get():
        request, = j.take()
        assert (request[0], urlsplit(request[1]).path, request[2]) == (
            "GET", "/2/tweets/sample/stream", b"")

    def stream_summary(raw, expected, count):
        assert len(raw) == len(expected), raw
        assert raw == expected
        status, body = raw.decode().splitlines()
        assert status == "saved Ok"
        result = json.loads(body, object_pairs_hook=unique_object)
        assert set(result) == {"count", "stop"}
        assert type(result["count"]) is int and result["count"] == count
        assert type(result["stop"]) is str and result["stop"] == "Exhausted"

    def private_file(path, expected):
        info = path.lstat()
        assert stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
        assert info.st_uid == os.geteuid() and info.st_nlink == 1
        assert path.read_bytes() == expected
        return info.st_dev, info.st_ino, info.st_mtime_ns

    def fences():
        found = {}
        for path in j.session.glob("x-stream-*"):
            assert re.fullmatch(r"x-stream-[0-9a-f]{64}", path.name)
            found[path.name] = private_file(path, bytes.fromhex(path.name.removeprefix("x-stream-")))
        return found

    sample = {
        "op": "x.stream.sample", "version": 1, "account": "xr",
        "operands": {"select": "id", "maxEvents": 1, "durationSeconds": 5}}
    stream, _ = private_definition(j.session, "stored-stream", sample)
    flags = (stream.name, 1, 13, "xr", "stream.sample")
    assert j.invoke("saved", "fresh", *flags) == ["saved Refused"]
    j.empty()
    assert fences() == {}

    frame = b'{"data":{"id":"42"}}\n'
    selected = b'{"id":"42"}\n'
    j.script(frame)
    assert j.invoke("saved", "reader-fixture", *flags, "--expect-dials", 1) == [
        selected.decode().rstrip("\n"), "0 1 Exhausted"]
    sample_get()
    reader_fence = fences()
    assert len(reader_fence) == 1
    assert j.invoke("saved", "reader-fixture", *flags, "--expect-dials", 0) == ["1 0 Refused"]
    j.empty()
    assert fences() == reader_fence
    for bad_flags in (
        (stream.name, 2, 13, "xr", "stream.sample"),
        (stream.name, 1, 14, "xr", "stream.sample"),
        (stream.name, 1, 13, "xn", "stream.sample"),
        (stream.name, 1, 13, "xr", "stream.filtered"),
        (*flags, "11" * 16, "22" * 32),
        (*flags, "--selectors", "api.x.com", "bearer"),
    ):
        assert j.invoke("saved", "reader-fixture", *bad_flags, "--expect-dials", 0) == ["saved Refused"]
        j.empty()
        assert fences() == reader_fence

    sink = j.session.resolve(strict=True) / "stream-sink"
    sink.mkdir(mode=0o700)
    assert j.invoke("provision-stream-file", "xn", sink) == []
    j.provision("xl", "reader", [(16, "stream.sample")], roots=("", str(sink)))
    j.empty()

    def native(name, run, output, *, account="xn", events=1, seconds=5):
        literal = sample | {"account": account, "operands": sample["operands"] | {
            "output": str(output), "maxEvents": events, "durationSeconds": seconds}}
        definition, _ = private_definition(j.session, name, literal)
        return definition.name, 1, run, account, "stream.sample"

    def call_stream(mode, args, *grants, dials=0, **options):
        create = tuple(value for path in grants for value in ("--connector-create-grant", path))
        return j.invoke("saved", mode, *args, *create, "--expect-dials", dials, **options)

    output = sink / "selected.ndjson"
    positive = native("native-stream", 14, output)
    assert call_stream("reader-fixture", flags, output) == ["saved Refused"]
    j.empty()
    assert fences() == reader_fence and not os.path.lexists(output)
    wrong = sink / "wrong.ndjson"
    outside = j.session / "ungranted.ndjson"
    existing = sink / "existing.ndjson"
    existing.touch(mode=0o600, exist_ok=False)
    existing.write_bytes(b"existing sink\n")
    existing_id = private_file(existing, b"existing sink\n")
    link = sink / "linked.ndjson"
    link.symlink_to(existing.name)
    link_id = link.lstat()
    denied = [
        ("fresh", positive, (), "Refused"),
        ("fresh", flags, (output,), "Refused"),
        ("fresh", native("relative-stream", 15, "selected.ndjson"), (output,), "Refused"),
        ("fresh", positive, (wrong,), "Refused"),
        ("fresh", positive, (output, wrong), "Refused"),
        ("fresh", (*positive[:3], "xr", positive[4]), (output,), "Refused"),
        ("fresh", (*positive[:4], "stream.filtered"), (output,), "Refused"),
        ("preview", positive, (output,), "Refused"),
        ("fresh", native("no-root-stream", 16, outside), (outside,), "Refused"),
        ("fresh", native("low-capacity-stream", 17, output, account="xl"), (output,), "Refused"),
        ("fresh", native("occupied-stream", 18, existing), (existing,), "Lost"),
        ("fresh", native("symlink-stream", 19, link), (link,), "Lost"),
    ]
    for index, limits in enumerate(
            ({"events": 0}, {"events": 1001}, {"seconds": 0}, {"seconds": 86401})):
        denied.append(("fresh", native(f"invalid-stream-{index}", 20 + index, output, **limits),
                       (output,), "Refused"))
    for mode, args, grants, result in denied:
        got = call_stream(mode, args, *grants)
        assert got == [f"saved {result}"], (mode, args, grants, got)
        j.empty()
        assert fences() == reader_fence
        assert not os.path.lexists(outside)
        assert set(sink.iterdir()) == {existing, link}
        assert private_file(existing, b"existing sink\n") == existing_id
        after_link = link.lstat()
        assert (after_link.st_dev, after_link.st_ino, after_link.st_mode) == (
            link_id.st_dev, link_id.st_ino, link_id.st_mode)
        assert link.readlink().as_posix() == existing.name

    assert call_stream("fresh", positive, output, cut="Saved_Stream_Stale_Ticket") == ["saved Refused"]
    j.empty()
    assert fences() == reader_fence and not os.path.lexists(output)

    j.script(frame)
    stream_summary(call_stream("fresh", positive, output, dials=1, raw=True),
                   b'saved Ok\n{"count":1,"stop":"Exhausted"}\n', 1)
    sample_get()
    output_id = private_file(output, selected)
    native_fences = fences()
    assert len(native_fences.keys() - reader_fence.keys()) == 1
    assert all(native_fences[key] == value for key, value in reader_fence.items())
    # No host publication is recorded by the driver. The file and fence alone
    # cannot publish a result or authorize another execution of this ticket.
    assert call_stream("resume", positive, output) == ["saved Lost"]
    j.empty()
    assert private_file(output, selected) == output_id and fences() == native_fences

    # Both ends of the operand bounds reach the real post-fence send gate.
    for run, events, seconds in ((24, 1, 1), (25, 1000, 86400)):
        cut_output = sink / f"cut-{run}.ndjson"
        cut_args = native(f"cut-stream-{run}", run, cut_output, events=events, seconds=seconds)
        before = fences()
        assert call_stream("fresh", cut_args, cut_output, cut="Saved_Stream_Before_Get") == ["saved Lost"]
        j.empty()
        after = fences()
        assert len(after.keys() - before.keys()) == 1 and not os.path.lexists(cut_output)
        assert all(after[key] == value for key, value in before.items())
        assert call_stream("resume", cut_args, cut_output) == ["saved Lost"]
        j.empty()
        assert fences() == after and not os.path.lexists(cut_output)

    # Valid JSON of exactly the frame ceiling is accepted, and the same
    # frame with one extra byte cannot produce a selected line.
    head, tail = b'{"data":{"id":"42","text":"', b'"}}'
    for extra, expected in (
        (0, ["saved Ok", '{"count":1,"stop":"Exhausted"}']),
        (1, ["saved Lost"]),
    ):
        boundary = sink / f"frame-{extra}.ndjson"
        boundary_args = native(f"frame-stream-{extra}", 26 + extra, boundary)
        frame_bytes = head + b"a" * (1024 * 1024 + extra - len(head) - len(tail)) + tail
        j.script(reply(200, frame_bytes + b"\n"))
        raw = call_stream("fresh", boundary_args, boundary, dials=1, raw=True)
        if not extra:
            stream_summary(raw, b'saved Ok\n{"count":1,"stop":"Exhausted"}\n', 1)
        assert raw.decode().splitlines() == expected
        sample_get()
        if extra:
            assert not os.path.lexists(boundary)
        else:
            private_file(boundary, selected)

    closed_output = sink / "closed.ndjson"
    closed_args = native("closed-stream", 28, closed_output, events=2)
    j.script(frame + b'{"data":{"id":"43"}}\n')
    assert call_stream("fresh", closed_args, closed_output, dials=1, closed=True) == ["saved Lost"]
    sample_get()
    private_file(closed_output, selected)

    paired_output = sink / "paired.ndjson"
    paired_args = native("paired-stream", 29, paired_output, events=2)
    before = fences()
    j.script(frame + b'{"data":{"id":"43"}}\n')
    stream_summary(call_stream("fresh", paired_args, paired_output, dials=1, raw=True),
                   b'saved Ok\n{"count":2,"stop":"Exhausted"}\n', 2)
    sample_get()
    private_file(paired_output, selected + b'{"id":"43"}\n')
    after = fences()
    assert len(after.keys() - before.keys()) == 1
    assert all(after[key] == value for key, value in before.items())


COLLECTION_JOURNEYS = {
    "lookup": lookup_collection,
    "author": author_checkpoint,
    "lookup-owner-subject": lookup_owner_subject,
}


def exercise_full(driver, root, cert, peer, call, reply):
    oauth_nonces = set()
    for name, use in (
        ("writer-matrix", writer_matrix), ("writer-graphql", writer_graphql),
        ("irreversible", lambda j: serious_outcomes(j, reply)),
        ("rules", lambda j: rule_validation(j, reply, oauth_nonces)), ("read-local", read_and_local),
        ("legacy-reader", lambda j: legacy_reader(j, reply)),
        ("lookup", lookup_collection), ("author", author_checkpoint),
        ("stream", lambda j: stream_controls(j, reply)), ("multipart", uploads),
        ("attached", lambda j: attached(j, reply)),
        ("attached-oauth1", lambda j: attached_oauth1(j, reply, oauth_nonces)),
        ("digest-backends", digest_backends),
        ("saved", saved_peer), ("saved-selectors-stream", lambda j: saved_oauth_and_stream(j, reply, oauth_nonces)),
        ("lookup-owner-subject", lookup_owner_subject),
    ):
        journey = Journey(driver, root / name, cert, peer, call)
        use(journey)
        print(f"X {name} assertions complete")
