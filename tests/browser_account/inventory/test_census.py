"""Standard library controls for the offline static comparison.

With --blobs DIR, the coordinator supplies immutable numbered blobs in
the order printed by --list-pins. With --pristine DIR, report the public
census summary.
The harness never locates or exports Git objects.
"""

from collections import Counter
import argparse
from dataclasses import FrozenInstanceError, fields, replace
import hashlib
import io
import json
import os
import re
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
            try:
                blob_fd = os.open(f"{i:02}.blob", flags, dir_fd=fd)
            except FileNotFoundError:
                raise census._Mismatch(census.Invalid("missingBlob", position=i)) from None
            with os.fdopen(blob_fd, "rb") as file:
                info = os.fstat(file.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size != size:
                    raise census._Mismatch(census.Invalid("blobSize", position=i))
                blobs[version] = file.read(size + 1)
    finally:
        os.close(fd)
    return blobs


def _pristine(directory):
    """Report the public census totals and references in one JSON object."""
    try:
        result = census.inspect(_read_blobs(directory))
    except census._Mismatch as failure:
        result = failure.diagnostic
    except OSError:
        result = census.Invalid("blobMap")
    except MemoryError:
        result = census.Invalid("exhausted")
    if isinstance(result, census.Invalid):
        report = {"result": "Invalid", "rule": result.rule, "family": result.family,
                  "census": result.census, "position": result.position, "field": result.field}
        status = 1
    else:
        report = {
            "result": "Open",
            "worlds": len(result.worlds),
            "idsByFamily": result.idsByFamily,
            "local": result.local,
            "direct": result.direct,
            "expanded": result.expanded,
            "firstLedger": {"path": result.firstLedger.path, "revision": result.firstLedger.revision},
            "outstanding": result.outstanding,
        }
        status = 0
    print(json.dumps(report, sort_keys=True))
    return status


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

    def test_cases_and_joins_reject_the_layout_token_in_public_comparison(self):
        token = b'{"historicalReferences":{"verificationElapsedSeconds":180.885}}\n'
        for version in (census._CASES, census._JOINS):
            # Supply only the pinned versions reached before the numeric check.
            cases = b"{}\n"
            raw = {census._CASES: cases, version: token}
            pins = tuple((site, len(data), hashlib.sha256(data).hexdigest())
                         for site, data in raw.items())
            families = () if version == census._JOINS else census._FAMILIES
            with self.subTest(version=version), patch.object(census, "_PINS", pins), \
                    patch.object(census, "_FAMILIES", families):
                self.assertEqual(census.inspect(raw), census.Invalid("number"))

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

    def test_public_inspection_handles_decoder_exception_and_interruption(self):
        raw = b"{}\n"
        pin = (census._CASES, len(raw), hashlib.sha256(raw).hexdigest())
        blobs = {census._CASES: raw}
        with patch.object(census, "_PINS", (pin,)):
            with patch.object(census, "_decode", side_effect=RuntimeError("private detail")) as decode:
                self.assertEqual(census.inspect(blobs), census.Invalid("schema"))
                decode.assert_called_once_with(raw)
            with patch.object(census, "_decode", side_effect=KeyboardInterrupt):
                with self.assertRaises(KeyboardInterrupt):
                    census.inspect(blobs)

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

    def test_authority_pin_slots_preserve_distinct_historical_versions(self):
        pins = census._PINS
        self.assertEqual(len(pins), 41)
        self.assertEqual(len({version for version, _, _ in pins}), 41)
        self.assertEqual(pins[33][0], census._JOINS)
        self.assertEqual(pins[34][0], census._CENSUS_ADDENDUM)
        self.assertEqual(pins[35][0], census._CENSUS_PLAN)
        self.assertEqual(pins[34][0].path, pins[35][0].path)
        for first, second in ((9, 17), (10, 19), (12, 15), (15, 18)):
            with self.subTest(first=first, second=second):
                self.assertEqual(pins[first][0].path, pins[second][0].path)
                self.assertNotEqual(pins[first][0].revision, pins[second][0].revision)
                self.assertEqual(pins[first][1:], pins[second][1:])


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
        cls.directed_raw = raw[census._ADVERSARIAL]
        cls.layout_raw = raw[census._MODEL_LAYOUT]
        directed = census._decode_directed(cls.directed_raw)
        layout = census._decode_layout(cls.layout_raw)
        cls.directed, cls.directed_history = directed.tree, directed.history
        cls.layout, cls.layout_history = layout.tree, layout.history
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

    def test_snapshot_failures_keep_direct_and_inherited_occurrence_diagnostics(self):
        section = self.section
        tables = section["tables"]
        snapshots = tables["snapshots"]
        n = 1188
        index = snapshots["indexByCase"][n]
        pair = snapshots["entries"][index]

        def with_snapshots(**changes):
            return {**section, "tables": {**tables, "snapshots": {**snapshots, **changes}}}

        def with_pair(replacement):
            entries = list(snapshots["entries"])
            entries[index] = replacement
            return with_snapshots(entries=entries)

        choices = list(snapshots["indexByCase"])
        choices[n] = len(snapshots["entries"])
        mutations = [
            ("tableTag", "snapshots", with_snapshots(table="setups")),
            ("tableCount", "snapshots", with_snapshots(entries=snapshots["entries"][:-1])),
            ("entryIndex", "snapshots", with_snapshots(indexByCase=choices)),
            ("snapshotPair", "before", with_pair({"before": pair["before"]})),
        ]
        for column, side, other_side in ((7, "before", "after"), (8, "after", "before")):
            rows = list(section["cases"])
            row = list(rows[n])
            row[column] = [n, other_side]
            rows[n] = row
            mutations.append(("snapshotSide", side, {**section, "cases": rows}))
            mutations.append(("snapshotOpen", side, with_pair({
                **pair, side: {**pair[side], "fullDurableAndVolatile": {"open": "baselineCounts"}},
            })))

        for path in ((1188,), (1196, 1188), (1206, 1196, 1188)):
            joins = tuple(self.coordinates[number].case.join for number in path)
            expected_use = census.Use(joins[0], joins)
            world = self.worlds[path[0] - 1130]
            segment = world.segments[0]
            self.assertEqual(segment.case.census, n)
            self.assertEqual(segment.use, expected_use)
            args = (self.coordinates[n], segment.parent, segment.use)
            self.assertEqual(census._segment(section, *args), segment)
            for rule, field, altered in mutations:
                with self.subTest(path=path, rule=rule, field=field):
                    report = self.rejects(rule, census._segment, altered, *args,
                                          use=expected_use, census_index=n, field=field)
                    self.assertEqual(report.family, census._CEREMONY)

    def test_offer_cut_obligations_and_first_ledger_gaps_are_independent(self):
        launch = self.first.steps[0]
        occurrence_name = "emptyLaunchReadyAndAnnouncement"
        self.assertIn(occurrence_name, {gap.obligation for gap in launch.obligations})

        cuts = self.history["cuts"]
        self.assertIn("launchWitness", cuts[0]["gaps"])
        census._ledger_cuts(self.history, self.first, self.spans, self.directed)
        changed = {**cuts[0], "gaps": [
            occurrence_name if gap == "launchWitness" else gap for gap in cuts[0]["gaps"]
        ]}
        altered = {**self.history, "cuts": [changed, *cuts[1:]]}
        self.rejects("ledgerCut", census._ledger_cuts, altered, self.first, self.spans,
                     self.directed, position=0, field="gaps", use=self.first.use)

    def test_offer_obligations_cover_each_position_and_inherited_use(self):
        total = 0
        related = set()
        for world in self.worlds:
            for segment in world.segments:
                positional = tuple(gap for gap in segment.gaps if gap.position is not None)
                self.assertEqual(positional, tuple(gap for step in segment.steps for gap in step.obligations))
                segment_sites = {gap.at for gap in segment.gaps if gap.position is None}
                self.assertTrue(segment_sites.issuperset((
                    *segment.setup, segment.before, segment.after, *segment.cleanup, *segment.followup,
                )))
                for i, step in enumerate(segment.steps):
                    self.assertEqual(step.local.position, i)
                    self.assertIs(step.use, segment.use)
                    self.assertIs(type(step.obligations), tuple)
                    for gap in step.obligations:
                        self.assertIs(gap.use, step.use)
                        self.assertEqual(gap.position, i)
                        self.assertIs(type(gap.related), tuple)
                        related.update(gap.related)
                    self.assertEqual(step.obligations[0], census.GapAt(
                        segment.use, step.fault, i, "MissingHook", "productionBarrierAndFaultOccurrence",
                        census.Span(census.Version(census._SSN, census._MODEL_CONTRACT), 760, 769),
                        (step.cut_ref,),
                    ))
                    total += 1
        self.assertEqual(total, 6764)
        for site in sorted(related, key=lambda site: (site.version.path, site.path)):
            tree = {census._CASES: self.cases, census._ADVERSARIAL: self.directed}[site.version]
            with self.subTest(site=site.path):
                census._pointer(tree, site.path)

        local = self.worlds[1188 - 1130].segments[0].steps[4]
        parent = self.worlds[1196 - 1130].segments[0].steps[4]
        grandparent = self.worlds[1206 - 1130].segments[0].steps[4]
        self.assertEqual(local.local, parent.local)
        self.assertEqual(local.local, grandparent.local)
        self.assertEqual([len(step.use.path) for step in (local, parent, grandparent)], [1, 2, 3])
        self.assertEqual(len({step.obligations[0] for step in (local, parent, grandparent)}), 3)
        self.assertIsNot(local.obligations, parent.obligations)
        self.assertIsNot(parent.obligations, grandparent.obligations)
        with self.assertRaises(FrozenInstanceError):
            grandparent.obligations = ()
        with self.assertRaises(FrozenInstanceError):
            grandparent.obligations[0].position = 0

    def test_offer_obligations_identify_early_producers_and_parent_receipts(self):
        options, finish, status = self.worlds[1206 - 1130].segments
        expected = {
            0: "emptyLaunchReadyAndAnnouncement",
            1: "validatedOptionsPromptCallbackAndNewFinishRequest",
            2: "exactOriginMetadataAndCookieAdmission",
            3: "exactBodyAndFrameBoundary",
            4: "parkSubmitTakeAndRealLease",
            5: "uniqueLoanConsumption",
            6: "singleTakeBeforeVerification",
            7: "originalCredentialBytesAndExactSubject",
            8: "separateCredentialCommitProposal",
            9: "freshUnderLockCredentialRecheckAndCommit",
            10: "actualCredentialCommitResultOnce",
            11: "matchingSlotReservationAndCleanupCredit",
            12: "separateExactHashInsertProposal",
            13: "confirmedInsertionOfSameHash",
            14: "actualExactHashInsertResultOnce",
            15: "checkedStagingOfImmutableOwnedFrame",
        }
        for position, name in expected.items():
            with self.subTest(position=position, obligation=name):
                self.assertIn(name, {gap.obligation for gap in finish.steps[position].obligations})
        for child, parent, name, position in (
            (finish, options, "validatedOptionsPromptCallbackAndNewFinishRequest", 13),
            (status, finish, "validatedFinishCookieTransportAndDistinctLaterIntent", 21),
        ):
            gap = next(g for g in child.steps[1].obligations if g.obligation == name)
            self.assertEqual(gap.kind, "Unresolved")
            self.assertEqual(gap.related[1], parent.steps[position].cut_ref)
            self.assertEqual(gap.at, child.steps[1].local.pointer)
            self.assertEqual(gap.use, child.use)

        for root, suffix in (
            (1130, "cookie/registerOptions/localhost/absent"), (1188, "loginSchema/emptyObject"),
            (1138, "cookie/registerFinish/localhost/absent"), (1196, "cookie/loginFinish/localhost/absent"),
            (1148, "cookie/status/absent/canonicalAlone"), (1156, "cookie/status/absent/validUnmapped"),
            (1222, "cookie/status/absent/absent"), (1172, "cookie/logout/localhost/canonicalAlone"),
            (1180, "cookie/logout/localhost/absent"),
        ):
            with self.subTest(root=root):
                step = self.worlds[root - 1130].segments[-1].steps[2]
                gap = next(g for g in step.obligations if g.obligation == "exactOriginMetadataAndCookieAdmission")
                head_step = gap.related[0].path
                self.assertTrue(head_step.endswith("/6/0"))
                self.assertEqual(census._pointer(self.cases, head_step[:-4] + "/0"), "head_matrix/" + suffix)

    def test_offer_obligations_distinguish_retry_release_and_receipt_positions(self):
        for first in (1146, 1204, 1262, 1320):
            for root, delta in ((first, 0), (first + 1, 4)):
                segment = self.worlds[root - 1130].segments[-1]
                with self.subTest(root=root):
                    for position, name in (
                        (16 + delta, "winningLossAndUnwind"),
                        (19 + delta, "busyDeleteZeroRemovalsAtPinnedDb"),
                        (20 + delta, "retainOnlyExactHashDebtAfterBusy"),
                        (21 + delta, "blockIssuanceUntilDebtClears"),
                        (22 + delta, "custodyReturnsAndCollectsBeforeRetryWithDifferentHash"),
                        (22 + delta, "installedHandbackAndReceiptBeforeRetirement"),
                        (23 + delta, "consumeRetryResultOnceAndConfirmDebtEmpty"),
                        (24 + delta, "distinctFinalSettlementAfterCollection"),
                    ):
                        self.assertIn(name, {gap.obligation for gap in segment.steps[position].obligations})
        resumed = self.worlds[1205 - 1130].segments[-1]
        for position, name in (
            (16, "actualHeaderByteAtZeroToOne"), (17, "successfulUnlockBeforePending"),
            (18, "pendingResultConsumptionBeforeHandback"), (19, "pollUnlockedThenFreshSubmitAndTake"),
        ):
            self.assertIn(name, {gap.obligation for gap in resumed.steps[position].obligations})
        owner_loss = next(g for g in resumed.steps[20].obligations
                          if g.obligation == "ownerLossPublicationSides")
        self.assertEqual(owner_loss.related, tuple(census.Site(
            census._CASES, f"/publication_matrix/tables/steps/{i}") for i in (7190, 7177)))

        for root, position, name in (
            (1199, 18, "serverPromotionSeparateFromClientAcceptance"),
            (1201, 21, "delayedReceiptHasNoFinalVerdict"),
            (1202, 21, "invalidateCurrentIntentBeforeCancelledReceipt"),
            (1202, 22, "cancelledReceiptMatchesPriorInvalidationOfSameIntent"),
            (1203, 17, "failedReleaseReferenceHasNoClientReceipt"),
            (1203, 18, "actualPublicationResultConsumedOnce"),
            (1203, 23, "validatedReceiptIndependentOfServerAbort"),
            (1203, 24, "independentRefusalProducer"),
            (1203, 24, "clearUnusableStateOnIndependentRefusal"),
        ):
            with self.subTest(root=root, position=position):
                step = self.worlds[root - 1130].segments[-1].steps[position]
                self.assertIn(name, {gap.obligation for gap in step.obligations})

    def test_offer_obligations_keep_each_counter_conflict_at_the_child_boundary(self):
        affected = {base + delta for base in (1206, 1230, 1322, 1346) for delta in range(8)}
        for world in self.worlds:
            child = world.segments[-1]
            gaps = [gap for segment in world.segments for gap in segment.gaps if gap.kind == "Chronology"]
            with self.subTest(root=child.case.census):
                if child.case.census not in affected:
                    self.assertEqual(gaps, [])
                    continue
                [gap] = gaps
                previous = world.segments[-2]
                field = "/tracked/counterK"
                self.assertEqual(gap, census.GapAt(
                    child.use, census.Site(census._CASES, child.before.path + field), None,
                    "Chronology", "counterKConflict", census.Span(census._CENSUS_PLAN, 249, 254),
                    (census.Site(census._CASES, previous.after.path + field),
                     census.Site(census._CASES, child.after.path + field)),
                ))
                self.assertEqual([census._pointer(self.cases, site.path)
                                  for site in (gap.related[0], gap.at, gap.related[1])], [8, 7, 7])

    def _reviewed_occurrences(self):
        # Join-plan 115–151 gives the four cells, eight route blocks and
        # two predecessor edges. Build expected paths without census._coordinates.
        cases = {}
        paths = {}
        suffixes = (
            "complete", "firstLoss", "resumedLoss", "receiptLost", "receiptTruncated",
            "receiptDelayed", "receiptCancelled", "releaseFailedFull",
            "firstLossCleanupRetry", "resumedLossCleanupRetry",
        )
        family = "ceremony_matrix"
        for base, algorithm, kind, options, finish in (
            (1130, "ES256", "register", "registerOptions", "enrollFinish"),
            (1188, "ES256", "login", "loginOptions", "loginFinish"),
            (1246, "Ed25519", "register", "registerOptions", "enrollFinish"),
            (1304, "Ed25519", "login", "loginOptions", "loginFinish"),
        ):
            for offset, route, variant, ancestors in (
                (0, options, "new", ()), (8, finish, "new", (base,)),
                (18, "mappedStatus", "mapped", (base + 8, base)),
                (26, "signedOut", "unmapped", ()), (34, "signedOut", "absent", ()),
                (42, "logoutAck", "mapped", (base + 8, base)),
                (50, "logoutAck", "absent", ()),
            ):
                for i, suffix in enumerate(suffixes if offset == 8 else suffixes[:8]):
                    n = base + offset + i
                    cases[n] = census.Case(
                        f"{family}/joined/{algorithm}/{kind}/{route}/{variant}/{suffix}", n,
                        f"join/{family}/{route}/{algorithm}/{kind}/{variant}/{suffix}",
                    )
                    paths[n] = (n, *ancestors)

        self.assertEqual(len(self.worlds), 232)
        for root, path in paths.items():
            world = self.worlds[root - 1130]
            self.assertEqual(world.root, cases[root])
            self.assertEqual(len(world.segments), len(path))
            for depth in range(len(path) - 1, -1, -1):
                n = path[depth]
                joins = tuple(cases[i].join for i in path[:depth + 1])
                use = census.Use(cases[root].join, joins)
                segment = world.segments[len(path) - 1 - depth]
                self.assertEqual(segment.case, cases[n])
                self.assertEqual(segment.use, use)
                self.assertEqual(segment.parent,
                                 cases[path[depth + 1]].join if depth + 1 < len(path) else None)
                yield path, depth, segment, use

    def _rejects_ceremony(self, rule, call, *args, use=None, **site):
        diagnostic = self.rejects(rule, call, *args, use=use, **site)
        self.assertEqual(diagnostic.family, "ceremony_matrix")
        self.assertEqual(diagnostic.use, use)

    def test_each_root_rejects_id_and_coverage_edits_at_the_axis(self):
        rows = self.section["cases"]
        ids = self.section["coverage"]["orderedIds"]
        for path, depth, segment, _ in self._reviewed_occurrences():
            if depth:
                continue
            n = path[0]
            row = rows[n]
            expected_id = segment.case.id
            with self.subTest(census=n):
                # Leave the duplicate's source row in place. For a transpose
                # the first changed row is n and n+1 carries its original ID.
                neighbor = n + 1
                census._check_axis_ids(row, ids[n], expected_id, n)
                census._check_axis_ids(rows[neighbor], ids[neighbor], ids[neighbor], neighbor)
                for changed in (row[1:], [], [rows[n - 1][0], *row[1:]],
                                [expected_id + "/renamed", *row[1:]]):
                    self._rejects_ceremony(
                        "axisId", census._check_axis_ids, changed,
                        ids[n], expected_id, n, census_index=n
                    )
                for replacement in (None, ids[n - 1], expected_id + "/renamed", ids[neighbor]):
                    self._rejects_ceremony(
                        "coverageId", census._check_axis_ids, row, replacement,
                        expected_id, n, census_index=n
                    )
                self._rejects_ceremony(
                    "axisId", census._check_axis_ids, [ids[n - 1], *row[1:]],
                    ids[n - 1], expected_id, n, census_index=n
                )
                # Removing a row shifts the next pair into n. Inserting a
                # duplicate keeps n valid and fails at the first shifted row.
                self._rejects_ceremony(
                    "axisId", census._check_axis_ids, rows[neighbor], ids[neighbor],
                    expected_id, n, census_index=n
                )
                self._rejects_ceremony(
                    "axisId", census._check_axis_ids, row, ids[n],
                    ids[neighbor], neighbor, census_index=neighbor
                )
                transposed = {n: [ids[neighbor], *row[1:]],
                              neighbor: [expected_id, *rows[neighbor][1:]]}
                self._rejects_ceremony(
                    "axisId", census._check_axis_ids, transposed[n], ids[neighbor],
                    expected_id, n, census_index=n
                )
                self._rejects_ceremony(
                    "axisId", census._check_axis_ids, transposed[neighbor], expected_id,
                    ids[neighbor], neighbor, census_index=neighbor
                )
        # No row comparisons or ID hashing are repeated for the excess check.
        self._rejects_ceremony(
            "axisCensus", census._check_axis_end, rows + rows[-2:], ids, 1476,
            census_index=1476
        )
        self._rejects_ceremony(
            "coverageId", census._check_axis_end, rows, ids + ids[-2:], 1476,
            census_index=1476
        )

    def test_each_occurrence_rejects_citation_link_and_deficit_edits(self):
        section = self.section
        citations = (
            "membership", "externalRows", "commonVocabulary", "acceptance", "commit",
            "wire", "publication", "intent", "lifecycle", "joins", "joins",
        )
        for path, depth, segment, use in self._reviewed_occurrences():
            n = path[depth]
            c = self.coordinates[n]
            row = section["cases"][n]
            links = row[11]
            joint = section["joins"][segment.case.join]
            with self.subTest(root=path[0], census=n):
                self.assertEqual(tuple(row[1]), citations)
                for i, citation in enumerate(citations):
                    for refs in (citations[:i] + citations[i + 1:],
                                 citations[:i] + (citation,) + citations[i:],
                                 citations[:i] + ("foreign",) + citations[i + 1:]):
                        mutant = [row[0], list(refs), *row[2:]]
                        self._rejects_ceremony(
                            "caseField", census._check_case_fields, c, mutant, use,
                            use=use, census_index=n, field="refs"
                        )
                reordered = list(citations)
                reordered[8], reordered[9] = reordered[9], reordered[8]
                self._rejects_ceremony(
                    "caseField", census._check_case_fields, c,
                    [row[0], reordered, *row[2:]], use,
                    use=use, census_index=n, field="refs"
                )

                other = section["cases"][n - 1 if n == 1361 else n + 1]
                projected = [segment.case.join + "/" + model for model in "SHBPV"]
                self.assertEqual(links, [segment.case.join, projected])
                for candidate in ([other[11][0], projected],
                                  [links[0], [projected[1], projected[0], *projected[2:]]],
                                  [links[0], projected + [projected[-1]]]):
                    self._rejects_ceremony(
                        "caseLinks", census._check_segment_join, c, candidate, joint,
                        use, use=use, census_index=n
                    )
                self._rejects_ceremony(
                    "joinBacklink", census._check_segment_join, c, links,
                    {**joint, "case": other[0]}, use, use=use, census_index=n
                )
                self._rejects_ceremony(
                    "projectionEvidence", census._check_segment_join, c, links,
                    {**joint, "projectionEvidence": {"resolved": True}}, use,
                    use=use, census_index=n
                )
                for i in range(len(joint["forbid"])):
                    forbidden = [*joint["forbid"][:i], *joint["forbid"][i + 1:]]
                    self._rejects_ceremony(
                        "forbid", census._check_segment_join, c, links,
                        {**joint, "forbid": forbidden}, use, use=use, census_index=n
                    )
                for model in "SHBPV":
                    mutation = {**joint["projectionRefs"], model: links[0] + "/unbound"}
                    self._rejects_ceremony(
                        "projectionRefs", census._check_segment_join, c, links,
                        {**joint, "projectionRefs": mutation}, use,
                        use=use, census_index=n
                    )
                for key in ("custodyExactCase", "publicationExactCase", "publicationRoute"):
                    mutation = {**joint["crossFamilyRefs"], key: None}
                    self._rejects_ceremony(
                        "crossFamilyRefs", census._check_segment_join, c, links,
                        {**joint, "crossFamilyRefs": mutation}, use,
                        use=use, census_index=n
                    )

                names = ["syntheticOperands", "wireAndDom", "productionAnchors", "reachability"]
                if "/signedOut/" in segment.case.id or segment.case.id.endswith("/receiptDelayed"):
                    names += ["baselineCounts", "branch"]
                names += ["joinedProjections"]
                deficit = section["openItems"]["deficits"][n]
                self.assertEqual(census._check_deficits(c, deficit, use), segment.deficits)
                self.assertEqual([site.path for site in segment.deficits], [
                    f"/ceremony_matrix/openItems/deficits/{n}/1/{i}" for i in range(len(names))
                ])
                self._rejects_ceremony(
                    "deficits", census._check_deficits, c, [other[0], names], use,
                    use=use, census_index=n
                )
                for i, name in enumerate(names):
                    for altered in (names[:i] + names[i + 1:],
                                    names[:i] + [name] + names[i:],
                                    names[:i] + ["resolved"] + names[i + 1:]):
                        self._rejects_ceremony(
                            "deficits", census._check_deficits, c,
                            [segment.case.id, altered], use, use=use, census_index=n
                        )
                transposed = [names[1], names[0], *names[2:]]
                self._rejects_ceremony(
                    "deficits", census._check_deficits, c,
                    [segment.case.id, transposed], use, use=use, census_index=n
                )
                census._check_case_fields(c, row, use)
                census._check_segment_join(c, links, joint, use)

    def test_each_occurrence_rejects_single_and_compensating_tuple_edits(self):
        section = self.section
        keys = (
            "attemptOrdinals ceremonyDeadlineNs ceremonyID challenge connectionIndex credential "
            "frameID generation hash incarnation intent invitationDeadlineNs kind offset "
            "receiptOrdinal requestTicket route sessionDeadlineNs slotIdentity subject"
        ).split()
        for path, depth, segment, use in self._reviewed_occurrences():
            n = path[depth]
            c = self.coordinates[n]
            join = section["joins"][segment.case.join]
            table = section["inputs"]
            input_variant = table["entries"][table["indexByCase"][n]]["variant"]
            joint_variant = join["tuple"]
            self.assertEqual(input_variant.keys(), set(keys))
            self.assertEqual(joint_variant.keys(), set(keys))
            for field in keys:
                with self.subTest(root=path[0], census=n, field=field):
                    mutated_join = {**joint_variant, field: None}
                    mutated_input = {**input_variant, field: None}
                    for actual_join, actual_input in ((mutated_join, input_variant),
                                                      (joint_variant, mutated_input),
                                                      (mutated_join, mutated_input)):
                        self._rejects_ceremony(
                            "tupleField", census._check_variant,
                            c, actual_join, actual_input, use, field=field,
                            use=use, census_index=n
                        )
            census._check_variant(c, joint_variant, input_variant, use)

    def test_each_recursive_use_rejects_substituted_parent_and_backlink(self):
        section = self.section
        inherited = 0
        for path, depth, segment, use in self._reviewed_occurrences():
            if depth == 0:
                continue
            inherited += 1
            n, child = path[depth], path[depth - 1]
            child_row, parent_row = section["cases"][child], section["cases"][n]
            parent = use.path[-1]
            child_join = use.path[-2]
            c = self.coordinates[child]
            own_use = census.Use(child_join, (child_join,))
            join = section["joins"][child_join]
            self.assertEqual(parent_row[11][0], parent)
            sibling = section["cases"][n + 1]
            other_n = 1130 + (n - 1130 + 116) % 232
            other_world = section["cases"][other_n]
            with self.subTest(root=path[0], child=child, parent=n):
                for predecessors in ([], [parent, parent], [sibling[11][0]],
                                     [other_world[11][0]], [use.root], [child_join]):
                    self._rejects_ceremony(
                        "predecessor", census._check_predecessor, c, predecessors,
                        parent, use=own_use, census_index=child
                    )
                # Compensate by moving the parent reference and giving the
                # substituted join the expected parent's case backlink.
                alias_join = other_world[11][0]
                alias_use = census.Use(alias_join, (alias_join,))
                candidates = {
                    child_join: {**join, "predecessorJoins": [alias_join]},
                    alias_join: {**section["joins"][alias_join], "case": parent_row[0]},
                }
                self._rejects_ceremony(
                    "predecessor", census._check_predecessor, c,
                    candidates[child_join]["predecessorJoins"], parent,
                    use=own_use, census_index=child
                )
                self._rejects_ceremony(
                    "joinBacklink", census._check_segment_join,
                    self.coordinates[other_n], other_world[11], candidates[alias_join],
                    alias_use, use=alias_use, census_index=other_n
                )
                census._check_predecessor(c, join["predecessorJoins"], parent)
                census._check_segment_join(c, child_row[11], join, own_use)
        self.assertEqual(inherited, 168)

    def test_each_occurrence_keeps_controls_and_pointers_at_its_own_sites(self):
        section = self.section
        tables = section["tables"]
        first_use = {}
        for path, depth, segment, use in self._reviewed_occurrences():
            n = path[depth]
            c = self.coordinates[n]
            row = section["cases"][n]
            with self.subTest(root=path[0], census=n):
                # The referenced steps stay local. Repeated inherited uses
                # share physical sites and keep separate occurrence records.
                earlier = first_use.setdefault(n, segment)
                if earlier is not segment:
                    self.assertNotEqual(earlier.use, use)
                    self.assertIsNot(earlier.gaps[0], segment.gaps[0])
                    for previous, current in zip(earlier.steps, segment.steps, strict=True):
                        self.assertIsNot(previous, current)
                        self.assertEqual(previous.local, current.local)
                        self.assertNotEqual(previous.use, current.use)
                input_index = section["inputs"]["indexByCase"][n]
                input_path = f"/ceremony_matrix/inputs/entries/{input_index}"
                observation_index = section["expectations"]["indexByCase"][n]
                expectation_path = f"/ceremony_matrix/expectations/entries/{observation_index}"
                seen = Counter()
                for i, offer in enumerate(segment.steps):
                    actor, cut = tables["stepRows"]["entries"][n][i][:2]
                    local = f"/ceremony_matrix/tables/stepRows/entries/{n}/{i}"
                    cut_ref = segment.case.join.replace("/", "~1")
                    self.assertEqual(offer.use, use)
                    self.assertEqual(offer.local, census.Local(
                        segment.case, i, seen[actor, cut], actor, cut,
                        census.Site(census._CASES, local)))
                    seen[actor, cut] += 1
                    self.assertEqual(offer.fault, census.Site(census._CASES, local + "/6"))
                    self.assertEqual(offer.cut_ref, census.Site(
                        census._CASES, f"/ceremony_matrix/joins/{cut_ref}/cutRefs/{i}"))
                    self.assertEqual(offer.input, census.Site(census._CASES, input_path))
                    self.assertEqual(offer.tuple_site,
                                     census.Site(census._CASES, input_path + "/variant"))
                    expected_path = local + "/8" if i < len(segment.steps) - 1 else expectation_path
                    self.assertEqual(offer.expectation, census.Site(census._CASES, expected_path))
                    for gap, site, name in zip(
                        offer.obligations[:3],
                        (offer.fault, offer.cut_ref, offer.expectation),
                        ("productionBarrierAndFaultOccurrence", "perOccurrenceIdentityRefinement",
                         "exactObservationAtItsOwnOccurrence"),
                        strict=True,
                    ):
                        self.assertEqual((gap.use, gap.at, gap.position, gap.obligation),
                                         (use, site, i, name))
                self.assertTrue(all(gap.use == use for gap in segment.gaps))
                first_offer_gap = len(segment.setup) + 1
                offer_gaps = tuple(gap for offer in segment.steps for gap in offer.obligations)
                self.assertEqual(segment.gaps[first_offer_gap:first_offer_gap + len(offer_gaps)],
                                 offer_gaps)

                args = (c, segment.parent, use)
                setup = 13
                if "/registerOptions/" in segment.case.id:
                    setup = 9
                elif "/loginOptions/" in segment.case.id:
                    setup = 10
                elif "/enrollFinish/" in segment.case.id:
                    setup = 0
                elif "/loginFinish/" in segment.case.id:
                    setup = 1
                elif "/mapped/" in segment.case.id:
                    setup = 14 if "/register/" in segment.case.id else 15
                sequences = tables["setupSequences"]
                self.assertEqual(segment.setup[0].path,
                                 f"/ceremony_matrix/tables/setupSequences/{setup}/0")
                mutant = list(sequences)
                mutant[setup] = sequences[setup][1:]
                self._rejects_ceremony(
                    "setupSequence", census._segment,
                    {**section, "tables": {**tables, "setupSequences": mutant}}, *args,
                    use=use, census_index=n
                )
                for column, side, wrong_side in ((7, "before", "after"), (8, "after", "before")):
                    changed = list(row)
                    changed[column] = [n, wrong_side]
                    self._rejects_ceremony(
                        "snapshotSide", census._snapshot, section, changed, column,
                        side, n, use, use=use, census_index=n, field=side
                    )

                cleanup = row[9]
                steps = tables["cleanup"][cleanup]
                self.assertEqual(segment.cleanup[-1].path,
                                 f"/ceremony_matrix/tables/cleanup/{cleanup}/{len(steps) - 1}")
                edited = {**tables["cleanup"], cleanup: [*steps[:-1], "resolved"]}
                self._rejects_ceremony(
                    "cleanup", census._segment,
                    {**section, "tables": {**tables, "cleanup": edited}}, *args,
                    use=use, census_index=n
                )

                key = "freshRegister" if "/register/" in segment.case.id else "freshLogin"
                control = tables["followup"][key]
                self.assertEqual(segment.followup[-1].path, f"/ceremony_matrix/tables/followup/{key}/final")
                ordered = control["ordered"]
                for altered in (ordered[:-1], [ordered[1], ordered[0], *ordered[2:]]):
                    self._rejects_ceremony(
                        "followup", census._check_followup, key,
                        {**control, "ordered": altered}, n, use, use=use, census_index=n
                    )
                final = control["final"]
                for field in final:
                    self._rejects_ceremony(
                        "followup", census._check_followup, key,
                        {**control, "final": {**final, field: None}}, n, use,
                        use=use, census_index=n
                    )
                for name in final["dispatch"]:
                    dispatch = {**final["dispatch"], name: 1 - final["dispatch"][name]}
                    self._rejects_ceremony(
                        "followup", census._check_followup, key,
                        {**control, "final": {**final, "dispatch": dispatch}}, n, use,
                        use=use, census_index=n
                    )
                self.assertEqual(census._check_followup(key, control, n, use), segment.followup)

    def test_each_step_rejects_single_actor_cut_and_reference_edits(self):
        section = self.section
        steps_table = section["tables"]["stepRows"]
        for path, depth, segment, use in self._reviewed_occurrences():
            n = path[depth]
            self.assertEqual(steps_table["indexByCase"][n], n)
            steps = steps_table["entries"][n]
            refs = section["joins"][segment.case.join]["cutRefs"]
            for i, row in enumerate(steps):
                expected = (row[0], row[1], row[7])
                final = i == len(steps) - 1
                with self.subTest(root=path[0], census=n, position=i):
                    for column, field in ((0, "actor"), (1, "cut")):
                        changed = list(row)
                        changed[column] = "unknown"
                        self._rejects_ceremony(
                            "offerField", census._check_offer, segment.case, changed,
                            refs[i], use, i, expected, final,
                            use=use, census_index=n, position=i, field=field
                        )
                    for column, replacement in ((0, "unknown"), (1, "unknown"), (2, True),
                                                (3, segment.case.join + "/elsewhere")):
                        changed_ref = list(refs[i])
                        changed_ref[column] = replacement
                        self._rejects_ceremony(
                            "cutRef", census._check_offer, segment.case, row,
                            changed_ref, use, i, expected, final,
                            use=use, census_index=n, position=i
                        )
                    census._check_offer(segment.case, row, refs[i], use, i, expected, final)

    def test_each_occurrence_rejects_splices_and_trailing_extras(self):
        section = self.section
        table = section["tables"]["stepRows"]
        for path, depth, segment, use in self._reviewed_occurrences():
            n = path[depth]
            c = self.coordinates[n]
            steps = table["entries"][n]
            refs = section["joins"][segment.case.join]["cutRefs"]
            other_n = 1130 + (n - 1130 + 116) % 232
            other_steps = table["entries"][other_n]
            first, second = steps[:2]
            # Independently locate the first excess using the join-plan
            # segments and suffixes, including the two retry variants.
            route, _, suffix = segment.case.id.split("/")[-3:]
            options = route.endswith("Options")
            finish = route.endswith("Finish")
            first_loss = suffix.startswith("firstLoss")
            resumed_loss = suffix.startswith("resumedLoss")
            failed = suffix == "releaseFailedFull"
            abort = first_loss or resumed_loss or failed
            body = 9 if finish else 3 if route == "logoutAck" else 1
            attempts = 1 if first_loss else 5 if resumed_loss else 2
            cleanup = (1 if options else 2 if finish else 0) if abort else 0
            if suffix.endswith("CleanupRetry"):
                cleanup += 4
            excess = 6 + body + 1 + attempts + 1 + cleanup + 3 + int(
                suffix == "receiptCancelled") + int(failed)
            self.assertEqual(len(steps), excess)
            args = (use, n, segment.steps[0].input, segment.steps[-1].expectation)
            with self.subTest(root=path[0], census=n):
                self._rejects_ceremony(
                    "offerField", census._check_offers, c,
                    [second, first, *steps[2:]], [refs[1], refs[0], *refs[2:]], *args,
                    use=use, census_index=n, position=0, field="actor"
                )
                # A stutter has a new ordinal and a matching cut reference
                # yet repeats launch where the request must occur.
                stutter = [*first[:2], 1, 1, *first[4:]]
                stutter_ref = [*refs[0][:2], 1, refs[0][3]]
                self._rejects_ceremony(
                    "offerField", census._check_offers, c,
                    [first, stutter, *steps[1:]], [refs[0], stutter_ref, *refs[1:]], *args,
                    use=use, census_index=n, position=1, field="actor"
                )
                premature = [*first[:7], "refuseAfterLoss", first[8]]
                self._rejects_ceremony(
                    "offerField", census._check_offers, c, [premature, *steps[1:]],
                    refs, *args, use=use, census_index=n, position=0, field="offered"
                )
                # The other algorithm uses the same first actor, cut and
                # ordinals; its first input pointer still identifies its own case.
                self._rejects_ceremony(
                    "offerField", census._check_offers, c, other_steps, refs, *args,
                    use=use, census_index=n, position=0, field="inputRef"
                )
                self._rejects_ceremony(
                    "cutRef", census._check_offers, c, steps, refs[:-1], *args,
                    use=use, census_index=n, position=excess - 1
                )
                for outer_steps, outer_refs in (
                    (steps + steps[-2:], refs), (steps, refs + refs[-2:]),
                    (steps + steps[-2:], refs + refs[-2:]),
                ):
                    self._rejects_ceremony(
                        "extraOffer", census._check_offers, c, outer_steps,
                        outer_refs, *args, use=use, census_index=n, position=excess
                    )

    def test_all_thirty_two_conflicts_reject_suppression_at_each_counter_site(self):
        section = self.section
        tables = section["tables"]
        snapshots = tables["snapshots"]
        for start, child_snapshot in ((1206, 21), (1230, 23), (1322, 21), (1346, 23)):
            for n in range(start, start + 8):
                world = self.worlds[n - 1130]
                c = self.coordinates[n]
                join = section["cases"][n][11][0]
                use = census.Use(join, (join,))
                prefix = "/ceremony_matrix/tables/snapshots/entries/"
                conflict = census._chronology(section, world, c)
                self.assertEqual(conflict.use, use)
                self.assertEqual(conflict.previous_after.path, prefix + "1/after/tracked/counterK")
                self.assertEqual(conflict.next_before.path,
                                 f"{prefix}{child_snapshot}/before/tracked/counterK")
                self.assertEqual(conflict.next_after.path,
                                 f"{prefix}{child_snapshot}/after/tracked/counterK")
                gap = world.segments[-1].gaps[-1]
                self.assertEqual((gap.use, gap.kind, gap.obligation, gap.position),
                                 (use, "Chronology", "counterKConflict", None))
                self.assertEqual(gap.at, conflict.next_before)
                self.assertEqual(gap.related, (conflict.previous_after, conflict.next_after))
                for index, side, value in ((1, "before", 8), (1, "after", 7),
                                           (child_snapshot, "before", 8), (child_snapshot, "after", 8)):
                    with self.subTest(census=n, snapshot=index, side=side):
                        entries = list(snapshots["entries"])
                        pair = entries[index]
                        state = pair[side]
                        entries[index] = {**pair, side: {
                            **state, "tracked": {**state["tracked"], "counterK": value},
                        }}
                        modified = {**section, "tables": {**tables, "snapshots": {
                            **snapshots, "entries": entries,
                        }}}
                        self._rejects_ceremony(
                            "chronologySites", census._chronology, modified, world, c,
                            census_index=n, use=use
                        )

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

    def test_pristine_public_inspection_publishes_the_complete_open_boundary(self):
        blobs = _read_blobs(self.directory)
        decode = census._decode
        inspect = census.inspect
        scratch = []
        inspections = []

        def capture_candidates(raw):
            candidate = decode(raw)
            if raw is blobs[census._CASES]:
                scratch.append(candidate[census._CEREMONY]["cases"][1222])
            elif raw is blobs[census._JOINS]:
                scratch.append(candidate["gaps"][0])
            return candidate

        def capture_inspection(candidate):
            result = inspect(candidate)
            inspections.append(result)
            return result

        with (
            patch(f"{__name__}._read_blobs", return_value=blobs),
            patch.object(census, "inspect", new=capture_inspection),
            patch.object(census, "_decode", side_effect=capture_candidates) as decoder,
            patch("sys.stdout", new_callable=io.StringIO) as output,
        ):
            self.assertEqual(_pristine(self.directory), 0)
        result, = inspections
        self.assertEqual(decoder.call_count, 2)
        self.assertEqual(len(scratch), 2)
        blobs.clear()
        for candidate in scratch:
            candidate.clear()
        self.assertIs(type(result), census.Open)
        self.assertEqual(tuple(field.name for field in fields(result)), (
            "worlds", "idsByFamily", "local", "direct", "expanded", "firstLedger", "outstanding",
        ))
        self.assertEqual(result.idsByFamily, (1476, 4331, 4462, 850, 49094))
        self.assertEqual((result.local, result.direct, result.expanded), (3900, 104, 6764))
        self.assertEqual(result.firstLedger, census.Version(
            "tests/browser_account/inventory/joins.json", "356139ad0b34d6d576c69df296697aaa40feac07",
        ))
        self.assertEqual(tuple(world.root.census for world in result.worlds), tuple(range(1130, 1362)))
        self.assertEqual(result.worlds, self.worlds)
        segments = [segment for world in result.worlds for segment in world.segments]
        self.assertEqual(len(segments), 400)
        self.assertEqual(len({id(segment) for segment in segments}), 400)
        self.assertEqual(len({id(segment.use) for segment in segments}), 400)
        self.assertEqual(len({id(offer) for segment in segments for offer in segment.steps}), 6764)
        first, = result.worlds[1222 - 1130].segments
        self.assertEqual((first.case.census, len(first.steps), len(first.deficits)), (1222, 14, 7))
        mapped = result.worlds[1206 - 1130]
        self.assertEqual(tuple(segment.case.census for segment in mapped.segments), (1188, 1196, 1206))
        for segment in mapped.segments[:-1]:
            local = result.worlds[segment.case.census - 1130].segments[-1]
            self.assertIsNot(segment, local)
            self.assertIsNot(segment.use, local.use)
            self.assertIsNot(segment.steps[0], local.steps[0])
            self.assertIsNot(segment.steps[0].obligations[0], local.steps[0].obligations[0])
            self.assertEqual(segment.use.root, mapped.root.join)
        conflicts = [
            world.root.census for world in result.worlds for gap in world.segments[-1].gaps
            if gap.kind == "Chronology"
        ]
        self.assertEqual(conflicts, [base + i for base in (1206, 1230, 1322, 1346) for i in range(8)])
        self.assertEqual(result.outstanding[:30], (
            "sourcePinReview", "productionAnchors", "reachability", "joinedProjections", "wireAndDom",
            "launchWitness", "documentDelivery", "beforeSnapshot", "afterSnapshot", "selectorSequence",
            "physicalHandoff", "loanIdentity", "consumeLoan", "statusAuthority", "stageAuthority",
            "stageAndSendClocks", "sendProposal", "absenceLocks", "releaseEvidence", "consumePublication",
            "collection", "finalSettlement", "receiptInput", "healthyFollowup", "headReconciliation",
            "publicationReconciliation", "installedIdentity", "syntheticOperands", "baselineCounts", "branch",
        ))
        self.assertEqual(len(result.outstanding), len(set(result.outstanding)))
        self.assertLessEqual({
            gap.obligation for world in result.worlds for segment in world.segments for gap in segment.gaps
        }, set(result.outstanding))
        gates = (
            "independentCensusReview", "remainingCaseLedgers", "crossFamilyRefinement",
            "nativeCeremonyHooksAndFixtures", "operationalMutationsAndFirstDivergences",
            "bindingExhaustiveVeilNoVerdict", "webSafeTimeout", "bindingTranslation",
            "proofClosureAndAudits", "accountBoundsAndGuards", "accountPort", "accountAuth",
            "nativeVectors", "formalSimulations", "exhaustiveVerification", "rustFirstNamedRefutations",
            "disabledAttempts", "independentAFixtureLaunchLedgerAndReplay", "currentTypedReplayFromInit",
            "nativeJoins", "packedJavaScriptCoreV", "offlineHeadlessV", "assetReproduction",
            "relocatedInstallation", "exactInventories", "packageAndImporterChecks",
            "fatalBadMemory", "addressSanitizer", "threadSanitizer", "safety",
            "packageBoundaries", "checkModes", "migrationLedger", "defaultWebGate",
            "releaseWebGate", "independentIntegrationReview", "finalIntegration",
        )
        self.assertEqual(result.outstanding[-len(gates):], gates)

        record_types = {census.Open, census.World, census.Segment, census.Case, census.Use,
                        census.Offer, census.Local, census.GapAt, census.Site, census.Span, census.Version}
        seen = set()
        checked_types = set()

        def assert_immutable(value):
            if id(value) in seen:
                return
            seen.add(id(value))
            kind = type(value)
            if kind in {str, int, type(None)}:
                return
            if kind is tuple:
                for child in value:
                    assert_immutable(child)
                return
            self.assertIn(kind, record_types)
            self.assertFalse(hasattr(value, "__dict__"))
            members = fields(value)
            if kind not in checked_types:
                with self.assertRaises(FrozenInstanceError):
                    setattr(value, members[0].name, None)
                checked_types.add(kind)
            for member in members:
                assert_immutable(getattr(value, member.name))

        assert_immutable(result)
        self.assertEqual(checked_types, record_types)
        with self.assertRaises(TypeError):
            result.worlds[0] = first

        self.assertEqual(json.loads(output.getvalue()), {
            "result": "Open", "worlds": 232, "idsByFamily": [1476, 4331, 4462, 850, 49094],
            "local": 3900, "direct": 104, "expanded": 6764,
            "firstLedger": {"path": "tests/browser_account/inventory/joins.json",
                            "revision": "356139ad0b34d6d576c69df296697aaa40feac07"},
            "outstanding": list(result.outstanding),
        })

    def test_public_inspection_fails_closed_on_exhaustion_at_publication(self):
        blobs = _read_blobs(self.directory)
        with patch.object(census, "Open", side_effect=MemoryError) as publish:
            self.assertEqual(census.inspect(blobs), census.Invalid("exhausted"))
            publish.assert_called_once()

    def test_pristine_cli_reports_only_invalid_when_the_final_ledger_check_fails(self):
        compare_negatives = census._ledger_negatives

        def change_last_negative(cases, ledger, use):
            negatives = ledger["negatives"]
            altered = [*negatives[:-1], {**negatives[-1], "reason": "NoDivergence"}]
            compare_negatives(cases, {**ledger, "negatives": altered}, use)

        with (
            patch.object(census, "_ledger_negatives", side_effect=change_last_negative),
            patch.object(census, "Open", wraps=census.Open) as publish,
            patch("sys.stdout", new_callable=io.StringIO) as output,
        ):
            self.assertEqual(_pristine(self.directory), 1)
            publish.assert_not_called()
        self.assertEqual(json.loads(output.getvalue()), {
            "result": "Invalid", "rule": "negative", "family": "ceremony_matrix",
            "census": 1222, "position": 13, "field": None,
        })

    def test_parent_inventory_rejects_compensating_ordered_id_edits(self):
        family = census._CEREMONY
        coverage = self.section["coverage"]
        ids = coverage["orderedIds"]
        rows = self.section["cases"]
        altered = {**self.section, "cases": [rows[1], rows[0], *rows[2:]],
                   "coverage": {**coverage, "orderedIds": [ids[1], ids[0], *ids[2:]]}}
        report = self.rejects("idDigest", census._parent_census, {**self.cases, family: altered})
        self.assertEqual(report.family, family)
        self.assertEqual(rows[0][0], ids[0])
        self.assertEqual(self.publication[44503][1][0], census._PUBLICATION_CASE.id)

    def test_parent_inventory_rejects_credit_and_status_mutations(self):
        for family, field, value in (
            (census._CEREMONY, "creditForIncompleteRows", False),
            (census._CUSTODY, "observationCredit", 1),
            (census._HEAD, "credited", True),
            (census._INSTALLED, "zeroCreditUntilOutstandingLiteralsAndReachabilityReviewed", 1),
            (census._PUBLICATION, "executionCredit", 1),
            (census._PUBLICATION, "reportedStatus", "complete"),
        ):
            with self.subTest(family=family, field=field):
                section = self.cases[family]
                altered = {**section, "coverage": {**section["coverage"], field: value}}
                report = self.rejects("coverageMarker", census._parent_census,
                                      {**self.cases, family: altered}, field=field)
                self.assertEqual(report.family, family)

    def test_parent_inventory_resolves_local_references_in_each_family(self):
        head = self.cases[census._HEAD]
        publication = self.cases[census._PUBLICATION]
        for family, section, row, column, value, compare in (
            (census._CEREMONY, self.section, self.section["cases"][0], 10, "missing",
             census._ceremony_inventory),
            (census._CUSTODY, self.cases[census._CUSTODY], self.cases[census._CUSTODY]["cases"][0],
             6, True, census._custody_inventory),
            (census._HEAD, head, head["cases"]["rows"][0], 3, "missing", census._head_inventory),
            (census._INSTALLED, self.cases[census._INSTALLED], self.cases[census._INSTALLED]["cases"][0],
             4, "missing", census._installed_inventory),
            (census._PUBLICATION, publication, self.publication[0][1], 8, -1,
             census._publication_inventory),
        ):
            with self.subTest(family=family):
                edited = [*row[:column], value, *row[column + 1:]]
                field = census._CASE_COLUMNS[column]
                if family == census._HEAD:
                    cases = section["cases"]
                    args = ({**section, "cases": {**cases, "rows": [edited, *cases["rows"][1:]]}},)
                elif family == census._PUBLICATION:
                    coord, _, route, shard, physical = self.publication[0]
                    args = (section, [(coord, edited, route, shard, physical), *self.publication[1:]])
                else:
                    args = ({**section, "cases": [edited, *section["cases"][1:]]},)
                report = self.rejects("inventoryReference", compare, *args, census_index=0, field=field)
                self.assertEqual(report.family, family)

    def test_parent_inventory_preserves_named_controls_and_open_deficits(self):
        open_items = self.section["openItems"]
        gates = open_items["gates"]
        altered = {**self.section, "openItems": {**open_items, "gates": [*gates[:-1], gates[0]]}}
        self.rejects("inventoryControl", census._ceremony_inventory, altered, field="gates")

        custody = self.cases[census._CUSTODY]
        items = custody["openItems"]
        allocation = items["allocation"]
        first, *rest = allocation["frontiers"]
        altered = {**custody, "openItems": {**items, "allocation": {
            **allocation, "frontiers": [{**first, "occurrence": 0}, *rest],
        }}}
        self.rejects("allocationFrontierMarker", census._custody_inventory, altered,
                     position=0, field="occurrence")
        self.assertEqual(rest[0]["occurrence"], ["open", "allocation"])

        head = self.cases[census._HEAD]
        items = head["open_items"]
        wire = items["wire"]
        positions = wire["affected_ordered_id_indices"]
        altered = {**head, "open_items": {**items, "wire": {
            **wire, "affected_ordered_id_indices": [positions[0], positions[0], *positions[2:]],
        }}}
        self.rejects("inventoryDeficit", census._head_inventory, altered, position=1, field="wire")

        installed = self.cases[census._INSTALLED]
        observations = installed["expectations"]
        rows = list(observations["rows"])
        script = observations["byCase"]["installed_matrix/wireScriptByte"]
        clean = observations["byCase"]["installed_matrix/wireClean"]
        rows[script] = rows[clean]
        self.rejects("wireControls", census._installed_inventory,
                     {**installed, "expectations": {**observations, "rows": rows}}, census_index=1)
        self.assertEqual(observations["rows"][script][4][1:4], [False, "styleApplies", True])

    def test_parent_inventory_requires_distinct_publication_dictionaries(self):
        publication = self.cases[census._PUBLICATION]
        tables = publication["tables"]
        columns = publication["dictionaryColumns"]
        self.rejects("publicationDictionaryColumns", census._publication_dictionaries,
                     {**publication, "dictionaryColumns": {**columns, "operationSteps": columns["steps"]}})
        for name, field, bad_index in (("steps", "prefixes", len(tables["prefixes"])),
                                       ("operationSteps", "stepLiterals", len(tables["stepLiterals"])),
                                       ("operationSteps", "operationSteps", len(tables["operationExpectations"]))):
            with self.subTest(field=field):
                first, *rest = tables[name]
                bad = {"prefixes": [bad_index, *first[1:]],
                       "stepLiterals": [[bad_index], first[-1]],
                       "operationSteps": [first[0], bad_index]}[field]
                altered = {**publication, "tables": {**tables, name: [bad, *rest]}}
                self.rejects("inventoryReference", census._publication_dictionaries, altered,
                             census_index=0, field=field)
        census._publication_dictionaries(publication)

    def test_parent_inventory_checks_both_publication_link_index_domains(self):
        family = census._PUBLICATION
        publication = self.cases[family]
        joins = publication["joins"]
        self.assertEqual(len(joins), 49094)
        for altered in (joins[:-1], [*joins, joins[-1]]):
            report = self.rejects("publicationLinks", census._publication_rows,
                                  {**publication, "joins": altered})
            self.assertEqual(report.family, family)
        coord, row, route, shard, physical = self.publication[44503]
        link = joins[row[11]]
        self.assertEqual((physical, row[11], link["clean"], link["pairedSide"]), (37, 48847, 44503, 44469))
        for field, value, rule in (
            ("pairedSide", 44503, "publicationJoinTarget"),
            ("clean", 48847, "publicationJoinTarget"),
            ("cuts", len(publication["tables"]["joinCuts"]), "publicationJoinTarget"),
            ("projectionRows", [], "publicationJoinMarker"),
        ):
            with self.subTest(field=field):
                self.rejects(rule, census._publication_link, self.publication, coord, row,
                             {**link, field: value}, 44503, publication["tables"], False,
                             census_index=44503, field=field)
        census._publication_link(self.publication, coord, row, link, 44503, publication["tables"], False)
        cases = publication["cases"]
        event_rows = cases[route][shard]
        edited = [*row[:-1], event_rows[physical - 1][11]]
        altered = {**publication, "cases": {**cases, route: {
            **cases[route], shard: [*event_rows[:physical], edited, *event_rows[physical + 1:]],
        }}}
        self.rejects("publicationLink", census._publication_rows, altered, census_index=37)

    def test_parent_inventory_checks_publication_layer_and_open_index_coverage(self):
        publication = self.cases[census._PUBLICATION]
        coverage = publication["coverage"]
        layers = coverage["layers"]
        base = layers["base"]
        ids = base["orderedIds"]
        altered = {**publication, "coverage": {**coverage, "layers": {
            **layers, "base": {**base, "orderedIds": [ids[1], ids[0], *ids[2:]]},
        }}}
        self.rejects("publicationLayers", census._publication_inventory, altered,
                     self.publication, field="base")
        altered = {**publication, "coverage": {**coverage, "layers": {
            **layers, "base": {**base, "orderedIdsSha256": layers["busy"]["orderedIdsSha256"]},
        }}}
        self.rejects("publicationLayerDigest", census._publication_inventory, altered,
                     self.publication, field="base")

        open_indices = coverage["openItemCaseIndices"]
        scope = open_indices["scopeFreeze"]
        altered = {**publication, "coverage": {**coverage, "openItemCaseIndices": {
            **open_indices, "scopeFreeze": scope[:-1],
        }}}
        self.rejects("inventoryDeficit", census._publication_inventory, altered,
                     self.publication, field="openItemCaseIndices")
        self.assertEqual((scope[0], scope[-1]), (0, 49093))

    def test_parent_inventory_keeps_head_gate_scope_distinct_from_row_indices(self):
        head = self.cases[census._HEAD]
        items = head["open_items"]
        gates = items["gates"]
        self.assertEqual(gates["affected_ordered_id_indices"], {"tag": "whole_section"})
        for replacement in ([0], {"tag": "wholeSection"}, {"tag": "whole_section", "index": 0}):
            with self.subTest(replacement=replacement):
                edited = {**gates, "affected_ordered_id_indices": replacement}
                self.rejects("inventoryDeficit", census._head_inventory,
                             {**head, "open_items": {**items, "gates": edited}}, field="gates")
        wire = {**items["wire"], "affected_ordered_id_indices": {"tag": "whole_section"}}
        self.rejects("inventoryDeficit", census._head_inventory,
                     {**head, "open_items": {**items, "wire": wire}}, field="wire")

    def test_parent_inventory_resolves_installed_join_cut_and_its_observation(self):
        installed = self.cases[census._INSTALLED]
        case_id = "installed_matrix/joined/registerOptions/ES256/complete"
        joins = installed["joins"]
        join = joins[case_id]
        first, *rest = join["cuts"]
        self.assertEqual(first, ["S", "Launch", "open:projectionRows"])
        other_actor = ["V", *first[1:]]
        edited = {**installed, "joins": {**joins, case_id: {**join, "cuts": [other_actor, *rest]}}}
        self.rejects("inventoryJoin", census._installed_inventory, edited,
                     census_index=198, field="links")

        observations = installed["expectations"]
        cut_observations = observations["cutObservations"]
        local = {name: value for name, value in cut_observations[case_id].items() if name != "Launch"}
        edited = {**installed, "expectations": {**observations, "cutObservations": {
            **cut_observations, case_id: local,
        }}}
        self.rejects("inventoryReference", census._installed_inventory, edited,
                     census_index=198, position=0, field="cutObservations")

    def test_parent_inventory_checks_shared_send_cut_extent_and_tuple(self):
        publication = self.cases[census._PUBLICATION]
        tables = publication["tables"]
        joins = publication["joins"]
        coord, row, _, _, _ = self.publication[0]
        self.assertEqual(row[11], 0)
        link = joins[0]
        first, *rest = tables["joinCuts"]
        self.assertEqual(link["cuts"], 0)
        size = len(tables["steps"][row[6]][1])
        cuts = [[*first, ["P", "target", size, "targetSyscall"]], *rest]
        edited = {**publication, "tables": {**tables, "joinCuts": cuts}}
        self.rejects("publicationJoinTarget", census._publication_inventory, edited,
                     self.publication, census_index=0, field="cuts")

        operand = link["tuple"]
        self.assertEqual(operand[1], 0)
        edited = {**publication, "joins": [
            {**link, "tuple": [operand[0], False, *operand[2:]]}, *joins[1:],
        ]}
        self.rejects("publicationJoinTarget", census._publication_inventory, edited,
                     self.publication, census_index=0, field="tuple")
        for field, marker in (("relatedDesign", "absence-only-variant"),
                              ("receiptVariant", "validated"), ("priorSendAbort", 7415)):
            with self.subTest(field=field):
                self.rejects("publicationJoinMarker", census._publication_link,
                             self.publication, coord, row, {**link, field: marker}, 0, tables,
                             False, census_index=0, field=field)

    def test_parent_inventory_checks_inline_operation_cut_and_history_variants(self):
        publication = self.cases[census._PUBLICATION]
        tables = publication["tables"]
        _, row, _, _, _ = self.publication[907]
        self.assertEqual(row[0], "publication_matrix/enrollFinish/cleanupDelete/after/allocationFailure")
        joins = publication["joins"]
        link_index = row[11]
        link = joins[link_index]
        cuts = link["cuts"]
        for position, replacement in (
            (0, ["S", "setup", True, 0]),
            (3, ["offer", "operation", len(tables["operationSteps"][row[6]][0]), cuts[3][3]]),
            (len(cuts) - 1, ["V", "receipt", 1, "independent-browser-event"]),
        ):
            with self.subTest(position=position):
                edited_cut = [*cuts[:position], replacement, *cuts[position + 1:]]
                edited = {**publication, "joins": [
                    *joins[:link_index], {**link, "cuts": edited_cut}, *joins[link_index + 1:],
                ]}
                self.rejects("publicationJoinTarget", census._publication_inventory, edited,
                             self.publication, census_index=907, position=position, field="cuts")
        factors = list(tables["factors"])
        operand = factors[row[5]]
        factors[row[5]] = [*operand[:2], "first", *operand[3:]]
        edited = {**publication, "tables": {**tables, "factors": factors}}
        self.rejects("publicationFactors", census._publication_inventory, edited,
                     self.publication, census_index=907)

    def test_publication_observation_checks_all_sixteen_columns(self):
        family = "publication_matrix"
        publication = self.cases[family]
        columns = publication["dictionaryColumns"]["expectations"]
        rows = publication["expectations"]
        row = rows[12699]
        self.assertEqual(len(row), 16)
        self.assertEqual(columns[11:13], ["release", "freshResolution"])
        self.assertEqual(row[11:13], ["ok", [0, "none", 0]])
        census._partners(self.cases, self.publication, self.history, self.first.use)

        def reject(edited_row, field=None, edited_columns=columns, rule="publicationObservation"):
            edited_rows = list(rows)
            edited_rows[12699] = edited_row
            altered = {**self.cases, family: {
                **publication, "expectations": edited_rows,
                "dictionaryColumns": {**publication["dictionaryColumns"], "expectations": edited_columns},
            }}
            report = self.rejects(rule, census._partners, altered, self.publication, self.history,
                                  self.first.use, census_index=44503, field=field)
            self.assertEqual(report.family, family)

        for position, field in enumerate(columns):
            with self.subTest(position=position, field=field):
                edited = list(row)
                edited[position] = None
                reject(edited, field)
        reject(row[:-1])
        reject([*row, None])
        swapped = [*row[:11], row[12], row[11], *row[13:]]
        reject(swapped, "release")
        reject([*row[:12], "ok", *row[13:]], "freshResolution")
        swapped_columns = [*columns[:11], columns[12], columns[11], *columns[13:]]
        reject(swapped, edited_columns=swapped_columns, rule="publicationObservationColumns")
        for count, value in (("priorSend", 1), ("targetSend", True), ("preventedTarget", 1),
                             ("completeDelivery", 0), ("terminalAbort", 1)):
            with self.subTest(count=count):
                reject([*row[:7], {**row[7], count: value}, *row[8:]], "counts")

    def test_publication_receipt_and_cleanup_keep_separate_cut_positions(self):
        family = "publication_matrix"
        publication = self.cases[family]
        tables = publication["tables"]
        original = tables["joinCuts"][1642]
        self.assertEqual(original[15:], [
            ["V", "receipt", 1, "independent-browser-event"],
            ["B", "cleanup", 0, "release-then-settlement-and-exact-cleanup"],
        ])
        for position, replacement in ((15, original[16]), (16, original[15])):
            with self.subTest(position=position):
                cuts = list(original)
                cuts[position] = replacement
                join_cuts = list(tables["joinCuts"])
                join_cuts[1642] = cuts
                altered = {**self.cases, family: {
                    **publication, "tables": {**tables, "joinCuts": join_cuts},
                }}
                report = self.rejects("publicationPartnerCut", census._partners, altered,
                                      self.publication, self.history, self.first.use,
                                      position=position, census_index=44503)
                self.assertEqual(report.family, family)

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
        for i in (0, 9, 17, 22, 25):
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

    def test_each_directed_timing_token_rejects_its_own_spelling_change(self):
        raw = self.directed_raw
        # Skip quoted strings while locating the original, unconverted number
        # spans in source order. Repeated spellings get separate byte edits.
        tokens = re.finditer(rb'"(?:[^"\\]|\\.)*"|(-?\d+\.\d+)', raw)
        spans = [match.span(1) for match in tokens if match.group(1) is not None]
        self.assertEqual(len(spans), 77)
        self.assertEqual(len({timing.site for timing in self.directed_history}), 77)
        for timing, (start, end) in zip(self.directed_history, spans, strict=True):
            with self.subTest(site=timing.site.path):
                self.assertEqual(timing.site.version, census._ADVERSARIAL)
                self.assertEqual(raw[start:end], timing.token.ascii)
                self.assertEqual(census._pointer(self.directed, timing.site.path), timing.token)
                changed = raw[:end] + b"0" + raw[end:]
                self.rejects("number", census._decode_directed, changed)

    def test_directed_timing_rejects_substitutions_moves_and_extra_tokens(self):
        raw = self.directed_raw
        member = b'"seconds": 3.36,'
        second = b'"seconds": 2.975,'
        self.assertEqual(raw.count(member), 1)
        self.assertEqual(raw.count(second), 1)
        # Replace both spans without matching a replacement again.
        earlier, between_and_later = raw.split(member, 1)
        between, later = between_and_later.split(second, 1)
        swapped = earlier + second + between + member + later
        controls = (
            (raw.replace(member, b'"seconds": 336e-2,', 1), "number"),
            (raw.replace(member, b'"seconds": "3.36",', 1), "number"),
            (raw.replace(member, b'"seconds": 3,', 1), "number"),
            (raw.replace(member, b"", 1), "number"),
            (raw.replace(member, member + member, 1), "duplicateKey"),
            (swapped, "number"),
            (raw.replace(b'"assetControls": {', b'"assetControls": {"unused": [3.36],', 1), "number"),
            (raw.replace(b'"incarnation": 1,', b'"incarnation": 3.36,', 1), "number"),
            (raw.replace(member, b'"seconds": /*0*/ 3.36,', 1), "encoding"),
        )
        for i, (candidate, rule) in enumerate(controls):
            with self.subTest(control=i):
                self.assertNotEqual(candidate, raw)
                self.rejects(rule, census._decode_directed, candidate)
        self.rejects("directedLeafType", census._leaf, "int",
                     census._TimingToken(b"3.36"))

    def test_layout_retains_one_separate_timing_site_and_the_no_verdict(self):
        site = census.Site(census._MODEL_LAYOUT, "/models/2/historicalReferences/verificationElapsedSeconds")
        token = census._TimingToken(b"180.885")
        self.assertEqual(self.layout_history, (census._Timing(site, token),))
        self.assertEqual(census._pointer(self.layout, site.path), token)
        references = self.layout["models"][2]["historicalReferences"]
        self.assertEqual(self.layout["models"][2]["key"], "B")
        self.assertIsNone(references["recordedStateCount"])
        self.assertIs(type(references["recordedExit"]), int)
        self.assertEqual(references["recordedExit"], 1)
        self.assertEqual(references["recordedVerdict"], "no verdict")

    def test_layout_rejects_timing_drift_at_its_own_decoder(self):
        raw = self.layout_raw
        member = b'"verificationElapsedSeconds": 180.885,'
        self.assertEqual(raw.count(member), 1)
        for replacement in (b"180.886", b"180.8850", b"180885e-3", b"180", b'"180.885"'):
            with self.subTest(token=replacement):
                self.rejects("number", census._decode_layout,
                             raw.replace(member, b'"verificationElapsedSeconds": ' + replacement + b","))
        absent = raw.replace(member, b"")
        other_model = b'"historicalReferences": {'
        semantic_array = b'"comparisonOrder": ['
        controls = (
            (absent, "number"),
            (absent.replace(other_model, other_model + member, 1), "number"),
            (raw.replace(other_model, other_model + member, 1), "number"),
            (raw.replace(semantic_array, semantic_array + b"180.885,", 1), "number"),
            (b'{"models":{"2":{"key":"B","historicalReferences":{"verificationElapsedSeconds":180.885}}}}',
             "number"),
            (raw.replace(member, member + member, 1), "duplicateKey"),
            (raw.replace(b'"recordedExit": 1,', b'"recordedExit": true,', 1), "layoutHistory"),
        )
        for i, (candidate, rule) in enumerate(controls):
            with self.subTest(control=i):
                self.assertNotEqual(candidate, raw)
                self.rejects(rule, census._decode_layout, candidate)

    def test_dispatch_columns_must_keep_reviewed_order(self):
        tables = self.section["tables"]
        columns = tables["dispatchColumns"]
        altered = [columns[1], columns[0], *columns[2:]]
        report = self.rejects("dispatchColumns", census._worlds,
                              {**self.section, "tables": {**tables, "dispatchColumns": altered}})
        self.assertEqual(report.family, "ceremony_matrix")

    def test_dispatch_table_rejects_each_wrong_count_and_marker_replacement(self):
        entries = self.section["expectations"]["entries"]
        columns = self.section["tables"]["dispatchColumns"]
        for entry, observation in enumerate(entries):
            actual = observation["dispatch"]
            site = census._case_site(f"/expectations/entries/{entry}/dispatch")
            for column in columns:
                value = actual[column]
                replacements = (value + 1, {"open": "baselineCounts"}) if type(value) is int else (0, 1)
                for replacement in replacements:
                    with self.subTest(entry=entry, column=column, replacement=replacement):
                        report = self.rejects("dispatch", census._check_dispatch, entry, site,
                                              {**actual, column: replacement}, None, None,
                                              position=entry, field=column)
                        self.assertEqual(report.family, "ceremony_matrix")
                        self.assertIsNone(report.census)
                        self.assertIsNone(report.use)

    def test_dispatch_table_reports_shape_and_value_failures_at_physical_entries(self):
        entries = self.section["expectations"]["entries"]
        marker = "browserOptionsRequests"
        nonjoined = entries[2]["dispatch"]
        self.assertEqual(nonjoined[marker], {"open": "baselineCounts"})
        known_zero = entries[87]["dispatch"]
        known_two = entries[48]["dispatch"]
        self.assertEqual(known_two[marker], 2)
        controls = (
            (2, {**nonjoined, marker: {"open": "branch"}}, marker),
            (2, {**nonjoined, marker: {"open": "baselineCounts", "extra": None}}, marker),
            (87, {**known_zero, "extra": 0}, None),
            (87, [0] * 21, None),
            (87, {key: val for key, val in known_zero.items() if key != marker}, marker),
            (87, {**known_zero, marker: False}, marker),
            (87, {**known_zero, marker: 2**32}, marker),
            (48, {**known_two, marker: 1}, marker),
            (48, {**known_two, "instanceDispatch": 1, marker: 1}, marker),
        )
        for entry, actual, field in controls:
            with self.subTest(entry=entry, field=field, actual=actual):
                changed = list(entries)
                changed[entry] = {**entries[entry], "dispatch": actual}
                report = self.rejects("dispatch", census._check_dispatch_table, changed,
                                      position=entry, field=field)
                self.assertEqual(report.family, "ceremony_matrix")

    def test_dispatch_selection_rejects_wrong_entries_in_every_use(self):
        table = self.section["expectations"]
        for world in self.worlds:
            for segment in world.segments:
                n = segment.case.census
                selected = table["indexByCase"][n]
                wrong = 98 if selected == 87 else 87
                choices = list(table["indexByCase"])
                choices[n] = wrong
                altered = {**self.section, "expectations": {**table, "indexByCase": choices}}
                with self.subTest(census=n, use=segment.use):
                    report = self.rejects("dispatchIndex", census._segment, altered, self.coordinates[n],
                                          segment.parent, segment.use, use=segment.use, census_index=n)
                    self.assertEqual(report.family, "ceremony_matrix")
        n = 1222
        segment = self.first
        for wrong in (False, -1, 129):
            choices = list(table["indexByCase"])
            choices[n] = wrong
            altered = {**self.section, "expectations": {**table, "indexByCase": choices}}
            self.rejects("entryIndex", census._segment, altered, self.coordinates[n],
                         segment.parent, segment.use, use=segment.use, census_index=n,
                         field="expectations")

    def test_dispatch_values_keep_occurrence_diagnostics_for_local_and_inherited_uses(self):
        table = self.section["expectations"]
        for n, root, entry, field, value in (
            (1222, 1222, 87, "CReads", 1),
            (1203, 1203, 112, "clientNextAcceptances", 0),
            (1196, 1206, 107, "takes", {"open": "baselineCounts"}),
        ):
            world = self.worlds[root - 1130]
            segment = next(segment for segment in world.segments if segment.case.census == n)
            entries = list(table["entries"])
            observation = entries[entry]
            entries[entry] = {**observation, "dispatch": {**observation["dispatch"], field: value}}
            altered = {**self.section, "expectations": {**table, "entries": entries}}
            with self.subTest(census=n, use=segment.use):
                report = self.rejects("dispatch", census._segment, altered, self.coordinates[n],
                                      segment.parent, segment.use, use=segment.use, census_index=n,
                                      field=field)
                self.assertEqual(report.family, "ceremony_matrix")

    def test_delayed_dispatch_markers_and_compensating_swaps_remain_distinct(self):
        table = self.section["expectations"]
        entries = table["entries"]
        marker = "clientNextAcceptances"
        at = census._case_site("/expectations/entries/111/dispatch")
        actual = entries[111]["dispatch"]
        for n, other in ((1201, 1317), (1317, 1201)):
            segment = self.worlds[n - 1130].segments[-1]
            twin = self.worlds[other - 1130].segments[-1]
            with self.subTest(census=n):
                c = self.coordinates[n]
                self.assertEqual(table["indexByCase"][n], 111)
                self.assertEqual(len(segment.deficits), 7)
                self.assertIs(entries[111]["view"]["acceptsNext"], False)
                self.assertEqual(actual["serverNextActivations"], 1)
                self.assertEqual(actual["promotions"], 1)
                typed = dict(census._check_dispatch(111, at, actual, c, segment.use))
                self.assertEqual(typed[marker], census._BaselineOpen())
                self.assertEqual(typed["promotions"], census._Count(1))
                for replacement in (0, 1, {"open": "branch"}):
                    self.rejects("dispatch", census._check_dispatch, 111, at,
                                 {**actual, marker: replacement}, c, segment.use,
                                 use=segment.use, census_index=n, field=marker)
                self.assertEqual(census._segment(self.section, self.coordinates[other],
                                                twin.parent, twin.use), twin)
        self.assertEqual([table["indexByCase"][n] for n in (1199, 1200, 1202, 1203, 1222)],
                         [110, 110, 110, 112, 87])
        self.assertEqual(entries[112]["dispatch"][marker], 1)
        self.assertEqual(entries[112]["dispatch"]["serverNextActivations"], 0)
        self.assertEqual(entries[112]["dispatch"]["promotions"], 0)
        self.assertTrue(all(value == 0 for value in entries[87]["dispatch"].values()))

        swapped = list(entries)
        swapped[110], swapped[111] = swapped[111], swapped[110]
        choices = [111 if i == 110 else 110 if i == 111 else i for i in table["indexByCase"]]
        edited = {**self.section, "expectations": {**table, "entries": swapped, "indexByCase": choices}}
        for n in (1199, 1201, 1317):
            segment = self.worlds[n - 1130].segments[-1]
            self.rejects("dispatchIndex", census._segment, edited, self.coordinates[n],
                         segment.parent, segment.use, use=segment.use, census_index=n)
        self.rejects("dispatch", census._check_dispatch_table, swapped, position=110, field=marker)

    def test_1196_rejects_missing_options_preparation(self):
        c = self.coordinates[1196]
        segment = self.worlds[1196 - 1130].segments[-1]
        tables = self.section["tables"]
        sequences = list(tables["setupSequences"])
        sequence = sequences[1]
        self.assertEqual(sequence[4], "loginOptions")
        sequences[1] = [*sequence[:4], *sequence[5:]]
        edited = {**self.section, "tables": {**tables, "setupSequences": sequences}}
        self.assertEqual(self.rejects("setupSequence", census._segment, edited, c,
                                     segment.parent, segment.use, census_index=1196, use=segment.use),
                         census.Invalid("setupSequence", "ceremony_matrix", 1196, segment.use))

    def test_named_scenario_obligations_keep_their_local_authority(self):
        # Exact annotations for cuts whose operational producers are still absent.
        def directed(model, run, rows):
            return tuple(census.Site(census._ADVERSARIAL, f"/{model}/vectors/{run}_run/{i - 1}")
                         for i in rows)

        options_receipt = census._case_site(
            "/joins/join~1ceremony_matrix~1loginOptions~1ES256~1login~1new~1complete/cutRefs/13"
        )
        offset = census._case_site("/inputs/entries/1040/variant/offset")
        controls = (
            (1196, 1, "missing options", "Unresolved", "validatedOptionsPromptCallbackAndNewFinishRequest",
             (143, 152), (census._case_site("/cases/1188"), options_receipt)),
            (1196, 9, "swapped commit", "OutsideProjection", "partitionEffectReleaseAndBindingConsumption",
             (334, 342), directed("P", "loginDelivery", (6, 7))),
            (1196, 13, "swapped insert", "OutsideProjection", "partitionEffectReleaseAndBindingConsumption",
             (334, 342), directed("P", "loginDelivery", (13, 14))),
            (1196, 15, "seeded stage", "Unresolved", "stageOnlyAfterConfirmedInsertAndRelease",
             (334, 342), directed("P", "loginDelivery", (15,))),
            (1205, 19, "stale loan", "OutsideProjection", "freshLoanTicketWithUnchangedRequestAndFiveSecondOrigin",
             (281, 296), directed("H", "writableReturn", range(5, 11))),
            (1205, 20, "reset prefix", "Unspecified", "wireIntervalAndAcceptedPrefixAtAttempt",
             (344, 356), (offset,)),
            (1205, 23, "wrong hash", "MissingHook", "separateDeleteProposal", (298, 304), ()),
            (1205, 26, "bystander removal", "Unresolved", "oneExactRemovalBystanderUnchangedNoCredentialRollback",
             (359, 377), ()),
            (1205, 27, "missing consumption", "Unresolved", "consumeRetryResultOnceAndConfirmDebtEmpty",
             (359, 377), ()),
            (1203, 18, "false activation", "Unresolved", "noSecondEffectAndNoPromotionOnAbortOrPending",
             (302, 312), ()),
        )
        for root, position, mutation, kind, name, bounds, related in controls:
            with self.subTest(census=root, position=position, mutation=mutation):
                segment = self.worlds[root - 1130].segments[-1]
                at = census._case_site(f"/tables/stepRows/entries/{root}/{position}")
                expected = census.GapAt(segment.use, at, position, kind, name,
                                        census.Span(census._PLAN, *bounds), related)
                self.assertEqual(tuple(gap for gap in segment.steps[position].obligations
                                       if gap.obligation == name), (expected,))
                self.assertEqual(tuple(gap for gap in segment.gaps if gap.position == position
                                       and gap.obligation == name), (expected,))

    def test_1196_rejects_a_seeded_stage_observation(self):
        n, position = 1196, 15
        segment = self.worlds[n - 1130].segments[-1]
        table = self.section["tables"]["stepRows"]
        steps = list(table["entries"][n])
        stage = steps[position]
        self.assertEqual(stage[7:], ["ownedFrame", {"open": "reachability"}])
        steps[position] = [*stage[:8], {"ownedFrame": True}]
        refs = self.section["joins"][segment.case.join]["cutRefs"]
        report = self.rejects("offerField", census._check_offers, self.coordinates[n], steps, refs,
                              segment.use, n, segment.steps[0].input, segment.steps[-1].expectation,
                              position=position, field="expectationRef", use=segment.use, census_index=n)
        self.assertEqual(report.family, "ceremony_matrix")

    def test_1205_rejects_prefix_reset_and_bystander_removal_in_static_observations(self):
        n = 1205
        segment = self.worlds[n - 1130].segments[-1]
        args = (self.coordinates[n], segment.parent, segment.use)
        expectations = self.section["expectations"]
        entries = list(expectations["entries"])
        observation = entries[114]
        self.assertEqual(observation["prefix"], {"acceptedEnd": 1, "extent": "unchangedHeaderPrefix"})
        entries[114] = {**observation, "prefix": {**observation["prefix"], "acceptedEnd": 0}}
        edited = {**self.section, "expectations": {**expectations, "entries": entries}}
        self.rejects("expectationPrefix", census._segment, edited, *args,
                     use=segment.use, census_index=n)

        tables = self.section["tables"]
        snapshots = tables["snapshots"]
        entries = list(snapshots["entries"])
        pair = entries[18]
        after = pair["after"]
        self.assertEqual(after["tracked"]["bystander"], "VUnchanged")
        entries[18] = {**pair, "after": {**after, "tracked": {**after["tracked"], "bystander": "removed"}}}
        edited = {**self.section, "tables": {**tables, "snapshots": {**snapshots, "entries": entries}}}
        self.rejects("retrySnapshot", census._segment, edited, *args, use=segment.use, census_index=n)

    def test_1205_rejects_a_substituted_hash_in_both_tuple_copies(self):
        n = 1205
        segment = self.worlds[n - 1130].segments[-1]
        inputs = self.section["inputs"]
        entries = list(inputs["entries"])
        original = entries[1040]
        self.assertEqual(original["variant"]["hash"], "hashA")
        variant = {**original["variant"], "hash": "hashOld"}
        entries[1040] = {**original, "variant": variant}
        joins = self.section["joins"]
        key = segment.case.join
        edited = {**self.section, "inputs": {**inputs, "entries": entries},
                  "joins": {**joins, key: {**joins[key], "tuple": variant}}}
        self.rejects("tupleField", census._segment, edited, self.coordinates[n], segment.parent,
                     segment.use, field="hash", use=segment.use, census_index=n)

    def test_1205_rejects_stale_loan_and_omitted_consumption_cut_annotations(self):
        n = 1205
        segment = self.worlds[n - 1130].segments[-1]
        steps = self.section["tables"]["stepRows"]["entries"][n]
        refs = self.section["joins"][segment.case.join]["cutRefs"]
        self.assertEqual(refs[4][:3], ["H", "loan", 4])
        self.assertEqual(refs[19][:3], ["H", "continuationLoan", 19])
        self.assertEqual(refs[27][:3], ["B", "consumeCleanupResult", 27])
        stale = [*refs[:19], [*refs[19][:3], refs[4][3]], *refs[20:]]
        omitted = [*refs[:27], *refs[28:]]
        for position, edited in ((19, stale), (27, omitted)):
            with self.subTest(census=n, position=position):
                report = self.rejects("cutRef", census._check_offers, self.coordinates[n], steps, edited,
                                      segment.use, n, segment.steps[0].input, segment.steps[-1].expectation,
                                      position=position, use=segment.use, census_index=n)
                self.assertEqual(report.family, "ceremony_matrix")

    def test_1203_rejects_counting_client_acceptance_as_server_activation(self):
        n = 1203
        segment = self.worlds[n - 1130].segments[-1]
        table = self.section["expectations"]
        entries = list(table["entries"])
        observation = entries[112]
        dispatch = observation["dispatch"]
        self.assertEqual(dispatch["clientNextAcceptances"], 1)
        false_activation = {**dispatch, "serverNextActivations": dispatch["clientNextAcceptances"]}
        entries[112] = {**observation, "dispatch": false_activation}
        edited = {**self.section, "expectations": {**table, "entries": entries}}
        self.rejects("dispatch", census._segment, edited, self.coordinates[n], segment.parent,
                     segment.use, field="serverNextActivations", use=segment.use, census_index=n)

    def test_all_ledger_negative_descriptions_reject_changed_claims_and_receiving_sites(self):
        negatives = self.ledger["negatives"]
        positions = (3, 6, 6, 8, 2, 4, 10, 4, 7, 8, 8, 9, 13)
        use = self.first.use
        census._ledger_negatives(self.cases, self.ledger, use)
        for i, (negative, position) in enumerate(zip(negatives, positions, strict=True)):
            neighbor = negatives[(i + 1) % len(positions)]
            for field, value in (
                ("id", neighbor["id"]), ("change", neighbor["change"]),
                ("reason", "NoDivergence"),
                ("at", {**negative["at"], "sequence": (position + 1) % 14}),
                ("first", {**negative["first"], "sequence": (position + 1) % 14}),
                ("field", {**negative["field"], "path": "/ceremony_matrix/cases/1222"}),
            ):
                with self.subTest(negative=negative["id"], receiving=position, field=field):
                    self.assertNotEqual(negative[field], value)
                    edited = [*negatives[:i], {**negative, field: value}, *negatives[i+1:]]
                    self.rejects("negative", census._ledger_negatives, self.cases,
                                 {**self.ledger, "negatives": edited}, use,
                                 position=position, use=use, census_index=1222)

    def test_all_ledger_gap_claims_reject_false_resolution_and_removal(self):
        gaps = self.ledger["gaps"]
        use = self.first.use
        self.assertEqual(len(gaps), 27)
        census._ledger_gaps(self.cases, self.ledger, self.spans, self.directed, use)
        for i, gap in enumerate(gaps):
            dropped = [*gaps[:i], *gaps[i+1:]]
            replacements = (
                ("false resolution", [*gaps[:i], {**gap, "missing": "Resolved"}, *gaps[i+1:]]),
                ("no evidence needed", [*gaps[:i], {**gap, "needed": "None"}, *gaps[i+1:]]),
                ("drop and replace", [*dropped[:i], gaps[(i + 1) % 27], *dropped[i:]]),
            )
            for mutation, edited in replacements:
                with self.subTest(gap=gap["id"], mutation=mutation):
                    self.rejects("ledgerGap", census._ledger_gaps, self.cases,
                                 {**self.ledger, "gaps": edited}, self.spans, self.directed, use,
                                 position=i, use=use, census_index=1222)
            with self.subTest(gap=gap["id"], mutation="drop"):
                self.rejects("ledgerGapCount", census._ledger_gaps, self.cases,
                             {**self.ledger, "gaps": dropped}, self.spans, self.directed, use,
                             use=use, census_index=1222)

    def test_ledger_cut_gap_links_cannot_disappear_at_the_receiving_cut(self):
        cuts = self.history["cuts"]
        use = self.first.use
        for i, cut in enumerate(cuts):
            gaps = cut["gaps"]
            for j, gap in enumerate(gaps):
                if (i, gap) == (13, "receiptInput"):
                    continue  # Already removed at this site in the partner and anchor control.
                with self.subTest(cut=i, gap=gap):
                    edited = {**cut, "gaps": [*gaps[:j], *gaps[j+1:]]}
                    self.rejects("ledgerCut", census._ledger_cuts,
                                 {**self.history, "cuts": [*cuts[:i], edited, *cuts[i+1:]]},
                                 self.first, self.spans, self.directed,
                                 position=i, field="gaps", use=use, census_index=1222)

    def test_ledger_directed_rows_and_incompatible_labels_reject_independent_changes(self):
        cuts = self.history["cuts"]
        use = self.first.use
        incompatible = []
        for i, cut in enumerate(cuts):
            groups = cut["anchors"]
            for j, group in enumerate(groups):
                refs = group["refs"]
                for k, ref in enumerate(refs):
                    if "Directed" not in ref:
                        continue
                    directed = ref["Directed"]
                    row = directed["row"]
                    mutations = [("row", {**directed, "row": {**row, "index": row["index"] + 1}})]
                    if directed["relation"] == "Incompatible":
                        incompatible.append((i, group["model"], row["index"]))
                        if i != 7:  # The receiving-cut matrix already claims Exact at 7.
                            mutations.append(("relation", {**directed, "relation": "Exact"}))
                    for field, edited_ref in mutations:
                        with self.subTest(cut=i, model=group["model"], row=row["index"], field=field):
                            edited_group = {**group, "refs": [*refs[:k], {"Directed": edited_ref}, *refs[k+1:]]}
                            edited_cut = {**cut, "anchors": [*groups[:j], edited_group, *groups[j+1:]]}
                            self.rejects("ledgerCut", census._ledger_cuts,
                                         {**self.history, "cuts": [*cuts[:i], edited_cut, *cuts[i+1:]]},
                                         self.first, self.spans, self.directed,
                                         position=i, field="anchors", use=use, census_index=1222)
        self.assertEqual(incompatible, [(4, "H", 3), (4, "H", 4), (7, "P", 1), (8, "P", 7),
                                        (9, "P", 8), (11, "H", 8), (11, "H", 9),
                                        (13, "V", 8), (13, "V", 9)])

    def test_ledger_source_only_operands_reject_independent_changes(self):
        cuts = self.history["cuts"]
        cut = cuts[6]
        groups = cut["anchors"]
        refs = groups[2]["refs"]
        for i in (0, 1):
            source = refs[i]["SourceOnly"]
            operands = source["operands"]
            for field, operand in operands.items():
                if (i, field) in ((0, "counter"), (1, "hostLock")):
                    continue  # Already edited separately in the group matrix.
                edits = ((field, False),) if field != "lease" else tuple(
                    (f"lease.{name}", {**operand, name: 1 if name != "ticket" else "ticketA"})
                    for name in ("generation", "incarnation", "slotId", "ticket")
                )
                for path, value in edits:
                    with self.subTest(source=i, operand=path):
                        edited_source = {**source, "operands": {**operands, field: value}}
                        group = {**groups[2], "refs": [*refs[:i], {"SourceOnly": edited_source}, *refs[i+1:]]}
                        edited_cut = {**cut, "anchors": [*groups[:2], group, *groups[3:]]}
                        self.rejects("ledgerCut", census._ledger_cuts,
                                     {**self.history, "cuts": [*cuts[:6], edited_cut, *cuts[7:]]},
                                     self.first, self.spans, self.directed,
                                     position=6, field="anchors", use=self.first.use, census_index=1222)

    def test_ledger_partners_keep_receiving_sequence_and_incompatible_relation(self):
        partners = self.history["partners"]
        use = self.first.use
        self.assertEqual([i for i, p in enumerate(partners) if p["relation"] == "Incompatible"], [16, 17, 18])
        for i, partner in enumerate(partners):
            target = partner["target"]
            moved = {**target, "sequence": (target["sequence"] + 1) % 14}
            mutations = [("target sequence", {**partner, "target": moved})]
            if i in (16, 17, 18):
                mutations.append(("relation", {**partner, "relation": "Exact"}))
            for field, edited in mutations:
                with self.subTest(partner=i, field=field):
                    self.rejects("partner", census._partners, self.cases, self.publication,
                                 {**self.history, "partners": [*partners[:i], edited, *partners[i+1:]]},
                                 use, position=i, use=use, census_index=1222)

    def test_layout_rejects_an_escaped_duplicate_timing_key(self):
        member = b'"verificationElapsedSeconds": 180.885,'
        self.assertEqual(self.layout_raw.count(member), 1)
        duplicate = br'"verificationElapsed\u0053econds": 180.886,'
        self.rejects("duplicateKey", census._decode_layout, self.layout_raw.replace(member, member + duplicate))

    def test_nonjoined_dispatch_preserves_typed_open_and_two_counts(self):
        table = self.section["expectations"]
        field = "browserOptionsRequests"
        for n, entry, expected in ((4, 2, census._BaselineOpen()),
                                   (686, 48, census._Count(2)), (688, 49, census._Count(2))):
            with self.subTest(census=n, entry=entry):
                self.assertNotIn(n, self.coordinates)
                self.assertEqual(table["indexByCase"][n], entry)
                at = census._case_site(f"/expectations/entries/{entry}/dispatch")
                actual = table["entries"][entry]["dispatch"]
                typed = dict(census._check_dispatch(entry, at, actual, None, None))
                self.assertIs(type(typed[field]), type(expected))
                self.assertEqual(typed.pop(field), expected)
                self.assertEqual(len(typed), 20)
                self.assertTrue(all(value == census._Count(0) for value in typed.values()))

    def test_worked_authority_requires_obligations_at_each_position(self):
        steps = self.first.steps
        for i, step in enumerate(steps):
            with self.subTest(position=i):
                altered = replace(step, obligations=step.obligations[:-1])
                segment = replace(self.first, steps=(*steps[:i], altered, *steps[i+1:]))
                self.rejects("workedOffer", census._ledger_cuts, self.history, segment,
                             self.spans, self.directed, position=i, use=self.first.use,
                             census_index=1222)

    def test_worked_authority_checks_obligation_types_order_and_pins(self):
        steps = self.first.steps
        barrier, *launch_tail = steps[0].obligations
        *consume_prefix, transfer = steps[5].obligations
        head, frame, loan = transfer.related
        cases = (
            (0, "wrong position type", (replace(barrier, position=False), *launch_tail)),
            (0, "wrong clause bounds", (
                replace(barrier, clause=replace(barrier.clause, first=761)), *launch_tail,
            )),
            (0, "wrong gap site", (replace(barrier, at=steps[1].fault), *launch_tail)),
            (0, "wrong container type", list(steps[0].obligations)),
            (5, "reordered gaps", (*consume_prefix[:-1], transfer, consume_prefix[-1])),
            (5, "reordered earlier sites", (*consume_prefix, replace(transfer, related=(frame, head, loan)))),
            (5, "wrong earlier step", (
                *consume_prefix, replace(transfer, related=(head, frame, steps[5].local.pointer)),
            )),
            (5, "wrong source version", (*consume_prefix, replace(transfer, related=(
                replace(head, version=replace(head.version, revision="0" * 40)), frame, loan,
            )))),
        )
        for i, mutation, obligations in cases:
            with self.subTest(position=i, mutation=mutation):
                altered = replace(steps[i], obligations=obligations)
                segment = replace(self.first, steps=(*steps[:i], altered, *steps[i+1:]))
                self.rejects("workedOffer", census._ledger_cuts, self.history, segment,
                             self.spans, self.directed, position=i, use=self.first.use,
                             census_index=1222)

    def test_public_inspection_rejects_a_worked_offer_with_a_missing_obligation(self):
        blobs = _read_blobs(self.directory)
        materialize = census._worlds

        def omit_receipt_obligation(section):
            worlds, conflicts = materialize(section)
            index = 1222 - 1130
            world = worlds[index]
            segment = world.segments[-1]
            receipt = segment.steps[13]
            altered = replace(receipt, obligations=receipt.obligations[:-1])
            segment = replace(segment, steps=(*segment.steps[:13], altered))
            world = replace(world, segments=(*world.segments[:-1], segment))
            return (*worlds[:index], world, *worlds[index+1:]), conflicts

        with patch.object(census, "_worlds", side_effect=omit_receipt_obligation):
            self.assertEqual(census.inspect(blobs), census.Invalid(
                "workedOffer", census._CEREMONY, 1222, self.first.use, position=13,
            ))

    def test_worked_authority_rejects_leaf_changes_in_each_projection(self):
        for actor, run, position, record, leaf, changed, field in (
            ("S", "missingFetch_run", 9, "input", "fixture", "status_missing_mode", "inp.fixture"),
            ("S", "missingFetch_run", 16, "output", "priorSlot.progress", "prefix", "out.priorSlot.progress"),
            ("V", "advisoryStatus_run", 6, "state", "detail", "userV", "view.detail"),
            ("H", "parkReturn_run", 8, "state", "returnNotice", False, "s.returnNotice"),
            ("P", "signedOut_run", 8, "effect", "effect.released",
             ["database", "host", "exclusion"], "effect.released"),
        ):
            with self.subTest(actor=actor, row=position, field=field):
                source = self.directed[actor]
                edge_id = source["vectors"][run][position - 1]
                edge = source["edges"][edge_id]
                altered = {**self.directed, actor: {**source, "edges": {
                    **source["edges"], edge_id: {**edge, record: {**edge[record], leaf: changed}},
                }}}
                self.rejects("directedAuthorityLeaf", census._first_ledger, self.cases, self.ledger,
                             self.spans, altered, self.layout, self.publication, self.first,
                             position=position, field=f"{run}/{field}", census_index=1222)
        binding = self.directed["B"]
        initial = binding["initRow"]
        altered = {**self.directed, "B": {**binding, "initRow": {
            **initial, "s": {**initial["s"], "consumed": ["A"]},
        }}}
        self.rejects("directedAuthorityLeaf", census._directed_facts, altered, self.layout,
                     position=0, field="B/init/s.consumed", census_index=1222)

    def test_worked_authority_rejects_compensating_selector_edits(self):
        selector = self.directed["S"]
        run = "missingFetch_run"
        original = selector["vectors"][run]
        vector = list(original)
        edges = dict(selector["edges"])
        first, second = vector[8:10]
        vector[8:10] = [second, first]
        edges[first], edges[second] = edges[second], edges[first]
        altered = {**self.directed, "S": {
            **selector, "vectors": {**selector["vectors"], run: vector}, "edges": edges,
        }}
        self.rejects("directedAuthorityEdge", census._directed_facts, altered, self.layout,
                     position=9, field=run, census_index=1222)
        fixture = "status_duplicate_dest"
        altered = {**self.directed, "S": {**selector, "heads": {
            **selector["heads"], fixture: {**selector["heads"][fixture], "dest": "empty"},
        }}}
        self.rejects("directedSelectorHead", census._directed_facts, altered, self.layout,
                     position=13, census_index=1222)

    def test_worked_authority_rejects_all_seventy_group_changes(self):
        cuts = self.history["cuts"]
        for i, cut in enumerate(cuts):
            for j, group in enumerate(cut["anchors"]):
                with self.subTest(cut=i, model=group["model"]):
                    groups = list(cut["anchors"])
                    groups[j] = {**group, "refs": group["refs"][1:]}
                    edited = {**cut, "anchors": groups}
                    history = {**self.history, "cuts": [*cuts[:i], edited, *cuts[i+1:]]}
                    self.rejects("ledgerCut", census._ledger_cuts, history,
                                 self.first, self.spans, self.directed, position=i, field="anchors",
                                 use=self.first.use, census_index=1222)
        cut = cuts[6]
        for j, field, changed in ((0, "counter", 0), (1, "hostLock", "busy")):
            groups = list(cut["anchors"])
            refs = list(groups[2]["refs"])
            source = refs[j]["SourceOnly"]
            refs[j] = {"SourceOnly": {**source, "operands": {**source["operands"], field: changed}}}
            groups[2] = {**groups[2], "refs": refs}
            history = {**self.history, "cuts": [*cuts[:6], {**cut, "anchors": groups}, *cuts[7:]]}
            self.rejects("ledgerCut", census._ledger_cuts, history, self.first, self.spans,
                         self.directed, position=6, field="anchors", use=self.first.use, census_index=1222)
        groups = list(cut["anchors"])
        first, second, gap = groups[2]["refs"]
        groups[2] = {**groups[2], "refs": [second, first, gap]}
        history = {**self.history, "cuts": [*cuts[:6], {**cut, "anchors": groups}, *cuts[7:]]}
        self.rejects("ledgerCut", census._ledger_cuts, history, self.first, self.spans, self.directed,
                     position=6, field="anchors", use=self.first.use, census_index=1222)

    def test_worked_authority_rejects_compensating_port_changes(self):
        cuts = self.history["cuts"]
        for producer, port, consumer in (
            (0, "ready", 2), (1, "request", 2), (2, "head", 3), (3, "frame", 4),
            (4, "loan", 5), (5, "admitted", 6), (6, "decision", 7), (7, "frame", 8),
            (8, "call", 9), (9, "result", 10), (10, "disposition", 11), (11, "return", 12),
            (1, "intent", 13),
        ):
            with self.subTest(producer=producer, port=port, consumer=consumer):
                edited = list(cuts)
                edited[producer] = {**cuts[producer], "produces": [
                    "substitute" if name == port else name for name in cuts[producer]["produces"]
                ]}
                edited[consumer] = {**cuts[consumer], "consumes": [
                    {**ref, "port": "substitute"} if ref["sequence"] == producer and ref["port"] == port
                    else ref for ref in cuts[consumer]["consumes"]
                ]}
                self.rejects("ledgerCut", census._ledger_cuts, {**self.history, "cuts": edited},
                             self.first, self.spans, self.directed, position=producer, field="produces",
                             use=self.first.use, census_index=1222)

    def test_worked_authority_rejects_all_nineteen_partner_reason_and_target_changes(self):
        partners = self.history["partners"]
        for i, partner in enumerate(partners):
            for field, replacement in (
                ("reason", "UnsupportedClaim"), ("target", {**partner["target"], "port": "intent"}),
            ):
                with self.subTest(partner=i, field=field):
                    edited = {**partner, field: replacement}
                    history = {**self.history, "partners": [*partners[:i], edited, *partners[i+1:]]}
                    self.rejects("partner", census._partners, self.cases, self.publication, history,
                                 self.first.use, position=i, use=self.first.use, census_index=1222)

    def test_worked_authority_rejects_a_publication_handoff_with_no_credit(self):
        family = "publication_matrix"
        publication = self.cases[family]
        tables = publication["tables"]
        index = tables["steps"][23491][1][0]
        literals = list(tables["stepLiterals"])
        literals[index] = [*literals[index][:-1], 0]
        edited = {**self.cases, family: {
            **publication, "tables": {**tables, "stepLiterals": literals},
        }}
        self.rejects("publicationPartnerOperand", census._partners, edited,
                     self.publication, self.history, self.first.use, position=0, census_index=44503)

    def test_worked_authority_rejects_seeded_snapshot_state(self):
        tables = self.section["tables"]
        snapshots = tables["snapshots"]
        entries = list(snapshots["entries"])
        pair = entries[12]
        after = pair["after"]
        entries[12] = {**pair, "after": {**after, "tracked": {
            **after["tracked"], "settledSlot": "empty",
        }}}
        cases = {**self.cases, "ceremony_matrix": {**self.section, "tables": {
            **tables, "snapshots": {**snapshots, "entries": entries},
        }}}
        self.rejects("workedSnapshot", census._first_ledger, cases, self.ledger,
                     self.spans, self.directed, self.layout, self.publication, self.first,
                     field="after", use=self.first.use, census_index=1222)

    def test_additional_authority_blobs_are_required_at_the_public_boundary(self):
        raw = _read_blobs(self.directory)
        for position in range(35, 41):
            version, _, _ = census._PINS[position]
            data = raw[version]
            impostor = census.Version(version.path, "0" * 40)
            missing = {site: blob for site, blob in raw.items() if site != version}
            for rule, candidate in (
                ("blobMembership", missing),
                ("missingBlob", {**missing, impostor: data}),
                ("blobSize", {**raw, version: data[:-1]}),
                ("blobDigest", {**raw, version: bytes([data[0] ^ 1]) + data[1:]}),
            ):
                with self.subTest(position=position, rule=rule):
                    expected = census.Invalid(rule, position=None if rule == "blobMembership" else position)
                    self.assertEqual(census.inspect(candidate), expected)

    def test_ledger_authority_rejects_in_bounds_edits_and_reordered_sources(self):
        raw = census._read_pins(_read_blobs(self.directory))
        sources = self.ledger["sources"]
        # modelRuns is frozen even when no first-ledger fact uses the clause.
        position = 9
        record = sources[position]
        clauses = record["clauses"]
        key = "modelRuns"
        first, current, third, *rest = clauses
        self.assertEqual(current["key"], key)
        for edited, rule, field in (
            ([first, {**current, "first": 71}, third, *rest], "spanAuthority", key),
            ([first, {**current, "last": 75}, third, *rest], "spanAuthority", key),
            ([first, {**current, "key": "modelLaunch"}, third, *rest], "spanAuthority", key),
            ([first, third, current, *rest], "spanAuthority", key),
            ([first, {**current, "last": True}, third, *rest], "spanBounds", None),
            ([first, {**current, "key": first["key"]}, third, *rest], "spanBounds", None),
        ):
            candidate = [*sources[:position], {**record, "clauses": edited}, *sources[position + 1:]]
            with self.subTest(edited=edited[1]):
                self.rejects(rule, census._source_spans,
                             {**self.ledger, "sources": candidate}, raw,
                             position=position, field=field)
        for edited in (clauses[:-1], [*clauses, clauses[-1]]):
            candidate = [*sources[:position], {**record, "clauses": edited}, *sources[position + 1:]]
            self.rejects("spanCount", census._source_spans,
                         {**self.ledger, "sources": candidate}, raw, position=position)
        reordered = list(sources)
        reordered[9], reordered[17] = reordered[17], reordered[9]
        self.rejects("sourceVersion", census._source_spans,
                     {**self.ledger, "sources": reordered}, raw, position=9)
        self.assertEqual(census._source_spans(self.ledger, raw), self.spans)
        self.assertEqual(len(self.spans), 132)

    def test_scoped_authority_checks_every_span_and_preserves_section_roles(self):
        raw = census._read_pins(_read_blobs(self.directory))
        scoped = census._scoped_source_spans(raw)
        self.assertEqual(len(scoped), 53)
        census._section_authorities(self.cases, self.spans, scoped)
        # Change bytes inside a join-plan segment that has its own scope.
        lines = raw[census._PLAN].splitlines(keepends=True)
        lines[399] = bytes([lines[399][0] ^ 1]) + lines[399][1:]
        self.rejects("spanDigest", census._scoped_source_spans,
                     {**raw, census._PLAN: b"".join(lines)}, position=0, field="joinPlanControls")

        for family, key, change in (
            ("ceremony_matrix", "durable", {"lines": [98, 101]}),
            ("head_matrix", "numeric", {"clause": "Existing admission and health"}),
            ("head_matrix", "devices", {"lines": [88, 129]}),
            ("installed_matrix", "installed", {"fileRevision": census._MODEL_CONTRACT}),
            ("installed_matrix", "installed", {"reviewedRevision": census._EXTERNAL}),
        ):
            with self.subTest(family=family, key=key, change=change):
                section = self.cases[family]
                refs = section["references"]
                candidate = {**section, "references": {**refs, key: {**refs[key], **change}}}
                report = self.rejects("caseAuthority", census._section_authorities,
                                      {**self.cases, family: candidate}, self.spans, scoped, field=key)
                self.assertEqual(report.family, family)
        # Identical hashes at two revisions do not make them interchangeable.
        family = census._PUBLICATION
        section = self.cases[family]
        refs = section["references"]
        key = "bindingMembership"
        edited = list(refs[key])
        edited[1] = census._MODEL_CONTRACT
        candidate = {**section, "references": {**refs, key: edited}}
        self.rejects("caseAuthority", census._section_authorities,
                     {**self.cases, family: candidate}, self.spans, scoped, field=key)
        family = census._CUSTODY
        section = self.cases[family]
        refs = section["references"]
        key = "binding"
        edited = {**refs["clauses"][key], "source": "Ssn"}
        candidate = {**section, "references": {**refs, "clauses": {**refs["clauses"], key: edited}}}
        self.rejects("caseAuthority", census._section_authorities,
                     {**self.cases, family: candidate}, self.spans, scoped, field=key)

    def test_source_pin_review_gap_keeps_its_designated_pointer_source(self):
        gaps = self.ledger["gaps"]
        gap = gaps[0]
        self.assertEqual(gap["id"], "sourcePinReview")
        altered = {**gap, "at": {**gap["at"], "source": census._CENSUS_PLAN.path}}
        self.rejects("ledgerGap", census._ledger_gaps, self.cases,
                     {**self.ledger, "gaps": [altered, *gaps[1:]]}, self.spans,
                     self.directed, self.first.use, position=0, use=self.first.use)

    def test_ledger_authority_rejects_a_local_pointer_used_as_cut_input(self):
        cuts = self.history["cuts"]
        cut = cuts[0]
        local = cut["local"]["pointer"]
        self.assertEqual(local["source"], cut["input"]["source"])
        self.assertNotEqual(local["path"], cut["input"]["path"])
        altered = {**self.history, "cuts": [{**cut, "input": local}, *cuts[1:]]}
        self.rejects("ledgerCut", census._ledger_cuts, altered, self.first, self.spans,
                     self.directed, position=0, field="input", use=self.first.use)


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
        raise SystemExit(_pristine(args.pristine))
    PinnedControls.directory = args.blobs
    unittest.main(argv=[__file__, *options])
