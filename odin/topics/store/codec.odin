// Durable image codec and private Darwin storage for the topic authority.
// The pure domain lives in odin/topics; this package adds only bytes and files.
package topicstore

import tp ".."
import wb "../../workboard"
import "core:mem"

MAGIC :: "NKTP0001"
VERSION :: u32(1)
HEADER :: 24
MAX_IMAGE :: 1 << 20

// Little-endian writer. With a nil buffer it only counts, so the exact image
// size is known before the single allocation.
@(private)
Writer :: struct {
	buf: []u8,
	at:  int,
}

@(private)
put_u8 :: proc(w: ^Writer, v: u8) {
	if w.buf != nil {w.buf[w.at] = v}
	w.at += 1
}

@(private)
put_u32 :: proc(w: ^Writer, v: u32) {
	for i in 0 ..< 4 {put_u8(w, u8(v >> (8 * u32(i))))}
}

@(private)
put_u64 :: proc(w: ^Writer, v: u64) {
	for i in 0 ..< 8 {put_u8(w, u8(v >> (8 * u64(i))))}
}

@(private)
put_bytes :: proc(w: ^Writer, b: []u8) {
	for x in b {put_u8(w, x)}
}

@(private)
put_topic :: proc(w: ^Writer, id: ^tp.Topic_ID) {
	put_u8(w, id.n)
	put_bytes(w, id.bytes[:id.n])
}

@(private)
payload :: proc(w: ^Writer, s: ^tp.State) {
	put_u64(w, u64(s.bot))
	put_u64(w, u64(s.order))
	put_u8(w, s.n_topics)
	put_u32(w, u32(s.n_receipts))
	for i in 0 ..< int(s.n_topics) {
		t := &s.topics[i]
		put_topic(w, &t.id)
		put_u32(w, u32(t.title_n))
		put_bytes(w, t.title[:t.title_n])
		put_u8(w, u8(t.life))
		put_u8(w, t.pinned ? 1 : 0)
		put_u64(w, u64(t.revision))
		put_u64(w, u64(t.deadline))
		put_u64(w, u64(t.last_tick))
		put_u8(w, t.timed ? 1 : 0)
		put_u64(w, u64(t.next_seq))
		put_u8(w, t.n_events)
		for k in 0 ..< int(t.n_events) {
			e := t.events[k]
			put_u64(w, u64(e.seq))
			put_u8(w, u8(e.kind))
			put_u64(w, u64(e.revision))
			put_u64(w, e.arg)
		}
	}
	for k in 0 ..< int(s.n_receipts) {
		rc := &s.receipts[k]
		put_u64(w, u64(rc.request))
		put_topic(w, &rc.topic)
		put_u64(w, u64(rc.revision))
	}
}

@(private)
checksum :: proc(data: []u8) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for b in data {h = (h ~ u64(b)) * 0x100000001b3}
	return h
}

// Encode a validated state into one exactly sized image.
encode :: proc(s: ^tp.State, allocator: mem.Allocator) -> (image: []u8, why: tp.Reason) {
	if !tp.state_valid(s) {return nil, .Corrupt}
	count := Writer{}
	payload(&count, s)
	total := HEADER + count.at
	if total > MAX_IMAGE {return nil, .Limit}
	buf, err := make([]u8, total, allocator)
	if err != .None {return nil, .Out_Of_Memory}
	body := Writer{buf = buf[HEADER:]}
	payload(&body, s)
	head := Writer{buf = buf[:HEADER]}
	put_bytes(&head, transmute([]u8)string(MAGIC))
	put_u32(&head, VERSION)
	put_u32(&head, u32(count.at))
	put_u64(&head, checksum(buf[HEADER:]))
	return buf, .None
}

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
get_u8 :: proc(r: ^Reader) -> u8 {
	b := take(r, 1)
	if b == nil {return 0}
	return b[0]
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
get_u64 :: proc(r: ^Reader) -> u64 {
	b := take(r, 8)
	if b == nil {return 0}
	v: u64
	for i in 0 ..< 8 {v |= u64(b[i]) << (8 * u64(i))}
	return v
}

@(private)
get_topic :: proc(r: ^Reader) -> (t: tp.Topic_ID, ok: bool) {
	n := int(get_u8(r))
	b := take(r, n)
	if r.bad {return {}, false}
	return wb.topic_make(string(b))
}

// Decode and fully validate an image. The input is only borrowed. Sizes are
// checked before the one State allocation; on failure nothing is retained.
decode :: proc(data: []u8, allocator: mem.Allocator) -> (s: ^tp.State, why: tp.Reason) {
	if len(data) > MAX_IMAGE || len(data) < HEADER {return nil, .Corrupt}
	if string(data[:8]) != MAGIC {return nil, .Corrupt}
	hr := Reader{data = data, at = 8}
	version := get_u32(&hr)
	length := int(get_u32(&hr))
	sum := get_u64(&hr)
	if version != VERSION {return nil, .Unsupported}
	if length != len(data) - HEADER || sum != checksum(data[HEADER:]) {return nil, .Corrupt}
	st, ok := tp.state_new(allocator)
	if !ok {return nil, .Out_Of_Memory}
	// Every failure below returns nil, so the one state is freed exactly once.
	defer if why != .None {tp.state_free(st)}
	r := Reader{data = data, at = HEADER}
	st.bot = tp.MainBot_ID(get_u64(&r))
	st.order = tp.Order_Version(get_u64(&r))
	nt := int(get_u8(&r))
	nr := int(get_u32(&r))
	if r.bad || nt > tp.MAX_TOPICS || nr > tp.MAX_RECEIPTS {return nil, .Corrupt}
	st.n_topics, st.n_receipts = u8(nt), u16(nr)
	for i in 0 ..< nt {
		if !decode_topic(&r, &st.topics[i]) {return nil, .Corrupt}
	}
	for k in 0 ..< nr {
		if !decode_receipt(&r, &st.receipts[k]) {return nil, .Corrupt}
	}
	if r.bad || r.at != len(data) || !tp.state_valid(st) {return nil, .Corrupt}
	return st, .None
}

// One topic record with its event history; false on any malformed field.
@(private = "file")
decode_topic :: proc(r: ^Reader, t: ^tp.Topic) -> bool {
	id, iok := get_topic(r)
	if !iok {return false}
	t.id = id
	tn := int(get_u32(r))
	if tn < 1 || tn > tp.MAX_TITLE {return false}
	tb := take(r, tn)
	if tb == nil {return false}
	t.title_n = u16(tn)
	copy(t.title[:], tb)
	life := get_u8(r)
	pinned := get_u8(r)
	if life > u8(tp.Lifecycle.Archived) || pinned > 1 {return false}
	t.life, t.pinned = tp.Lifecycle(life), pinned == 1
	t.revision = tp.Revision(get_u64(r))
	t.deadline = tp.Tick(get_u64(r))
	t.last_tick = tp.Tick(get_u64(r))
	timed := get_u8(r)
	if timed > 1 {return false}
	t.timed = timed == 1
	t.next_seq = tp.Sequence(get_u64(r))
	ne := int(get_u8(r))
	if ne < 1 || ne > tp.MAX_HISTORY {return false}
	t.n_events = u8(ne)
	for k in 0 ..< ne {
		e := &t.events[k]
		e.seq = tp.Sequence(get_u64(r))
		kind := get_u8(r)
		if kind > u8(tp.Event_Kind.Admitted) {return false}
		e.kind = tp.Event_Kind(kind)
		e.revision = tp.Revision(get_u64(r))
		e.arg = get_u64(r)
	}
	return !r.bad
}

// One receipt record; false on a malformed topic id.
@(private = "file")
decode_receipt :: proc(r: ^Reader, rc: ^tp.Receipt) -> bool {
	rc.request = tp.Request_ID(get_u64(r))
	id, iok := get_topic(r)
	if !iok {return false}
	rc.topic = id
	rc.revision = tp.Revision(get_u64(r))
	return true
}
