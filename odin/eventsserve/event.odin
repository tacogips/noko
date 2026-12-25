package eventsserve

// Envelopes, receipt identity, duplicate suppression and the receipt record.
// Follows noko-events contract.rs and events_dispatch.rs at a5e62e1a.

import "base:runtime"
import "core:crypto/sha2"
import "core:strings"

MAX_ENVELOPE_BYTES :: 1 << 20
RECEIPT_ID_BYTES :: 36
RECEIPT_PREFIX :: "evt-"
READ_ONLY_REASON :: "read-only"

// payload is a node of the document the envelope was read from.
Envelope :: struct {
	source_id:   string,
	event_id:    string,
	occurred_at: i64,
	payload:     int,
}

parse_integer :: proc(token: string) -> (value: i64, ok: bool) {
	if len(token) == 0 {
		return 0, false
	}
	negative := token[0] == '-'
	body := token[1:] if negative else token
	if len(body) == 0 {
		return 0, false
	}
	// Accumulate below zero so that the smallest value fits.
	for i in 0 ..< len(body) {
		c := body[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		digit := i64(c - '0')
		if value < (min(i64) + digit) / 10 {
			return 0, false
		}
		value = value * 10 - digit
	}
	if negative {
		return value, true
	}
	if value == min(i64) {
		return 0, false
	}
	return -value, true
}

// True when the value already is a complete envelope.
envelope_full :: proc(d: ^Doc) -> (e: Envelope, ok: bool) {
	source := member_of_kind(d, 0, "source_id", .String) or_return
	event := member_of_kind(d, 0, "event_id", .String) or_return
	time := member_of_kind(d, 0, "occurred_at", .Number) or_return
	payload := member(d, 0, "payload") or_return
	e.occurred_at = parse_integer(d.nodes[time].text) or_return
	e.source_id, e.event_id, e.payload = d.nodes[source].text, d.nodes[event].text, payload
	return e, true
}

// The emit envelope. A value that is not a complete envelope becomes the
// payload of a new one.
envelope_for_emit :: proc(d: ^Doc, source, fallback_id: string, now: i64) -> Envelope {
	if e, ok := envelope_full(d); ok {
		return e
	}
	e := Envelope{source_id = source, event_id = fallback_id, occurred_at = now, payload = 0}
	if id, ok := member_of_kind(d, 0, "eventId", .String); ok && d.nodes[id].text != "" {
		e.event_id = d.nodes[id].text
	}
	return e
}

// The intake body is a complete envelope or a source_id, payload and optional
// event_id wrapper.
envelope_for_intake :: proc(d: ^Doc, fallback_id: string, now: i64) -> (e: Envelope, ok: bool) {
	if full, complete := envelope_full(d); complete {
		return full, true
	}
	source := member_of_kind(d, 0, "source_id", .String) or_return
	payload := member(d, 0, "payload") or_return
	e = {source_id = d.nodes[source].text, event_id = fallback_id, occurred_at = now, payload = payload}
	if id, found := member(d, 0, "event_id"); found {
		if d.nodes[id].kind != .String {
			return {}, false
		}
		e.event_id = d.nodes[id].text
	}
	return e, true
}

put_integer :: proc(out: ^[dynamic]u8, value: i64) {
	buf: [24]u8
	i := len(buf)
	x := u64(value) if value >= 0 else u64(-(value + 1)) + 1
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	if value < 0 {
		i -= 1
		buf[i] = '-'
	}
	put(out, string(buf[i:]))
}

render_envelope :: proc(d: ^Doc, e: Envelope, out: ^[dynamic]u8) {
	put(out, `{"event_id":`)
	put_quoted(out, e.event_id)
	put(out, `,"occurred_at":`)
	put_integer(out, e.occurred_at)
	put(out, `,"payload":`)
	render(d, e.payload, out)
	put(out, `,"source_id":`)
	put_quoted(out, e.source_id)
	put(out, "}")
}

Admit :: enum u8 {
	Ok,
	Source_Mismatch,
	Empty_Event_Id,
	Too_Large,
}

ADMIT_MESSAGES := [Admit]string {
	.Ok              = "",
	.Source_Mismatch = "event source does not match",
	.Empty_Event_Id  = "event_id must not be empty",
	.Too_Large       = "event envelope exceeds the size limit",
}

admit_envelope :: proc(e: Envelope, expected_source: string, rendered_bytes: int) -> Admit {
	if e.source_id != expected_source {
		return .Source_Mismatch
	}
	if e.event_id == "" {
		return .Empty_Event_Id
	}
	if rendered_bytes > MAX_ENVELOPE_BYTES {
		return .Too_Large
	}
	return .Ok
}

// SHA-256 over each part behind its 8 byte big endian length. The first 16
// digest bytes are the identifier.
receipt_id :: proc(source, event, rule: string) -> (out: [RECEIPT_ID_BYTES]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in ([3]string{source, event, rule}) {
		length: [8]u8
		for i in 0 ..< 8 {
			length[i] = u8(u64(len(part)) >> uint(56 - 8 * i))
		}
		sha2.update(&ctx, length[:])
		sha2.update(&ctx, transmute([]u8)part)
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	copy(out[:], RECEIPT_PREFIX)
	for i in 0 ..< 16 {
		out[len(RECEIPT_PREFIX) + 2 * i] = hex[digest[i] >> 4]
		out[len(RECEIPT_PREFIX) + 2 * i + 1] = hex[digest[i] & 15]
	}
	return
}

Key :: struct {
	source, event, rule: string,
}

Mode :: enum u8 {
	Emit,
	Serve,
}

Step :: enum u8 {
	Duplicate,
	Suppressed, // read only, nothing is dispatched
	Dispatch,
}

Plan :: struct {
	step:     Step,
	existing: int, // index into the prior keys for a duplicate
	append:   bool, // a new receipt line is written
}

// The one decision for a rule and an event. A serve listener in read only mode
// writes no receipt. A manual emit keeps the historical skipped receipt.
// The state of a key is its last receipt, so a correction replaces the first.
match_and_deduplicate :: proc(prior: []Key, key: Key, mode: Mode, read_only: bool) -> Plan {
	found := -1
	for each, i in prior {
		if each == key {
			found = i
			when MUTANT == "first_receipt" {
				break
			}
		}
	}
	if found >= 0 {
		return {step = .Duplicate, existing = found}
	}
	step := Step.Suppressed if read_only else Step.Dispatch
	return {step = step, existing = -1, append = mode == .Emit || !read_only}
}

Outcome :: enum u8 {
	Dispatched,
	Skipped,
	Failed,
}

OUTCOME_NAMES := [Outcome]string {
	.Dispatched = "dispatched",
	.Skipped    = "skipped",
	.Failed     = "failed",
}

// envelope is canonical JSON. detail is the session id or the reason.
Receipt :: struct {
	receipt_id, event_id, rule_id, source_id: string,
	envelope:                                 string,
	outcome:                                  Outcome,
	detail:                                   string,
	agent_access:                             Agent_Access,
}

receipt_destroy :: proc(r: ^Receipt, allocator: runtime.Allocator) {
	delete(r.receipt_id, allocator)
	delete(r.event_id, allocator)
	delete(r.rule_id, allocator)
	delete(r.source_id, allocator)
	delete(r.envelope, allocator)
	delete(r.detail, allocator)
	r^ = {}
}

receipt_key :: proc(r: Receipt) -> Key {
	return {r.source_id, r.event_id, r.rule_id}
}

// duplicate is written only for command output, never for the log.
render_receipt :: proc(out: ^[dynamic]u8, r: Receipt, duplicate: Maybe(bool) = nil) {
	put(out, "{")
	// Keys stay sorted. A receipt from before this member renders unchanged.
	if r.agent_access != .Unstated {
		put(out, `"agent_access":`)
		put_quoted(out, agent_access_name(r.agent_access))
		put(out, ",")
	}
	if flag, shown := duplicate.?; shown {
		put(out, `"duplicate":`)
		put(out, "true," if flag else "false,")
	}
	put(out, `"envelope":`)
	put(out, r.envelope)
	put(out, `,"event_id":`)
	put_quoted(out, r.event_id)
	put(out, `,"outcome":{"kind":`)
	put_quoted(out, OUTCOME_NAMES[r.outcome])
	put(out, `,"session_id":` if r.outcome == .Dispatched else `,"reason":`)
	put_quoted(out, r.detail)
	put(out, `},"receipt_id":`)
	put_quoted(out, r.receipt_id)
	put(out, `,"rule_id":`)
	put_quoted(out, r.rule_id)
	put(out, "}")
}

// One log record under the same required members as noko events list. The
// strings of the result belong to allocator.
parse_receipt :: proc(line: []u8, allocator: runtime.Allocator) -> (r: Receipt, ok: bool) {
	d := parse(line, allocator, MAX_CONFIG_DEPTH) or_return
	defer destroy(&d)
	id := member_of_kind(&d, 0, "receipt_id", .String) or_return
	event := member_of_kind(&d, 0, "event_id", .String) or_return
	rule := member_of_kind(&d, 0, "rule_id", .String) or_return
	envelope := member_of_kind(&d, 0, "envelope", .Object) or_return
	outcome := member_of_kind(&d, 0, "outcome", .Object) or_return
	source := member_of_kind(&d, envelope, "source_id", .String) or_return
	_ = member_of_kind(&d, envelope, "event_id", .String) or_return
	time := member_of_kind(&d, envelope, "occurred_at", .Number) or_return
	_ = parse_integer(d.nodes[time].text) or_return
	_ = member(&d, envelope, "payload") or_return
	tag := member_of_kind(&d, outcome, "kind", .String) or_return
	known := false
	for name, each in OUTCOME_NAMES {
		if name == d.nodes[tag].text {
			r.outcome, known = each, true
		}
	}
	if !known {
		return {}, false
	}
	detail := member_of_kind(&d, outcome, "session_id" if r.outcome == .Dispatched else "reason", .String) or_return
	if level, present := member(&d, 0, "agent_access"); present {
		if d.nodes[level].kind != .String {
			return {}, false
		}
		r.agent_access = agent_access_parse(d.nodes[level].text) or_return
	}
	rendered := make([dynamic]u8, allocator)
	render(&d, envelope, &rendered)
	r.envelope = string(rendered[:])
	r.receipt_id = strings.clone(d.nodes[id].text, allocator)
	r.event_id = strings.clone(d.nodes[event].text, allocator)
	r.rule_id = strings.clone(d.nodes[rule].text, allocator)
	r.source_id = strings.clone(d.nodes[source].text, allocator)
	r.detail = strings.clone(d.nodes[detail].text, allocator)
	return r, true
}

// Every non-empty line must be a valid record. The entries belong to
// allocator, which is expected to be an arena.
parse_log :: proc(data: []u8, allocator: runtime.Allocator) -> (out: [dynamic]Receipt, ok: bool) {
	out = make([dynamic]Receipt, allocator)
	rest := data
	for len(rest) > 0 {
		end := 0
		for end < len(rest) && rest[end] != '\n' {
			end += 1
		}
		line := rest[:end]
		rest = rest[min(end + 1, len(rest)):]
		if len(line) == 0 {
			continue
		}
		r := parse_receipt(line, allocator) or_return
		append(&out, r)
	}
	return out, true
}
