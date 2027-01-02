"""Private one-change controls for the real standalone replay executable."""
from dataclasses import dataclass
import json
import re

from proof_dispatch import Rejected, _require


@dataclass(frozen=True)
class Probe:
    name: str
    raw: bytes
    count: str = "4"
    exit: int = 2
    site: str = ""
    row: int | None = None
    field: str = ""


def fixture(source):
    """Expand the existing Odin test's string-only fixture declarations."""
    names = ("IDLE", "ACTIVE", "AFTER_GRANT", "COMMON", "TRACE_PREFIX", "ROW_INIT",
             "ROW_BEGIN", "ROW_REFUSED", "ROW_ACCEPTED", "FIXTURE")
    found = {}
    for name in names:
        match = re.search(rf"^{name} :: ((?:`[^`]*`|\"[^\"]*\"|[A-Z_]+|[ +])+)$", source, re.M)
        _require(match is not None, f"missing fixture literal: {name}")
        # Split only between tokens; a raw JSON string is kept intact.
        tokens = re.findall(r'`[^`]*`|"[^"]*"|[A-Z_]+', match[1])
        _require(" + ".join(tokens) == match[1], f"unexpected fixture expression: {name}")
        try:
            found[name] = "".join(token[1:-1] if token.startswith("`") else
                                  json.loads(token) if token.startswith('"') else found[token]
                                  for token in tokens)
        except (ValueError, KeyError) as error:
            raise Rejected(f"invalid fixture literal: {name}") from error
    return found["FIXTURE"].encode("utf-8")


def probes(clean):
    doc = json.loads(clean)
    _require(len(doc["states"]) == 4, "wrong replay fixture length")

    def change(edit):
        value = json.loads(clean)
        edit(value, value["states"])
        return json.dumps(value, separators=(",", ":")).encode()

    def replace(old, new):
        _require(clean.count(old) >= 1, f"missing fixture anchor: {old!r}")
        return clean.replace(old, new, 1)

    def malformed(name, edit, site, row=None):
        return Probe(name, change(edit), site=site, row=row)

    def difference(name, index, field, edit):
        return Probe(name, change(edit), exit=1, row=index, field=field)

    return (
        Probe("clean", clean, exit=0),
        malformed("drop-row-3", lambda d, r: r.pop(), "trace.states row count"),
        malformed("valid-short-prefix", lambda d, r: r.__delitem__(slice(2, None)), "trace.states row count"),
        malformed("extra-row", lambda d, r: r.append(dict(r[-1], **{"#meta": {"index": 4}})),
                  "trace.states row count"),
        Probe("leading-zero-count", clean, count="04", site="invalid expected row count"),
        Probe("zero-count", clean, count="0", site="invalid expected row count"),
        Probe("over-cap-count", clean, count="82", site="invalid expected row count"),
        Probe("malformed-json", clean[:-1], site="malformed-json"),
        Probe("duplicate-key", replace(b'"format":"ITF"', b'"format":"ITF","format":"ITF"'), site="duplicate-key"),
        malformed("wrong-vars", lambda d, r: d["vars"].reverse(), "trace.vars"),
        malformed("wrong-index", lambda d, r: r[2]["#meta"].update(index=1), "row.#meta.index", 2),
        malformed("noncanonical-bigint", lambda d, r: r[2]["requested"].update({"#bigint": "01"}), "requested", 2),
        malformed("over-cap-bigint", lambda d, r: r[2]["requested"].update({"#bigint": "63"}), "requested", 2),
        malformed("unknown-row-field", lambda d, r: r[2].update(extra=False), "row", 2),
        malformed("invalid-operand", lambda d, r: r[2]["input"].update(outcome="none"),
                  "invalid operation or operands", 2),
        difference("init-op", 0, "op", lambda d, r: r[0].update(op="observe")),
        difference("init-reply", 0, "reply", lambda d, r: r[0].update(reply="observed")),
        difference("init-input", 0, "input.observed", lambda d, r: r[0]["input"]["observed"].update({"#bigint": "3"})),
        difference("init-state", 0, "s.origStage", lambda d, r: r[0]["s"]["origStage"].update({"#bigint": "0"})),
        difference("refused-request", 2, "requested", lambda d, r: r[2]["requested"].update({"#bigint": "0"})),
        difference("first-of-two", 2, "requested",
                   lambda d, r: (r[2]["requested"].update({"#bigint": "0"}), r[3].update(reply="refused"))),
    )


def verify(probe, operand, stdout, stderr, diagnostics):
    if probe.exit == 0:
        _require(stdout == b"Replayed 1 traces and 4 rows\n" and not stderr, "wrong clean control output")
        return
    _require(not stdout and stderr.endswith(b"\n"), f"incomplete negative output: {probe.name}")
    text = stderr.decode("utf-8")
    _require("\r" not in text and "\0" not in text, f"invalid negative output: {probe.name}")
    head = json.dumps(str(operand), ensure_ascii=False)
    if probe.row is not None:
        head += f" row {probe.row}"
    if probe.exit == 1:
        _require(re.fullmatch(re.escape(f"{head}: divergence at {probe.field}\n")
                              + r"expected [^\n]+\nactual   [^\n]+\n", text),
                 f"wrong divergence output: {probe.name}")
    else:
        tail = diagnostics.get(probe.site, probe.site)
        _require(text == f"{head}: {tail}\n", f"wrong refusal site: {probe.name}")
