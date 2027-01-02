package eventsserve

// Envelopes, receipt identity, duplicate suppression and the receipt record.
// Follows noko-events contract.rs and events_dispatch.rs at a5e62e1a.

import "base:runtime"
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

put_integer :: proc(out: ^Writer, value: i64) {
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

render_envelope :: proc(d: ^Doc, e: Envelope, out: ^Writer) {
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
	digest := digest_fields({source, event, rule})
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
	original_receipt_id, request_digest:      string,
	envelope_matches:                         bool,
	line_digest:                              Digest, // exact stored bytes, excluding the separator
}

receipt_destroy :: proc(r: ^Receipt, allocator: runtime.Allocator) {
	delete(r.receipt_id, allocator)
	delete(r.event_id, allocator)
	delete(r.rule_id, allocator)
	delete(r.source_id, allocator)
	delete(r.envelope, allocator)
	delete(r.detail, allocator)
	delete(r.original_receipt_id, allocator)
	delete(r.request_digest, allocator)
	r^ = {}
}

receipt_key :: proc(r: Receipt) -> Key {
	return {r.source_id, r.event_id, r.rule_id}
}

// duplicate is written only for command output, never for the log.
render_receipt :: proc(out: ^Writer, r: Receipt, duplicate: Maybe(bool) = nil) {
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
	if r.original_receipt_id != "" {
		put(out, `,"original_receipt_id":`)
		put_quoted(out, r.original_receipt_id)
	}
	put(out, `,"outcome":{"kind":`)
	put_quoted(out, OUTCOME_NAMES[r.outcome])
	put(out, `,"session_id":` if r.outcome == .Dispatched else `,"reason":`)
	put_quoted(out, r.detail)
	put(out, `},"receipt_id":`)
	put_quoted(out, r.receipt_id)
	if r.original_receipt_id != "" {
		put(out, `,"request_digest":`)
		put_quoted(out, r.request_digest)
	}
	put(out, `,"rule_id":`)
	put_quoted(out, r.rule_id)
	put(out, "}")
}

// The size up to which a log is read again, and therefore written.
MAX_LOG_BYTES :: 64 * 1024 * 1024

// True when length more bytes keep a log of size bytes readable. Proved in
// proofs/EventsAgents.lean as fits.
log_fits :: proc "contextless" (size, length: int, limit := MAX_LOG_BYTES) -> bool {
	return size >= 0 && length >= 0 && size <= limit && length <= limit - size
}

// The longest detail of a receipt: a static reason, a session number or
// "local-" and 32 digits. None of them needs an escape.
MAX_DETAIL_BYTES :: 64

// Bytes that the log line of r takes at most, whatever its outcome, detail and
// access become, with a line feed before and after it.
receipt_line_bound :: proc(r: Receipt, allocator: runtime.Allocator) -> (bytes: int, ok: bool) {
	probe := r
	probe.envelope, probe.detail = "", ""
	probe.outcome, probe.agent_access = .Dispatched, .Danger_Full_Access
	out := writer(allocator)
	defer delete(out.bytes)
	render_receipt(&out, probe)
	if out.failed {
		return 0, false
	}
	return len(out.bytes) + len(r.envelope) + MAX_DETAIL_BYTES + 2, true
}

// What a log line holds besides the payload: the envelope object and its three
// scalars, then the record, its four strings, the outcome with its two, and the
// optional access. Proved in proofs/EventsAgents.lean as admitted_line_readable.
ENVELOPE_NODES :: 4
RECEIPT_NODES :: 8
MAX_RECEIPT_NODES :: MAX_NODES + ENVELOPE_NODES + RECEIPT_NODES

// One log record under the same required members as noko events list. Every
// string of the result is a copy that receipt_destroy releases. A failed copy
// fails the record.
parse_receipt :: proc(line: []u8, allocator: runtime.Allocator) -> (r: Receipt, ok: bool) {
	d := parse(line, allocator, MAX_CONFIG_DEPTH, MAX_RECEIPT_NODES) or_return
	defer destroy(&d)
	id := member_of_kind(&d, 0, "receipt_id", .String) or_return
	event := member_of_kind(&d, 0, "event_id", .String) or_return
	rule := member_of_kind(&d, 0, "rule_id", .String) or_return
	envelope := member_of_kind(&d, 0, "envelope", .Object) or_return
	outcome := member_of_kind(&d, 0, "outcome", .Object) or_return
	source := member_of_kind(&d, envelope, "source_id", .String) or_return
	inner_event := member_of_kind(&d, envelope, "event_id", .String) or_return
	time := member_of_kind(&d, envelope, "occurred_at", .Number) or_return
	_ = parse_integer(d.nodes[time].text) or_return
	_ = member(&d, envelope, "payload") or_return
	tag := member_of_kind(&d, outcome, "kind", .String) or_return
	built := Receipt{envelope_matches = d.nodes[event].text == d.nodes[inner_event].text}
	parent, has_parent := member(&d, 0, "original_receipt_id")
	request, has_request := member(&d, 0, "request_digest")
	if has_parent != has_request {
		return {}, false
	}
	if has_parent {
		if d.nodes[parent].kind != .String || d.nodes[request].kind != .String ||
		   d.nodes[parent].text == "" || d.nodes[parent].text == d.nodes[id].text ||
		   !digest_text_valid(d.nodes[request].text) || !built.envelope_matches {
			return {}, false
		}
		digest := digest_from_text(d.nodes[request].text)
		child := redispatch_id(&digest)
		if d.nodes[id].text != string(child[:]) {
			return {}, false
		}
		built.line_digest = digest_bytes(line)
	}
	known := false
	for name, each in OUTCOME_NAMES {
		if name == d.nodes[tag].text {
			built.outcome, known = each, true
		}
	}
	if !known {
		return {}, false
	}
	detail := member_of_kind(&d, outcome, "session_id" if built.outcome == .Dispatched else "reason", .String) or_return
	if level, present := member(&d, 0, "agent_access"); present {
		if d.nodes[level].kind != .String {
			return {}, false
		}
		built.agent_access = agent_access_parse(d.nodes[level].text) or_return
	}
	rendered := writer(allocator)
	defer delete(rendered.bytes)
	render(&d, envelope, &rendered)
	if rendered.failed {
		return {}, false
	}
	copied := true
	copy_of :: proc(text: string, allocator: runtime.Allocator, copied: ^bool) -> string {
		out, err := strings.clone(text, allocator)
		if err != nil {
			copied^ = false
		}
		return out
	}
	built.envelope = copy_of(string(rendered.bytes[:]), allocator, &copied)
	built.receipt_id = copy_of(d.nodes[id].text, allocator, &copied)
	built.event_id = copy_of(d.nodes[event].text, allocator, &copied)
	built.rule_id = copy_of(d.nodes[rule].text, allocator, &copied)
	built.source_id = copy_of(d.nodes[source].text, allocator, &copied)
	built.detail = copy_of(d.nodes[detail].text, allocator, &copied)
	if has_parent {
		built.original_receipt_id = copy_of(d.nodes[parent].text, allocator, &copied)
		built.request_digest = copy_of(d.nodes[request].text, allocator, &copied)
	}
	if !copied {
		receipt_destroy(&built, allocator)
		return {}, false
	}
	return built, true
}

log_destroy :: proc(list: ^[dynamic]Receipt, allocator: runtime.Allocator) {
	for &r in list {
		receipt_destroy(&r, allocator)
	}
	delete(list^)
	list^ = nil
}

// Every non-empty line must be a valid record. All of them are returned or
// none. The list and the strings belong to allocator, and log_destroy releases
// them.
parse_log :: proc(data: []u8, allocator: runtime.Allocator) -> (out: [dynamic]Receipt, ok: bool) {
	list := make([dynamic]Receipt, allocator)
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
		r, parsed := parse_receipt(line, allocator)
		if !parsed {
			log_destroy(&list, allocator)
			return nil, false
		}
		if _, err := append(&list, r); err != nil {
			receipt_destroy(&r, allocator)
			log_destroy(&list, allocator)
			return nil, false
		}
	}
	if !lineage_valid(list[:], allocator) {
		log_destroy(&list, allocator)
		return nil, false
	}
	return list, true
}
