"""Independent PDF fixture writer and standard security handler for check.py.

AES follows FIPS-197, the handler follows ISO 32000-2 algorithms 1, 1.A, 2,
2.B, 3, 5, 8, 9 and 10. Nothing here reads anything the Odin code produced.
The published cipher vectors are checked on import.
"""
import hashlib

# --- AES ------------------------------------------------------------------------------------


def _xtime(a):
    return ((a << 1) ^ (0x1B if a & 0x80 else 0)) & 0xFF


def _mul(a, b):
    result = 0
    while b:
        if b & 1:
            result ^= a
        a, b = _xtime(a), b >> 1
    return result


def _sbox():
    exp, log = [0] * 255, [0] * 256
    x = 1
    for i in range(255):
        exp[i], log[x] = x, i
        x = _mul(x, 3)
    box = []
    for a in range(256):
        inv = exp[(255 - log[a]) % 255] if a else 0
        value = inv
        for shift in range(1, 5):
            value ^= ((inv << shift) | (inv >> (8 - shift))) & 0xFF
        box.append(value ^ 0x63)
    return box


SBOX = _sbox()


def _expand(key):
    words = len(key) // 4
    rounds = words + 6
    w = [list(key[4 * i:4 * i + 4]) for i in range(words)]
    rcon = 1
    for i in range(words, 4 * (rounds + 1)):
        t = list(w[i - 1])
        if i % words == 0:
            t = [SBOX[b] for b in t[1:] + t[:1]]
            t[0] ^= rcon
            rcon = _xtime(rcon)
        elif words > 6 and i % words == 4:
            t = [SBOX[b] for b in t]
        w.append([a ^ b for a, b in zip(w[i - words], t)])
    return rounds, [sum(w[4 * r:4 * r + 4], []) for r in range(rounds + 1)]


_MUL2 = [_mul(a, 2) for a in range(256)]
_MUL3 = [_mul(a, 3) for a in range(256)]


def _encrypt_block(schedule, block):
    rounds, keys = schedule
    s = [a ^ b for a, b in zip(block, keys[0])]
    for r in range(1, rounds + 1):
        s = [SBOX[b] for b in s]
        s = [s[(i + 4 * (i % 4)) % 16] for i in range(16)]
        if r != rounds:
            mixed = []
            for c in range(0, 16, 4):
                a0, a1, a2, a3 = s[c:c + 4]
                mixed += [
                    _MUL2[a0] ^ _MUL3[a1] ^ a2 ^ a3,
                    a0 ^ _MUL2[a1] ^ _MUL3[a2] ^ a3,
                    a0 ^ a1 ^ _MUL2[a2] ^ _MUL3[a3],
                    _MUL3[a0] ^ a1 ^ a2 ^ _MUL2[a3],
                ]
            s = mixed
        s = [a ^ b for a, b in zip(s, keys[r])]
    return bytes(s)


def cbc_encrypt(key, iv, data):
    """CBC without padding; len(data) is a multiple of 16."""
    assert len(data) % 16 == 0
    schedule, out, previous = _expand(key), bytearray(), iv
    for i in range(0, len(data), 16):
        previous = _encrypt_block(schedule, bytes(a ^ b for a, b in zip(data[i:i + 16], previous)))
        out += previous
    return bytes(out)


def ecb_encrypt_block(key, block):
    return _encrypt_block(_expand(key), block)


def rc4(key, data):
    s = list(range(256))
    j = 0
    for i in range(256):
        j = (j + s[i] + key[i % len(key)]) & 0xFF
        s[i], s[j] = s[j], s[i]
    i = j = 0
    out = bytearray()
    for b in data:
        i = (i + 1) & 0xFF
        j = (j + s[i]) & 0xFF
        s[i], s[j] = s[j], s[i]
        out.append(b ^ s[(s[i] + s[j]) & 0xFF])
    return bytes(out)


def _self_test():
    plain = bytes.fromhex("00112233445566778899aabbccddeeff")
    for size, expected in ((16, "69c4e0d86a7b0430d8cdb78070b4c55a"), (32, "8ea2b7ca516745bfeafc49904b496089")):
        got = ecb_encrypt_block(bytes(range(size)), plain)
        if got.hex() != expected:
            raise SystemExit(f"oracle AES-{size * 8} fails FIPS-197: {got.hex()}")
    if rc4(b"Key", b"Plaintext").hex() != "bbf316e8d940af0ad3":
        raise SystemExit("oracle RC4 fails its published vector")


_self_test()

# --- standard security handler ----------------------------------------------------------------

PAD = bytes.fromhex("28bf4e5e4e758a4164004e56fffa01082e2e00b6d0683e802f0ca9fe6453697a")
PERMISSIONS = -4


def _md5(data):
    return hashlib.md5(data).digest()


def _pad(password):
    return (password + PAD)[:32]


def _rc4_20(key, data):
    for i in range(20):
        data = rc4(bytes(b ^ i for b in key), data)
    return data


def _hash_2b(password, salt, udata):
    k = hashlib.sha256(password + salt + udata).digest()
    done = 0
    while True:
        block = (password + k + udata) * 64
        e = cbc_encrypt(k[:16], k[16:32], block)
        choice = sum(e[:16]) % 3
        k = (hashlib.sha256, hashlib.sha384, hashlib.sha512)[choice](e).digest()
        done += 1
        if done >= 64 and e[-1] <= done - 32:
            return k[:32]


class Handler:
    """revision 3 (RC4 128), 4 (AES-128) or 6 (AES-256)."""

    def __init__(self, revision, user, owner, file_id):
        self.revision = revision
        self.counter = 0
        p = PERMISSIONS.to_bytes(4, "little", signed=True)
        if revision == 6:
            self.key = hashlib.sha256(b"oracle file key").digest()
            zero = bytes(16)
            u = _hash_2b(user, b"uservsal", b"") + b"uservsalukeysalt"
            ue = cbc_encrypt(_hash_2b(user, b"ukeysalt", b""), zero, self.key)
            o = _hash_2b(owner, b"ownrvsal", u) + b"ownrvsalokeysalt"
            oe = cbc_encrypt(_hash_2b(owner, b"okeysalt", u), zero, self.key)
            perms = ecb_encrypt_block(self.key, p + b"\xff\xff\xff\xffTadbRAND")
            self.entries = (b"/V 5 /R 6 /Length 256 /CF << /StdCF << /CFM /AESV3 /Length 32 >> >> "
                            b"/StmF /StdCF /StrF /StdCF /O <%s> /U <%s> /OE <%s> /UE <%s> /Perms <%s>"
                            % (_hex(o), _hex(u), _hex(oe), _hex(ue), _hex(perms)))
            return
        k = _md5(_pad(owner))
        for _ in range(50):
            k = _md5(k)
        o = _rc4_20(k, _pad(user))
        k = _md5(_pad(user) + o + p + file_id)
        for _ in range(50):
            k = _md5(k[:16])
        self.key = k[:16]
        u = _rc4_20(self.key, _md5(PAD + file_id)) + bytes(16)
        head = b"/V 2 /R 3 /Length 128"
        if revision == 4:
            head = (b"/V 4 /R 4 /Length 128 /CF << /StdCF << /CFM /AESV2 /Length 16 >> >> "
                    b"/StmF /StdCF /StrF /StdCF")
        self.entries = head + b" /O <%s> /U <%s>" % (_hex(o), _hex(u))

    def dictionary(self):
        return b"<< /Filter /Standard " + self.entries + b" /P %d >>" % PERMISSIONS

    def encrypt(self, num, data):
        aes = self.revision != 3
        key = self.key
        if self.revision != 6:
            seed = self.key + num.to_bytes(3, "little") + bytes(2) + (b"sAlT" if aes else b"")
            key = _md5(seed)[:16]
        if not aes:
            return rc4(key, data)
        self.counter += 1
        iv = _md5(b"iv%d" % self.counter)
        fill = 16 - len(data) % 16
        return iv + cbc_encrypt(key, iv, data + bytes([fill]) * fill)


def _hex(data):
    return data.hex().upper().encode()


# --- documents --------------------------------------------------------------------------------


def document(pages, title=None, outline=False, handler=None, file_id=bytes(range(16)), plain=False):
    """pages: a list of (mark, width, height). Each page shows its mark in
    Helvetica. plain leaves out the font and the text: each page fills a
    rectangle, which the strict `noko pdf validate` admits. outline adds one top level bookmark per page. With a handler
    every string and stream outside the encryption dictionary is encrypted."""
    count = len(pages)
    font = 3
    first_page = 4
    first_content = first_page + count
    info = first_content + count
    outlines = info + 1
    first_item = outlines + 1
    encrypt = first_item + (count if outline else 0)

    def text(num, value):
        data = value.encode("ascii")
        if handler:
            data = handler.encrypt(num, data)
        return b"<" + _hex(data) + b">"

    objects = {}
    catalog = b"<< /Type /Catalog /Pages 2 0 R"
    if outline:
        catalog += b" /Outlines %d 0 R" % outlines
    objects[1] = catalog + b" >>"
    kids = b" ".join(b"%d 0 R" % (first_page + i) for i in range(count))
    objects[2] = b"<< /Type /Pages /Kids [" + kids + b"] /Count %d >>" % count
    if not plain:
        objects[font] = b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
    for i, (mark, width, height) in enumerate(pages):
        objects[first_page + i] = (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %d %d] /Contents %d 0 R "
            b"/Resources %s >>" % (width, height, first_content + i,
                                   b"<< >>" if plain else b"<< /Font << /F1 %d 0 R >> >>" % font))
        data = b"20 40 24 24 re f" if plain else b"BT /F1 24 Tf 20 40 Td (%s) Tj ET" % mark.encode("ascii")
        if handler:
            data = handler.encrypt(first_content + i, data)
        objects[first_content + i] = b"<< /Length %d >>\nstream\n" % len(data) + data + b"\nendstream"
    if title is not None:
        objects[info] = b"<< /Title " + text(info, title) + b" >>"
    if outline:
        objects[outlines] = b"<< /Type /Outlines /First %d 0 R /Last %d 0 R /Count %d >>" % (
            first_item, first_item + count - 1, count)
        for i, (mark, _, _) in enumerate(pages):
            num = first_item + i
            item = b"<< /Title " + text(num, "to " + mark) + b" /Parent %d 0 R /Dest [%d 0 R /Fit]" % (
                outlines, first_page + i)
            if i > 0:
                item += b" /Prev %d 0 R" % (num - 1)
            if i + 1 < count:
                item += b" /Next %d 0 R" % (num + 1)
            objects[num] = item + b" >>"
    if handler:
        objects[encrypt] = handler.dictionary()

    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = {}
    for num in sorted(objects):
        offsets[num] = len(out)
        out += b"%d 0 obj\n" % num + objects[num] + b"\nendobj\n"
    size = max(objects) + 1
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for num in range(1, size):
        out += b"%010d 00000 n \n" % offsets[num] if num in offsets else b"0000000000 00000 f \n"
    out += b"trailer\n<< /Size %d /Root 1 0 R" % size
    if title is not None:
        out += b" /Info %d 0 R" % info
    out += b" /ID [<%s> <%s>]" % (_hex(file_id), _hex(file_id))
    if handler:
        out += b" /Encrypt %d 0 R" % encrypt
    out += b" >>\nstartxref\n%d\n%%%%EOF\n" % xref
    return bytes(out)


def encrypted_document(revision, user, owner, pages, title=None):
    file_id = bytes(range(16))
    handler = Handler(revision, user.encode("ascii"), owner.encode("ascii"), file_id)
    return document(pages, title=title, handler=handler, file_id=file_id)
