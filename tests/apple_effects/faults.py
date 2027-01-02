"""Offline write, close and durability failures at the host publication boundary."""
import argparse
from pathlib import Path

from check import Case, HERE, absolute_private, grant, refused, require, select, signed_fixture


def publication_faults(folder):
    folder = absolute_private(folder)
    # The same production adapter and signed delivery run in the external
    # consumer. Each executable contains one compile-time fault.
    for fault in ("short_write", "sync", "close", "directory_sync"):
        host, pin = signed_fixture(folder / fault, HERE / "consumer", export_fault=fault)
        c = Case(folder / f"{fault}-case", host, pin)
        c.policy([grant("notes_attachments", note_id=c.note),
                  grant("file_export", note_id=c.note, attachment_id="item-1", leaf="file.bin")])
        token = select(c)
        source = b"\x00host-publication-test\xff"
        (c.fixture / "attachment.bin").write_bytes(source)
        reply = c.run("attachments", "export", "--handle", token, "--to", "file.bin")
        target = c.exports / "file.bin"
        if fault == "directory_sync":
            refused(reply, "NATIVE_FAILURE", 6, "unknown")
            require(target.read_bytes() == source, "post-rename uncertainty lost the complete file")
        else:
            refused(reply, "NATIVE_FAILURE", 6, "not_dispatched")
            require(not target.exists(), f"{fault} published a file")
        require(c.events().count("attachment save") == 1, "publication loss caused another native save")
        print(f"PASS {fault}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    publication_faults(parser.parse_args().folder)
