package workboard

// One emitter for every signed or hashed byte string. It counts, fills a bounded
// buffer, feeds a hash or compares with stored bytes, so the four can never
// disagree about a size or a byte, and none of them grows storage.

import "core:crypto/sha2"
import "core:mem"

// Above the largest canonical request or session record with valid lengths:
// the fixed fields, topic and name stay under 1 KiB, and each of payload,
// finding and reason is at most MAX_TEXT.
CANON_MAX :: 1024 + 2 * MAX_TEXT

@(private)
Canon :: struct {
	dst:     []u8, // filled when not empty
	hash:    ^sha2.Context_256, // fed when set
	expect:  []u8, // compared when not empty
	n:       int, // bytes emitted so far
	differs: bool, // dst was too small or expect did not match
}

@(private)
canon_bytes :: proc(c: ^Canon, b: []u8) {
	if c.hash != nil {sha2.update(c.hash, b)}
	if len(c.dst) > 0 {
		if !c.differs && len(b) <= len(c.dst) - c.n {
			copy(c.dst[c.n:], b)
		} else {
			c.differs = true
		}
	}
	if len(c.expect) > 0 && !c.differs {
		c.differs = len(b) > len(c.expect) - c.n || string(c.expect[c.n:c.n + len(b)]) != string(b)
	}
	c.n += len(b)
}

@(private)
canon_text :: proc(c: ^Canon, s: string) {
	canon_bytes(c, transmute([]u8)s)
}

@(private)
canon_u8 :: proc(c: ^Canon, v: u8) {
	one := [1]u8{v}
	canon_bytes(c, one[:])
}

@(private)
put_le :: proc(c: ^Canon, v: u64) {
	raw: [8]u8
	for i in 0 ..< 8 {raw[i] = u8(v >> (8 * u64(i)))}
	canon_bytes(c, raw[:])
}

@(private)
put_blob :: proc(c: ^Canon, b: []u8) {
	n := u32(len(b))
	raw: [4]u8
	for i in 0 ..< 4 {raw[i] = u8(n >> (8 * u32(i)))}
	canon_bytes(c, raw[:])
	canon_bytes(c, b)
}

// Length-delimited, versioned and unambiguous bytes that a signer signs.
@(private)
request_emit :: proc(c: ^Canon, req: ^Request) {
	canon_text(c, req.delegation.present ? DELEGATED_MAGIC : REQUEST_MAGIC)
	canon_u8(c, u8(req.action))
	t := req.topic
	canon_u8(c, t.n)
	canon_bytes(c, t.bytes[:t.n])
	put_le(c, u64(req.task))
	canon_bytes(c, req.actor[:])
	canon_bytes(c, req.nonce[:])
	put_le(c, req.device)
	put_le(c, req.inode)
	put_le(c, req.version)
	put_le(c, req.revision)
	canon_bytes(c, req.content[:])
	put_le(c, req.generation)
	put_le(c, req.attempt)
	canon_bytes(c, req.prev[:])
	canon_bytes(c, req.worker[:])
	canon_bytes(c, req.reviewer[:])
	put_le(c, req.ref_seq)
	canon_bytes(c, req.ref[:])
	put_blob(c, req.payload)
	put_blob(c, transmute([]u8)req.finding)
	if d := &req.delegation; d.present {
		canon_u8(c, u8(d.route))
		canon_bytes(c, d.id[:])
		put_le(c, d.bot)
		put_le(c, d.topic_device)
		put_le(c, d.topic_inode)
		put_le(c, d.policy)
		put_le(c, d.edit_version)
		canon_bytes(c, d.owner[:])
		canon_u8(c, d.name.n)
		canon_bytes(c, d.name.bytes[:d.name.n])
		put_le(c, d.epoch)
		put_le(c, d.prior_deadline)
		put_le(c, d.deadline)
		canon_bytes(c, d.snapshot[:])
		put_le(c, d.question_id)
		canon_u8(c, transmute(u8)d.choices)
		canon_u8(c, u8(d.choice))
	}
}

request_size :: proc(req: ^Request) -> int {
	c: Canon
	request_emit(&c, req)
	return c.n
}

// Fill the front of dst. Not ok means dst is too small and holds no usable
// request.
request_write :: proc(req: ^Request, dst: []u8) -> (n: int, ok: bool) {
	if len(dst) == 0 {return 0, false}
	c := Canon{dst = dst}
	request_emit(&c, req)
	if c.differs {return 0, false}
	return c.n, true
}

// Whether data is exactly the canonical form of req.
request_matches :: proc(req: ^Request, data: []u8) -> bool {
	if len(data) == 0 {return false}
	c := Canon{expect = data}
	request_emit(&c, req)
	return !c.differs && c.n == len(data)
}

// The owned canonical bytes, or nil when allocator refuses. Canonical bytes are
// never empty, so nil is never a request to sign.
request_canonical :: proc(req: ^Request, allocator := context.allocator) -> []u8 {
	out, err := mem.alloc_bytes(request_size(req), 1, allocator)
	if err != .None {return nil}
	request_write(req, out)
	return out
}

@(private)
session_emit :: proc(c: ^Canon, in_: ^Session_Intent) {
	canon_text(c, SESSION_MAGIC)
	canon_u8(c, u8(in_.action))
	canon_u8(c, SESSION_SCOPE_LOCAL)
	canon_u8(c, in_.topic.n)
	canon_bytes(c, in_.topic.bytes[:in_.topic.n])
	put_le(c, u64(in_.task))
	canon_bytes(c, in_.actor[:])
	canon_bytes(c, in_.nonce[:])
	put_le(c, in_.device)
	put_le(c, in_.inode)
	put_le(c, in_.run_device)
	put_le(c, in_.run_inode)
	put_le(c, in_.version)
	put_le(c, in_.revision)
	put_le(c, in_.edit_version)
	canon_bytes(c, in_.content[:])
	canon_bytes(c, in_.head[:])
	put_le(c, in_.generation)
	put_le(c, in_.attempt)
	put_le(c, in_.run_id)
	canon_bytes(c, in_.definition[:])
	canon_bytes(c, in_.policy[:])
	put_le(c, in_.run_revision)
	canon_bytes(c, in_.run_digest[:])
	canon_u8(c, transmute(u8)in_.sinks)
	put_blob(c, transmute([]u8)in_.reason)
	canon_bytes(c, in_.target[:])
}

session_size :: proc(in_: ^Session_Intent) -> int {
	c: Canon
	session_emit(&c, in_)
	return c.n
}

session_write :: proc(in_: ^Session_Intent, dst: []u8) -> (n: int, ok: bool) {
	if len(dst) == 0 {return 0, false}
	c := Canon{dst = dst}
	session_emit(&c, in_)
	if c.differs {return 0, false}
	return c.n, true
}

session_matches :: proc(in_: ^Session_Intent, data: []u8) -> bool {
	if len(data) == 0 {return false}
	c := Canon{expect = data}
	session_emit(&c, in_)
	return !c.differs && c.n == len(data)
}

// As request_canonical.
session_canonical :: proc(in_: ^Session_Intent, allocator := context.allocator) -> []u8 {
	out, err := mem.alloc_bytes(session_size(in_), 1, allocator)
	if err != .None {return nil}
	session_write(in_, out)
	return out
}
