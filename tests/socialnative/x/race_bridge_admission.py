"""Independent preimages for the private synthetic writer's admission."""
from contextlib import ExitStack
from dataclasses import dataclass, field
import os
import re
import stat

from race_bridge_inspection import Inventory, Item, drift, framed, metadata, private_record_metadata
from race_harness_io import OPEN_FLAGS, private_directory, require


# The bound grant names the X writer role. The embedded policy alone
# carries the fixture provider identity "9" (socialauth.login).
WRITER_SUBJECT = b"x:writer"
CREATE_POST = (18, b"create_post")
DELETE_POST = (21, b"delete_post")
SCOPES = (b"bookmark.write dm.write follows.write like.write list.write mute.write "
          b"tweet.read tweet.write users.read")


def writer_policy(right):
    fields = (24, 1, 1, b"xw", b"local", b"https://api.x.com", b"9", b"fixture", SCOPES,
              512 * 1024 * 1024, 1024 * 1024 * 1024, 512 * 1024 * 1024, 5005, 86400,
              1, *right, 1, b"", 1, b"")
    values = (str(value).encode("ascii") if type(value) is int else value for value in fields)
    return b"noko-social-policy:1:" + b"".join(str(len(value)).encode("ascii") + b":" + value for value in values)


@dataclass(frozen=True)
class WriterAccount:
    directories: tuple
    record: Item = field(repr=False)
    generation: int
    login: bytes = field(repr=False)
    policy: bytes = field(repr=False)
    right: tuple

    def generation_digest(self):
        return framed(b"noko.x.policy.v1", 1, WRITER_SUBJECT, self.policy, self.login, self.generation, 0)


def writer_account(source, identity, issued, *, right=CREATE_POST):
    """Read the exact fixture account under the original effects pin."""
    require(right in (CREATE_POST, DELETE_POST) and private_directory(source.fd) == identity
            and not source.acl(source.fd), "unexpected writer account fixture pin or right")
    with ExitStack() as stack:
        directories = []
        parent = source.fd
        pins = []
        for leaf in ("credentials", "x"):
            fd = os.open(leaf, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS, dir_fd=parent)
            stack.callback(os.close, fd)
            child = private_directory(fd)
            require(child[0] == identity[0] and not source.acl(fd), "unsafe fixture credential directory")
            directories.append(child)
            pins.append((parent, leaf, fd))
            parent = fd
        name = "xw.cred"
        info = os.stat(name, dir_fd=parent, follow_symlinks=False)
        require(stat.S_ISREG(info.st_mode), "unexpected fixture account file type")
        item, raw = Inventory(parent).regular(name, info)
        require(private_record_metadata(item.entry.metadata, identity), "unsafe fixture writer account")
        current = os.stat(name, dir_fd=parent, follow_symlinks=False)
        require(metadata(current) == metadata(info) and drift(current) == drift(info),
                "fixture account name changed while reading")
        for owner, leaf, fd in reversed(pins):
            require(metadata(os.stat(leaf, dir_fd=owner, follow_symlinks=False)) == metadata(os.fstat(fd)),
                    "fixture credential directory name changed")

    policy = writer_policy(right)
    match = re.match(rb"noko-bound-credential 1\ngeneration ([1-9][0-9]{0,18})\nstate active\n"
                     rb"login ([0-9a-f]{32})\n", raw)
    require(match is not None, "invalid fixture writer generation or state")
    generation = int(match[1])
    login = bytes.fromhex(match[2].decode("ascii"))
    require(generation < 1 << 63 and any(login), "invalid fixture writer login")
    fixed = (b"service x\naccount xw\nsubject " + WRITER_SUBJECT + b"\nscopes " + SCOPES +
             b"\nclient-id fixture\nclient-private \nexpires-at " + str(issued + 1000).encode("ascii") +
             b"\naccess synthetic-x\nrefresh \npolicy " + policy + b"\nend\n")
    require(raw[match.end():] == fixed, "fixture writer does not hold the exact expected policy and grant")
    return WriterAccount(tuple(directories), item, generation, login, policy, right)


def verify_right_removed(before, after):
    require(before.right == CREATE_POST and after.right == DELETE_POST
            and before.directories == after.directories
            and before.record.entry.metadata.inode != after.record.entry.metadata.inode
            and after.generation == before.generation + 1 and after.login != before.login,
            "fixture did not replace its original writer with the exact right-absent generation")
    return True
