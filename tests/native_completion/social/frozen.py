"""Exercise the shipped social CLI against exact pre-integration command output."""
import hashlib
import json
from pathlib import Path
import re
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "socialnative"))
from discovery import CLI, check_discovery, check_workflow, load_inventory  # noqa: E402


LIST = ("connector", "list")
SHARED_ARGV = {("--help",)} | {
    ("connector", family, "--help", "--operations")
    for family in ("wrike", "resend", "google-document-ocr")
}
SOCIAL_REVISION = "105cbf6375cb5d95984d3375bf573dd811905d43"
SHARED_REVISION = "8d5ef35f4f758f8b0184662e18a1097ad68fc998"
SOCIAL_SHA256 = "a5d47e8d60a255901db3f9d9296f96c398585890f65ebcb622d75bf047ca6fa4"
SHARED_SHA256 = "e0b78eb09cab64d94bb0758492bc5b382c01194b74b2fe89a78d8dab5f0914e6"
HISTORICAL_LIST_SHA256 = "6e78e5820a24f878ef1d9c9f1d97c836f5faf13ae03366fd87fcb33e25b55ace"
CURRENT_LIST_SHA256 = "a0fe9650ed3313a08817309bcd15e07108bfb209adc34db192efa361b48671f8"
DOCUMENT_PINS = (
    b"e5330ac8516ef3f34a87018c4d325c19aeea972f6437e5596f8fc74f944775b1",
    b"843844b4c7d9742cc943a631cb01748e762698dd0de630210eba53225772b31e",
    b"79a260eb969ed27b0403f434b9deee10d4917249a1dcbc370c7a5cf027547838",
    b"8b0bac43d72088477702c7911b10c9681c29af0555a5662497fc99df9b0015fb",
)
# Reviewed listing spans for the two noko.pdf.info releases, in order.
PDF_SPANS = ((982, 1046), (1179, 1243))
HISTORICAL_PDF_PINS = (
    b"c3b2be1e2e4474cfac536f61907de80286fad04cfe5912784075760cbf3b7eca",
    b"cf9b3845f145524ac499524c6cbd8f4f6931745219165d35410f4801c956b448",
)
CURRENT_PDF_PINS = (
    b"f80ca7ba4f298ff788ec3f3a15366290589e6a40b46cabdd46a054a0a9863afb",
    b"56d5019253de8ec117d6297ae47a694e76fd0bd7a7f170ffc09d0eef9ff49979",
)
PIN_FIELD = re.compile(rb'"pin":"([0-9a-f]{64})"')


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def unique_keys(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs), "duplicate JSON key")
    return fields


def read_capture(path, revision, digest):
    data = path.read_bytes()
    require(sha256(data) == digest, f"capture SHA-256 differs: {path.name}")
    capture = json.loads(data, object_pairs_hook=unique_keys)
    require(
        isinstance(capture, dict) and set(capture) == {"revision", "responses"}
        and capture["revision"] == revision and isinstance(capture["responses"], list),
        f"invalid capture: {path.name}",
    )
    responses = {}
    for row in capture["responses"]:
        require(isinstance(row, dict) and isinstance(row.get("argv"), list)
                and row["argv"] and all(isinstance(arg, str) and arg for arg in row["argv"]),
                f"invalid capture argv: {path.name}")
        argv = tuple(row["argv"])
        require(argv not in responses, f"duplicate capture argv: {argv}")
        responses[argv] = row
    return responses


class Frozen:
    def __init__(self):
        # Four responses are identical to fixtures from the earlier service gate.
        # Pin their digests independently to the bytes captured from 105cbf63.
        shared = read_capture(HERE.parent / "services/8d5ef35f.json", SHARED_REVISION, SHARED_SHA256)
        fixture = read_capture(HERE / "105cbf63.json", SOCIAL_REVISION, SOCIAL_SHA256)
        require(fixture.keys() == SHARED_ARGV | {LIST}, "unexpected social capture argv set")
        require(SHARED_ARGV <= shared.keys() and LIST not in shared, "unexpected shared capture origins")
        for argv, row in shared.items():
            require(set(row) == {"argv", "stdout"} and isinstance(row["stdout"], str),
                    f"invalid shared response: {argv}")
        self.pending = {}
        for argv, row in fixture.items():
            fields = {"argv", "sha256", "stdout"} if argv == LIST else {"argv", "sha256"}
            require(set(row) == fields, f"unexpected social response origin: {argv}")
            stdout = row["stdout"] if argv == LIST else shared[argv]["stdout"]
            require(isinstance(stdout, str), f"invalid social response: {argv}")
            data = stdout.encode("utf-8")
            require(data and sha256(data) == row["sha256"], f"response SHA-256 differs: {argv}")
            self.pending[argv] = data
        assert len(self.pending) == 5

    def call(self, *argv):
        return self.pending.pop(argv)


def validate_listing(data, pdf_pins):
    require(len(data) == 1267 and data.endswith(b"\n"), "invalid connector listing framing")
    listing = json.loads(data, object_pairs_hook=unique_keys)
    require(isinstance(listing, dict) and tuple(listing) == ("schema", "operations")
            and listing["schema"] == "noko.connector.list/1", "invalid connector listing schema")
    rows = listing["operations"]
    require(isinstance(rows, list) and len(rows) == 6, "invalid connector listing row count")
    pins = DOCUMENT_PINS + pdf_pins
    specs = (
        ("noko.document.detect", 256),
        ("noko.document.convert", 1_000_000),
        ("noko.pdf.info", 256),
    )
    for index, (row, pin) in enumerate(zip(rows, pins, strict=True)):
        op, output = specs[index // 2]
        release = index % 2 + 1
        expected = dict(id=op, release=release, schema=1, effect="read",
                        inputCeiling=500_000 * release, outputCeiling=output,
                        pin=pin.decode("ascii"), pinVerified=True)
        require(isinstance(row, dict) and tuple(row) == tuple(expected)
                and all(type(row[key]) is type(value) and row[key] == value
                        for key, value in expected.items()),
                f"invalid connector listing row: {op} release {release}")
    fields = list(PIN_FIELD.finditer(data))
    require(tuple(field[1] for field in fields) == pins
            and tuple(field.span(1) for field in fields[-2:]) == PDF_SPANS,
            "invalid connector listing pin spans")


def splice_pdf_pins(data, pins):
    (first, first_end), (second, second_end) = PDF_SPANS
    return data[:first] + pins[0] + data[first_end:second] + pins[1] + data[second_end:]


def current_listing(capture: bytes) -> bytes:
    require(sha256(capture) == HISTORICAL_LIST_SHA256, "historical listing SHA-256 differs")
    validate_listing(capture, HISTORICAL_PDF_PINS)
    expected = splice_pdf_pins(capture, CURRENT_PDF_PINS)
    validate_listing(expected, CURRENT_PDF_PINS)
    require(splice_pdf_pins(expected, HISTORICAL_PDF_PINS) == capture, "listing inverse differs")
    require(sha256(expected) == CURRENT_LIST_SHA256, "current listing SHA-256 differs")
    return expected


class Current:
    def __init__(self, baseline: Frozen):
        self.baseline = baseline

    def call(self, *argv: str) -> bytes:
        data = self.baseline.call(*argv)
        return current_listing(data) if argv == LIST else data


def main(binary, manifest):
    inventory = load_inventory(manifest)
    baseline = Frozen()
    with tempfile.TemporaryDirectory(prefix="social-frozen-") as scratch:
        home = Path(scratch).resolve()
        check_discovery(CLI(binary, home), inventory, Current(baseline))
        require(not baseline.pending, f"unused frozen responses: {list(baseline.pending)}")
        check_workflow(binary, home)
    print("Checked 5 frozen responses with two reviewed PDF pin substitutions in the list expectation, "
          "and all 8 native social families offline.")


if __name__ == "__main__":
    main(*(Path(arg).resolve(strict=True) for arg in sys.argv[1:]))
