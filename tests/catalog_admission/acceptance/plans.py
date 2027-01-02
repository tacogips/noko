"""Fixture plans and flowplan-format goldens computed without the production code."""
import hashlib
import json
import struct

IDS = ("check", "judge", "edit", "finish")
ROLES = ("verify", "review", "repair", "accept")


def dumps(document):
    return json.dumps(document, separators=(",", ":"), ensure_ascii=False).encode()


def revision(source):
    return hashlib.sha256(source).digest()


def instance(source, pairs):
    """The noko-instance-1 stream. Pairs are (name, value) in declaration order."""
    digest = hashlib.sha256()
    digest.update(b"noko-instance-1")
    digest.update(revision(source))
    digest.update(struct.pack(">I", len(pairs)))
    for pair in pairs:
        for part in pair:
            raw = part.encode()
            digest.update(struct.pack(">I", len(raw)))
            digest.update(raw)
    return digest.digest()


def digests(source, pairs):
    return revision(source).hex(), instance(source, pairs).hex()


def local(ident, text="a"):
    return dumps({"format": "noko-local-v1", "id": ident, "entryStepId": "s",
                  "nodes": [{"id": "n", "kind": "literal", "text": text}],
                  "steps": [{"id": "s", "nodeId": "n"}], "transitions": []})


def edge(origin, target, **condition):
    return {"fromStepId": origin, "target": {"kind": "local", "toStepId": target, **condition}}


def typed(ident, params, requires=(), used=None):
    """A chain of literals, one per referenced parameter. params is [(name, default or None)]."""
    names = [name for name, _ in params]
    names = names if used is None else names[:used]
    document = {"format": "noko-plan-1", "id": ident, "entryStepId": "s0",
                "parameters": [{"name": n, "type": "text", **({} if d is None else {"default": d})} for n, d in params],
                "nodes": [{"id": f"n{i}", "kind": "literal", "text": {"param": n}} for i, n in enumerate(names)],
                "steps": [{"id": f"s{i}", "nodeId": f"n{i}"} for i in range(len(names))],
                "transitions": [edge(f"s{i}", f"s{i + 1}") for i in range(len(names) - 1)]}
    if requires:
        document["requires"] = list(requires)
    return dumps(document)


def agent_branch(ident, kind, role=None):
    """Takes the pass branch. The untaken branch ends in a node of the given kind."""
    node = {"id": "off", "kind": kind, **({} if role is None else {"role": role})}
    return dumps({"format": "noko-plan-1", "id": ident, "entryStepId": "s",
                  "nodes": [{"id": "n", "kind": "literal", "text": "a"}, {"id": "t", "kind": "pass"}, node],
                  "steps": [{"id": "s", "nodeId": "n"}, {"id": "t", "nodeId": "t"}, {"id": "u", "nodeId": "off"}],
                  "transitions": [edge("s", "t", equals="a"), edge("s", "u", otherwise=True)]})


def _gate_body(judge):
    topic = {"id": "origin", "kind": "literal", "text": {"param": "topic"}}
    nodes = [topic, {"id": "ncheck", "kind": "agent"}, judge,
             {"id": "nedit", "kind": "agent", "requires": ["edit"]}, {"id": "nfinish", "kind": "agent"}]
    steps = [{"id": "seed", "nodeId": "origin"}] + [
        {"id": n, "nodeId": "n" + n, "input": {"kind": "prefix", "value": n + ":"}} for n in IDS]
    transitions = [edge("seed", "check"), edge("check", "judge"), edge("judge", "finish", equals="approved"),
                   edge("judge", "edit", otherwise=True), edge("edit", "check")]
    return nodes, steps, transitions


def gate(ident="gate", limit=12, inherited=False, reviewer=True):
    """The review gate with Reviewer on judge and a required topic in the entry literal.

    Returns the source and the permissions it needs. Plain needs edit, which only the
    untaken repair branch names. Inherited needs common, audit, read and edit. The base
    node that the root replaces contributes nothing. Without reviewer the plain judge is
    an Assistant, as in the existing gate fixtures.
    """
    if not inherited:
        judge = {"id": "njudge", "kind": "agent", **({"role": "reviewer"} if reviewer else {})}
        nodes, steps, transitions = _gate_body(judge)
        return dumps({"format": "noko-plan-1", "id": ident, "entryStepId": "seed", "maxIssues": limit,
                      "parameters": [{"name": "topic", "type": "text"}],
                      "nodes": nodes, "steps": steps, "transitions": transitions}), ["edit"]
    nodes, steps, transitions = _gate_body({"id": "njudge", "kind": "agent", "requires": ["obsolete"]})
    return dumps({"format": "noko-plan-1", "id": ident, "extends": "base", "maxIssues": limit, "requires": ["audit"],
                  "nodes": [{"id": "njudge", "kind": "agent", "role": "reviewer", "requires": ["read"]}],
                  "bases": [{"id": "base", "entryStepId": "seed", "requires": ["common"],
                             "parameters": [{"name": "topic", "type": "text"}],
                             "nodes": nodes, "steps": steps, "transitions": transitions}]}), ["common", "audit", "read", "edit"]
