"""Standard library controls for the offline static comparison.

With --blobs DIR, the coordinator supplies immutable numbered blobs in
the order printed by --list-pins. With --pristine DIR, run the public
boundary alone.
The harness never locates or exports Git objects.
"""

from collections import Counter
import argparse
import json
import os
import stat
import unittest
from unittest.mock import patch

import census


def _read_blobs(directory):
    blobs = {}
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for i, (version, size, _) in enumerate(census._PINS):
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            with os.fdopen(os.open(f"{i:02}.blob", flags, dir_fd=fd), "rb") as file:
                info = os.fstat(file.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size != size:
                    raise ValueError(f"Invalid fixture blob {i:02}")
                blobs[version] = file.read(size + 1)
    finally:
        os.close(fd)
    return blobs


class Control(unittest.TestCase):
    def rejects(self, rule, call, *args, position=None, field=None, use=None, census_index=None):
        with self.assertRaises(census._Mismatch) as failure:
            call(*args)
        report = failure.exception.diagnostic
        self.assertEqual(report.rule, rule)
        self.assertEqual(report.position, position)
        self.assertEqual(report.field, field)
        if use is not None:
            self.assertEqual(report.use, use)
        if census_index is not None:
            self.assertEqual(report.census, census_index)
        return report


class Boundary(Control):
    def test_decoder_rejects_nested_duplicate_keys_and_nonintegral_numbers(self):
        cases = (
            (b'{"a":{"key":1,"key":2}}', "duplicateKey"),
            (b'{"x":1.0}', "number"), (b'{"x":1e2}', "number"),
            (b'{"x":NaN}', "number"), (b'{"x":Infinity}', "number"),
            (b'{"x":-Infinity}', "number"), (b'{"x":-0}', "number"),
            (b'{"x":18446744073709551616}', "number"),
            (b'{"x":-9223372036854775809}', "number"),
            (b'\xef\xbb\xbf{}', "encoding"), (b'{"x":"\xff"}', "encoding"),
            (b'{}{}', "encoding"), (b'{"x":', "encoding"),
            (b'/* note */{}', "encoding"), (b'[]', "object"),
        )
        for raw, rule in cases:
            with self.subTest(raw=raw):
                self.rejects(rule, census._decode, raw)
        self.assertEqual(census._decode(b'{"x":-1}'), {"x": -1})
        self.assertFalse(census._same({"x": [True]}, {"x": [1]}))

    def test_canonical_bytes_reject_noncanonical_key_order_spacing_and_endings(self):
        value = {"a": 0, "b": ["x", -1]}
        census._canonical_ledger(value, b'{"a":0,"b":["x",-1]}\n')
        for raw in (
            b'{"b":["x",-1],"a":0}\n', b'{"a": 0,"b":["x",-1]}\n',
            b'{"a":0,"b":["x",-1]}', b'{"a":0,"b":["x",-1]}\r\n',
            b'{"a":0,"b":["x",-1]}\n\n',
        ):
            with self.subTest(raw=raw):
                self.rejects("canonicalBytes", census._canonical_ledger, value, raw)

    def test_pointer_checks_type_escape_index_and_bounds_before_lookup(self):
        obj = {"~1": [41], "/": 42, "": 43}
        self.assertEqual(census._pointer(obj, "/~01/0"), 41)
        self.assertEqual(census._pointer(obj, "/~1"), 42)
        self.assertEqual(census._pointer(obj, "/"), 43)
        for path in ("/~01/-1", "/~01/00", "/~01/1", "/~01/4294967296",
                     "/~01/12345678901", "/~01/+0", "/~01/٠"):
            with self.subTest(path=path):
                self.rejects("pointerIndex", census._pointer, obj, path)
        self.rejects("pointerEscape", census._pointer, obj, "/~2")
        self.rejects("pointer", census._pointer, obj, "relative")
        self.rejects("pointerKey", census._pointer, obj, "/~0")
        self.rejects("entryIndex", census._at, [42, 43], True, "entryIndex")

    def test_leaf_sets_and_lists_keep_distinct_rules(self):
        self.assertEqual(census._leaf("Set[int]", [2, 1]), frozenset({1, 2}))
        self.assertEqual(census._leaf("List[str]", ["second", "first"]), ("second", "first"))
        self.rejects("directedLeafType", census._leaf, "Set[int]", [True])
        self.rejects("directedDuplicateSetMember", census._leaf, "Set[str]", ["a", "a"])

    def test_membership_at_public_boundary(self):
        self.assertEqual(census.inspect({}), census.Invalid("blobMembership"))
        self.assertEqual(census.inspect([]), census.Invalid("blobMap"))
        blobs = dict.fromkeys(version for version, _, _ in census._PINS)
        blobs.pop(census._PLAN)
        blobs[census.Version("../external", census._JOIN_PLAN)] = None
        self.assertEqual(census.inspect(blobs), census.Invalid("missingBlob", position=0))
        blobs[census._PLAN] = b""
        self.assertEqual(census.inspect(blobs), census.Invalid("blobMembership"))

    def test_public_inspect_rejects_malformed_blob_pin_identifiers(self):
        version = census.Version("synthetic", "a" * 40)
        digest = "b" * 64
        for field, valid in (("revision", version.revision), ("sha256", digest)):
            for malformed in (valid[:-1], valid[:-2], valid + "0", valid[:-1] + "g",
                              valid[:-1] + "０", valid.upper(), valid + "\n", None):
                with self.subTest(field=field, value=malformed):
                    if field == "revision":
                        pin = (census.Version(version.path, malformed), 0, digest)
                    else:
                        pin = (version, 0, malformed)
                    with patch.object(census, "_PINS", ((version, 0, digest), pin)):
                        self.assertEqual(census.inspect({}), census.Invalid(
                            "pinFormat", position=1, field=field))

    def test_public_inspect_rejects_malformed_section_and_design_identifiers(self):
        section = ("synthetic", 0, "a" * 40, "b" * 64, "c" * 64)
        for index, field in ((2, "revision"), (3, "sectionSha256"), (4, "orderedIdsSha256")):
            with self.subTest(field=field):
                malformed = (*section[:index], section[index][:-1], *section[index + 1:])
                with patch.object(census, "_FAMILIES", (malformed,)):
                    self.assertEqual(census.inspect({}), census.Invalid(
                        "pinFormat", family="synthetic", field=field))
        with patch.object(census, "_CENSUS_PLAN", census.Version("synthetic", "g" * 40)):
            self.assertEqual(census.inspect({}), census.Invalid("pinFormat", field="censusPlanRevision"))


class PinnedControls(Control):
    directory = None

    @classmethod
    def setUpClass(cls):
        if cls.directory is None:
            raise unittest.SkipTest("Explicit --blobs is required for controls on the reviewed inventory")
        raw = census._read_pins(_read_blobs(cls.directory))
        cls.check_public_pins(raw)
        cls.cases = census._decode(raw[census._CASES])
        census._canonical_cases(cls.cases, raw[census._CASES])
        cls.ledger = census._decode(raw[census._JOINS])
        census._canonical_ledger(cls.ledger, raw[census._JOINS])
        cls.spans = census._source_spans(cls.ledger, raw)
        cls.directed = census._decode(raw[census._ADVERSARIAL])
        cls.layout = census._decode(raw[census._MODEL_LAYOUT])
        cls.publication = census._parent_census(cls.cases)
        cls.section = cls.cases[census._CEREMONY]
        cls.coordinates = {c.census: c for c in census._coordinates()}
        cls.worlds, cls.conflicts = census._worlds(cls.section)
        cls.history = cls.ledger["histories"][0]
        cls.first = cls.worlds[92].segments[-1]
        census._first_ledger(cls.cases, cls.ledger, cls.spans, cls.directed, cls.layout,
                             cls.publication, cls.first)

    @classmethod
    def check_public_pins(cls, raw):
        shortest, original_size, _ = next(pin for pin in census._PINS if pin[1] == 919)
        # Change one small blob. Both calls stop before decoding cases.
        for data, rule in ((raw[shortest][:-1], "blobSize"), (b"a" * original_size, "blobDigest")):
            actual = census.inspect({**raw, shortest: data})
            expected_position = next(i for i, pin in enumerate(census._PINS) if pin[0] == shortest)
            if actual != census.Invalid(rule, position=expected_position):
                raise AssertionError(actual)

    def test_census_totals_and_conflicts_remain_distinct(self):
        self.assertEqual(sum(spec[1] for spec in census._FAMILIES), 60213)
        self.assertEqual(len(self.worlds), 232)
        self.assertEqual(sum(len(w.segments[-1].steps) for w in self.worlds), 3900)
        self.assertEqual(sum(len(w.segments) - 1 for w in self.worlds), 168)
        self.assertEqual(sum(len(w.segments) for w in self.worlds), 400)
        self.assertEqual(sum(len(s.steps) for w in self.worlds for s in w.segments), 6764)
        self.assertEqual(Counter(len(w.segments) for w in self.worlds), {1: 128, 2: 40, 3: 64})
        coordinates = {w.root.join: w.root.census for w in self.worlds}
        affected = [coordinates[conflict.use.root] for conflict in self.conflicts]
        self.assertEqual(affected, [base + i for base in (1206, 1230, 1322, 1346) for i in range(8)])
        for conflict in self.conflicts:
            self.assertEqual(census._pointer(self.cases, conflict.previous_after.path), 8)
            self.assertEqual(census._pointer(self.cases, conflict.next_before.path), 7)
            self.assertEqual(census._pointer(self.cases, conflict.next_after.path), 7)
        world = self.worlds[1206 - 1130]
        self.assertEqual(tuple(s.case.census for s in world.segments), (1188, 1196, 1206))
        self.assertEqual([len(s.use.path) for s in world.segments], [3, 2, 1])

    def test_every_root_rejects_independent_predecessor_mutations(self):
        direct = 0
        for n, c in self.coordinates.items():
            with self.subTest(census=n):
                original = self.section["joins"][c.case.join]["predecessorJoins"]
                parent = self.coordinates[c.parent].case.join if c.parent is not None else None
                census._check_predecessor(c, original, parent)
                direct += bool(original)
                use = census.Use(c.case.join, (c.case.join,))
                mutations = [[c.case.join], ["dangling"], [self.coordinates[1222].case.join]]
                if parent is not None:
                    mutations.extend(([], [parent, parent], [parent, c.case.join]))
                    grandparent = self.coordinates[c.parent].parent
                    if grandparent is not None:
                        mutations.append([self.coordinates[grandparent].case.join])
                for altered in mutations:
                    self.rejects("predecessor", census._check_predecessor, c, altered, parent,
                                 use=use, census_index=n)
        self.assertEqual(direct, 104)

    def test_compensating_case_and_coverage_edits_reject(self):
        rows = self.section["cases"]
        coverage = self.section["coverage"]
        for n in (1130, 1196, 1205, 1222, 1361):
            for sibling in (n - 1, n + 1):
                row = rows[n]
                altered_rows = list(rows)
                altered_ids = list(coverage["orderedIds"])
                altered_rows[n] = [rows[sibling][0], *row[1:]]
                altered_ids[n] = rows[sibling][0]
                altered = {**self.section, "cases": altered_rows,
                           "coverage": {**coverage, "orderedIds": altered_ids}}
                self.rejects("axisId", census._ceremony_axes, altered, self.coordinates,
                             census_index=n)

    def test_every_root_rejects_row_edits_and_compensating_tuple_edits(self):
        fields = ((1, "refs", []), (3, "setup", False), (5, "factors", []))
        for n, c in self.coordinates.items():
            section = self.section
            segment = self.worlds[n - 1130].segments[-1]
            use = segment.use
            row = section["cases"][n]
            for index, field, replacement in fields:
                with self.subTest(census=n, field=field):
                    copy = list(row)
                    copy[index] = replacement
                    rows = list(section["cases"])
                    rows[n] = copy
                    self.rejects("caseField", census._segment, {**section, "cases": rows},
                                 c, segment.parent, use, use=use, census_index=n, field=field)
            for index, field, replacement, rule in (
                (7, "before", [n, "after"], "snapshotSide"),
                (8, "after", [n, "before"], "snapshotSide"),
                (9, None, "debt", "cleanup"),
                (10, "followup", "debtBlockedThenHealthy", "caseField"),
                (11, None, [c.case.join, list(reversed(row[11][1]))], "caseLinks"),
            ):
                with self.subTest(census=n, field=field, column=index):
                    rows = list(section["cases"])
                    mutant = list(row)
                    mutant[index] = replacement
                    rows[n] = mutant
                    self.rejects(rule, census._segment, {**section, "cases": rows},
                                 c, segment.parent, use, use=use, census_index=n, field=field)
            inputs = section["inputs"]
            index = inputs["indexByCase"][n]
            original = inputs["entries"][index]
            join = section["joins"][c.case.join]
            for field in original["variant"]:
                with self.subTest(census=n, tuple_field=field):
                    variant = {**original["variant"], field: None}
                    entries = list(inputs["entries"])
                    entries[index] = {**original, "variant": variant}
                    joins = {**section["joins"], c.case.join: {**join, "tuple": variant}}
                    modified = {**section, "inputs": {**inputs, "entries": entries}, "joins": joins}
                    self.rejects("tupleField", census._segment, modified, c, segment.parent, use,
                                 use=use, census_index=n, field=field)

    def test_every_occurrence_rejects_step_edits_in_its_own_use(self):
        step_rows = self.section["tables"]["stepRows"]
        for world in self.worlds:
            for segment in world.segments:
                n = segment.case.census
                c = self.coordinates[n]
                use = segment.use
                index = step_rows["indexByCase"][n]
                steps = step_rows["entries"][index]
                refs = self.section["joins"][segment.case.join]["cutRefs"]
                first = segment.steps[0]
                args = (use, index, first.input, segment.steps[-1].expectation)
                for i, row in enumerate(steps):
                    with self.subTest(root=world.root.census, census=n, position=i):
                        edits = (
                            (0, "actor", "unknown"), (1, "cut", "unknown"),
                            (2, "arrivalOrdinal", -1), (3, "releaseOrdinal", True),
                            (4, "inputRef", n - 1), (5, "faultLabel", "none"),
                            (6, "faultOccurrence", 0), (7, "offered", "refused"),
                            (8, "expectationRef", n if i < len(steps) - 1 else {"open": "reachability"}),
                        )
                        for column, field, replacement in edits:
                            changed = list(row)
                            changed[column] = replacement
                            altered = [*steps[:i], changed, *steps[i + 1:]]
                            paired_refs = refs
                            if column in (0, 1):
                                actor, cut = changed[:2]
                                paired = [actor, cut, i, c.case.join + "/" + actor + "/" + cut]
                                paired_refs = [*refs[:i], paired, *refs[i + 1:]]
                            self.rejects("offerField", census._check_offers, c, altered, paired_refs,
                                         *args, position=i, field=field, use=use, census_index=n)
                        bad_ref = [*refs[i][:3], "elsewhere"]
                        self.rejects("cutRef", census._check_offers, c, steps,
                                     [*refs[:i], bad_ref, *refs[i+1:]], *args,
                                     position=i, use=use, census_index=n)
                        deleted = [*steps[:i], *steps[i+1:]]
                        if i == len(steps) - 1:
                            self.rejects("missingOffer", census._check_offers, c, deleted, refs,
                                         *args, position=i, use=use, census_index=n)
                        else:
                            next_field = next(field for field, actual, expected in
                                              zip(("actor", "cut", "arrivalOrdinal"), steps[i+1], row)
                                              if actual != expected)
                            self.rejects("offerField", census._check_offers, c, deleted, refs,
                                         *args, position=i, field=next_field, use=use, census_index=n)
                        duplicated = [*steps[:i], row, *steps[i:]]
                        if i == len(steps) - 1:
                            self.rejects("extraOffer", census._check_offers, c, duplicated, refs,
                                         *args, position=i+1, use=use, census_index=n)
                        else:
                            next_field = next(field for field, actual, expected in
                                              zip(("actor", "cut", "arrivalOrdinal"), row, steps[i+1])
                                              if actual != expected)
                            self.rejects("offerField", census._check_offers, c, duplicated, refs,
                                         *args, position=i+1, field=next_field, use=use, census_index=n)
                self.assertEqual(census._check_offers(c, steps, refs, *args), segment.steps)

    def test_chronology_suppression_is_structural_drift(self):
        section = self.section
        tables = section["tables"]
        world = self.worlds[1206 - 1130]
        snapshots = tables["snapshots"]
        entries = list(snapshots["entries"])
        original = entries[21]
        entries[21] = {side: {**original[side], "tracked": {**original[side]["tracked"], "counterK": 8}}
                       for side in ("before", "after")}
        altered = {**section, "tables": {**tables, "snapshots": {**snapshots, "entries": entries}}}
        self.rejects("chronologySites", census._chronology, altered, world, self.coordinates[1206],
                     census_index=1206, use=world.segments[-1].use)
        self.assertEqual(census._chronology(section, world, self.coordinates[1206]), self.conflicts[0])

    def test_first_ledger_rejects_all_thirteen_receiving_cut_mutations(self):
        original = self.history["cuts"]
        use = self.first.use

        def reject(i, field, replacement):
            cuts = list(original)
            cuts[i] = {**cuts[i], field: replacement}
            self.rejects("ledgerCut", census._ledger_cuts, {**self.history, "cuts": cuts},
                         self.first, self.spans, self.directed, position=i, field=field, use=use)

        def insert(i, record, field):
            cuts = [*original[:i], {**record, "sequence": i}, *original[i:]]
            self.rejects("ledgerCut", census._ledger_cuts, {**self.history, "cuts": cuts},
                         self.first, self.spans, self.directed, position=i, field=field, use=use)

        missing = [*original[:3], *original[4:]]
        self.rejects("ledgerCut", census._ledger_cuts, {**self.history, "cuts": missing},
                     self.first, self.spans, self.directed, position=3, field="sequence", use=use)
        insert(6, original[5], "local")
        early = [*original[:6], {**original[7], "sequence": 6}, original[6], *original[8:]]
        self.rejects("ledgerCut", census._ledger_cuts, {**self.history, "cuts": early},
                     self.first, self.spans, self.directed, position=6, field="local", use=use)
        insert(8, {**original[7], "local": {**original[7]["local"], "cut": "idle"}}, "local")
        head_expected = list(original[2]["expected"])
        head_expected[10] = {"Fact": {**head_expected[10]["Fact"],
                                      "value": {"Known": {"Id": "route_refused"}}}}
        reject(2, "expected", head_expected)
        reject(4, "consumes", [])
        reject(10, "consumes", original[10]["consumes"] * 2)
        reject(4, "key", {**original[4]["key"], "generation": {"Known": "2"}})
        groups = list(original[7]["anchors"])
        group = groups[4]
        ref, *rest = group["refs"]
        groups[4] = {**group, "refs": [{"Directed": {**ref["Directed"], "relation": "Exact"}}, *rest]}
        reject(7, "anchors", groups)
        reject(8, "key", {**original[8]["key"], "frame": {"Known": "wrongFrame"}})
        reject(8, "key", {**original[8]["key"], "end": {"Known": "1"}})
        reject(9, "expected", original[9]["expected"][:1])
        reject(13, "consumes", [{"history": use.root, "port": "disposition", "sequence": 10}])
        census._ledger_cuts(self.history, self.first, self.spans, self.directed)

    def test_partner_sites_and_anchor_gaps_are_ordered(self):
        partners = self.history["partners"]
        for i, entry in enumerate(partners):
            with self.subTest(partner=i):
                local = entry["local"]
                replacement = {**entry, "local": {**local, "position": local["position"] + 1}}
                altered = {**self.history, "partners": [*partners[:i], replacement, *partners[i+1:]]}
                self.rejects("partner", census._partners, self.cases, self.publication, altered,
                             self.first.use, position=i, use=self.first.use)
        original = self.history["cuts"]
        changed = {**original[13], "gaps": [x for x in original[13]["gaps"] if x != "receiptInput"]}
        altered = {**self.history, "cuts": [*original[:13], changed]}
        self.rejects("ledgerCut", census._ledger_cuts, altered, self.first, self.spans, self.directed,
                     position=13, field="gaps", use=self.first.use)

    def test_retry_and_release_findings_keep_distinct_producers_open(self):
        retry = self.worlds[1205 - 1130].segments[-1]
        self.assertEqual(retry.steps[19].local.cut, "continuationLoan")
        self.assertEqual(retry.steps[20].offered, "refuseAfterLoss")
        self.assertEqual(retry.steps[23].offered, "busy")
        self.assertEqual(retry.steps[26].offered, "deleteHashA")
        self.assertEqual(retry.steps[27].local.cut, "consumeCleanupResult")
        retry_gaps = {gap.position: gap.obligation for gap in retry.gaps if gap.position in (19, 20, 26)}
        self.assertEqual(retry_gaps, {
            19: "pendingConsumptionCollectionPollAndFreshLoan",
            20: "winningLossAndUnwind",
            26: "retryOwnerAndDifferentPartnerOrder",
        })
        failed = self.worlds[1203 - 1130].segments[-1]
        self.assertEqual(failed.steps[17].offered, "failure")
        self.assertEqual(failed.steps[18].offered, "Aborted")
        self.assertEqual(failed.steps[23].offered, "validated")
        self.assertEqual(failed.steps[24].local.cut, "subsequentRefusal")
        self.assertIn("independentRefusalProducer", {gap.obligation for gap in failed.gaps})
        world = self.worlds[1196 - 1130]
        segment = world.segments[-1]
        c = self.coordinates[1196]
        steps = self.section["tables"]["stepRows"]["entries"][1196]
        refs = self.section["joins"][segment.case.join]["cutRefs"]
        for i, j, first_field in ((8, 12, "cut"), (9, 13, "cut"), (6, 15, "actor")):
            moved = list(steps)
            moved[i], moved[j] = moved[j], moved[i]
            self.rejects("offerField", census._check_offers, c, moved, refs, segment.use, 1196,
                         segment.steps[0].input, segment.steps[-1].expectation, position=i,
                         field=first_field, use=segment.use, census_index=1196)

    def test_gap_claim_cannot_change_site_or_authority(self):
        gaps = self.ledger["gaps"]
        for i in (0, 9, 17, 22):
            with self.subTest(gap=i):
                gap = gaps[i]
                altered = {**gap, "at": {**gap["at"], "path": "/"}}
                proposal = {**self.ledger, "gaps": [*gaps[:i], altered, *gaps[i+1:]]}
                self.rejects("ledgerGap", census._ledger_gaps, self.cases, proposal, self.spans,
                             self.directed, self.first.use, position=i, use=self.first.use)

    def test_directed_rows_cannot_splice_over_selector_refusals(self):
        source = self.directed["S"]
        vector = source["vectors"]["missingFetch_run"]
        edited = list(vector)
        edited[12], edited[13] = edited[13], edited[12]
        candidate = {**self.directed, "S": {
            **source, "vectors": {**source["vectors"], "missingFetch_run": edited},
        }}
        self.rejects("directedSelectorFacts", census._directed_facts, candidate, self.layout)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--blobs", metavar="DIR", help="run controls on the reviewed inventory")
    mode.add_argument("--pristine", metavar="DIR", help="run public inspect without structural overlays")
    mode.add_argument("--list-pins", action="store_true", help="describe the input manifest")
    args, options = parser.parse_known_args()
    if args.list_pins:
        try:
            census._validate_pin_format()
        except census._Mismatch as failure:
            parser.error(str(failure.diagnostic))
        print(json.dumps([
            {"file": f"{i:02}.blob", "path": version.path, "revision": version.revision,
             "size": size, "sha256": digest}
            for i, (version, size, digest) in enumerate(census._PINS)
        ], sort_keys=True))
        raise SystemExit(0)
    if args.pristine is not None:
        result = census.inspect(_read_blobs(args.pristine))
        print(json.dumps({"result": "Invalid", "rule": result.rule, "family": result.family,
                          "census": result.census, "position": result.position, "field": result.field},
                         sort_keys=True))
        raise SystemExit(1)
    PinnedControls.directory = args.blobs
    unittest.main(argv=[__file__, *options])
