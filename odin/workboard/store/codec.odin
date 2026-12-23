// Durable image codec and Darwin storage for the workboard. The pure domain
// lives in odin/workboard; this package adds only bytes and private files.
package store

import wb ".."
import ta "../../taskattempt"
import "core:mem"

MAGIC :: "NKWB0001"
// Managed handover schema. Only the private snapshot path reads it and only
// the private image encoder writes it.
@(private)
MAGIC_MANAGED :: "NKWB0002"
// Managed schema that also holds delegated entries and their commit seconds.
@(private)
MAGIC_DELEGATED :: "NKWB0003"
// Managed schema that also holds the signed session history.
@(private)
MAGIC_SESSION :: "NKWB0005"
// Schema with local task attempts: the body, one kind byte, the optional
// managed and session sections, then the attempt records.
@(private)
MAGIC_ATTEMPTS :: "NKWB0006"
// Wrapper for a nonempty external reference table. It holds a base schema tag,
// the complete base image and the counted ordered references. A state with no
// reference keeps the exact base encoding.
@(private)
MAGIC_EXTERNAL :: "NKWB0004"
// The same layout around the session and attempt schemas.
@(private)
MAGIC_EXTERNAL_LATER :: "NKWB0007"
@(private)
TAG_PLAIN :: u8(1)
@(private)
TAG_MANAGED :: u8(2)
@(private)
TAG_DELEGATED :: u8(3)
@(private)
TAG_SESSION :: u8(5)
@(private)
TAG_ATTEMPTS :: u8(6)
// Kind byte of an attempt image: which signed sections precede the records.
@(private)
KIND_PLAIN :: u8(0)
@(private)
KIND_MANAGED :: u8(1)
@(private)
KIND_DELEGATED :: u8(2)
@(private)
KIND_SESSION :: u8(3)
@(private)
KIND_SESSION_DELEGATED :: u8(4)
// Magic, tag, base length and reference count.
@(private)
WRAP_BYTES :: len(MAGIC_EXTERNAL) + 1 + 4 + 4
// Magic, version, three counters and four row counts.
@(private)
BODY_MIN :: len(MAGIC) + 4 * 8 + 4 * 4
// Smallest encoded rows. They bound every count before its reservation.
@(private)
TOPIC_MIN :: 1 + len(wb.TOPIC_PREFIX) + 1
@(private)
TASK_MIN :: 40
@(private)
COMMENT_MIN :: 37
@(private)
LINK_MIN :: 24
@(private)
EXTERNAL_MIN :: 8 + 1 + 4 + 1
@(private)
ENTRY_MIN :: 4 + 1 + 64
@(private)
SESSION_MIN :: 4 + 1 + 64 + 8 + 32
@(private)
RECORD_MIN :: 331
// Above the largest attempt record, so the scratch walker never grows.
@(private)
RECORD_MAX :: 8192
// Prerequisite extensions, written only for a nonempty table. The first two
// replace the magic of the plain and managed images. Every later image is kept
// whole inside the third. Each appends a count and strictly ascending
// (task, required) u64 pairs.
@(private)
MAGIC_DEPS :: "NKWB0008"
@(private)
MAGIC_MANAGED_DEPS :: "NKWB0010"
@(private)
MAGIC_WRAPPED_DEPS :: "NKWB0011"
// Envelope magic and inner length.
@(private)
ENVELOPE_BYTES :: len(MAGIC_WRAPPED_DEPS) + 4
@(private)
PAIR_BYTES :: 2 * 8
@(private)
MAX_REQUEST :: 1024 + 2 * wb.MAX_TEXT

// Private cursor over borrowed bytes. Every read checks the bound first.
@(private)
Reader :: struct {
	data: []u8,
	at:   int,
	bad:  bool,
}

@(private)
take :: proc(r: ^Reader, n: int) -> []u8 {
	if r.bad || n < 0 || n > len(r.data) - r.at {
		r.bad = true
		return nil
	}
	out := r.data[r.at:r.at + n]
	r.at += n
	return out
}

@(private)
get_u64 :: proc(r: ^Reader) -> u64 {
	b := take(r, 8)
	if b == nil {return 0}
	v: u64
	for i in 0 ..< 8 {v |= u64(b[i]) << (8 * u64(i))}
	return v
}

@(private)
get_u32 :: proc(r: ^Reader) -> u32 {
	b := take(r, 4)
	if b == nil {return 0}
	v: u32
	for i in 0 ..< 4 {v |= u32(b[i]) << (8 * u32(i))}
	return v
}

@(private)
get_u8 :: proc(r: ^Reader) -> u8 {
	b := take(r, 1)
	if b == nil {return 0}
	return b[0]
}

@(private)
get_topic :: proc(r: ^Reader) -> (t: wb.Topic_ID, ok: bool) {
	n := int(get_u8(r))
	b := take(r, n)
	if b == nil && n != 0 {return {}, false}
	return wb.topic_make(string(b))
}

// Text length is checked against the 4096 byte bound before any allocation.
@(private)
get_text :: proc(r: ^Reader, allocator: mem.Allocator) -> (s: string, why: wb.Reason) {
	n := int(get_u32(r))
	if r.bad || n < 1 || n > wb.MAX_TEXT {return "", .Corrupt}
	b := take(r, n)
	if b == nil {return "", .Corrupt}
	if !wb.text_valid(string(b)) {return "", .Corrupt}
	buf, err := mem.alloc_bytes(len(b), 1, allocator)
	if err != .None {return "", .Out_Of_Memory}
	copy(buf, b)
	return string(buf), .None
}

// Decode and validate a complete image. The input is only borrowed. On any
// failure everything allocated here is released.
decode :: proc(data: []u8, allocator := context.allocator) -> (s: wb.State, why: wb.Reason) {
	return decode_image(data, allocator, false)
}

// Shared by the public unmanaged decoder and the private snapshot path. Only
// the latter accepts the managed, session and attempt schemas.
@(private)
decode_image :: proc(data: []u8, allocator: mem.Allocator, managed_ok: bool) -> (s: wb.State, why: wb.Reason) {
	if len(data) > wb.MAX_IMAGE {return {}, .Corrupt}
	if len(data) >= len(MAGIC_WRAPPED_DEPS) && string(data[:len(MAGIC_WRAPPED_DEPS)]) == MAGIC_WRAPPED_DEPS {
		return decode_wrapped_deps(data, allocator, managed_ok)
	}
	return decode_selected(data, allocator, managed_ok)
}

// A complete image of a later schema followed by the prerequisite pairs. The
// envelope never nests and never holds a schema that has its own extension.
@(private)
decode_wrapped_deps :: proc(data: []u8, allocator: mem.Allocator, managed_ok: bool) -> (s: wb.State, why: wb.Reason) {
	r := Reader{data = data, at = len(MAGIC_WRAPPED_DEPS)}
	length := int(get_u32(&r))
	if r.bad || length < BODY_MIN || length > len(data) - r.at {return {}, .Corrupt}
	inner := take(&r, length)
	switch string(inner[:len(MAGIC)]) {
	case MAGIC_DELEGATED, MAGIC_EXTERNAL, MAGIC_SESSION, MAGIC_ATTEMPTS, MAGIC_EXTERNAL_LATER:
	case: return {}, .Corrupt
	}
	s, why = decode_selected(inner, allocator, managed_ok)
	if why != .None {return}
	why = get_deps(&r, &s, allocator)
	if why == .None && r.at != len(data) {why = .Corrupt}
	if why != .None {
		wb.state_release(&s)
		return {}, why
	}
	return s, .None
}

// One image chosen without regard to the prerequisite envelope.
@(private)
decode_selected :: proc(data: []u8, allocator: mem.Allocator, managed_ok: bool) -> (s: wb.State, why: wb.Reason) {
	if len(data) >= len(MAGIC_EXTERNAL) {
		magic := string(data[:len(MAGIC_EXTERNAL)])
		if magic == MAGIC_EXTERNAL || magic == MAGIC_EXTERNAL_LATER {
			return decode_external(data, allocator, managed_ok)
		}
	}
	return decode_base(data, allocator, managed_ok)
}

// The base magic a tag names under one wrapper, or empty when not permitted.
@(private)
wrapped_magic :: proc(wrapper: string, tag: u8) -> string {
	if wrapper == MAGIC_EXTERNAL {
		switch tag {
		case TAG_PLAIN: return MAGIC
		case TAG_MANAGED: return MAGIC_MANAGED
		case TAG_DELEGATED: return MAGIC_DELEGATED
		}
	} else {
		switch tag {
		case TAG_SESSION: return MAGIC_SESSION
		case TAG_ATTEMPTS: return MAGIC_ATTEMPTS
		}
	}
	return ""
}

// The wrapper never nests: the base image carries the magic its tag names.
@(private)
decode_external :: proc(data: []u8, allocator: mem.Allocator, managed_ok: bool) -> (s: wb.State, why: wb.Reason) {
	if len(data) < WRAP_BYTES {return {}, .Corrupt}
	r := Reader{data = data}
	wrapper := string(take(&r, len(MAGIC_EXTERNAL)))
	expected := wrapped_magic(wrapper, get_u8(&r))
	length := int(get_u32(&r))
	if expected == "" || length < BODY_MIN || length > len(data) - WRAP_BYTES {return {}, .Corrupt}
	base := take(&r, length)
	if r.bad || string(base[:len(MAGIC)]) != expected {return {}, .Corrupt}
	s, why = decode_base(base, allocator, managed_ok)
	if why != .None {return}
	failed :: proc(state: ^wb.State, reason: wb.Reason) -> (wb.State, wb.Reason) {
		wb.state_release(state)
		return {}, reason
	}
	count := int(get_u32(&r))
	if r.bad || count < 1 || count > wb.MAX_ROWS || count > (len(data) - r.at) / EXTERNAL_MIN {return failed(&s, .Corrupt)}
	context.allocator = allocator
	if reserve(&s.externals, count) != .None {return failed(&s, .Out_Of_Memory)}
	for _ in 0 ..< count {
		task := wb.Task_ID(get_u64(&r))
		kind := wb.Target_Kind(get_u8(&r))
		if r.bad || !wb.target_kind_valid(kind) {return failed(&s, .Corrupt)}
		target, terr := get_text(&r, allocator)
		if terr != .None {return failed(&s, terr)}
		append(&s.externals, wb.External{task, kind, target})
	}
	if r.at != len(data) || !wb.externals_valid(&s) {return failed(&s, .Corrupt)}
	return s, .None
}

@(private)
decode_base :: proc(data: []u8, allocator: mem.Allocator, managed_ok: bool) -> (s: wb.State, why: wb.Reason) {
	r := Reader{data = data}
	raw := take(&r, len(MAGIC))
	if raw == nil {return {}, .Corrupt}
	managed, sessions, attempted, with_deps: bool
	// Whether delegated requests must be present, when the schema fixes it.
	delegated: Maybe(bool)
	switch string(raw) {
	case MAGIC:
	case MAGIC_MANAGED: managed, delegated = true, false
	case MAGIC_DELEGATED: managed, delegated = true, true
	case MAGIC_SESSION: managed, sessions = true, true
	case MAGIC_ATTEMPTS: attempted = true
	case MAGIC_DEPS: with_deps = true
	case MAGIC_MANAGED_DEPS: managed, delegated, with_deps = true, false, true
	case: return {}, .Corrupt
	}
	if !managed_ok && (managed || attempted) {return {}, .Corrupt}
	s = wb.state_init(allocator)
	failed :: proc(state: ^wb.State, reason: wb.Reason) -> (wb.State, wb.Reason) {
		wb.state_release(state)
		return {}, reason
	}
	s.version, s.next_task, s.next_comment, s.next_link = get_u64(&r), get_u64(&r), get_u64(&r), get_u64(&r)
	nt, nk, nc, nl := int(get_u32(&r)), int(get_u32(&r)), int(get_u32(&r)), int(get_u32(&r))
	if r.bad || s.next_task == 0 || s.next_comment == 0 || s.next_link == 0 {return failed(&s, .Corrupt)}
	if nt > wb.MAX_ROWS || nk > wb.MAX_ROWS || nc > wb.MAX_ROWS || nl > wb.MAX_ROWS {return failed(&s, .Corrupt)}
	// Row counts are bounded, so this sum cannot overflow.
	if nt * TOPIC_MIN + nk * TASK_MIN + nc * COMMENT_MIN + nl * LINK_MIN > len(data) - r.at {return failed(&s, .Corrupt)}
	context.allocator = allocator
	if reserve(&s.topics, nt) != .None || reserve(&s.tasks, nk) != .None ||
	   reserve(&s.comments, nc) != .None || reserve(&s.links, nl) != .None {
		return failed(&s, .Out_Of_Memory)
	}
	for _ in 0 ..< nt {
		t, ok := get_topic(&r)
		if !ok || wb.topic_registered(&s, t) {return failed(&s, .Corrupt)}
		append(&s.topics, t)
	}
	prev: u64
	for _ in 0 ..< nk {
		t: wb.Task
		t.id = wb.Task_ID(get_u64(&r))
		topic, tok := get_topic(&r)
		kind, status := get_u8(&r), get_u8(&r)
		t.revision, t.edit_version = get_u64(&r), get_u64(&r)
		if r.bad || !tok || u64(t.id) <= prev || u64(t.id) >= s.next_task || !wb.topic_registered(&s, topic) {return failed(&s, .Corrupt)}
		if kind > 3 || int(status) >= wb.LANE_COUNT {return failed(&s, .Corrupt)}
		t.topic, t.kind, t.status = topic, wb.Kind(kind), wb.Status(status)
		title, terr := get_text(&r, allocator)
		if terr != .None {return failed(&s, terr)}
		t.title = title
		t.count = get_u8(&r)
		if r.bad || t.count > wb.MAX_LOCATIONS {
			delete(title, allocator)
			return failed(&s, .Corrupt)
		}
		for i in 0 ..< int(t.count) {
			parent, position, primary := get_u64(&r), get_u64(&r), get_u8(&r)
			if primary > 1 {r.bad = true}
			t.locations[i] = {wb.Task_ID(parent), position, primary == 1}
		}
		if r.bad {
			delete(title, allocator)
			return failed(&s, .Corrupt)
		}
		prev = u64(t.id)
		append(&s.tasks, t)
	}
	prev = 0
	for _ in 0 ..< nc {
		c: wb.Comment
		c.id, c.task = wb.Comment_ID(get_u64(&r)), wb.Task_ID(get_u64(&r))
		c.reply, c.promoted = wb.Comment_ID(get_u64(&r)), wb.Task_ID(get_u64(&r))
		if r.bad || u64(c.id) <= prev || u64(c.id) >= s.next_comment || wb.find_task(&s, c.task) < 0 {return failed(&s, .Corrupt)}
		if c.promoted != 0 && wb.find_task(&s, c.promoted) < 0 {return failed(&s, .Corrupt)}
		if c.reply != 0 {
			p := wb.find_comment(&s, c.reply)
			if p < 0 || s.comments[p].task != c.task {return failed(&s, .Corrupt)}
		}
		body, berr := get_text(&r, allocator)
		if berr != .None {return failed(&s, berr)}
		c.body = body
		prev = u64(c.id)
		append(&s.comments, c)
	}
	prev = 0
	for _ in 0 ..< nl {
		l: wb.Link
		l.id, l.from, l.to = wb.Link_ID(get_u64(&r)), wb.Task_ID(get_u64(&r)), wb.Task_ID(get_u64(&r))
		if r.bad || u64(l.id) <= prev || u64(l.id) >= s.next_link || l.from == l.to {return failed(&s, .Corrupt)}
		a, b := wb.find_task(&s, l.from), wb.find_task(&s, l.to)
		if a < 0 || b < 0 || s.tasks[a].topic != s.tasks[b].topic {return failed(&s, .Corrupt)}
		prev = u64(l.id)
		append(&s.links, l)
	}
	if attempted {
		kind := get_u8(&r)
		if r.bad || kind > KIND_SESSION_DELEGATED {return failed(&s, .Corrupt)}
		managed = kind != KIND_PLAIN
		sessions = kind == KIND_SESSION || kind == KIND_SESSION_DELEGATED
		delegated = kind == KIND_DELEGATED || kind == KIND_SESSION_DELEGATED
	}
	if managed {
		if hwhy := get_handover(&r, &s, allocator, delegated); hwhy != .None {return failed(&s, hwhy)}
	}
	if sessions {
		if swhy := get_sessions(&r, &s, allocator); swhy != .None {return failed(&s, swhy)}
	}
	if attempted {
		if awhy := get_attempts(&r, &s, allocator); awhy != .None {return failed(&s, awhy)}
	}
	if with_deps {
		if dwhy := get_deps(&r, &s, allocator); dwhy != .None {return failed(&s, dwhy)}
	}
	if r.bad || r.at != len(data) {return failed(&s, .Corrupt)}
	// Managed membership is authoritative before the attempts are checked.
	if managed {
		if vwhy := wb.handover_validate(&s); vwhy != .None {return failed(&s, vwhy)}
	}
	if attempted {
		if awhy := wb.attempts_validate(&s); awhy != .None {return failed(&s, awhy)}
	}
	return s, .None
}

// Prerequisite extension. The count is checked against the bound and the bytes
// left before any allocation. Pairs must be strictly ascending and nonzero.
// Existence, kind, topic and acyclicity are strict-read checks of the domain,
// so a forged image still opens for diagnostic reads.
@(private)
get_deps :: proc(r: ^Reader, s: ^wb.State, allocator: mem.Allocator) -> wb.Reason {
	count := int(get_u32(r))
	if r.bad || count < 1 || count > wb.MAX_DEPS || count > (len(r.data) - r.at) / PAIR_BYTES {return .Corrupt}
	context.allocator = allocator
	if reserve(&s.deps, count) != .None {return .Out_Of_Memory}
	prev: wb.Dependency
	for i in 0 ..< count {
		d := wb.Dependency{wb.Task_ID(get_u64(r)), wb.Task_ID(get_u64(r))}
		if r.bad || !dep_canonical(prev, d, i == 0) {return .Corrupt}
		prev = d
		append(&s.deps, d)
	}
	return .None
}

// Both ends are nonzero and each pair is strictly after the one before it.
@(private)
dep_canonical :: proc(prev, next: wb.Dependency, first: bool) -> bool {
	if next.task == 0 || next.required == 0 {return false}
	return first || prev.task < next.task || (prev.task == next.task && prev.required < next.required)
}

// Managed extension: nonce, directory identity, then every signed request in
// order. Each canonical request must be strict, so it re-encodes identically.
@(private)
get_handover :: proc(r: ^Reader, s: ^wb.State, allocator: mem.Allocator, delegated: Maybe(bool)) -> wb.Reason {
	want, fixed := delegated.?
	h := &s.handover
	nonce := take(r, 16)
	if nonce == nil {return .Corrupt}
	copy(h.nonce[:], nonce)
	h.device, h.inode = get_u64(r), get_u64(r)
	count := int(get_u32(r))
	if r.bad || count < 1 || count > wb.MAX_HISTORY || count > (len(r.data) - r.at) / ENTRY_MIN {return .Corrupt}
	if h.device == 0 || h.inode == 0 || h.nonce == ([16]u8{}) {return .Corrupt}
	h.bound = true
	h.next_attempt = 1
	context.allocator = allocator
	if reserve(&h.log, count) != .None {return .Out_Of_Memory}
	for _ in 0 ..< count {
		n := int(get_u32(r))
		if r.bad || n < 1 || n > MAX_REQUEST {return .Corrupt}
		canon := take(r, n)
		sigb := take(r, 64)
		if canon == nil || sigb == nil {return .Corrupt}
		req, ok := wb.request_parse(canon)
		if !ok {return .Corrupt}
		again := wb.request_canonical(&req, context.temp_allocator)
		same := string(again) == string(canon)
		delete(again, context.temp_allocator)
		if !same {return .Corrupt}
		sig: wb.Signature
		copy(sig[:], sigb)
		at: u64
		if req.delegation.present {
			if fixed && !want {return .Corrupt}
			at = get_u64(r)
			if r.bad || at == 0 {return .Corrupt}
		}
		e, eok := wb.entry_make(req, sig, allocator, at)
		if !eok {return .Out_Of_Memory}
		append(&h.log, e)
	}
	if fixed && want != has_delegation(s) {return .Corrupt}
	return .None
}

// Session section: count, then each canonical intent, signature, second and id.
// The stored id rejects a damaged second.
// An empty or damaged section is never accepted as no history.
@(private)
get_sessions :: proc(r: ^Reader, s: ^wb.State, allocator: mem.Allocator) -> wb.Reason {
	h := &s.handover
	count := int(get_u32(r))
	if r.bad || count < 1 || count > wb.MAX_SESSION || count > (len(r.data) - r.at) / SESSION_MIN {return .Corrupt}
	context.allocator = allocator
	if reserve(&h.sessions, count) != .None {return .Out_Of_Memory}
	for _ in 0 ..< count {
		n := int(get_u32(r))
		if r.bad || n < 1 || n > MAX_REQUEST {return .Corrupt}
		canon := take(r, n)
		sigb := take(r, 64)
		at := get_u64(r)
		idb := take(r, 32)
		if r.bad || at == 0 {return .Corrupt}
		intent, ok := wb.session_parse(canon)
		if !ok {return .Corrupt}
		again := wb.session_canonical(&intent, context.temp_allocator)
		same := string(again) == string(canon)
		delete(again, context.temp_allocator)
		if !same {return .Corrupt}
		sig: wb.Signature
		copy(sig[:], sigb)
		e, eok := wb.session_entry_make(intent, sig, at, allocator)
		if !eok {return .Out_Of_Memory}
		append(&h.sessions, e)
		if string(e.id[:]) != string(idb) {return .Corrupt}
	}
	return .None
}

// Attempt section: count, then each complete record in insertion order. A
// consumed source attempt or session never appears twice.
@(private)
get_attempts :: proc(r: ^Reader, s: ^wb.State, allocator: mem.Allocator) -> wb.Reason {
	count := int(get_u32(r))
	if r.bad || count < 1 || count > ta.MAX_ATTEMPTS || count > (len(r.data) - r.at) / RECORD_MIN {return .Corrupt}
	context.allocator = allocator
	if reserve(&s.attempts, count) != .None {return .Out_Of_Memory}
	w := ta.Wire{input = r.data, at = r.at}
	for _ in 0 ..< count {
		rec: ta.Record
		ta.wire_record(&w, &rec)
		if w.bad {return .Corrupt}
		for &other in s.attempts {
			if other.source.source_attempt == rec.source.source_attempt || other.source.source_session == rec.source.source_session {return .Corrupt}
		}
		append(&s.attempts, rec)
	}
	r.at = w.at
	return .None
}

@(private)
has_delegation :: proc(s: ^wb.State) -> bool {
	for &e in s.handover.log {
		if e.req.delegation.present {return true}
	}
	return false
}

@(private)
put_u64 :: proc(out: []u8, at: ^int, v: u64) {
	for i in 0 ..< 8 {out[at^ + i] = u8(v >> (8 * u64(i)))}
	at^ += 8
}

@(private)
put_u32 :: proc(out: []u8, at: ^int, v: u32) {
	for i in 0 ..< 4 {out[at^ + i] = u8(v >> (8 * u32(i)))}
	at^ += 4
}

@(private)
put_u8 :: proc(out: []u8, at: ^int, v: u8) {
	out[at^] = v
	at^ += 1
}

@(private)
put_bytes :: proc(out: []u8, at: ^int, text: string) {
	copy(out[at^:], text)
	at^ += len(text)
}

@(private)
put_topic :: proc(out: []u8, at: ^int, t: ^wb.Topic_ID) {
	put_u8(out, at, t.n)
	put_bytes(out, at, wb.topic_string(t))
}

@(private)
put_text :: proc(out: []u8, at: ^int, text: string) {
	put_u32(out, at, u32(len(text)))
	put_bytes(out, at, text)
}

// Exact encoded size of an unmanaged state without attempts.
encoded_size :: proc(s: ^wb.State) -> int {
	return base_size(s) + external_size(s) + deps_size(s, len(s.externals) > 0)
}

// Bytes the prerequisites add; zero without any. An enveloped image also
// carries the envelope magic and the inner length.
@(private)
deps_size :: proc(s: ^wb.State, enveloped: bool) -> int {
	if len(s.deps) == 0 {return 0}
	n := 4 + len(s.deps) * PAIR_BYTES
	if enveloped {n += ENVELOPE_BYTES}
	return n
}

// Bytes the wrapper adds; zero without references.
@(private)
external_size :: proc(s: ^wb.State) -> int {
	if len(s.externals) == 0 {return 0}
	n := WRAP_BYTES
	for &e in s.externals {n += 8 + 1 + 4 + len(e.target)}
	return n
}

@(private)
base_size :: proc(s: ^wb.State) -> int {
	n := BODY_MIN
	for &t in s.topics {n += 1 + int(t.n)}
	for &t in s.tasks {n += 8 + 1 + int(t.topic.n) + 2 + 16 + 4 + len(t.title) + 1 + int(t.count) * 17}
	for &c in s.comments {n += 32 + 4 + len(c.body)}
	n += len(s.links) * 24
	return n
}

// Public unmanaged encoder. It never emits a managed, session or attempt
// schema, and a state that carries one is refused rather than downgraded.
encode :: proc(s: ^wb.State, allocator := context.allocator) -> (out: []u8, why: wb.Reason) {
	if s.handover.bound || len(s.attempts) > 0 {return nil, .Unsupported}
	return encode_image(s, allocator)
}

// Size of the managed and session sections.
@(private)
handover_size :: proc(s: ^wb.State) -> int {
	n := 16 + 8 + 8 + 4
	for &e in s.handover.log {
		canon := wb.request_canonical(&e.req, context.temp_allocator)
		n += 4 + len(canon) + 64
		if e.req.delegation.present {n += 8}
		delete(canon, context.temp_allocator)
	}
	if len(s.handover.sessions) > 0 {
		n += 4
		for &e in s.handover.sessions {
			canon := wb.session_canonical(&e.intent, context.temp_allocator)
			n += 4 + len(canon) + 64 + 8 + 32
			delete(canon, context.temp_allocator)
		}
	}
	return n
}

// Walk one record into the reused scratch buffer.
@(private)
wire_one :: proc(w: ^ta.Wire, rec: ^ta.Record) -> []u8 {
	clear(&w.out)
	copy_of := rec^
	ta.wire_record(w, &copy_of)
	return w.out[:]
}

// Refuse a state that the private decoder would not load back.
@(private)
encodable :: proc(s: ^wb.State) -> wb.Reason {
	if len(s.deps) > wb.MAX_DEPS {return .Overflow}
	for d, i in s.deps {
		if !dep_canonical(i == 0 ? d : s.deps[i - 1], d, i == 0) {return .Corrupt}
	}
	h := &s.handover
	if h.bound != (len(h.log) > 0) || (!h.bound && len(h.sessions) > 0) {return .Corrupt}
	if len(h.log) > wb.MAX_HISTORY || len(h.sessions) > wb.MAX_SESSION {return .Corrupt}
	if len(s.externals) > 0 && !wb.externals_valid(s) {return .Corrupt}
	if len(s.attempts) == 0 {return .None}
	for &rec in s.attempts {
		if wb.managed_index(h, wb.Task_ID(rec.source.task)) >= 0 {return .Managed_Task}
	}
	return wb.attempts_validate(s)
}

// The one schema of a state: attempts first, then sessions, then the first three.
@(private)
base_schema :: proc(s: ^wb.State) -> (magic: string, tag: u8) {
	switch {
	case len(s.attempts) > 0: return MAGIC_ATTEMPTS, TAG_ATTEMPTS
	case len(s.handover.sessions) > 0: return MAGIC_SESSION, TAG_SESSION
	case !s.handover.bound: return MAGIC, TAG_PLAIN
	case has_delegation(s): return MAGIC_DELEGATED, TAG_DELEGATED
	}
	return MAGIC_MANAGED, TAG_MANAGED
}

@(private)
attempt_kind :: proc(s: ^wb.State) -> u8 {
	if !s.handover.bound {return KIND_PLAIN}
	delegated := has_delegation(s)
	if len(s.handover.sessions) > 0 {return delegated ? KIND_SESSION_DELEGATED : KIND_SESSION}
	return delegated ? KIND_DELEGATED : KIND_MANAGED
}

@(private)
encode_image :: proc(s: ^wb.State, allocator: mem.Allocator) -> (out: []u8, why: wb.Reason) {
	if refused := encodable(s); refused != .None {return nil, refused}
	managed := s.handover.bound
	attempted := len(s.attempts) > 0
	base := base_size(s)
	if managed {base += handover_size(s)}
	w := ta.Wire{writing = true}
	defer delete(w.out)
	if attempted {
		scratch, serr := make([dynamic]u8, 0, RECORD_MAX, allocator)
		if serr != .None {return nil, .Out_Of_Memory}
		w.out = scratch
		base += 1 + 4
		for &rec in s.attempts {
			base += len(wire_one(&w, &rec))
			if w.bad {return nil, .Corrupt}
		}
	}
	wrapped := len(s.externals) > 0
	inner := base + external_size(s)
	magic, tag := base_schema(s)
	has_deps := len(s.deps) > 0
	// Only the plain and managed schemas without references swap their magic.
	enveloped := has_deps && (wrapped || tag > TAG_MANAGED)
	size := inner + deps_size(s, enveloped)
	if size > wb.MAX_IMAGE {return nil, .Overflow}
	buf, err := make([]u8, size, allocator)
	if err != .None {return nil, .Out_Of_Memory}
	at := 0
	if enveloped {
		put_bytes(buf, &at, MAGIC_WRAPPED_DEPS)
		put_u32(buf, &at, u32(inner))
	} else if has_deps {
		magic = tag == TAG_PLAIN ? MAGIC_DEPS : MAGIC_MANAGED_DEPS
	}
	if wrapped {
		put_bytes(buf, &at, tag <= TAG_DELEGATED ? MAGIC_EXTERNAL : MAGIC_EXTERNAL_LATER)
		put_u8(buf, &at, tag)
		put_u32(buf, &at, u32(base))
	}
	put_bytes(buf, &at, magic)
	put_u64(buf, &at, s.version)
	put_u64(buf, &at, s.next_task)
	put_u64(buf, &at, s.next_comment)
	put_u64(buf, &at, s.next_link)
	put_u32(buf, &at, u32(len(s.topics)))
	put_u32(buf, &at, u32(len(s.tasks)))
	put_u32(buf, &at, u32(len(s.comments)))
	put_u32(buf, &at, u32(len(s.links)))
	for &t in s.topics {put_topic(buf, &at, &t)}
	for &t in s.tasks {
		put_u64(buf, &at, u64(t.id))
		put_topic(buf, &at, &t.topic)
		put_u8(buf, &at, u8(t.kind))
		put_u8(buf, &at, u8(t.status))
		put_u64(buf, &at, t.revision)
		put_u64(buf, &at, t.edit_version)
		put_text(buf, &at, t.title)
		put_u8(buf, &at, t.count)
		for i in 0 ..< int(t.count) {
			l := t.locations[i]
			put_u64(buf, &at, u64(l.parent))
			put_u64(buf, &at, l.position)
			put_u8(buf, &at, l.primary ? 1 : 0)
		}
	}
	for &c in s.comments {
		put_u64(buf, &at, u64(c.id))
		put_u64(buf, &at, u64(c.task))
		put_u64(buf, &at, u64(c.reply))
		put_u64(buf, &at, u64(c.promoted))
		put_text(buf, &at, c.body)
	}
	for l in s.links {
		put_u64(buf, &at, u64(l.id))
		put_u64(buf, &at, u64(l.from))
		put_u64(buf, &at, u64(l.to))
	}
	if attempted {put_u8(buf, &at, attempt_kind(s))}
	if managed {
		h := &s.handover
		put_bytes(buf, &at, string(h.nonce[:]))
		put_u64(buf, &at, h.device)
		put_u64(buf, &at, h.inode)
		put_u32(buf, &at, u32(len(h.log)))
		for &e in h.log {
			canon := wb.request_canonical(&e.req, context.temp_allocator)
			put_u32(buf, &at, u32(len(canon)))
			put_bytes(buf, &at, string(canon))
			delete(canon, context.temp_allocator)
			put_bytes(buf, &at, string(e.sig[:]))
			if e.req.delegation.present {put_u64(buf, &at, e.at)}
		}
		if len(h.sessions) > 0 {
			put_u32(buf, &at, u32(len(h.sessions)))
			for &e in h.sessions {
				canon := wb.session_canonical(&e.intent, context.temp_allocator)
				put_u32(buf, &at, u32(len(canon)))
				put_bytes(buf, &at, string(canon))
				delete(canon, context.temp_allocator)
				put_bytes(buf, &at, string(e.sig[:]))
				put_u64(buf, &at, e.at)
				put_bytes(buf, &at, string(e.id[:]))
			}
		}
	}
	if attempted {
		put_u32(buf, &at, u32(len(s.attempts)))
		for &rec in s.attempts {put_bytes(buf, &at, string(wire_one(&w, &rec)))}
	}
	if wrapped {
		put_u32(buf, &at, u32(len(s.externals)))
		for &e in s.externals {
			put_u64(buf, &at, u64(e.task))
			put_u8(buf, &at, u8(e.kind))
			put_text(buf, &at, e.target)
		}
	}
	if has_deps {
		put_u32(buf, &at, u32(len(s.deps)))
		for d in s.deps {
			put_u64(buf, &at, u64(d.task))
			put_u64(buf, &at, u64(d.required))
		}
	}
	if at != size {
		delete(buf, allocator)
		return nil, .Corrupt
	}
	return buf, .None
}
