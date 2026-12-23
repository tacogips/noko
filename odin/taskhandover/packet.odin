package taskhandover

import "core:crypto/sha2"

// Canonical version one packet. Keys are byte sorted, JSON is compact and the
// stored sinks are always empty. A reader rebuilds these bytes from confirmed
// evidence and requires byte equality, so no parser accepts stored JSON.

MAX_PACKET_BYTES :: 8192
MAX_TEXT_BYTES :: 128

REASON_INPUT :: "userInputRequired"
REASON_PRESENCE :: "userPresenceRequired"
BRIEF_INPUT :: "A workflow question awaits an answer."
BRIEF_PRESENCE :: "A workflow step awaits local presence."
QUESTION_PUBLISH :: "Publish result?"
QUESTION_SCREEN :: "Confirm screen access?"

Packet :: struct {
	id, task_id, from_attempt, created_at, request_id, resume_step: string,
	run_id, generation:                                             u64,
	revision, instance, park_chain:                                 [32]u8,
	presence:                                                       bool,
}

reason_kind :: proc(presence: bool) -> string {
	return REASON_PRESENCE if presence else REASON_INPUT
}

brief_text :: proc(presence: bool) -> string {
	return BRIEF_PRESENCE if presence else BRIEF_INPUT
}

question_text :: proc(presence: bool) -> string {
	return QUESTION_SCREEN if presence else QUESTION_PUBLISH
}

@(private)
Writer :: struct {
	out:    []u8,
	n:      int,
	failed: bool,
}

@(private)
put :: proc(w: ^Writer, s: string) {
	if w.failed || len(s) > len(w.out) - w.n {
		w.failed = true
		return
	}
	w.n += copy(w.out[w.n:], s)
}

@(private)
put_string :: proc(w: ^Writer, s: string) {
	digits := "0123456789abcdef"
	put(w, "\"")
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"':
			put(w, "\\\"")
		case c == '\\':
			put(w, "\\\\")
		case c == '\n':
			put(w, "\\n")
		case c == '\r':
			put(w, "\\r")
		case c == '\t':
			put(w, "\\t")
		case c == '\b':
			put(w, "\\b")
		case c == '\f':
			put(w, "\\f")
		case c < 0x20:
			put(w, "\\u00")
			put(w, digits[c >> 4:][:1])
			put(w, digits[c & 15:][:1])
		case:
			put(w, s[i:i + 1])
		}
	}
	put(w, "\"")
}

@(private)
put_u64 :: proc(w: ^Writer, v: u64) {
	buf: [20]u8
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = u8('0') + u8(x % 10)
		x /= 10
		if x == 0 {break}
	}
	put(w, string(buf[i:]))
}

// Lowercase hex of src into dst, which must be twice as long.
hex_encode :: proc(dst: []u8, src: []u8) -> bool {
	digits := "0123456789abcdef"
	if len(dst) != 2 * len(src) {return false}
	for b, i in src {
		dst[2 * i] = digits[b >> 4]
		dst[2 * i + 1] = digits[b & 15]
	}
	return true
}

@(private)
put_digest :: proc(w: ^Writer, d: [32]u8) {
	raw := d
	text: [64]u8
	_ = hex_encode(text[:], raw[:])
	put_string(w, string(text[:]))
}

encode_packet :: proc(p: Packet, digest: string, out: []u8) -> (int, bool) {
	w := Writer{out = out}
	put(&w, "{\"brief\":")
	put_string(&w, brief_text(p.presence))
	put(&w, ",\"contract\":{\"guardPolicy\":{},\"resumeStepId\":")
	put_string(&w, p.resume_step)
	put(&w, "},\"createdAt\":")
	put_string(&w, p.created_at)
	put(&w, ",\"digest\":")
	put_string(&w, digest)
	put(&w, ",\"fromAttemptId\":")
	put_string(&w, p.from_attempt)
	put(&w, ",\"fromSessionId\":\"")
	put_u64(&w, p.run_id)
	put(&w, "\",\"generation\":")
	put_u64(&w, p.generation)
	put(&w, ",\"id\":")
	put_string(&w, p.id)
	put(&w, ",\"reason\":{\"kind\":")
	put_string(&w, reason_kind(p.presence))
	if p.presence {
		put(&w, ",\"presence\":{\"traits\":[")
		put_string(&w, PRESENCE_TRAIT)
		put(&w, "]}}")
	} else {
		put(&w, ",\"question\":")
		put_string(&w, question_text(false))
		put(&w, ",\"questionId\":")
		put_string(&w, p.from_attempt)
		put(&w, "}")
	}
	put(&w, ",\"requestId\":")
	put_string(&w, p.request_id)
	put(&w, ",\"sinks\":[],\"taskId\":")
	put_string(&w, p.task_id)
	put(&w, ",\"version\":1,\"workflow\":{\"instance\":")
	put_digest(&w, p.instance)
	put(&w, ",\"parkChain\":")
	put_digest(&w, p.park_chain)
	put(&w, ",\"revision\":")
	put_digest(&w, p.revision)
	put(&w, "}}")
	if w.failed {return 0, false}
	return w.n, true
}

// The digest covers the packet with an empty digest and empty sinks. out holds
// the sealed bytes on success and is wiped to zero length otherwise.
seal_packet :: proc(p: Packet, out: []u8) -> (n: int, digest: [64]u8, ok: bool) {
	unsealed, first := encode_packet(p, "", out)
	if !first {return 0, {}, false}
	ctx: sha2.Context_256
	sum: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, out[:unsealed])
	sha2.final(&ctx, sum[:])
	_ = hex_encode(digest[:], sum[:])
	sealed, second := encode_packet(p, string(digest[:]), out)
	if !second {return 0, {}, false}
	return sealed, digest, true
}
