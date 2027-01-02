#!/usr/bin/env python3
"""Offline saved Sheets journeys. Usage: journeys.py NOKO NOKO_TEST GDOCS_DRIVER ROOT."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import time

REPO = Path(__file__).resolve().parents[3]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, REPO / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


direct = load("sheets_direct_peer", "tests/google_docs/check.py")
catalog = load("sheets_catalog_peer", "tests/catalog_durable/process_check.py")
ACCOUNT = "google-personal"
SHEET = "/v4/spreadsheets/S"
RESOURCE = {"spreadsheet-id": "S"}
A1 = dict(RESOURCE, range="Tab!A1")
VALUE_PATH = SHEET + "/values/Tab%21A1"
FILTER = b'{"dataFilters":[{"a1Range":"Tab!A1"}]}'
METADATA = b'{"dataFilters":[{"developerMetadataLookup":{"metadataId":7}}]}'
UPDATE = b'{"data":[{"range":"Tab!A1","values":[[8]]}]}'
FILTER_UPDATE = b'{"valueInputOption":"RAW","data":[{"dataFilter":{"a1Range":"Tab!A1"},"values":[[9]]}]}'
BATCH = b'{"requests":[{"addSheet":{"properties":{"title":"New"}}}]}'
RANGES = b'{"ranges":["Tab!A1"]}'
READER = direct.P + "spreadsheets.readonly"
WRITER = direct.P + "spreadsheets"
REPLY = b'{"spreadsheetId":"S","fixture":"complete"}\n'


@dataclass(frozen=True)
class Row:
    op: str
    direct: str
    operands: dict
    method: str
    target: str
    body: bytes = b""
    input_data: bytes = None
    effect: tuple = ()


ROWS = [
    Row("spreadsheet_get", "spreadsheet get", RESOURCE, "GET", SHEET),
    Row("spreadsheet_filter", "spreadsheet get-by-data-filter", RESOURCE, "POST",
        SHEET + ":getByDataFilter", FILTER, FILTER),
    Row("values_get", "values get", A1, "GET", VALUE_PATH),
    Row("values_batch_get", "values batch-get", A1, "GET", SHEET + "/values:batchGet?ranges=Tab%21A1"),
    Row("values_filter", "values batch-get-by-data-filter", RESOURCE, "POST",
        SHEET + "/values:batchGetByDataFilter", FILTER, FILTER),
    Row("metadata_get", "developer-metadata get", dict(RESOURCE, **{"metadata-id": "7"}),
        "GET", SHEET + "/developerMetadata/7"),
    Row("metadata_search", "developer-metadata search", RESOURCE, "POST",
        SHEET + "/developerMetadata:search", METADATA, METADATA),
    Row("spreadsheet_create", "spreadsheet create", {"title": "Budget"}, "POST", "/v4/spreadsheets",
        b'{"properties":{"title":"Budget"}}', effect=("title", "Budget")),
    Row("spreadsheet_update", "spreadsheet batch-update", dict(RESOURCE, **{"confirm-spreadsheet-id": "S"}),
        "POST", SHEET + ":batchUpdate", BATCH, BATCH, ("new-tab", "New")),
    Row("sheet_copy", "sheet copy-to", dict(RESOURCE, **{"sheet-id": "7", "destination-spreadsheet-id": "D"}),
        "POST", SHEET + "/sheets/7:copyTo", b'{"destinationSpreadsheetId":"D"}', effect=("destination", "D")),
    Row("values_append", "values append",
        dict(A1, **{"json-values": '[["=1+2"]]', "major-dimension": "COLUMNS", "value-input-option": "USER_ENTERED"}),
        "POST", VALUE_PATH + ":append?valueInputOption=USER_ENTERED",
        b'{"majorDimension":"COLUMNS","values":[["=1+2"]]}', effect=("Tab!A2", 3)),
    Row("values_update", "values update", dict(A1, **{"values": "[[7]]", "value-input-option": "RAW"}),
        "PUT", VALUE_PATH + "?valueInputOption=RAW", b'{"majorDimension":"ROWS","values":[[7]]}',
        effect=("Tab!A1", 7)),
    Row("values_clear", "values clear", dict(A1, **{"confirm-range": "Tab!A1"}),
        "POST", VALUE_PATH + ":clear", b"{}", effect=("Tab!A1", None)),
    Row("values_batch_update", "values batch-update", dict(RESOURCE, **{"value-input-option": "RAW"}),
        "POST", SHEET + "/values:batchUpdate", b'{"valueInputOption":"RAW",' + UPDATE[1:], UPDATE, ("Tab!A1", 8)),
    Row("values_filter_update", "values batch-update-by-data-filter", RESOURCE,
        "POST", SHEET + "/values:batchUpdateByDataFilter", FILTER_UPDATE, FILTER_UPDATE, ("Tab!A1", 9)),
    Row("values_batch_clear", "values batch-clear", dict(RESOURCE, **{"confirm-clear": True}),
        "POST", SHEET + "/values:batchClear", RANGES, RANGES, ("Tab!A1", None)),
    Row("values_filter_clear", "values batch-clear-by-data-filter", dict(RESOURCE, **{"confirm-clear": True}),
        "POST", SHEET + "/values:batchClearByDataFilter", FILTER, FILTER, ("Tab!A1", None)),
]


def require(ok, label):
    if not ok:
        raise AssertionError(label)


def hash_bytes(data):
    return hashlib.sha256(data).hexdigest()


def plan(op, operands, ident="saved-sheets", account=ACCOUNT, version=1):
    value = {
        "format": "noko-plan-2", "id": ident, "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "start"},
                  {"id": "sheet", "kind": "native",
                   "native": {"op": "sheets." + op, "version": version, "account": account,
                              "operands": operands}}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "use", "nodeId": "sheet"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "use"}}],
    }
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()


class Scenario(direct.Case):
    def __init__(self, run, tester, name):
        super().__init__(run, name)
        self.job = catalog.Job(self.dir, "sheets", str(run.noko), str(tester), name)
        self.tester = tester
        home = Path(self.job.env["HOME"])
        (home / ".noko").mkdir(mode=0o700)
        (home / ".noko" / "nokoapp").mkdir(mode=0o700)
        self.store = home / ".noko" / "nokoapp" / "credentials"
        self.job.cat_ok("init")
        self.input = self.job.project / "input.json"
        self.api_requests = self.servers[direct.SHEETS].requests

    def close(self):
        try:
            super().close()
        finally:
            self.job.close()

    def cli(self, *args, data=None, ok=True, catalog_access=True, exit_code=None, stderr=None):
        p = subprocess.run([self.job.binary, *args], input=data, capture_output=True, timeout=30,
                           cwd=self.job.dir / "cwd", env=self.job.env if catalog_access else self.job.bare_env,
                           pass_fds=self.job.fds if catalog_access else ())
        accepted = (p.returncode == 0) == ok if exit_code is None else p.returncode == exit_code
        require(accepted, f"unexpected CLI status {p.returncode} for {args[:3]}")
        require(b"canary-" not in p.stdout + p.stderr, "credential reached CLI streams")
        if stderr is not None:
            require(p.stderr == stderr, f"unexpected CLI error for {args[:3]}")
        return p.stdout

    def register(self, source, ident="saved-sheets", ok=True):
        self.cli("workflow", "register", "-", "--output", "json", data=source, ok=ok)
        if not ok:
            return None
        info = json.loads(self.cli("workflow", "catalog", "show", ident))
        token = info["snapshot"]
        exported = self.cli("workflow", "catalog", "export", ident, token)
        require(exported == source and hash_bytes(exported) == hash_bytes(source), "exact catalog source and digest")
        return token

    def setup_row(self, row, body=None):
        self.put((WRITER if row.effect else READER,))
        operands = dict(row.operands)
        if row.input_data is not None:
            body = row.input_data if body is None else body
            self.input.write_bytes(body)
            self.input.chmod(0o600)
            operands.update({"input-file": str(self.input), "inputSha256": hash_bytes(body)})
        self.api = Wire(row).answer
        return operands

    def path_args(self, row):
        return ["--connector-read-grant", str(self.input)] if row.input_data is not None else []

    def preview(self, row, token, ok=True, step="use", rights=None, account=ACCOUNT):
        rights = self.path_args(row) if rights is None else rights
        before = len(self.requests()), self.tokens
        out = self.cli("connector", "sheets", row.op, "--account", account, "--grant", row.op,
                       "--plan", "--snapshot", token, "--step", step, *rights, ok=ok)
        require((len(self.requests()), self.tokens) == before, "preview touched a provider")
        if not ok:
            return None
        approval = json.loads(out)
        require(approval["operation"] == row.op and approval["step"] == step and approval["account"] == ACCOUNT,
                "review identifies the pinned step and login alias")
        for key, size in (("id", 32), ("confirmation", 64), ("requestSha256", 64)):
            require(re.fullmatch(f"[0-9a-f]{{{size}}}", approval[key]), "canonical approval material")
        require(approval["bodyBytes"] == len(row.body) and approval["method"] == row.method, "reviewed wire metadata")
        require(int(time.time()) < approval["expiresAt"] <= int(time.time()) + 300, "short expiry")
        return approval

    def status(self, row, approval, state, ok=True, account=ACCOUNT):
        before = len(self.requests()), self.tokens
        out = self.cli("connector", "sheets", row.op, "--account", account, "--grant", row.op,
                       "--status", approval["id"], ok=ok, catalog_access=False)
        if ok:
            require(json.loads(out)["state"] == state, "unexpected authenticated effect state")
        require((len(self.requests()), self.tokens) == before, "status contacted a provider")

    def args(self, row, token, approval=None, run=11, right=None, grant=None, root=None):
        argv = ["run" if token else "resume", "--store", str(root or self.job.runs), "--run-id", str(run)]
        if token:
            argv += ["--catalog-snapshot", token]
        argv += ["--authorize-launch", "--connector-grant", grant or f"sheets.{row.op}@{ACCOUNT}"]
        argv += self.path_args(row) if right is None else right
        if approval:
            argv += ["--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"]]
        return argv

    def workflow(self, argv, *, crash=None, cut_after_claim=False):
        env = dict(self.job.env if argv[0] == "run" else self.job.bare_env, NO_COLOR="1", OTEL_SDK_DISABLED="true",
                   SHEETS_TEST_WORKFLOW="\n".join(argv),
                   SHEETS_TEST_API_PORT=str(self.servers[direct.SHEETS].port),
                   SHEETS_TEST_TOKEN_PORT=str(self.servers[direct.OAUTH].port),
                   SHEETS_TEST_API_CA=str(self.run.pki[direct.SHEETS].ca_pem),
                   SHEETS_TEST_TOKEN_CA=str(self.run.pki[direct.OAUTH].ca_pem))
        if cut_after_claim:
            env["SHEETS_TEST_CUT_AFTER_CLAIM"] = "1"
        if crash:
            env["RH_CRASH_POINT"] = crash
        p = subprocess.run([str(self.tester), "-tests:main.sheets_saved_loopback_workflow"], capture_output=True,
                           stdin=subprocess.DEVNULL, env=env, timeout=45, cwd=self.job.dir / "cwd",
                           pass_fds=self.job.fds if argv[0] == "run" else ())
        require(b"canary-" not in p.stdout + p.stderr, "credential reached workflow streams")
        if crash or cut_after_claim:
            require(p.returncode == 42, "requested crash cut was exercised")
            return 42
        require(p.returncode == 0, f"native test harness exited {p.returncode}")
        code = re.search(rb"SHEETS_WORKFLOW_EXIT=(\d+)", p.stderr)
        require(code is not None, "native workflow produced an exit status")
        return int(code[1])

    def result(self, run=11, expected=REPLY):
        reply = self.cli("session", "result", str(run), "--store", str(self.job.runs),
                         catalog_access=False, exit_code=1, stderr=b"noko session: error: result unavailable\n")
        require(reply == b"", "session export refuses the native Sheets sink")
        view = json.loads(self.cli("workflow", "status", "--store", str(self.job.runs), "--run-id", str(run),
                                   catalog_access=False))
        blobs = [file.read_bytes() for file in self.job.host(run).glob("r-*")]
        terminal = view["terminal"]
        if expected is None:
            require(not blobs and (terminal is None or terminal["sink"] is None), "run has no Sheets result")
            return
        ref = {"size": str(len(expected)), "hash": hash_bytes(expected)}
        require(terminal["cause"] == "succeeded" and terminal["decisive"][1] == "1" and terminal["sink"] == ref,
                "Sheets effect owns the exact terminal result")
        require([r["key"][1] for r in view["receipts"]] == ["0", "1"] and view["receipts"][1]["output"] == ref,
                "Sheets result is bound to the effect receipt")
        require(blobs == [expected], "complete committed result differs from direct output")


class Wire:
    def __init__(self, row, response=None):
        self.row = row
        self.response = response if response is not None else direct.reply(body=REPLY.rstrip(b"\n"))
        self.before = {"Tab!A1": 4, "Tab!A2": None, "Tab!B1": 5}
        self.state = dict(self.before)
        self.effects = 0

    def answer(self, request):
        row = self.row
        if (request["method"], request["path"], request["body"]) != (row.method, row.target, row.body):
            return direct.reply(400)
        credentials = [v for k, v in request["headers"] if k.lower() == "authorization"]
        if credentials != [direct.BEARER0]:
            return direct.reply(401)
        if not row.effect:
            return self.response
        body = json.loads(request["body"])
        if row.op == "spreadsheet_create":
            self.state["title"] = body["properties"]["title"]
        elif row.op == "spreadsheet_update":
            self.state["new-tab"] = body["requests"][0]["addSheet"]["properties"]["title"]
        elif row.op == "sheet_copy":
            self.state["destination"] = body["destinationSpreadsheetId"]
        elif row.op == "values_append":
            require(body["values"][0] == ["=1+2"], "formula received as entered")
            self.state["Tab!A2"] = 3 if "valueInputOption=USER_ENTERED" in request["path"] else "=1+2"
        elif row.op == "values_update":
            self.state["Tab!A1"] = body["values"][0][0]
        elif row.op == "values_clear":
            self.state["Tab!A1"] = None
        elif row.op in ("values_batch_update", "values_filter_update"):
            edit = body["data"][0]
            target = edit["range"] if "range" in edit else edit["dataFilter"]["a1Range"]
            self.state[target] = edit["values"][0][0]
        elif row.op == "values_batch_clear":
            for target in body["ranges"]:
                self.state[target] = None
        elif row.op == "values_filter_clear":
            for selected in body["dataFilters"]:
                self.state[selected["a1Range"]] = None
        else:
            return direct.reply(400)
        self.effects += 1
        return self.response

    def check(self, count):
        expected = dict(self.before)
        if self.row.effect and count:
            key, value = self.row.effect
            expected[key] = value
        require(self.state == expected and self.effects == (count if self.row.effect else 0),
                "provider effect or unaffected cell differs")


def direct_args(row, operands):
    argv = row.direct.split() + ["--account", ACCOUNT]
    for key, value in operands.items():
        if key != "inputSha256":
            argv += ["--" + key]
            if value is not True:
                argv.append(value)
    return argv


def journey(c, row):
    operands = c.setup_row(row)
    source = plan(row.op, operands)
    token = c.register(source)
    wire = Wire(row)
    c.api = wire.answer
    approval = c.preview(row, token) if row.effect else None
    if approval:
        c.status(row, approval, "ready")
    require(len(c.requests()) == c.tokens == 0, "admission and review made no remote call")
    require(c.workflow(c.args(row, token, approval)) == 0, "real saved worker failed")
    require(len(c.api_requests) == 1 and len(c.requests()) == 1 and c.tokens == 0, "one Sheets request was used")
    wire.check(1)
    c.result()
    if approval:
        c.status(row, approval, "applied")
        require(c.workflow(c.args(row, token, approval, run=12)) != 0, "spent approval authorized another run")
    require(c.workflow(c.args(row, None, approval, grant=f"sheets.{row.op}@different")) != 0,
            "a terminal resume accepted a different account")
    require(c.workflow(c.args(row, None, approval)) == 0, "authenticated terminal resume failed")
    c.result()
    require(len(c.requests()) == 1 and c.tokens == 0, "resume or spent approval sent another request")
    parity = Wire(row)
    c.api = parity.answer
    output, _ = c.gdocs(*direct_args(row, operands))
    require(output == REPLY, "saved result and direct response differ")
    parity.check(1)
    require(len(c.api_requests) == 2 and len(c.requests()) == 2, "direct path added exactly one request")
    fields = ("method", "path", "body")
    require(all(c.api_requests[0][k] == c.api_requests[1][k] for k in fields), "direct and saved wire differ")


def parser_denials(c):
    listed = c.cli("connector", "sheets", "--help", "--operations").decode()
    ids = re.findall(r"^  (noko\.\S+)  ", listed, re.MULTILINE)
    require(ids == ["noko.connector.sheets." + row.op for row in ROWS], "help lists all 17 Sheets operations")
    blocks = []
    for row in ROWS:
        help_text = c.cli("connector", "sheets", row.op, "--help", "--operation").decode()
        require(f"--connector-grant sheets.{row.op}@fixture" in help_text, "help shows the concrete selector")
        blocks.append(help_text)
    require(listed == "".join(blocks), "listing contains exactly the 17 individual help blocks")
    invalid = [
        plan("values_clear", dict(A1, **{"confirm-range": "Tab!B1"})),
        plan("spreadsheet_get", {}, version="1"),
        plan("spreadsheet_get", RESOURCE, account="reader@other"),
        plan("spreadsheet_get", dict(RESOURCE, **{"inputSha256": "a" * 64})),
        plan("spreadsheet_get", RESOURCE).replace(b'"sheets.spreadsheet_get"', b'"docs.spreadsheet_get"'),
        plan("spreadsheet_get", RESOURCE).replace(b'"spreadsheet-id":"S"', b'"spreadsheet-id":"S","spreadsheet-\\u0069d":"T"'),
        plan("spreadsheet_get", RESOURCE).replace(b'"spreadsheet-id":"S"', b'"spreadsheet-id":"\\u0000"'),
        plan("spreadsheet_get", dict(RESOURCE, **{"dry-run": True})),
        plan("values_batch_clear", dict(RESOURCE, **{"confirm-clear": "true", "input-file": str(c.input),
                                                     "inputSha256": "a" * 64})),
        plan("spreadsheet_filter", dict(RESOURCE, **{"input-file": "/tmp/../secret", "inputSha256": "a" * 64})),
        plan("values_update", dict(A1, values="[[7]]")),
        plan("values_update", dict(A1, **{"values": "[[7]]", "json-values": "[[8]]", "value-input-option": "RAW"})),
        plan("values_update", dict(A1, **{"values": "[[7]]", "value-input-option": "FORMULA"})),
    ]
    for text in invalid:
        c.register(text, ok=False)
    require(c.requests() == [] and c.tokens == 0, "invalid source reached provider")


def authority_denials(c, row):
    operands = c.setup_row(row)
    token = c.register(plan(row.op, operands))
    c.preview(row, token, ok=False, rights=[])
    c.preview(row, token, ok=False, step="other")
    c.preview(row, token, ok=False, step="start")
    c.preview(row, token, ok=False, account="other")
    c.preview(row, token, ok=False, rights=c.path_args(row) * 2)
    approval = c.preview(row, token)
    require(c.workflow(c.args(row, token, approval, right=[])) != 0, "required read right omitted")
    require(c.workflow(c.args(row, token, approval, grant=f"docs.{row.op}@{ACCOUNT}")) != 0, "wrong product")
    wrong = dict(approval, confirmation="1" * 64)
    require(c.workflow(c.args(row, token, wrong)) != 0, "wrong confirmation")
    backup = c.input.with_name("original")
    c.input.rename(backup)
    c.input.write_bytes(backup.read_bytes())
    c.input.chmod(0o600)
    require(c.workflow(c.args(row, token, approval)) != 0, "same bytes on a replaced inode")
    c.input.unlink()
    c.input.symlink_to(backup)
    require(c.workflow(c.args(row, token, approval)) != 0, "symlink replacement")
    c.input.unlink()
    c.input.hardlink_to(backup)
    require(c.workflow(c.args(row, token, approval)) != 0, "hard link replacement")
    c.input.unlink()
    backup.rename(c.input)
    c.status(row, approval, "ready")
    require(c.requests() == [] and c.tokens == 0, "denial touched a provider")
    wire = Wire(row)
    c.api = wire.answer
    require(c.workflow(c.args(row, token, approval)) == 0, "restoring authorized input resumes admission")
    wire.check(1)
    c.result()


def login_swap(c, row):
    c.put((READER,))
    token = c.register(plan(row.op, row.operands))
    c.preview(row, token, ok=False)
    c.put((WRITER, direct.P + "drive.file"))
    c.preview(row, token, ok=False)
    c.put((WRITER,))
    approval = c.preview(row, token)
    c.put((WRITER,))
    c.status(row, approval, "", ok=False)
    require(c.workflow(c.args(row, token, approval)) != 0, "same alias with replaced login")
    require(c.requests() == [] and c.tokens == 0, "login denial used remote authority")
    current = c.preview(row, token)
    wire = Wire(row)
    c.api = wire.answer
    require(c.workflow(c.args(row, token, current)) == 0, "current login and approval work")
    wire.check(1)
    c.result()


def body_denials(c, row):
    for i, bad in enumerate((
        b'{"requests":[{"insertText":{}}]}',
        b'{"requests":[{"addSheet":{},"deleteSheet":{}}]}',
        b'{"requests":[{"addSheet":{},"add\\u0053heet":{}}]}',
        b'{"requests":[],"reque\\u0073ts":[]}',
        b'{"requests":[{"addSheet":{}}]}\x00',
    )):
        operands = c.setup_row(row, bad)
        name = f"bad-body-{i}"
        token = c.register(plan(row.op, operands, ident=name), ident=name)
        c.preview(row, token, ok=False)
    require(c.requests() == [] and c.tokens == 0, "invalid batch reached provider")
    journey(c, row)


def formula_denials(c, row):
    for i, (data, flag) in enumerate((
        (b'{"data":[]}', None),
        (b'{"valueInputOption":"FORMULA","data":[]}', None),
        (b'{"valueInputOption":false,"data":[]}', None),
        (FILTER_UPDATE, "RAW"),
    )):
        operands = c.setup_row(row, data)
        if flag:
            operands["value-input-option"] = flag
        name = f"formula-{i}"
        token = c.register(plan(row.op, operands, ident=name), ident=name)
        c.preview(row, token, ok=False)
    require(c.requests() == [] and c.tokens == 0, "ambiguous formula behavior reached provider")
    journey(c, row)


def raw_formula(c, row):
    raw = replace(row, operands=dict(row.operands, **{"value-input-option": "RAW"}),
                  target=row.target.replace("USER_ENTERED", "RAW"), effect=("Tab!A2", "=1+2"))
    journey(c, raw)


def dual_claim(c, row):
    operands = c.setup_row(row)
    token = c.register(plan(row.op, operands))
    approval = c.preview(row, token)
    other = c.job.dir / "other-runs"
    other.mkdir(mode=0o700)
    wire = Wire(row)
    c.api = wire.answer
    with ThreadPoolExecutor(max_workers=2) as pool:
        first = pool.submit(c.workflow, c.args(row, token, approval))
        second = pool.submit(c.workflow, c.args(row, token, approval, root=other))
        codes = [first.result(), second.result()]
    require(sum(code == 0 for code in codes) == 1, "exactly one process consumed the review")
    require(len(c.api_requests) == 1 and c.tokens == 0, "only the claimant submitted")
    wire.check(1)
    c.status(row, approval, "applied")


def cuts(c, row, mode):
    operands = c.setup_row(row)
    token = c.register(plan(row.op, operands))
    approval = c.preview(row, token)
    response = None
    if mode == "lost":
        response = direct.reply(close=True)
    if mode == "oversize":
        response = direct.reply(body=b'{"reply":"' + b"x" * 65536 + b'"}')
    wire = Wire(row, response)
    c.api = wire.answer
    crash = {"literal": "after_receipt_commit:1", "journal": "after_receipt_commit:2"}.get(mode)
    code = c.workflow(c.args(row, token, approval), crash=crash, cut_after_claim=mode == "claim")
    require(code != 0, "cut or invalid output reported success")
    if mode == "literal":
        require(c.requests() == [] and c.tokens == 0, "the literal receipt cut preceded the Sheets request")
        c.status(row, approval, "ready")
        c.result(expected=None)
        require(c.workflow(c.args(row, None, approval)) == 0, "resume from the literal receipt failed")
        wire.check(1)
        require(len(c.requests()) == 1 and c.tokens == 0, "resuming the literal dispatched the reviewed effect once")
        c.status(row, approval, "applied")
        c.result()
        return
    count = int(mode != "claim")
    require(len(c.api_requests) == count, "wrong amount of effect traffic before the cut")
    wire.check(count)
    c.status(row, approval, {"claim": "unknown", "lost": "unknown", "oversize": "accepted_unread",
                             "journal": "applied"}[mode])
    require(c.workflow(c.args(row, token, approval, run=12)) != 0, "review was reusable after a possible effect")
    c.workflow(c.args(row, None, approval))
    require(len(c.requests()) == count and c.tokens == 0, "resume repeated an uncertain operation")
    if mode != "journal":
        c.result(expected=None)
    else:
        c.result()


def main():
    if len(sys.argv) != 5:
        raise SystemExit(__doc__)
    noko, tester, driver, root = (Path(arg).resolve() for arg in sys.argv[1:])
    run = direct.Run(driver, noko, root)

    def scenario(name, stage, *args):
        c = Scenario(run, tester, name)
        try:
            stage(c, *args)
        finally:
            c.close()
        print(f"passed saved Sheets {name}", flush=True)

    for row in ROWS:
        scenario(row.op, journey, row)
    scenario("parser", parser_denials)
    scenario("authority", authority_denials, next(row for row in ROWS if row.op == "values_batch_update"))
    scenario("invalid-batches", body_denials, next(row for row in ROWS if row.op == "spreadsheet_update"))
    scenario("formula-denials", formula_denials, next(row for row in ROWS if row.op == "values_filter_update"))
    scenario("literal-formula", raw_formula, next(row for row in ROWS if row.op == "values_append"))
    update = next(row for row in ROWS if row.op == "values_update")
    scenario("login", login_swap, update)
    scenario("race", dual_claim, update)
    for mode in ("claim", "lost", "oversize", "journal", "literal"):
        scenario(mode, cuts, update, mode)


if __name__ == "__main__":
    main()
