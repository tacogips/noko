"""Check installed help, exact lookup, migration names and frozen catalog bytes."""
import argparse
import json
from pathlib import Path
import re
import subprocess

from harness import box

# Independent from guides and registry. HELD is publicly described with its hold.
EXPECTED = {
    "docs": "document_get document_create document_update",
    "sheets": """
        spreadsheet_get spreadsheet_filter values_get values_batch_get values_filter
        metadata_get metadata_search spreadsheet_create spreadsheet_update sheet_copy
        values_append values_update values_clear values_batch_update values_filter_update
        values_batch_clear values_filter_clear
    """,
    "drive": """
        about_get changes_start changes_list drives_list drives_get files_list files_get
        files_download files_export permissions_list permissions_get comments_list comments_get
        replies_list replies_get revisions_list revisions_get revisions_download folders_create
        files_upload files_copy files_rename files_move files_trash files_untrash files_delete
        permissions_create permissions_update permissions_delete comments_create comments_update
        comments_delete replies_create replies_update replies_delete revisions_update
    """,
    "calendar": "calendars events event free_busy raw_read create update delete raw_write raw_delete",
    "gmail": """
        profile labels message_get thread_get attachment_get messages_list messages_search threads_list
        collect resume digest drafts_list draft_get draft_create draft_create_mail draft_update
        draft_reply draft_forward send_message send_reply send_forward draft_delete send_draft
        modify_message_labels trash_message untrash_message delete_message modify_thread_labels
        trash_thread untrash_thread delete_thread batch_modify_message_labels batch_delete_messages
        create_label update_label delete_label import_message insert_message
    """,
}
CROSSWALK = (
    ("google-docs-gateway-read", "noko/google-docs-read", "docs"),
    ("google-docs-gateway-write", "noko/google-docs-write", "docs"),
    ("google-sheet-gateway-read", "noko/google-sheet-read", "sheets"),
    ("google-sheet-gateway-write", "noko/google-sheet-write", "sheets"),
    ("google-drive-gateway-read", "noko/google-drive-read", "drive"),
    ("google-drive-gateway-write", "noko/google-drive-write", "drive"),
    ("gmail-gateway-read", "noko/gmail-read", "gmail"),
    ("gmail-gateway-reader", "noko/gmail-read", "gmail"),
    ("gmail-gateway-draft", "noko/gmail-draft", "gmail"),
    ("gmail-gateway-sender", "noko/gmail-send", "gmail"),
    ("gmail-collect", "noko/gmail-collect", "gmail"),
    ("gmail-digest", "noko/gmail-digest", "gmail"),
    (None, "noko/google-calendar-read", "calendar"),
    (None, "noko/google-calendar-write", "calendar"),
    (None, "noko/gmail-threads", "gmail"),
    (None, "noko/gmail-message-box", "gmail"),
)
HELP_ID = re.compile(rb"^  (noko\.\S+)  ", re.MULTILINE)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("baseline", type=Path, help="Shipped CLI from before the saved-productivity changes")
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    home = args.root.resolve()
    home.mkdir(mode=0o700)
    env = {"HOME": str(home), "TMPDIR": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C"}

    def invoke(binary, tail):
        run = subprocess.run([*box(()), str(binary.resolve()), *tail], cwd=home, env=env,
                             capture_output=True, timeout=30)
        return run.returncode, run.stdout, run.stderr

    def call(*tail, status=0):
        code, out, err = invoke(args.binary, tail)
        assert code == status, (tail, code, err)
        assert (out and not err) if status == 0 else (err and not out), tail
        return out

    root = call("--help")
    frozen_ids = HELP_ID.findall(root)
    assert len(frozen_ids) == len(set(frozen_ids)) == 181
    frozen_tails = [
        ("--help",), ("gdocs", "--help"), ("gmail", "--help"), ("calendar", "--help"),
        ("connector", "gmail", "--help"), ("connector", "gmail", "draft_create", "--help"),
        ("connector", "gmail", "send", "--help"), ("connector", "google-service", "--help"),
        ("plugin", "search", "gmail"), ("plugin", "search", "google-documents"),
        ("plugin", "search", "calendar"), ("plugin", "search", "gmail-gateway"),
    ]
    extension_ids = []
    for family in ("wrike", "resend", "google-document-ocr"):
        tail = ("connector", family, "--help", "--operations")
        extension_ids.extend(HELP_ID.findall(call(*tail)))
        frozen_tails.append(tail)
    assert len(extension_ids) == len(set(extension_ids)) == 36
    for tail in frozen_tails:
        assert invoke(args.baseline, tail) == invoke(args.binary, tail), tail

    saved = set()
    for family, suffixes in EXPECTED.items():
        suffixes = suffixes.split()
        listing = call("connector", family, "--help", "--operations")
        ids = [f"noko.connector.{family}.{op}".encode() for op in suffixes]
        assert HELP_ID.findall(listing) == ids
        assert not saved.intersection(ids)
        saved.update(ids)
        blocks = []
        for suffix, qualified in zip(suffixes, ids, strict=True):
            block = call("connector", family, suffix, "--help", "--operation")
            assert HELP_ID.findall(block) == [qualified]
            assert f"--connector-grant {family}.{suffix}@fixture".encode() in block
            assert b"    role:    " in block and b"    effect:  " in block and b"    fields:  " in block
            line, = [line for line in block.splitlines() if line.startswith(b"    example: ")]
            example = json.loads(line.removeprefix(b"    example: "))
            assert example["op"] == f"{family}.{suffix}" and example["account"] == "fixture"
            if family != "gmail" or suffix not in ("collect", "resume", "draft_create"):
                assert type(example["version"]) is int and example["version"] == 1
                assert isinstance(example["operands"], dict)
            if suffix == "send_draft":
                assert b"effect:  held\n" in block
            blocks.append(block)
        assert listing == b"".join(blocks)
        first = suffixes[0]
        for bad in ("", f"{family}.{first}", first.upper(), "auth", "not-a-row"):
            call("connector", family, bad, "--help", "--operation", status=2)
        call("connector", family, "--help", "--operations", "--operations", status=2)
        call("connector", family, first, "--help", "--operation", "--account", "fixture", status=2)
    assert not saved.intersection(frozen_ids + extension_ids)
    for retained, official, destination in CROSSWALK:
        for suffix in filter(None, (retained, official)):
            call("connector", destination, suffix, "--help", "--operation", status=2)
    call("connector", "gmail", "send", "--help", status=2)
    call("connector", "docs", "spreadsheet_get", "--help", "--operation", status=2)
    call("connector", "drive", "files_replace_content", "--help", "--operation", status=2)
    assert not list(home.iterdir()), "discovery created files"


if __name__ == "__main__":
    main()
