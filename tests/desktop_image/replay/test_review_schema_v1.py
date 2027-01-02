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
import check_modes


CHECKED, SPEED = check_modes.given(("none", "speed"))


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


def sample_metadata(profile, lane, origin, run):
    record = profile["lanes"][lane]
    meta = deepcopy(record["metadata"])
    if run is not None:
        meta["source"] = meta["source"].replace("{test}", run, 1)
    meta.update({key: values[origin] for key, values in record["generated"].items()})
    return meta


def sample_hash(profile, meta):
    # The row is a placeholder. These examples exercise only metadata and raw hashes.
    trace = {"#meta": meta, "vars": profile["variables"], "states": [{"#meta": {"index": 0}}]}
    return sha256(json.dumps(trace, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


class ReviewSchemaV1Test(unittest.TestCase):
    def setUp(self):
        path = HERE / "fixtures/review-v1-synthetic.json"
        self.bundle = decode_fixture(path.read_bytes())

    def validate(self, bundle, modes=(CHECKED, SPEED)):
        schema.validate(bundle["index"], bundle["records"], modes=modes)

    def test_synthetic_bundle_in_both_policies(self):
        repinned = deepcopy(self.bundle)
        pin_subordinates(repinned)
        self.assertEqual(repinned, self.bundle)
        self.validate(self.bundle)

        repinned["index"]["modes"] = ["none"]
        records = repinned["records"]
        del records["diagnostic"]["dependencies"][SPEED]
        del records["builds"]["byMode"][SPEED]
        del records["rosters"]["byMode"][SPEED]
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

    def test_wrapper_samples_use_the_complete_planned_producer_commands(self):
        from check import formal_plan
        from inventory import expected_inventory

        self.validate(self.bundle)
        producers = {producer.label: producer for producer in formal_plan(expected_inventory())}
        samples = self.bundle["records"]["transcripts"]["samples"]
        for lane, sample in samples.items():
            with self.subTest(lane=lane):
                producer = producers[f"image-{lane}"]
                actual = sample["launch"]["argv"][5:]
                self.assertIsNone(producer.reason)
                self.assertEqual(tuple(actual[:-1]), producer.argv[:-1])
                self.assertEqual("{output}/" + Path(actual[-1]).name, producer.argv[-1])

    def test_wire_rules(self):
        self.assertEqual(decode_fixture(b"[-9223372036854775808,0,9223372036854775807]"),
                         [-9223372036854775808, 0, 9223372036854775807])
        for bad in (b'{"outer":{"version":1,"versi\\u006fn":1}}', b"00", b"-0", b"1.0", b"1e0",
                    b"true false", b"NaN", b"Infinity", b"9223372036854775808", b"-9223372036854775809"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                decode_fixture(bad)

    def test_generated_metadata_varies_across_origins_and_within_lane(self):
        self.validate(self.bundle)
        profile = self.bundle["records"]["profile"]
        for lane, run in (("directed", "release_a_run"), ("random", None)):
            record = profile["lanes"][lane]
            for origin in ("held", "current"):
                meta = sample_metadata(profile, lane, origin, run)
                schema.trace_metadata(record, meta, run=run, actual_sha256=sample_hash(profile, meta),
                                      expected_sha256=record[origin + "Sample"]["sha256"])

        record = profile["lanes"]["random"]
        current = sample_metadata(profile, "random", "current", None)
        held = sample_metadata(profile, "random", "held", None)
        self.assertEqual({key for key in current if current[key] != held[key]},
                         {"description", "timestamp"})
        # Another independently pinned position in the current lane can have another stamp.
        next_current = {**current, "timestamp": current["timestamp"] + 1}
        next_pin = sample_hash(profile, next_current)
        self.assertNotEqual(next_pin, record["currentSample"]["sha256"])
        schema.trace_metadata(record, next_current, run=None, actual_sha256=next_pin,
                              expected_sha256=next_pin)
        for changed in (held, next_current):
            with self.subTest(timestamp=changed["timestamp"]), self.assertRaisesRegex(
                    schema.InvalidSchema, "trace hash differs from its origin pin"):
                schema.trace_metadata(record, changed, run=None, actual_sha256=sample_hash(profile, changed),
                                      expected_sha256=record["currentSample"]["sha256"])

    def test_refuse_unreviewed_metadata_even_with_a_matching_file_pin(self):
        profile = self.bundle["records"]["profile"]
        record = profile["lanes"]["random"]
        meta = sample_metadata(profile, "random", "current", None)
        for changed in (
            {**meta, "timestamp": True},
            {**meta, "timestamp": str(meta["timestamp"])},
            {**meta, "timestamp": 0},
            {**meta, "timestamp": schema.MAX_TIMESTAMP + 1},
            {**meta, "description": 1},
            {**meta, "description": "Created by Quint yesterday"},
            {**meta, "description": meta["description"].replace("00:00:00", "24:00:00")},
            {**meta, "description": meta["description"].replace("(Coordinated", "(" + "a" * 128)},
            {key: value for key, value in meta.items() if key != "timestamp"},
            {key: value for key, value in meta.items() if key != "description"},
            {**meta, "unreviewed": 1},
            {**meta, "format-description": "another literal"},
            {**meta, "source": "specs/other.qnt"},
        ):
            with self.subTest(meta=changed), self.assertRaises(schema.InvalidSchema):
                pin = sample_hash(profile, changed)
                schema.trace_metadata(record, changed, run=None, actual_sha256=pin, expected_sha256=pin)

        run = "release_a_run"
        record = profile["lanes"]["directed"]
        self.assertEqual(record["generated"], {})
        original = sample_metadata(profile, "directed", "held", run)
        for changed in ({**original, "timestamp": original["timestamp"] + 1},
                        {**original, "source": original["source"].replace(run, "release_b_run")}):
            with self.subTest(meta=changed), self.assertRaises(schema.InvalidSchema):
                pin = sample_hash(profile, changed)
                schema.trace_metadata(record, changed, run=run, actual_sha256=pin, expected_sha256=pin)

    def test_refuse_wrong_shape_and_conflicting_pins(self):
        cases = [
            (("index", "version"), True),
            (("index", "version"), 1.0),
            (("index", "version"), 2),
            (("index", "raven"), ["2" * 40]),
            (("index", "revision"), "A" * 40),
            (("index", "modes"), [SPEED, CHECKED]),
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
            (("records", "profile", "lanes", "random", "metadata", "format-description"), {"ordinal": 0.0}),
            (("records", "profile", "lanes", "random", "metadata", "format-description"), {"ordinal": 1 << 63}),
            (("records", "profile", "lanes", "random", "metadata", "timestamp"), 1767312000000),
            (("records", "profile", "lanes", "random", "generated", "source"), {}),
            (("records", "profile", "lanes", "random", "generated", "timestamp", "held"), True),
            (("records", "profile", "lanes", "random", "generated", "description", "current"), "yesterday"),
            (("records", "profile", "lanes", "random", "generated", "timestamp", "extraOrigin"), 1),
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
            (("records", "transcripts", "samples", "random", "launch", "argv", 0), "/wrong/python3"),
            (("records", "transcripts", "samples", "random", "launch", "argv", 2), "/wrong/formal.py"),
            (("records", "transcripts", "samples", "random", "launch", "argv", 5), "/wrong/quint"),
            (("records", "transcripts", "samples", "random", "launch", "argv", -3), "999"),
            (("records", "transcripts", "samples", "random", "launch", "argv", -1), "/wrong/{test}.itf.json"),
            (("records", "transcripts", "samples", "random", "launch", "argv"),
             ["/synthetic-image-review/tools/quint", "run", schema.MODEL]),
            (("records", "transcripts", "samples", "random", "launch", "attemptTimeoutSeconds"), 181),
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
        records = self.bundle["records"]
        guard = records["rosters"]["guardSource"]["path"]
        replay_test = guard.removesuffix(schema.GUARD_SOURCE) + schema.REPLAY_PACKAGE + "/replay_test.odin"
        locations = [
            ("index", "transcripts"),
            ("records", "diagnostic", "refusal", "duplicate-key"),
            ("records", "profile", "lanes", "random", "metadata", "source"),
            ("records", "profile", "lanes", "random", "generated"),
            ("records", "profile", "lanes", "random", "generated", "timestamp", "current"),
            ("records", "builds", "byMode", SPEED),
            ("records", "builds", "byMode", "none", "desktopimageTests"),
            ("records", "builds", "byMode", "none", "desktopimageTests", "dependencies", "source_files", guard),
            ("records", "builds", "byMode", SPEED, "replayTests", "dependencies", "source_files", replay_test),
            ("records", "rosters", "controls", 20),
            ("records", "rosters", "guards", 5),
            ("records", "transcripts", "samples", "random", "launch", "stderr"),
            ("records", "transcripts", "samples", "random", "launch", "environmentSha256"),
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
        metadata = records["profile"]["lanes"]["random"]
        builds = records["builds"]["byMode"]["none"]
        for parent, key, value in (
            (self.bundle["index"], "profile", self.bundle["index"]["builds"]),
            (launch, "stderr", launch["stdout"]),
            (metadata, "currentSample", metadata["heldSample"]),
            (metadata["currentSample"], "sha256", metadata["heldSample"]["sha256"]),
            (builds["desktopimageTests"], "dependencies", builds["replay"]["dependencies"]),
            (builds["desktopimageTests"], "dependencies", {
                "source_files": {**builds["desktopimageTests"]["dependencies"]["source_files"],
                                 **builds["replayTests"]["dependencies"]["source_files"]},
                "load_files": {},
            }),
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
