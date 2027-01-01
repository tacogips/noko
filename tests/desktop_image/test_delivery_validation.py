"""Independent synthetic delivery output vectors and denial controls."""

from dataclasses import replace
from importlib.util import module_from_spec, spec_from_file_location
import json
from pathlib import Path
import unittest


_path = (
    Path(__file__).resolve().parents[2]
    / "odin" / "cmd" / "noko-desktop-image" / "release_launcher.py"
)
_spec = spec_from_file_location("release_launcher", _path)
launcher = module_from_spec(_spec)
_spec.loader.exec_module(launcher)


# Independently chosen inputs. The wire vectors below are hand-authored.
VERSION = "12.0.7-RC.3.alpha-2+fixture.009"
BUILD_PIN = "1a" * 16 + ":" + "2b" * 32
BUNDLE_PIN = "3c" * 16 + ":" + "4d" * 32
TREE = "5e" * 32
EXPECTED = launcher.DeliveryExpected(VERSION, 41, 42, BUILD_PIN, BUNDLE_PIN, TREE)

# The pinned formatter emits empty arrays for all three empty collections.
BUILD = (
    b'{"verb":"build","status":"ok","version":"12.0.7-RC.3.alpha-2+fixture.009",'
    b'"build_number":42,"sequence":0,'
    b'"build_pin":"1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a:'
    b'2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b",'
    b'"bundle_pin":"","current":"","previous":"","state":"","tree_digest":"",'
    b'"phase":"Committed","transaction":"","review":"","provisioning":"unprovisioned",'
    b'"decision":"Allow","primary":"None","cleanup":"None","passkeys_available":false,'
    b'"recovery_required":false,"remaining":[],"changes":[],'
    b'"plan":{"artifact":"","entitlements":"","cask":"","actions":[]}}\n'
)
STAGE = (
    b'{"verb":"stage","status":"ok","version":"12.0.7-RC.3.alpha-2+fixture.009",'
    b'"build_number":42,"sequence":0,"build_pin":"",'
    b'"bundle_pin":"3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c:'
    b'4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d",'
    b'"current":"","previous":"","state":"",'
    b'"tree_digest":"5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e",'
    b'"phase":"Committed","transaction":"","review":"","provisioning":"unprovisioned",'
    b'"decision":"Allow","primary":"None","cleanup":"None","passkeys_available":false,'
    b'"recovery_required":false,"remaining":[],"changes":[],'
    b'"plan":{"artifact":"","entitlements":"","cask":"","actions":[]}}\n'
)
INSPECT = (
    b'{"verb":"inspect","status":"ok","version":"12.0.7-RC.3.alpha-2+fixture.009",'
    b'"build_number":42,"sequence":0,"build_pin":"",'
    b'"bundle_pin":"3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c:'
    b'4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d",'
    b'"current":"","previous":"","state":"",'
    b'"tree_digest":"5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e",'
    b'"phase":"Unchanged","transaction":"","review":"","provisioning":"unprovisioned",'
    b'"decision":"Allow","primary":"None","cleanup":"None","passkeys_available":false,'
    b'"recovery_required":false,"remaining":[],"changes":[],'
    b'"plan":{"artifact":"","entitlements":"","cask":"","actions":[]}}\n'
)
GOLDEN = {"build": BUILD, "stage": STAGE, "inspect": INSPECT}


def _result(raw):
    return 0, raw, b""


def _matches(expected=EXPECTED, **results):
    supplied = {slot: _result(raw) for slot, raw in GOLDEN.items()}
    supplied.update(results)
    return launcher.delivery_outputs_match(expected, **supplied)


def _wire(document):
    return json.dumps(document, ensure_ascii=False).encode("utf-8") + b"\n"


def _with_field(raw, key, value):
    document = json.loads(raw)
    document[key] = value
    return _wire(document)


def _version_number_rows(version, number):
    rows = {}
    for slot, raw in GOLDEN.items():
        doc = json.loads(raw)
        doc.update(version=version, build_number=number)
        rows[slot] = _result(_wire(doc))
    return rows


class _Integer(int):
    pass


class _String(str):
    pass


class _Bytes(bytes):
    pass


class _Tuple(tuple):
    pass


class _Expected(launcher.DeliveryExpected):
    __slots__ = ()


class DeliveryValidationTest(unittest.TestCase):
    def assert_denied(self, slot, raw):
        self.assertIs(_matches(**{slot: _result(raw)}), False)

    def test_independent_goldens_and_json_spacing_order(self):
        self.assertIs(_matches(), True)
        reordered = {}
        for slot, raw in GOLDEN.items():
            doc = json.loads(raw)
            doc["plan"] = dict(reversed(tuple(doc["plan"].items())))
            reordered[slot] = _result(_wire(dict(reversed(tuple(doc.items())))))
        self.assertIs(_matches(**reordered), True)

    def test_numeric_and_full_version_boundaries(self):
        max_u64 = 18446744073709551615
        max_version = "999999999.0.999999999-0.a+" + "M" * 102
        self.assertEqual(len(max_version), 128)
        for version, floor, number in (
            ("0.0.0", 1, 1),
            (VERSION, 42, 42),
            (max_version, max_u64, max_u64),
            ("0.1.0--.00A+000.-", 1, 2),
        ):
            with self.subTest(version=version, floor=floor, number=number):
                expected = replace(EXPECTED, version=version, minimum_build_number=floor,
                                   build_number=number)
                self.assertIs(_matches(expected, **_version_number_rows(version, number)), True)

    def test_invalid_expected_numbers_even_when_output_agrees(self):
        for floor, number in ((43, 42), (0, 42), (-1, 42), (1, 0), (1, -1), (1, 2**64)):
            with self.subTest(floor=floor, number=number):
                expected = replace(EXPECTED, minimum_build_number=floor, build_number=number)
                self.assertIs(_matches(expected, **_version_number_rows(VERSION, number)), False)

    def test_invalid_versions_even_when_output_agrees(self):
        for version in (
            "", "1.2", "1.2.3.4", "1..3", "01.2.3", "1.02.3", "1.2.03",
            "1000000000.0.0", "1.2.-3", "1.2.3-", "1.2.3+",
            "1.2.3-01", "1.2.3-0.00", "1.2.3-a..b", "1.2.3-a.",
            "1.2.3+.a", "1.2.3+a..b", "1.2.3+a+b", "1.2.3-a_b",
            "1.2.3-a+b_c", "1.2.3-é", "１.2.3", " 1.2.3", "1.2.3 ",
            "1.2.3\n", "1.2.3+" + "A" * 123,
        ):
            with self.subTest(version=version):
                self.assertIs(_matches(replace(EXPECTED, version=version),
                                       **_version_number_rows(version, 42)), False)

    def test_each_row_checks_full_version_and_number(self):
        for slot, raw in GOLDEN.items():
            for key, value in (
                ("version", "12.0.7"),
                ("version", VERSION.replace("RC", "rc")),
                ("version", VERSION.replace("009", "9")),
                ("build_number", 41), ("build_number", 43), ("build_number", 0),
            ):
                with self.subTest(slot=slot, key=key, value=value):
                    self.assert_denied(slot, _with_field(raw, key, value))

    def test_expected_record_and_leaf_types(self):
        self.assertIs(_matches(None), False)
        self.assertIs(_matches(launcher.DeliveryExpected.__new__(launcher.DeliveryExpected)), False)
        self.assertIs(_matches(_Expected(VERSION, 41, 42, BUILD_PIN, BUNDLE_PIN, TREE)), False)
        for key, alternatives in (
            ("version", (None, VERSION.encode(), _String(VERSION))),
            ("minimum_build_number", (False, True, 41.0, "41", _Integer(41))),
            ("build_number", (False, True, 42.0, "42", _Integer(42))),
            ("build_pin", (None, BUILD_PIN.encode(), _String(BUILD_PIN))),
            ("bundle_pin", (None, BUNDLE_PIN.encode(), _String(BUNDLE_PIN))),
            ("tree_digest", (None, TREE.encode(), _String(TREE))),
        ):
            for value in alternatives:
                with self.subTest(key=key, value=value):
                    self.assertIs(_matches(replace(EXPECTED, **{key: value})), False)

    def test_pin_and_tree_components_in_expectations_and_each_applicable_row(self):
        for key, pin, other, slots in (
            ("build_pin", BUILD_PIN, BUNDLE_PIN, ("build",)),
            ("bundle_pin", BUNDLE_PIN, BUILD_PIN, ("stage", "inspect")),
        ):
            generation, digest = pin.split(":")
            other_generation, other_digest = other.split(":")
            malformed = (
                "0" * 32 + ":" + digest, generation + ":" + "0" * 64,
                generation.upper() + ":" + digest, generation + ":" + digest.upper(),
                generation[1:] + ":" + digest, generation + ":" + digest[1:],
                generation + "/" + digest,
            )
            stale = (other_generation + ":" + digest, generation + ":" + other_digest,
                     generation + ":" + TREE)
            for changed in malformed + stale:
                with self.subTest(key=key, changed=changed):
                    self.assertIs(_matches(replace(EXPECTED, **{key: changed})), False)
                    for slot in slots:
                        self.assert_denied(slot, _with_field(GOLDEN[slot], key, changed))
                    if changed in malformed:
                        rows = {slot: _result(_with_field(GOLDEN[slot], key, changed))
                                for slot in slots}
                        self.assertIs(_matches(replace(EXPECTED, **{key: changed}), **rows), False)
        malformed = ("0" * 64, TREE.upper(), TREE[:-1], TREE + "0")
        for changed in (*malformed, BUNDLE_PIN[33:]):
            with self.subTest(tree=changed):
                self.assertIs(_matches(replace(EXPECTED, tree_digest=changed)), False)
                for slot in ("stage", "inspect"):
                    self.assert_denied(slot, _with_field(GOLDEN[slot], "tree_digest", changed))
                if changed in malformed:
                    self.assertIs(_matches(
                        replace(EXPECTED, tree_digest=changed),
                        stage=_result(_with_field(STAGE, "tree_digest", changed)),
                        inspect=_result(_with_field(INSPECT, "tree_digest", changed)),
                    ), False)

    def test_agreement_does_not_replace_independent_expectations(self):
        generation, digest = BUNDLE_PIN.split(":")
        for key, value in (
            ("bundle_pin", BUILD_PIN[:32] + ":" + digest),
            ("bundle_pin", generation + ":" + BUILD_PIN[33:]),
            ("tree_digest", "6f" * 32),
        ):
            with self.subTest(key=key, value=value):
                self.assertIs(_matches(
                    stage=_result(_with_field(STAGE, key, value)),
                    inspect=_result(_with_field(INSPECT, key, value)),
                ), False)
        for slot in ("stage", "inspect"):
            self.assert_denied(slot, _with_field(GOLDEN[slot], "build_pin", BUILD_PIN))
        self.assert_denied("build", _with_field(BUILD, "bundle_pin", BUNDLE_PIN))
        self.assert_denied("build", _with_field(BUILD, "tree_digest", TREE))
        generation, digest = BUILD_PIN.split(":")
        self.assertIs(_matches(
            build=_result(_with_field(BUILD, "build_pin", generation + ":" + BUNDLE_PIN[33:])),
            stage=_result(_with_field(STAGE, "bundle_pin", BUNDLE_PIN[:33] + digest)),
            inspect=_result(_with_field(INSPECT, "bundle_pin", BUNDLE_PIN[:33] + digest)),
        ), False)

    def test_slots_and_alternate_protocols(self):
        protocols = (
            b'{"verb":"handoff","status":"Refused","phase":"Invalid","attempt":"",'
            b'"primary":"Authority","cleanup":"None","publication":"none","completion":"Incomplete",'
            b'"request":"","build":"","bundle":"","manifest":"","image":""}\n',
            b'{"status":"failed","primary":"Output"}\n',
        )
        for slot, raw in GOLDEN.items():
            for peer, peer_wire in GOLDEN.items():
                if peer != slot:
                    with self.subTest(slot=slot, peer=peer):
                        self.assert_denied(slot, peer_wire)
                        self.assert_denied(slot, _with_field(raw, "verb", peer))
                        self.assertIs(_matches(**{slot: _result(peer_wire),
                                                  peer: _result(raw)}), False)
            package = json.loads(raw)
            package.update(verb="package", provisioning="plan-only")
            package["plan"]["artifact"] = "fixture.dmg"
            for alternate in (*protocols, _wire(package)):
                with self.subTest(slot=slot, wire=alternate):
                    self.assert_denied(slot, alternate)

    def test_wrong_values_of_the_right_type(self):
        for slot, raw in GOLDEN.items():
            for key, value in (
                ("phase", "Unchanged" if slot != "inspect" else "Committed"),
                ("status", "failed"), ("decision", "Deny"), ("primary", "Invalid"),
                ("cleanup", "IO"), ("passkeys_available", True), ("recovery_required", True),
                ("current", BUNDLE_PIN), ("previous", BUNDLE_PIN), ("state", "01"),
                ("sequence", 1), ("transaction", "1a" * 16), ("review", TREE),
                ("provisioning", "plan-only"), ("remaining", ["Current"]),
                ("changes", [{}]),
            ):
                with self.subTest(slot=slot, key=key):
                    self.assert_denied(slot, _with_field(raw, key, value))
            for key, value in (("artifact", "fixture.dmg"), ("entitlements", "fixture"),
                               ("cask", "fixture"), ("actions", [{}])):
                with self.subTest(slot=slot, plan_key=key):
                    doc = json.loads(raw)
                    doc["plan"][key] = value
                    self.assert_denied(slot, _wire(doc))

    def test_changes_empty_array_only(self):
        self.assertIs(_matches(), True)
        field = b'"changes":[],'
        null_rows = {}
        for slot, raw in GOLDEN.items():
            with self.subTest(slot=slot):
                self.assertEqual(raw.count(b'"changes":[]'), 1)
                null_row = raw.replace(field, b'"changes":null,')
                null_rows[slot] = _result(null_row)
                self.assert_denied(slot, null_row)
                self.assert_denied(slot, raw.replace(field, b""))
                self.assert_denied(slot, _with_field(raw, "remaining", None))
                doc = json.loads(raw)
                doc["plan"]["actions"] = None
                self.assert_denied(slot, _wire(doc))
            for value in (False, 0, "", {}, [{}], [None]):
                with self.subTest(slot=slot, changes=value):
                    self.assert_denied(slot, _with_field(raw, "changes", value))
        self.assertIs(_matches(**null_rows), False)

    def test_duplicate_changes(self):
        field = b'"changes":[],'
        for slot, raw in GOLDEN.items():
            for key in (b'"changes"', b'"\\u0063hanges"'):
                for value in (b"[]", b"null"):
                    duplicate = key + b":" + value + b","
                    for fields in (duplicate + field, field + duplicate):
                        with self.subTest(slot=slot, fields=fields):
                            self.assert_denied(slot, raw.replace(field, fields))
                            self.assertIs(_matches(), True)

    def test_each_level_is_closed_and_requires_each_key(self):
        for slot, raw in GOLDEN.items():
            for in_plan in (False, True):
                sample = json.loads(raw)
                keys = sample["plan"] if in_plan else sample
                for key in keys:
                    with self.subTest(slot=slot, in_plan=in_plan, missing=key):
                        doc = json.loads(raw)
                        del (doc["plan"] if in_plan else doc)[key]
                        self.assert_denied(slot, _wire(doc))
                keys["extra"] = ""
                self.assert_denied(slot, _wire(sample))

    def test_duplicates_even_when_values_agree_or_names_are_escaped(self):
        for slot, raw in GOLDEN.items():
            for duplicate in (
                b'{"verb":"' + slot.encode("ascii") + b'",',
                b'{"verb":"package",',
                b'{"\\u0076erb":"' + slot.encode("ascii") + b'",',
            ):
                with self.subTest(slot=slot, duplicate=duplicate):
                    self.assert_denied(slot, duplicate + raw[1:])
            for duplicate in (
                b'"artifact":"",', b'"artifact":"fixture",',
                b'"\\u0061rtifact":"",', b'"artif\\u0061ct":"fixture",',
            ):
                with self.subTest(slot=slot, plan_duplicate=duplicate):
                    self.assert_denied(slot, raw.replace(b'"plan":{', b'"plan":{' + duplicate))

    def test_cross_type_substitution_for_each_field(self):
        for slot, raw in GOLDEN.items():
            for in_plan in (False, True):
                sample = json.loads(raw)
                fields = sample["plan"] if in_plan else sample
                for key, original in fields.items():
                    for value in (None, False, 0, "", [], {}):
                        if type(original) is type(value):
                            continue
                        with self.subTest(slot=slot, in_plan=in_plan, key=key, value=value):
                            doc = json.loads(raw)
                            (doc["plan"] if in_plan else doc)[key] = value
                            self.assert_denied(slot, _wire(doc))

    def test_exact_tuple_wait_and_diagnostics(self):
        for slot, raw in GOLDEN.items():
            for result in (
                None, (), (raw, b""), (0, raw), (0, raw, b"", None),
                [0, raw, b""], _Tuple((0, raw, b"")),
                (False, raw, b""), (0.0, raw, b""), (_Integer(0), raw, b""),
                (None, raw, b""), (-9, raw, b""), (1, raw, b""), (256, raw, b""),
                (0, bytearray(raw), b""), (0, memoryview(raw), b""), (0, _Bytes(raw), b""),
                (0, raw, bytearray()), (0, raw, _Bytes()), (0, raw, None), (0, raw, ""),
                (0, raw, b"x"), (0, raw, b"x" * 8192), (0, raw, b"x" * 8193),
            ):
                with self.subTest(slot=slot, tuple_type=type(result), arity=(
                    len(result) if isinstance(result, (tuple, list)) else None
                )):
                    self.assertIs(_matches(**{slot: result}), False)

    def test_every_prefix_and_invalid_frame(self):
        for slot, raw in GOLDEN.items():
            for length in range(len(raw)):
                with self.subTest(slot=slot, prefix=length):
                    self.assert_denied(slot, raw[:length])
            for bad in (
                b"\xef\xbb\xbf" + raw, b" " + raw, raw[:-1] + b"\r\n",
                raw + b"\n", raw[:-1] + b" \n", raw + b"{}", raw[:-1] + raw,
                raw.replace(b'"status":"ok"', b'"status":\n"ok"'),
                raw.replace(b'"status":"ok"', b'"status":\r"ok"'),
                raw.replace(b'"status":"ok"', b'"status":"\xff"'),
                raw.replace(b'"status":"ok"', b'"status":"o\x00k"'),
                raw.replace(b'"status":"ok"', b'"status":"\\ud800"'),
                raw.replace(b'"status":"ok"', b'"status":[}'),
            ):
                with self.subTest(slot=slot, frame=bad):
                    self.assert_denied(slot, bad)

    def test_rejects_number_tokens_and_deep_nesting(self):
        for slot, raw in GOLDEN.items():
            for token in (
                b"00", b"-0", b"-1", b"+42", b"042", b"42.0", b"4.2e1", b"42E+0",
                b"NaN", b"Infinity", b"-Infinity", b"18446744073709551616", b"1" * 5000,
                b"[" * 4096 + b"0" + b"]" * 4096,
            ):
                with self.subTest(slot=slot, token_prefix=token[:20], size=len(token)):
                    self.assert_denied(slot, raw.replace(b'"build_number":42',
                                                         b'"build_number":' + token))
            self.assert_denied(slot, raw.replace(b'"sequence":0', b'"sequence":-0'))

    def test_stdout_bound_and_call_independence(self):
        for slot, raw in GOLDEN.items():
            padded = raw[:1] + b" " * (262144 - len(raw)) + raw[1:]
            with self.subTest(slot=slot):
                self.assertEqual(len(padded), 262144)
                self.assertIs(_matches(**{slot: _result(padded)}), True)
                self.assert_denied(slot, b"{ " + padded[1:])
                self.assertIs(_matches(), True)
