"""Check the first replay failure without treating arbitrary nonzero exits as kills."""

from dataclasses import dataclass
import re

from archive import require


PAIRS = ("ODIN != QUINT", "LEAN != QUINT", "ODIN != LEAN")
HEADER = re.compile(r".* step [0-9]+ action .+ kind [A-Z_]+")
PAIR = re.compile("|".join(PAIRS))
FIELD = re.compile(r"field (\S+): expected (.+) actual (.+)")


@dataclass(frozen=True)
class Mismatch:
    step: int
    action: str
    kind: str
    # Each row is (pair or empty string, field, expected, actual).
    fields: tuple[tuple[str, str, str, str], ...]
    pairs: tuple[str, ...] = ()


def mismatch(status, stdout, stderr, trace, wanted):
    require(status == 1, f"{trace}: mismatch must exit 1, got {status}")
    # Keep stream boundaries so a partial last line cannot complete a diagnostic.
    require(all(not stream or stream.endswith("\n") for stream in (stdout, stderr)),
            f"{trace}: incomplete replay output")
    lines = stdout.splitlines() + stderr.splitlines()
    headers = [(i, line) for i, line in enumerate(lines) if HEADER.fullmatch(line)]
    expected = f"{trace} step {wanted.step} action {wanted.action} kind {wanted.kind}"
    require(len(headers) == 1 and headers[0][1] == expected, f"{trace}: expected one diagnostic, {expected}")
    header_index = headers[0][0]
    details = [(i, line.strip()) for i, line in enumerate(lines) if "oracles diverged:" in line]
    if wanted.pairs:
        require(len(details) == 1 and details[0][0] > header_index
                and details[0][1] in ("oracles diverged: " + ", ".join(wanted.pairs),
                                      "detail: oracles diverged: " + ", ".join(wanted.pairs)),
                f"{trace}: oracle pair list differs")
        require(all(pair in wanted.pairs or pair not in stdout + stderr for pair in PAIRS),
                f"{trace}: unexpected oracle pair in output")
    else:
        require(not details and not PAIR.search(stdout + stderr), f"{trace}: unexpected oracle diagnostic")
    actual = []
    blocks = []
    active_pair = ""
    for i, line in enumerate(lines):
        item = line.strip()
        if "oracles diverged:" in item:
            continue
        pair_tags = PAIR.findall(item)
        if "field " not in item and not pair_tags and not ("expected " in item and " actual " in item):
            continue
        require(i > header_index, f"{trace}: field or pair precedes the failure")
        require(len(pair_tags) <= 1, f"{trace}: multiple oracle pairs in one field block")
        if pair_tags:
            active_pair = pair_tags[0]
            blocks.append(active_pair)
        if pair_tags and item.strip("[]: ") == active_pair:
            continue
        # Compare the entire field line, allowing pair tags carried on the
        # field or on their own heading.
        # The native reporter places the oracle label after the field name.
        # Match the entire suffix so that other text before ':' cannot disappear.
        suffix = re.fullmatch(r"field (\S+) \[(" + PAIR.pattern + r")\](: expected .+ actual .+)", item)
        if suffix:
            item = "field " + suffix[1] + suffix[3]
        field_line = PAIR.sub("", item).strip(" []:")
        field_line = re.sub(r"\[\s*\]|\(\s*\)", "", field_line)
        field_line = re.sub(r"^field [ .:/-]+", "field ", field_line.strip())
        if active_pair and not field_line.startswith("field "):
            field_line = "field " + field_line
        diff = FIELD.fullmatch(field_line)
        require(diff is not None, f"{trace}: malformed field difference {item!r}")
        name, expected_value, actual_value = diff.groups()
        actual.append((active_pair, name, expected_value, actual_value))
    require(tuple(blocks) == wanted.pairs, f"{trace}: oracle field block order differs")
    require(tuple(actual) == wanted.fields, f"{trace}: field differences differ: {actual!r}")


LEAN_MESSAGE = re.compile(r"^(.+?\.lean):(\d+):(\d+): (error|warning|info)(?:\([\w.]+\))?:\s*(.*)$")
FIT_OBLIGATIONS = (
    ("consume_inv", "have hc' := UInt32.le_iff_toNat_le.1 hc", "hc",
     r"cost < s\.tokens", r"(?:cost|\?m\.\d+) ≤ (?:s\.tokens|\?m\.\d+)", r"(?:UInt32\.le_iff_toNat_le\.(?:1|mp)|Iff\.mp UInt32\.le_iff_toNat_le) hc"),
    ("consume_accepts", "rename_i hn; exact absurd h hn", "hn",
     r"¬\s*cost < s\.tokens", r"¬\s*cost ≤ s\.tokens", r"absurd h hn"),
    ("consume_rejects", "rename_i hc; exact absurd hc h", "h",
     r"¬\s*cost ≤ s\.tokens", r"¬\s*cost < s\.tokens", r"absurd hc h"),
)


def strict_fit_refusal(result, cwd, relative, source):
    """Require precisely the three strict-fit type errors in the original theorems."""
    log = f"logs at {result.directory}"
    require(result.status == 1, f"full Lean mutant must exit 1; {log}")
    expected = {}
    theorem = None
    for number, line in enumerate(source.splitlines(), 1):
        declaration = re.match(r"theorem (\w+)", line)
        if declaration:
            theorem = declaration[1]
        for name, anchor, term, given, wanted, application in FIT_OBLIGATIONS:
            if theorem == name and anchor in line:
                expected[number] = re.compile(
                    rf"Application type mismatch: The argument {term} has type {given} "
                    rf"but is expected to have type {wanted} in the application "
                    + application
                )
    require(len(expected) == len(FIT_OBLIGATIONS), f"strict-fit proof anchors drifted; {log}")

    messages = []
    filenames = {relative, f"./{relative}", str(cwd / relative)}
    for stream in (result.stdout, result.stderr):
        require(not stream or stream.endswith(b"\n"), f"incomplete Lean diagnostic; {log}")
        active = None
        for line in stream.decode().splitlines():
            header = LEAN_MESSAGE.fullmatch(line)
            if header:
                path, row, _, severity, body = header.groups()
                require(path in filenames and severity == "error" and int(row) in expected,
                        f"unrelated Lean diagnostic; {log}")
                active = [int(row), body]
                messages.append(active)
            elif line.strip():
                require(active is not None and not re.search(r"\b(?:error|warning|fatal):", line, re.I),
                        f"unlocated Lean diagnostic; {log}")
                active.append(line)
    require(sorted(message[0] for message in messages) == sorted(expected),
            f"missing or duplicate strict-fit diagnostic; {log}")
    for row, *body in messages:
        require(expected[row].fullmatch(" ".join(" ".join(body).split())),
                f"unexpected strict-fit diagnostic at line {row}; {log}")
