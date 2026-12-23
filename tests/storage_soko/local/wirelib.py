"""Independent Python mirror of the noko storage wire, written from the design text.

Layout: a four byte big endian body length, then version and kind bytes, then fixed order
fields. Strings carry a 16 bit length, byte payloads a 32 bit length. Nothing here imports
the Odin code, so a codec change that hides behind itself shows up as a byte mismatch.
Used by run.py and by the isolated fixture worker.
"""
import hashlib

VERBS = ("put", "get", "head", "list", "delete")
STATUS = (
    "ok", "invalid-input", "denied", "not-found", "limit", "cancelled", "timeout",
    "unavailable", "protocol", "storage", "cleanup-failed", "unknown-mutation",
)
KIND_GRANT, KIND_REQUEST, KIND_START, KIND_REPLY = 1, 2, 3, 4
MAX_CONTENT = 1 << 20
FRAME_MAX = 2 << 20
MAX_NAME = 1024
MAX_PAGE = 100
ETAG_MAX = 64
DIGEST_HEX = 64
CURSOR_MAX = DIGEST_HEX + MAX_NAME
MUTATING = ("put", "delete")


def u(n, width):
    return int(n).to_bytes(width, "big")


def s16(x):
    b = x.encode() if isinstance(x, str) else bytes(x)
    return u(len(b), 2) + b


def frame(kind, body):
    b = bytes([1, kind]) + body
    return u(len(b), 4) + b


def verb_bits(verbs):
    bits = 0
    for v in verbs:
        bits |= 1 << VERBS.index(v)
    return bits


def grant(bucket, prefix, verbs, max_bytes, owner, gen, dev, ino, deadline_ns, verbs_raw=None):
    bits = verb_bits(verbs) if verbs_raw is None else verbs_raw
    return frame(KIND_GRANT, s16(bucket) + s16(prefix) + u(bits, 1) + u(max_bytes, 8) + u(owner, 8)
                 + u(gen, 8) + u(dev, 8) + u(ino, 8) + u(deadline_ns, 8))


def request(attempt, owner, gen, verb, bucket, name, length=0, limit=0, cursor="", payload=b""):
    return frame(KIND_REQUEST, u(attempt, 8) + u(owner, 8) + u(gen, 8) + u(VERBS.index(verb), 1)
                 + u(length, 4) + u(limit, 4) + s16(bucket) + s16(name) + s16(cursor)
                 + u(len(payload), 4) + payload)


def start(attempt, go=1):
    return frame(KIND_START, u(attempt, 8) + u(go, 1))


def reply(attempt, gen, verb, target, status=0, cause=0, size=0, etag="", data=b"", entries=(), nxt=""):
    body = u(attempt, 8) + u(gen, 8) + u(VERBS.index(verb), 1) + s16(target) + u(status, 1)
    if status:
        body += u(cause, 1)
    elif verb in ("put", "head"):
        body += u(size, 8) + s16(etag)
    elif verb == "get":
        body += u(len(data), 4) + data
    elif verb == "list":
        body += u(len(entries), 2)
        for key, sz, tag in entries:
            body += s16(key) + u(sz, 8) + s16(tag)
        body += s16(nxt)
    return frame(KIND_REPLY, body)


class Cur:
    def __init__(self, data):
        self.d, self.p = data, 0

    def take(self, n):
        if n < 0 or self.p + n > len(self.d):
            raise ValueError("truncated")
        out = self.d[self.p:self.p + n]
        self.p += n
        return out

    def num(self, n):
        return int.from_bytes(self.take(n), "big")

    def s16(self):
        return self.take(self.num(2)).decode()


def _open(data, kind):
    c = Cur(data)
    n = c.num(4)
    if n != len(data) - 4 or n < 2 or n > FRAME_MAX:
        raise ValueError("bad length")
    if c.num(1) != 1 or c.num(1) != kind:
        raise ValueError("bad version or kind")
    return c


def parse_request(data):
    c = _open(data, KIND_REQUEST)
    out = {"attempt": c.num(8), "owner": c.num(8), "generation": c.num(8)}
    out["verb"] = VERBS[c.num(1)]
    out["length"], out["limit"] = c.num(4), c.num(4)
    out["bucket"], out["name"], out["cursor"] = c.s16(), c.s16(), c.s16()
    out["payload"] = c.take(c.num(4))
    if c.p != len(data):
        raise ValueError("trailing")
    return out


def decode_reply(data):
    """Parses a reply frame and checks that re-encoding gives the identical bytes."""
    c = _open(data, KIND_REPLY)
    out = {"attempt": c.num(8), "gen": c.num(8)}
    out["verb"] = VERBS[c.num(1)]
    out["target"] = c.s16()
    out["status"] = c.num(1)
    if out["status"]:
        out["cause"] = c.num(1)
    elif out["verb"] in ("put", "head"):
        out["size"], out["etag"] = c.num(8), c.s16()
    elif out["verb"] == "get":
        out["data"] = c.take(c.num(4))
    elif out["verb"] == "list":
        out["entries"] = [(c.s16(), c.num(8), c.s16()) for _ in range(c.num(2))]
        out["nxt"] = c.s16()
    if c.p != len(data):
        raise ValueError("trailing")
    again = reply(out["attempt"], out["gen"], out["verb"], out["target"], out["status"],
                  out.get("cause", 0), out.get("size", 0), out.get("etag", ""),
                  out.get("data", b""), out.get("entries", ()), out.get("nxt", ""))
    if again != data:
        raise ValueError("not canonical")
    return out


def _t(s):
    b = s.encode()
    return u(len(b), 8) + b


def cursor(dev, ino, owner, gen, bucket, grant_prefix, list_prefix, limit, marker):
    """The continuation token: a SHA-256 over the full identity, then the marker."""
    h = hashlib.sha256()
    h.update(_t("noko-storage-cursor-1") + u(dev, 8) + u(ino, 8) + u(owner, 8) + u(gen, 8)
             + _t(bucket) + _t(grant_prefix) + _t(list_prefix) + u(limit, 8))
    return h.hexdigest() + marker
