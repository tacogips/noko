"""Read independently pinned version 1 review documents before owner planning."""
from collections.abc import Mapping
from copy import deepcopy
from dataclasses import dataclass, field
import os
from pathlib import Path
from types import MappingProxyType
from typing import Any

from corpus_compare import _decode
from held import Mark, directory, read, recheck
from inventory import Input, VECTOR_SHA
import check_modes
import review_schema_v1 as schema


@dataclass(frozen=True)
class ReviewIndex:
    index_mark: Mark
    record_marks: Mapping[str, Mark]
    _records: dict[str, dict[str, Any]] = field(repr=False)

    @property
    def records(self) -> dict[str, dict[str, Any]]:
        """Return a copy of the validated records for the owner plan."""
        return deepcopy(self._records)

    def recheck(self) -> None:
        """Recheck pinned bytes and file identities before dispatch or closure."""
        for mark in (self.index_mark, *self.record_marks.values()):
            recheck(mark)


def _read_record(pin: Input, label: str, excluded_roots: tuple[Path, ...]) -> tuple[Mark, dict[str, Any]]:
    schema.absolute(str(pin.path), f"{label}.path")
    schema.hex_string(pin.sha256, 64, f"{label}.sha256")
    schema.require(not any(pin.path.is_relative_to(root) for root in excluded_roots),
                   f"{label}: review file overlaps a protected root")
    mark, raw = read(pin.path, expected=pin.sha256, cap=schema.MAX_LOG)
    schema.require(mark.identity[4] == os.geteuid(), f"{label}: review file belongs to another user")
    record = _decode(raw)
    schema.require(type(record) is dict, f"{label}: expected a JSON object")
    return mark, record


def _check_package_sources(records, checkout: Path, tracked_sources: frozenset[Path]) -> None:
    image = checkout / schema.IMAGE_PACKAGE.lstrip("/")
    replay = checkout / schema.REPLAY_PACKAGE.lstrip("/")
    rosters = records["rosters"]
    schema.literal(rosters["guardSource"]["path"], str(checkout / schema.GUARD_SOURCE[1:]),
                   "rosters.guardSource.path")
    schema.literal(rosters["probeSource"]["path"], str(replay / "probes.py"), "rosters.probeSource.path")
    image_files, replay_files = (
        {path for path in tracked_sources if path.parent == package and path.suffix == ".odin"}
        for package in (image, replay)
    )
    image_runtime = {path for path in image_files if not path.name.endswith("_test.odin")}
    replay_runtime = {path for path in replay_files if not path.name.endswith("_test.odin")}
    schema.require(image_runtime and replay_runtime, "missing tracked package sources")
    expected = {
        "replay": image_runtime | replay_runtime,
        "desktopimageTests": image_files,
        "replayTests": image_runtime | replay_files,
    }
    for mode, targets in records["builds"]["byMode"].items():
        for target, record in targets.items():
            sources = {Path(path) for path in record["dependencies"]["source_files"]}
            local = {path for path in sources if path.parent in (image, replay)}
            schema.literal(local, expected[target], f"builds.{mode}.{target}: tracked package sources differ")


def load_index(index: Input, *, checkout: Path, revision: str, raven: str,
               modes: tuple[str, ...], archive: Path, tracked_sources: frozenset[Path],
               excluded_roots: tuple[Path, ...] = ()) -> ReviewIndex:
    """Validate review documents against independent pins and checkout inputs.

    The caller supplies the checked revision, Raven gitlink, selected modes,
    physical archive, and absolute package source paths from that revision.
    Hold archive custody and authenticate referenced artifacts in the owner.
    """
    # Keep the existing diagnostic's additional checks for every selected mode.
    from check import load_review

    schema.hex_string(revision, 40, "expected revision")
    schema.hex_string(raven, 40, "expected Raven commit")
    schema.literal(modes, check_modes.select(("none", "speed")), "selected modes")
    schema.absolute(str(checkout), "checkout")
    schema.absolute(str(archive), "archive")
    index_mark, body = _read_record(index, "index", excluded_roots)
    schema.fields(body, ("version", "revision", "raven", "modes", *schema.RECORDS), "index")
    for key, expected in (("version", 1), ("revision", revision), ("raven", raven), ("modes", list(modes))):
        schema.literal(body[key], expected, f"index.{key}")

    paths = {str(index.path)}
    for name in schema.RECORDS:
        ref = body[name]
        schema.input_ref(ref, f"index.{name}")
        schema.require(ref["path"] not in paths, f"index.{name}: repeated review path")
        paths.add(ref["path"])

    marks, records = {}, {}
    identities = {index_mark.identity[:2]}
    for name in schema.RECORDS:
        ref = body[name]
        mark, records[name] = _read_record(Input(Path(ref["path"]), ref["sha256"]), name, excluded_roots)
        schema.require(mark.identity[:2] not in identities, f"index.{name}: reused review file identity")
        identities.add(mark.identity[:2])
        marks[name] = mark

    schema.validate(body, records, modes=modes)
    diagnostic = records["diagnostic"]
    schema.literal(diagnostic["archive"], str(archive), "diagnostic.archive")
    schema.literal(diagnostic["vectorSha256"], VECTOR_SHA, "diagnostic.vectorSha256")
    with directory(checkout), directory(archive):
        _check_package_sources(records, checkout, tracked_sources)
        pin = marks["diagnostic"]
        for mode in modes:
            mark, _, _, version, _, _ = load_review(pin.path, pin.sha256, checkout, revision, archive, mode)
            schema.literal(mark, pin, "diagnostic: file changed between validation reads")
            schema.literal(records["builds"]["compilerVersion"], version, "builds.compilerVersion")
        result = ReviewIndex(index_mark, MappingProxyType(marks), records)
        result.recheck()
    return result
