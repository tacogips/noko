"""Frozen standalone companion fixture inputs and expected inventories."""

from pathlib import Path
from typing import NamedTuple


class Member(NamedTuple):
    path: str
    kind: str
    mode: int


SETS = ("voice", "apple", "both")
ROOT = Member(".", "dir", 0o700)
METADATA = (
    Member("manifest.sig", "file", 0o600),
    Member("manifest.v1", "file", 0o600),
)
PAIR = (
    Member("bin", "dir", 0o700),
    Member("bin/noko", "exe", 0o755),
    Member("bin/noko-storage", "exe", 0o755),
)
APPLE = (
    Member("bin/NokoAppleNotifier.app", "dir", 0o755),
    Member("bin/NokoAppleNotifier.app/Contents", "dir", 0o755),
    Member("bin/NokoAppleNotifier.app/Contents/Info.plist", "file", 0o644),
    Member("bin/NokoAppleNotifier.app/Contents/MacOS", "dir", 0o755),
    Member("bin/NokoAppleNotifier.app/Contents/MacOS/NokoAppleNotifier", "exe", 0o755),
    Member("bin/NokoAppleNotifier.app/Contents/_CodeSignature", "dir", 0o755),
    Member("bin/NokoAppleNotifier.app/Contents/_CodeSignature/CodeResources", "file", 0o644),
)
VOICE = (
    Member("libexec", "dir", 0o700),
    Member("libexec/noko", "dir", 0o700),
    Member("libexec/noko/noko-voice-capture", "exe", 0o755),
    Member("libexec/noko/noko-voice-capture.sha256", "file", 0o600),
)
PAYLOADS = {
    "voice": (*PAIR, *VOICE),
    "apple": (PAIR[0], *APPLE, *PAIR[1:]),
    "both": (PAIR[0], *APPLE, *PAIR[1:], *VOICE),
}

# Content samples for the literal manifests. These are inert bytes.
HOST_BYTES = {
    "voice": b"fixture host voice\n",
    "apple": b"fixture host apple\n",
    "both": b"fixture host both\n",
}
FILE_BYTES = {
    "bin/noko-storage": b"fixture storage\n",
    "bin/NokoAppleNotifier.app/Contents/Info.plist": b"fixture plist\n",
    "bin/NokoAppleNotifier.app/Contents/MacOS/NokoAppleNotifier": b"fixture Apple notifier\n",
    "bin/NokoAppleNotifier.app/Contents/_CodeSignature/CodeResources": b"fixture resource seal\n",
    "libexec/noko/noko-voice-capture": b"fixture voice capture\n",
    "libexec/noko/noko-voice-capture.sha256": (
        b"5bd6488df29ef46b69ebba7766c9913108c99cc108c22b0afb3b98544eb0ccac\n"
    ),
}

# Inventories exclude the enclosing archive/app path. Snapshot their contents
# independently when exercising the existing release controls.
FORMULA_ARCHIVE = ("noko", "noko-storage")
DESKTOP_APP = (
    Member("Contents", "dir", 0o755),
    Member("Contents/Info.plist", "file", 0o644),
    Member("Contents/MacOS", "dir", 0o755),
    Member("Contents/MacOS/noko", "exe", 0o755),
    Member("Contents/MacOS/noko-app", "exe", 0o755),
    Member("Contents/MacOS/noko-storage", "exe", 0o755),
    Member("Contents/Resources", "dir", 0o755),
    Member("Contents/Resources/NokoAppIcon.icns", "file", 0o644),
)


def manifest_bytes(selection: str) -> bytes:
    if selection not in SETS:
        raise ValueError(f"unknown fixture set: {selection}")
    return Path(__file__).with_name(f"oracle-{selection}.manifest.v1").read_bytes()


def prefix_inventory(selection: str) -> tuple[Member, ...]:
    return (ROOT, *sorted((*METADATA, *PAYLOADS[selection])))


def kit_inventory(selection: str) -> tuple[Member, ...]:
    return (
        ROOT,
        *METADATA,
        Member("noko-companion-install", "exe", 0o755),
        Member("payload", "dir", 0o700),
        *(Member(f"payload/{path}", kind, mode) for path, kind, mode in PAYLOADS[selection]),
    )


class Edit(NamedTuple):
    name: str
    before: bytes
    after: bytes
    sets: tuple[str, ...] = SETS


# Each vector changes one field, one member record, or one framing boundary.
# Except for the one ordering case, unchanged bytes keep their original order.
BIN_ROW = b"bin dir 0700 0 - - -\n"
STORAGE_DIGEST = b"64fe53547c695e38de8f6f10e8c2f62b99e4f5c248a552efd35a35910eae9302"
STORAGE_ID = b"com.tacogips.noko.storage"
STORAGE_CDHASH = b"4444444444444444444444444444444444444444"
MANIFEST_EDITS = (
    Edit("unknown_format", b"noko.companions.v1", b"noko.companions.v2"),
    Edit("version", b"1.2.3 ", b"invalid "),
    Edit("commit_width", b"a" * 40, b"a" * 39),
    Edit("commit_case", b"a" * 40, b"A" + b"a" * 39),
    Edit("build_digest_width", b" darwin-arm64", b"0 darwin-arm64"),
    Edit("target", b" darwin-arm64 ", b" darwin-amd64 "),
    Edit("deployment_floor", b" 14.0 ", b" 014.0 "),
    Edit("team_missing", b" FIXTURE001 ", b" - "),
    Edit("team_non_ascii", b" FIXTURE001 ", b" FIXTURE00\xff "),
    Edit("protocol", b" 1\n" + BIN_ROW, b" 2\n" + BIN_ROW),
    Edit("path_alias", b"bin/noko-storage exe", b"bin/./noko-storage exe"),
    Edit("path_traversal", b"bin/noko-storage exe", b"bin/../noko-storage exe"),
    Edit("path_empty_component", b"bin/noko-storage exe", b"bin//noko-storage exe"),
    Edit("path_absolute", b"bin/noko-storage exe", b"/bin/noko-storage exe"),
    Edit("path_case", b"bin/noko-storage exe", b"bin/Noko-storage exe"),
    Edit("path_nul", b"bin/noko-storage exe", b"bin/noko\x00-storage exe"),
    Edit("kind", b"bin/noko-storage exe", b"bin/noko-storage link"),
    Edit("mode", b"bin/noko-storage exe 0755", b"bin/noko-storage exe 0775"),
    Edit("mode_width", b"bin/noko-storage exe 0755", b"bin/noko-storage exe 755"),
    Edit("mode_non_octal", b"bin/noko-storage exe 0755", b"bin/noko-storage exe 0785"),
    Edit("length_leading_zero", b" 16 " + STORAGE_DIGEST, b" 016 " + STORAGE_DIGEST),
    Edit("length_negative", b" 16 " + STORAGE_DIGEST, b" -16 " + STORAGE_DIGEST),
    Edit("length_overflow", b" 16 " + STORAGE_DIGEST, b" 18446744073709551616 " + STORAGE_DIGEST),
    Edit("directory_length", BIN_ROW, b"bin dir 0700 1 - - -\n"),
    Edit("directory_digest", BIN_ROW, b"bin dir 0700 0 " + STORAGE_DIGEST + b" - -\n"),
    Edit("digest_missing", STORAGE_DIGEST, b"-"),
    Edit("digest_width", STORAGE_DIGEST, STORAGE_DIGEST[:-1]),
    Edit("digest_case", STORAGE_DIGEST, b"64FE" + STORAGE_DIGEST[4:]),
    Edit("signing_id_missing", STORAGE_ID, b"-"),
    Edit("signing_id_token", STORAGE_ID, b"com.tacogips/noko.storage"),
    Edit("signing_id_long", STORAGE_ID, b"x" * 1024),
    Edit("cdhash_missing", STORAGE_CDHASH, b"-"),
    Edit("cdhash_width", STORAGE_CDHASH, STORAGE_CDHASH[:-1]),
    Edit("cdhash_case", STORAGE_CDHASH, b"A" + STORAGE_CDHASH[1:]),
    Edit("nonexec_signing_id", BIN_ROW, b"bin dir 0700 0 - " + STORAGE_ID + b" -\n"),
    Edit("nonexec_cdhash", BIN_ROW, b"bin dir 0700 0 - - " + STORAGE_CDHASH + b"\n"),
    Edit("missing_member", BIN_ROW, b""),
    Edit("duplicate_member", BIN_ROW, BIN_ROW + BIN_ROW),
    Edit("extra_member", BIN_ROW, b"backup dir 0700 0 - - -\n" + BIN_ROW),
    Edit("blank_line", BIN_ROW, BIN_ROW + b"\n"),
    Edit("crlf", BIN_ROW, BIN_ROW[:-1] + b"\r\n"),
    Edit("double_space", BIN_ROW, b"bin  dir 0700 0 - - -\n"),
    Edit("tab", BIN_ROW, b"bin\tdir 0700 0 - - -\n"),
    Edit("missing_column", BIN_ROW, b"bin dir 0700 0 - -\n"),
    Edit("extra_column", BIN_ROW, b"bin dir 0700 0 - - - -\n"),
    Edit("manifest_too_large", b"1.2.3 ", b"x" * 65537 + b" "),
    Edit("voice_sidecar_mode", b".sha256 file 0600 ", b".sha256 file 0644 ", ("voice", "both")),
    Edit("apple_resource_mode", b"CodeResources file 0644 ", b"CodeResources file 0600 ", ("apple", "both")),
)


def rejected_manifests(selection: str) -> dict[str, bytes]:
    """Materialize exact bad inputs from one edit to the clean input."""
    clean = manifest_bytes(selection)
    cases = {}
    for edit in MANIFEST_EDITS:
        if selection in edit.sets:
            if clean.count(edit.before) != 1:
                raise ValueError(f"fixture anchor must occur once: {selection}/{edit.name}")
            cases[edit.name] = clean.replace(edit.before, edit.after, 1)

    lines = clean.splitlines(keepends=True)
    set_token = b" " + selection.encode("ascii") + b" 1\n"
    cases["set_unknown"] = clean.replace(set_token, b" neither 1\n", 1)
    other = b"both" if selection != "both" else b"voice"
    cases["set_membership_mismatch"] = clean.replace(set_token, b" " + other + b" 1\n", 1)
    cases["unsorted_members"] = b"".join((*lines[:2], lines[3], lines[2], *lines[4:]))
    cases["missing_final_lf"] = clean[:-1]
    return cases


class Control(NamedTuple):
    name: str
    change: str
    refusal_boundary: str
    sets: tuple[str, ...] = SETS


# Each integration control starts with the corresponding clean fixture. These
# inputs describe future fixture injections, not actions taken by this module.
OFFLINE_CONTROLS = (
    Control("pin", "change one lowercase hex digit in the external manifest pin", "pin"),
    Control("key", "verify against a different fixture public key", "authentication"),
    Control("signature_missing", "omit manifest.sig", "kit_inventory"),
    Control("signature_invalid", "change one byte of the detached signature", "authentication"),
    Control("signature_trailing", "append one byte to the detached signature", "authentication"),
    Control("signature_size", "replace manifest.sig with 129 bytes", "metadata_bounds"),
    Control("manifest_tampered", "mutate a manifest digest and leave the original signature", "authentication"),
    Control("build", "give the host a different embedded build identity", "host_binding"),
    Control("version", "give the host a different embedded release version", "host_binding"),
    Control("role", "give the storage worker the host signing ID", "role_identity"),
    Control("team_empty", "report no team for the storage worker", "role_identity"),
    Control("team_mismatch", "report a different team for the storage worker", "role_identity"),
    Control("mode", "make bin/noko-storage mode 0775", "tree_verification"),
    Control("owner", "give bin/noko-storage an unapproved synthetic owner", "tree_verification"),
    Control("executable", "change one byte of bin/noko-storage", "tree_verification"),
    Control("voice_pair", "replace helper and matching sidecar together", "tree_verification", ("voice", "both")),
    Control("sealed_resource", "change one byte of CodeResources", "tree_verification", ("apple", "both")),
    Control("entitlement", "add one unapproved entitlement to the Apple role", "role_identity", ("apple", "both")),
    Control("path", "change the spelling of bin/noko-storage", "tree_verification"),
    Control("symlink", "replace bin/noko-storage with a symbolic link", "tree_verification"),
    Control("hardlink", "give bin/noko-storage a second link", "tree_verification"),
    Control("acl", "attach a disallowed ACL to bin/noko-storage", "tree_verification"),
    Control("size", "report a length one byte shorter than the pinned length", "tree_verification"),
    Control("eof", "return EOF before the pinned length after the length check", "tree_verification"),
    Control("missing", "omit bin/noko-storage", "tree_verification"),
    Control("excess", "add payload/extra", "tree_verification"),
    Control("side_file", "add an unexpected file next to manifest.sig", "kit_inventory"),
    Control("parent_swap", "replace the held parent name before publication", "prepublication_rebind"),
    Control("occupied", "preseed the destination with a foreign tree", "exclusive_publish"),
    Control("dangling", "preseed the destination with a dangling link", "exclusive_publish"),
    Control("early_success", "report installed before sync and checked reopen", "durability_observation"),
    Control("replacement", "permit rename over an existing destination", "preserved_destination"),
)
