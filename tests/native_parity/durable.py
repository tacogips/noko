"""Independent decoding and re-encoding of the durable fixture layouts.

Header is 144 bytes, a frame 1088, a seal 80, a binding 232 and a receipt 765.
The policy formulas follow odin/runhost/pure.odin and binding_plan.odin.
"""
import hashlib
import struct

PREFIX = b"noko-local-v1/runhost-2/node-access/stated-or-default"
PLAN_TAG = b"noko-durable-plan-1"
PLAN_MAGIC = b"NOKOPLN1"
LEGACY_MAGIC = b"NOKOHST1"
HEADER, FRAME, SEAL, BINDING, RECEIPT = 144, 1088, 80, 232, 765
OPS = ["reserve", "dispatch", "progress", "complete", "stop", "poll", "recover"]
OUTCOMES = [None, "success", "failed", "internal", "out_of_memory", "cancelled", "timeout", "lost"]
CAUSES = [None, "succeeded", "failed", "step_limit", "timeout", "cancelled", "stalled", "ambiguous",
          "exhausted", "internal", "out_of_memory"]


def require(condition, what):
    if not condition:
        raise AssertionError(what)


def sha(data):
    return hashlib.sha256(data).digest()


def le(data):
    return int.from_bytes(data, "little")


def instance_of(revision):
    return sha(b"noko-instance-1" + revision + struct.pack(">I", 0))


def grant_fingerprint(grant=None):
    """`grant` is (executable, working_dir, home, model) as passed on the command line."""
    if grant is None:
        return sha(b"\x00")
    data = b"\x01"
    for field in grant:
        raw = str(field).encode()
        data += struct.pack("<I", len(raw)) + raw
    return sha(data)


def base_policy(fingerprint, boot, start_ms):
    """CLI defaults are limit 256, deadline 300000 and stall 0."""
    return sha(PREFIX + fingerprint + boot + struct.pack("<IQQQ", 256, start_ms, 300000, 0))


def plan_policy(revision, instance, base):
    return sha(PLAN_TAG + PLAN_MAGIC + revision + instance + base)


def seal_of(image):
    seal = image[-SEAL:]
    require(seal[:8] == b"NOKOEND1" and sha(seal[:48]) == seal[48:], "invalid journal seal")
    return le(seal[8:16]), seal[16:48]


def check_binding(binding, journal, magic):
    """Envelope, header digest and default limits of one binding and its journal."""
    require(len(binding) == BINDING and binding[:8] == magic, f"unexpected binding magic {binding[:8]!r}")
    require(sha(binding[:200]) == binding[200:], "binding checksum")
    header = binding[8:8 + HEADER]
    require(header[:8] == b"NOKORUN1" and sha(header[:112]) == header[112:], "header digest")
    require(journal[:HEADER] == header, "journal header differs from the binding")
    require((le(header[84:88]), le(header[96:104]), le(header[104:112])) == (256, 300000, 0), "run limits")


def boot_and_start(binding):
    return binding[152:168], le(binding[8 + 88:8 + 96])


def rebound(binding, definition, policy):
    """A canonical binding with another definition and policy, same boot and timing."""
    header = bytearray(binding[8:8 + HEADER])
    header[20:52] = definition
    header[52:84] = policy
    header[112:144] = sha(bytes(header[:112]))
    out = bytearray(binding)
    out[8:8 + HEADER] = header
    out[200:] = sha(bytes(out[:200]))
    return bytes(out)


def revision_one_journal(binding):
    header = binding[8:8 + HEADER]
    seal = b"NOKOEND1" + (1).to_bytes(8, "little") + header[112:]
    return header + seal + sha(seal)


def reseal(receipt):
    out = bytearray(receipt)
    out[733:] = sha(bytes(out[:733]))
    return bytes(out)


def receipt_with(receipt, binding=None, chain=None):
    require(len(receipt) == RECEIPT and sha(receipt[:733]) == receipt[733:], "receipt layout")
    out = bytearray(receipt)
    if binding is not None:
        out[8:240] = binding
    if chain is not None:
        out[248:280] = chain
    return reseal(out)


def terminal_receipt_with(receipt, binding):
    """Move the embedded binding, terminal identity and decisive key identity together."""
    old = receipt[8:240]
    out = bytearray(receipt_with(receipt, binding=binding))
    definition, policy = old[28:60], old[60:92]
    for offset in (296, 377):
        require(bytes(out[offset:offset + 64]) == definition + policy, "identity offset")
        out[offset:offset + 64] = binding[28:92]
    return reseal(out)


def event_rows(path):
    """Expected rows after the revision-one header, and the head revision."""
    raw = path.read_bytes()
    require((len(raw) - HEADER - SEAL) % FRAME == 0, "journal size")
    frames = (len(raw) - HEADER - SEAL) // FRAME
    rows = []
    for index in range(frames):
        start = HEADER + index * FRAME
        body = raw[start + 14:start + 1056]
        keyed = body[96] in (1, 2, 3)
        rows.append({
            "revision": str(le(body[80:88])), "kind": OPS[body[96]],
            "serial": str(le(body[177:181])) if keyed else None,
            "attempt": str(le(body[193:201])) if keyed else None,
            "outcome": OUTCOMES[body[201]] if body[201] else None,
            "cause": CAUSES[body[677]] if body[677] else None,
        })
    head, _ = seal_of(raw)
    require(head == frames + 1, "sealed head differs from the frame count")
    return rows, head
