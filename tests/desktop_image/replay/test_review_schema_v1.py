"""Offline tests of the draft review shapes using synthetic input only."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import sys
import unittest

import review_schema_v1 as schema

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
import probes


def reject_number(token):
    raise schema.InvalidSchema(f"noninteger number: {token}")


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise schema.InvalidSchema(f"duplicate key: {key}")
        result[key] = value
    return result


def decode_fixture(raw):
    # These are wire requirements for the future reader. No path is followed.
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_keys,
                      parse_int=schema.number_token, parse_float=reject_number,
                      parse_constant=reject_number)


def pin_subordinates(bundle):
    for name, value in bundle["records"].items():
        raw = json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")
        bundle["index"][name]["sha256"] = sha256(raw).hexdigest()


class ReviewSchemaV1Test(unittest.TestCase):
    def setUp(self):
        path = HERE / "fixtures/review-v1-synthetic.json"
        self.bundle = decode_fixture(path.read_bytes())

    def validate(self, bundle, modes=("none", "speed")):
        schema.validate(bundle["index"], bundle["records"], modes=modes)

    def test_synthetic_bundle_in_both_policies(self):
        repinned = deepcopy(self.bundle)
        pin_subordinates(repinned)
        self.assertEqual(repinned, self.bundle)
        self.validate(self.bundle)

        repinned["index"]["modes"] = ["none"]
        records = repinned["records"]
        del records["diagnostic"]["dependencies"]["speed"]
        del records["builds"]["byMode"]["speed"]
        del records["rosters"]["byMode"]["speed"]
        pin_subordinates(repinned)
        self.validate(repinned, ("none",))

    def test_every_control_matches_the_existing_probe_contract(self):
        clean = probes.fixture((HERE / "replay_test.odin").read_text(encoding="utf-8"))
        cases = probes.probes(clean)
        roster = self.bundle["records"]["rosters"]["controls"]
        observed = [(p.name, p.count, p.exit, p.site or None, p.row, p.field or None) for p in cases]
        self.assertEqual(observed, [tuple(row[key] for key in ("name", "count", "exit", "site", "row", "field"))
                                    for row in roster])
        self.assertEqual([sum(p.exit == code for p in cases) for code in range(3)], [1, 6, 14])

    def test_wire_rules(self):
        self.assertEqual(decode_fixture(b"[-9223372036854775808,0,9223372036854775807]"),
                         [-9223372036854775808, 0, 9223372036854775807])
        for bad in (b'{"outer":{"version":1,"versi\\u006fn":1}}', b"00", b"-0", b"1.0", b"1e0",
                    b"true false", b"NaN", b"Infinity", b"9223372036854775808", b"-9223372036854775809"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                decode_fixture(bad)

    def test_refuse_wrong_shape_and_conflicting_pins(self):
        cases = [
            (("index", "version"), True),
            (("index", "version"), 1.0),
            (("index", "version"), 2),
            (("index", "raven"), ["2" * 40]),
            (("index", "revision"), "A" * 40),
            (("index", "modes"), ["speed", "none"]),
            (("index", "modes"), ["none", "none"]),
            (("index", "profile", "path"), "/synthetic/../profile"),
            (("index", "profile", "path"), "//synthetic/profile"),
            (("index", "profile", "path"), "/synthetic/profile\n"),
            (("index", "profile", "path"), "/synthetic/profile/"),
            (("index", "profile", "path"), "synthetic/profile"),
            (("index", "profile", "sha256"), "a" * 63),
            (("index", "profile", "sha256"), "A" * 64),
            (("index", "profile", "length"), 1),
            (("records", "diagnostic", "vectorSha256"), "0" * 64),
            (("records", "diagnostic", "raven"), "2" * 40),
            (("records", "profile", "revision"), "3" * 40),
            (("records", "profile", "raven"), "3" * 40),
            (("records", "profile", "exceptions"), []),
            (("records", "profile", "variables"), ["s", "requested", "reply", "op", "input"]),
            (("records", "profile", "versions", "current", "quint"), None),
            (("records", "profile", "lanes", "directed", "metadata", "source"), "specs/other.qnt"),
            (("records", "profile", "lanes", "random", "metadata", "status"), True),
            (("records", "profile", "lanes", "random", "metadata", "reviewSample", "ordinal"), 0.0),
            (("records", "profile", "lanes", "random", "metadata", "reviewSample", "ordinal"), 1 << 63),
            (("records", "builds", "compiler", "sha256"), "0" * 64),
            (("records", "builds", "byMode", "none", "extraTests"), {}),
            (("records", "builds", "byMode", "none", "replay", "link", "objects"), ["../../escape.o"]),
            (("records", "builds", "byMode", "none", "replay", "link", "absent"),
             ["/synthetic-image-review/tools/odin"]),
            (("records", "rosters", "guards", 0, "afterFailure"), 0),
            (("records", "rosters", "controls", 0, "exit"), False),
            (("records", "rosters", "controls", 4, "count"), "4"),
            (("records", "rosters", "controls", 10, "row"), 1),
            (("records", "rosters", "controls", 20, "field"), "reply"),
            (("records", "rosters", "byMode", "none", "desktopimage"), ["desktopimage.synthetic_test"]),
            (("records", "transcripts", "samples", "random", "launch", "argv", 0), "/wrong/quint"),
            (("records", "transcripts", "samples", "random", "launch", "timeoutSeconds"), 181),
            (("records", "transcripts", "samples", "random", "launch", "exit"), 1),
            (("records", "transcripts", "samples", "random", "launch", "stdout", "length"), True),
            (("records", "transcripts", "samples", "random", "launch", "stdout", "length"), 1 << 25),
            (("records", "transcripts", "samples", "random", "launch", "stderr", "sha256"), "1" * 64),
            (("records", "comparisons", "freshCorpusComparison"), self.bundle["index"]["profile"]),
        ]
        for location, replacement in cases:
            with self.subTest(location=location, replacement=replacement):
                bundle = deepcopy(self.bundle)
                parent = bundle
                for key in location[:-1]:
                    parent = parent[key]
                parent[location[-1]] = replacement
                with self.assertRaises(schema.InvalidSchema):
                    self.validate(bundle)

    def test_refuse_missing_subordinate_keys_and_controls(self):
        locations = [
            ("index", "transcripts"),
            ("records", "diagnostic", "refusal", "duplicate-key"),
            ("records", "profile", "lanes", "random", "metadata", "source"),
            ("records", "builds", "byMode", "speed"),
            ("records", "builds", "byMode", "none", "desktopimageTests"),
            ("records", "rosters", "controls", 20),
            ("records", "rosters", "guards", 5),
            ("records", "transcripts", "samples", "random", "launch", "stderr"),
            ("records", "comparisons", "originals", "outerFirst"),
            ("records", "comparisons", "lowering", "imgvariant"),
        ]
        for location in locations:
            with self.subTest(location=location):
                bundle = deepcopy(self.bundle)
                parent = bundle
                for key in location[:-1]:
                    parent = parent[key]
                del parent[location[-1]]
                with self.assertRaises(schema.InvalidSchema):
                    self.validate(bundle)

    def test_refuse_reused_subordinate_stream_control_and_mode(self):
        records = self.bundle["records"]
        launch = records["transcripts"]["samples"]["directed"]["launch"]
        controls = records["rosters"]["controls"]
        for parent, key, value in (
            (self.bundle["index"], "profile", self.bundle["index"]["builds"]),
            (launch, "stderr", launch["stdout"]),
            (records["rosters"], "controls", controls[:18] + [controls[19], controls[18], controls[20]]),
            (records["rosters"], "controls", controls[:-1] + [controls[-2]]),
        ):
            with self.subTest(key=key), self.assertRaises(schema.InvalidSchema):
                previous = parent[key]
                try:
                    parent[key] = value
                    self.validate(self.bundle)
                finally:
                    parent[key] = previous
        with self.assertRaises(schema.InvalidSchema):
            self.validate(self.bundle, ("none",))
