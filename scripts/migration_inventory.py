"""Audit pinned pre-cutover Noko sources and optionally compare a local Riela checkout."""
import argparse
import collections
import csv
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import tomllib

HERE = Path(__file__).resolve().parents[1]
OUT = HERE / "docs/migration"
NOKO = "a5e62e1aa6e2420f1a24de437dcba95ebf516340"
RIELA = "627cecc50f3877a9713f8f1dfd81c9e1d657236b"
# Routing hints only. They never establish implementation or test coverage.
ROUTES = {
    "catalog": "workflow registry|definition|catalog|schema|d39|package|registry|config|workflow model|workflow validation",
    "execution": "session|fanout|nested|retry|watchdog|stall|dispatch|runner|transaction|claim|recover|sqlite|resume|loop|retention",
    "agents": "agent|provider|acp|muse|openrouter|claude|codex|opencode|antigravity|usage|model routing",
    "work": "work runtime|worktree|specialist|memory|bot|drone|topic|knowledge|search|research|orchestrat|inbox|task board",
    "service": "graphql|websocket|endpoint|server|serve|hook|event|subscription|daemon|cron|routine",
    "isolation": "sandbox|distributed|mesh|contain|remote worker|placement|tailscale|tailcat|broker|worker lease|p2p",
    "connectors": "plugin|addon|oauth|auth|google|apple|document|pdf|gmail|s3|webhook|publicweb|social|notion|wrike|tiktok|youtube|instagram|resend|marketing|anydoc|thread",
    "surfaces": "cli|tui|dashboard|desktop|gpui|voice|media|speech|viewer|navigation|layout|gui|swiftui|command|terminal",
    "assurance": "release|lean|formal|verification|audit|cutover|review|signoff|parity|regression|supply chain|test matrix|test policy",
}
PATTERNS = {k: re.compile(r"\b(?:" + v + ")", re.I) for k, v in ROUTES.items()}


def git(root, *args):
    return subprocess.check_output(["git", "-C", root, *args])


def files(root, ref, *roots):
    tree = git(root, "ls-tree", "-rz", ref, "--", *roots)
    entries = []
    for record in tree.split(b"\0"):
        if not record:
            continue
        meta, name = record.split(b"\t", 1)
        _, kind, oid = meta.split()
        if kind == b"blob":
            entries.append((name.decode(), oid))
    result = subprocess.run(["git", "-C", root, "cat-file", "--batch"], check=True,
                            input=b"".join(oid+b"\n" for _, oid in entries), stdout=subprocess.PIPE)
    buf = io.BytesIO(result.stdout)
    for name, oid in entries:
        digest, kind, size = buf.readline().split()
        data = buf.read(int(size))
        if digest != oid or kind != b"blob" or len(data) != int(size) or buf.read(1) != b"\n":
            raise ValueError(name)
        yield name, data.decode()


def route(label, content=""):
    weight = collections.Counter()
    for text, factor in [(label, 15), (content, 1)]:
        normalized = re.sub(r"[-_./:]", " ", text)
        for key, pattern in PATTERNS.items():
            n = len(pattern.findall(normalized))
            if n:
                weight[key] += min(10, n)*factor
    return ",".join(key for key, _ in weight.most_common(3)) or "triage"


def document(name, text):
    headings = re.findall(r"^#{1,6}\s+(.+)", text, re.M)
    title = headings[0] if headings else Path(name).stem
    status = re.search(r"(?im)^[* >-]*status[*: ]+([^\n]+)", text)
    status = status[1].strip("* ")[:96] if status else ""
    if name.endswith(".json"):
        obj = json.loads(text)
        if isinstance(obj, dict):
            title = str(obj.get("taskId", title))
    links = sorted(set(re.findall(r"(?:design-docs|impl-plans|crates|bins|src)/[\w./-]+", text)))
    checks = re.findall(r"(?m)^\s*[-*] \[([ xX])\]", text)
    decisions = sorted(set(re.findall(r"\bD[0-9]{1,3}\b", text)))
    return (name, title, route(name+" "+title, text), status, len(headings), len(checks),
            checks.count(" "), ",".join(decisions), len(links), hashlib.sha256(text.encode()).hexdigest())


def output(name, columns, records, write):
    stream = io.StringIO()
    w = csv.writer(stream, delimiter="\t", lineterminator="\n")
    w.writerow(columns.split())
    for row in records:
        w.writerow([" ".join(str(v).split()) for v in row])
    dest = OUT / (name+".tsv")
    if write:
        dest.write_text(stream.getvalue())
    elif dest.read_text() != stream.getvalue():
        raise SystemExit(f"{dest} differs from the pinned source")
    print(name, len(records))


def check_replacements(rows, directory):
    """Each excluded ID has exactly one primary owner in one of the two plans."""
    groups = {"deferred": [], "replacements": []}
    for identifier, disposition, reason, *_ in rows:
        if disposition == "excluded":
            groups["deferred" if reason == "deferred_phase8" else "replacements"].append(identifier)
    for table, field in [("deferred", "journey"), ("replacements", "gate")]:
        with (directory / (table + ".tsv")).open(newline="") as source:
            entries = list(csv.DictReader(source, delimiter="\t"))
        ids = [row["legacy_id"] for row in entries]
        if not ids or len(set(ids)) != len(ids) or sorted(ids) != sorted(groups[table]):
            raise ValueError(f"missing, duplicate or extraneous assignment in {table}")
        plan = (directory / (table + ".md")).read_text()
        gates = re.findall(r"^\| ([a-z]+) \|", plan, re.M)
        if sorted({row[field] for row in entries}) != sorted(gates):
            raise ValueError(f"unmapped or duplicate {field} in {table}")
        print(table, len(entries), field, len(gates))


# Reviewed line assignments at NOKO. A later progress note may supersede
# a checkbox. Keep its replacement test discoverable in service.md.
SERVICE = {
    "p6-server-http-graphql": {
        "build": [158,162,385,438,443,454,491,535,601,625,665,702,709,715,733,738,743,831],
        "entry": [395,412,463,469,631,891],
        "dispatch": [384,424,428,448,473,474,486,500,541,588,589,594,649,660,812,814,825,838,872,873,903],
        "replay": [506,527,528,567,580,635,639,644,654,655,671,676,686,714,721,727],
        "catalog": [830],
    },
    "p6-plugin-host-catalog": {
        "build": [138,139,140,258],
        "dispatch": [325,1162],
        "catalog": [853],
        "provider": [196,331,336,342,354,360,370,387,719,722,724,728,741,742],
        "records": [392,400,405,411,416,427,428,467,473,479,489,490,502,513,518,530,
                    535,542,548,553,558,563,576,580,581,625,751],
    },
}


def service_checks(sources):
    for stem, groups in SERVICE.items():
        path = f"impl-plans/active/{stem}.md"
        planned = {}
        for gate, numbers in groups.items():
            if f"## {gate}\n" not in (OUT / "service.md").read_text():
                raise ValueError(f"missing gate {gate}")
            for number in numbers:
                if number in planned:
                    raise ValueError(f"duplicate assignment {path} {number}")
                planned[number] = gate
        for number, line in enumerate(sources[path].splitlines(), 1):
            if re.match(r"^\s*[-*] \[ \]", line):
                if number not in planned:
                    raise ValueError(f"missing assignment {path} {number}")
                yield path, number, planned.pop(number)
        if planned:
            raise ValueError(f"obsolete assignments {path} {sorted(planned)}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--riela", type=Path)
    args = parser.parse_args()
    sources = dict(files(HERE, NOKO, "impl-plans", "design-docs", "docs", "testdata/audit"))
    docs = [document(k, v) for k, v in sources.items()
            if k.split("/")[0] in ("impl-plans", "design-docs", "docs") and not k.endswith(".gitkeep")]
    output("references", "path title routes old_status headings tasks unchecked decisions references sha256", docs, args.write)
    output("service", "path line gate", list(service_checks(sources)), args.write)

    def ledger(path):
        return tomllib.loads(sources["testdata/audit/"+path])
    frozen = ledger("frozen-inventory.toml")
    rows = []
    for path in ledger("traceability.toml")["include"]:
        for item in ledger(path)["row"]:
            targets = item["rust_targets"]
            rows.append((item["id"], item["disposition"], item.get("exclusion_reason", ""),
                         path, route(item["id"], " ".join(targets)), len(targets), len(item["test_evidence"])))
    ids = {row[0] for row in rows}
    if len(ids) != len(rows) or set(frozen["ids"]) - ids or set(frozen["surface_cli"]) - ids:
        raise ValueError("duplicate or missing historical capability")
    output("capabilities", "legacy_id rust_disposition reason ledger routes rust_targets rust_tests", rows, args.write)
    check_replacements(rows, OUT)
    gaps = ledger("gaps.toml")["gap"]
    # Rationale lives in comments immediately above each [[gap]] table.
    raw = sources["testdata/audit/gaps.toml"].splitlines()
    starts = [i for i, line in enumerate(raw) if line.strip() == "[[gap]]"]
    if len(starts) != len(gaps) or len({g["id"] for g in gaps}) != len(gaps):
        raise ValueError("unmapped or duplicate historical gap")
    issues = []
    for start, gap in zip(starts, gaps, strict=True):
        first = start
        while first and raw[first-1].lstrip().startswith("#"):
            first -= 1
        reason = " ".join(line.lstrip("# ") for line in raw[first:start])
        if not reason:
            raise ValueError(gap["id"])
        issues.append((gap["id"], start+1, gap["severity"], gap["status"],
                       route(gap["id"], reason), reason))
    output("issues", "id line severity rust_status routes historical_evidence", issues, args.write)
    contract = tomllib.loads(git(HERE, "show", NOKO+":testdata/contracts/gaps.toml").decode())
    differences = [(key, item, route(item)) for key in ("missing_catalog_paths", "uncatalogued_live_leaves")
                   for item in contract[key]]
    output("cli-differences", "rust_gap command routes", differences, args.write)
    print("historical dispositions", collections.Counter(row[1] for row in rows))
    print("historical issues", collections.Counter(item["status"] for item in gaps))
    print("Noko document routing", collections.Counter(row[2].split(",")[0] for row in docs))
    if args.riela:
        comparison = []
        for path, text in files(args.riela, RIELA, "design-docs", "impl-plans"):
            if not path.endswith(".gitkeep"):
                comparison.append(document(path, text))
        output("riela", "path title routes old_status headings tasks unchecked decisions references sha256",
               comparison, args.write)
        counts = collections.Counter(row[2].split(",")[0] for row in comparison)
        print("Riela comparative documents", sum(counts.values()), counts)


if __name__ == "__main__":
    main()
