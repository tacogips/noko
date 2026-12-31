"""In-memory evidence retained by the foreground owner."""

from dataclasses import dataclass
import json
import re
import struct

MAX_RECORD = 256 * 1024
HEX = re.compile(r"[0-9a-f]+")
STATE_PREFIX = b"\0\0\0\x15noko.desktop.state.v1"
MUTATIONS = {"install", "rollback", "uninstall"}


def checked_hex(text, size):
    if not isinstance(text, str) or len(text) != 2 * size or not HEX.fullmatch(text):
        raise ValueError("invalid hexadecimal field")
    raw = bytes.fromhex(text)
    if not any(raw):
        raise ValueError("empty identifier")
    return raw


def pin_bytes(text):
    if not isinstance(text, str):
        raise ValueError("invalid pin")
    generation, separator, digest = text.partition(":")
    if not separator:
        raise ValueError("invalid pin")
    return checked_hex(generation, 16) + checked_hex(digest, 32)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON field")
        result[key] = value
    return result


def _invalid_constant(_):
    raise ValueError("invalid JSON number")


def decode_json(raw):
    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object,
                          parse_constant=_invalid_constant)
    except (RecursionError, UnicodeError) as exc:
        raise ValueError("invalid JSON") from exc


@dataclass(frozen=True)
class State:
    root: bytes
    sequence: int
    current: str = ""
    previous: str = ""

    def wire(self):
        return (STATE_PREFIX + self.root + struct.pack(">Q", self.sequence) +
                b"".join(b"\x01" + pin_bytes(pin) if pin else b"\0"
                         for pin in (self.current, self.previous)))

    @classmethod
    def parse(cls, text):
        if not isinstance(text, str) or len(text) not in (102, 198, 294):
            raise ValueError("invalid state length")
        raw = checked_hex(text, len(text) // 2)
        if not raw.startswith(STATE_PREFIX):
            raise ValueError("invalid state format")
        root = raw[25:41]
        device, inode, sequence = struct.unpack_from(">QQQ", raw, 25)
        if not (0 < device <= 0xffffffff and inode != 0):
            raise ValueError("invalid state root")
        at = 49
        pins = []
        for _ in range(2):
            flag = raw[at:at + 1]
            at += 1
            if flag == b"\0":
                pins.append("")
            elif flag == b"\x01" and at + 48 <= len(raw):
                pin = raw[at:at + 16].hex() + ":" + raw[at + 16:at + 48].hex()
                pin_bytes(pin)
                pins.append(pin)
                at += 48
            else:
                raise ValueError("invalid state pin")
        current, previous = pins
        if (at != len(raw) or (current and not sequence) or
                (previous and (not current or previous[:32] == current[:32]))):
            raise ValueError("inconsistent state")
        return cls(root, sequence, current, previous)


@dataclass(frozen=True)
class Receipt:
    state: State
    transaction: str = ""

    def select(self, expect, transaction, current):
        return (self.state.current and current == self.state.current and
                State.parse(expect) == self.state and
                checked_hex(transaction, 16).hex() == self.transaction)


def command_receipt(result, verb, root):
    code, output, diagnostics = result
    if (code != 0 or diagnostics or not 1 < len(output) <= MAX_RECORD or
            not output.endswith(b"\n") or b"\n" in output[:-1] or b"\r" in output):
        raise ValueError("delivery did not return a clean result")
    doc = decode_json(output)
    if not isinstance(doc, dict) or any(doc.get(key) != value for key, value in {
            "verb": verb, "status": "ok", "decision": "Allow", "primary": "None",
            "cleanup": "None", "provisioning": "unprovisioned", "review": "",
            "passkeys_available": False, "recovery_required": False,
    }.items()):
        raise ValueError("delivery result is not clean")
    if doc["recovery_required"] is not False or doc["passkeys_available"] is not False:
        raise ValueError("invalid delivery flags")
    state = State.parse(doc.get("state"))
    if (state.root != root or type(doc.get("sequence")) is not int or
            doc["sequence"] != state.sequence or doc.get("current") != state.current or
            doc.get("previous") != state.previous):
        raise ValueError("inconsistent delivery state")
    slots = [name for name, pin in (("Current", state.current), ("Previous", state.previous)) if pin]
    remaining = doc.get("remaining")
    if remaining != slots or "changes" not in doc or doc["changes"] not in ([], None):
        raise ValueError("unexpected delivery inventory")
    tx = doc.get("transaction")
    if verb == "recover":
        checked_hex(tx, 16)
        if doc.get("phase") not in ("Committed", "Unchanged"):
            raise ValueError("unresolved recovery")
    elif state.sequence:
        checked_hex(tx, 16)
        if doc.get("phase") != "Committed":
            raise ValueError("delivery state is uncommitted")
    elif tx != "" or doc.get("phase") != "Unchanged":
        raise ValueError("inconsistent empty receipt")
    return Receipt(state, tx)


@dataclass(frozen=True)
class Transition:
    before: Receipt
    after: Receipt

    @classmethod
    def reviewed(cls, verb, options, before, transaction):
        if State.parse(options.get("--expect")) != before.state:
            return None
        checked_hex(options.get("--apply"), 32)
        old = before.state
        if old.sequence == 2**64 - 1:
            return None
        if verb == "install":
            current, previous = options.get("--bundle"), old.current
            pin_bytes(current)
            if current[:32] in (old.current[:32], old.previous[:32]):
                return None
        elif verb == "rollback":
            current, previous = options.get("--previous"), old.current
            if not old.previous or current != old.previous:
                return None
        else:
            if not old.current:
                return None
            current = previous = ""
        return cls(before, Receipt(State(old.root, old.sequence + 1, current, previous), transaction))
