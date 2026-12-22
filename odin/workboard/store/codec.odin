// Durable image codec and Darwin storage for the workboard. The pure domain
// lives in odin/workboard; this package adds only bytes and private files.
package store

import wb ".."
import "core:mem"

MAGIC :: "NKWB0001"
// Managed handover schema. Only the private snapshot path reads it and only
// the private image encoder writes it.
@(private)
MAGIC_MANAGED :: "NKWB0002"
// Managed schema that also holds delegated entries and their commit seconds.
@(private)
MAGIC_DELEGATED :: "NKWB0003"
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
// the latter accepts the managed handover schema.
@(private)
decode_image :: proc(data: []u8, allocator: mem.Allocator, managed_ok: bool) -> (s: wb.State, why: wb.Reason) {
	if len(data) > wb.MAX_IMAGE {return {}, .Corrupt}
	r := Reader{data = data}
	magic := take(&r, len(MAGIC))
	delegated := managed_ok && magic != nil && string(magic) == MAGIC_DELEGATED
	managed := delegated || (managed_ok && magic != nil && string(magic) == MAGIC_MANAGED)
	if magic == nil || (string(magic) != MAGIC && !managed) {return {}, .Corrupt}
	s = wb.state_init(allocator)
	failed :: proc(state: ^wb.State, reason: wb.Reason) -> (wb.State, wb.Reason) {
		wb.state_release(state)
		return {}, reason
	}
	s.version, s.next_task, s.next_comment, s.next_link = get_u64(&r), get_u64(&r), get_u64(&r), get_u64(&r)
	nt, nk, nc, nl := int(get_u32(&r)), int(get_u32(&r)), int(get_u32(&r)), int(get_u32(&r))
	if r.bad || s.next_task == 0 || s.next_comment == 0 || s.next_link == 0 {return failed(&s, .Corrupt)}
	if nt > wb.MAX_ROWS || nk > wb.MAX_ROWS || nc > wb.MAX_ROWS || nl > wb.MAX_ROWS {return failed(&s, .Corrupt)}
	// Row counts are bounded and each row needs at least one byte.
	if nt + nk + nc + nl > len(data) {return failed(&s, .Corrupt)}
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
	if managed {
		if hwhy := get_handover(&r, &s, allocator, delegated); hwhy != .None {return failed(&s, hwhy)}
	}
	if r.bad || r.at != len(data) {return failed(&s, .Corrupt)}
	if managed {
		if vwhy := wb.handover_validate(&s); vwhy != .None {return failed(&s, vwhy)}
	}
	return s, .None
}

// Managed extension: nonce, directory identity, then every signed request in
// order. Each canonical request must be strict, so it re-encodes identically.
@(private)
get_handover :: proc(r: ^Reader, s: ^wb.State, allocator: mem.Allocator, delegated: bool) -> wb.Reason {
	h := &s.handover
	nonce := take(r, 16)
	if nonce == nil {return .Corrupt}
	copy(h.nonce[:], nonce)
	h.device, h.inode = get_u64(r), get_u64(r)
	count := int(get_u32(r))
	if r.bad || count < 1 || count > wb.MAX_HISTORY || h.device == 0 || h.inode == 0 {return .Corrupt}
	if h.nonce == ([16]u8{}) {return .Corrupt}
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
			if !delegated {return .Corrupt}
			at = get_u64(r)
			if r.bad || at == 0 {return .Corrupt}
		}
		e, eok := wb.entry_make(req, sig, allocator, at)
		if !eok {return .Out_Of_Memory}
		append(&h.log, e)
	}
	if delegated != has_delegation(s) {return .Corrupt}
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

// Exact encoded size; the caller reserves the whole image before writing.
encoded_size :: proc(s: ^wb.State) -> int {
	n := len(MAGIC) + 4 * 8 + 4 * 4
	for &t in s.topics {n += 1 + int(t.n)}
	for &t in s.tasks {n += 8 + 1 + int(t.topic.n) + 2 + 16 + 4 + len(t.title) + 1 + int(t.count) * 17}
	for &c in s.comments {n += 32 + 4 + len(c.body)}
	n += len(s.links) * 24
	return n
}

// Public unmanaged encoder. It never emits the managed handover schema, and a
// state that carries a signed history is refused rather than downgraded.
encode :: proc(s: ^wb.State, allocator := context.allocator) -> (out: []u8, why: wb.Reason) {
	if s.handover.bound {return nil, .Unsupported}
	return encode_image(s, allocator)
}

// Size of the managed extension: nonce, identity, count and every request.
@(private)
handover_size :: proc(s: ^wb.State) -> int {
	n := 16 + 8 + 8 + 4
	for &e in s.handover.log {
		canon := wb.request_canonical(&e.req, context.temp_allocator)
		n += 4 + len(canon) + 64
		if e.req.delegation.present {n += 8}
		delete(canon, context.temp_allocator)
	}
	return n
}

@(private)
encode_image :: proc(s: ^wb.State, allocator: mem.Allocator) -> (out: []u8, why: wb.Reason) {
	managed := s.handover.bound
	size := encoded_size(s)
	if managed {size += handover_size(s)}
	if size > wb.MAX_IMAGE {return nil, .Overflow}
	buf, err := make([]u8, size, allocator)
	if err != .None {return nil, .Out_Of_Memory}
	at := 0
	put_bytes(buf, &at, managed ? (has_delegation(s) ? MAGIC_DELEGATED : MAGIC_MANAGED) : MAGIC)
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
	if managed {
		h := &s.handover
		copy(buf[at:], h.nonce[:])
		at += 16
		put_u64(buf, &at, h.device)
		put_u64(buf, &at, h.inode)
		put_u32(buf, &at, u32(len(h.log)))
		for &e in h.log {
			canon := wb.request_canonical(&e.req, context.temp_allocator)
			put_u32(buf, &at, u32(len(canon)))
			copy(buf[at:], canon)
			at += len(canon)
			delete(canon, context.temp_allocator)
			copy(buf[at:], e.sig[:])
			at += 64
			if e.req.delegation.present {put_u64(buf, &at, e.at)}
		}
	}
	if at != size {
		delete(buf, allocator)
		return nil, .Corrupt
	}
	return buf, .None
}
