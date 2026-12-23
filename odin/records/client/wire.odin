// Bounded wire format of the private records channel.
//
// A frame is a 12 byte header and a body. The header holds two magic bytes,
// the version, the tag, a nonzero request id and the body length, all in
// network order. A request body is a list of fields in strictly ascending tag
// order, each a tag byte, a four byte length and the bytes. A field that is
// empty or zero is left out, so every message has exactly one encoding. The
// decoder rejects unknown tags, repeated or unordered tags, bad lengths,
// invalid UTF-8, truncated or trailing bytes and numeric overflow.
//
// Nothing here opens a file, a socket or a database. Lengths are checked
// before any allocation. Strings decoded from a request borrow the body.
// Strings decoded from a reply are copied with the allocator given to the
// call and released with one destroy_result.
package recordsclient

import records ".."
import "core:mem"
import "core:unicode/utf8"

VERSION :: 1
HEADER_SIZE :: 12
MAX_REQUEST_BODY :: 2100000
MAX_REPLY_BODY :: 4100000
MAX_ENTRIES :: records.MAX_ROWS

@(private)
MAGIC_0 :: u8('R')
@(private)
MAGIC_1 :: u8('C')
@(private)
MAX_INT32 :: 0x7fffffff
// Smallest encoded entry, four empty strings with their lengths and a revision.
@(private)
MIN_ENTRY :: 24

Tag :: enum u8 {
	Request = 1,
	Reply   = 2,
	Cancel  = 3,
}

Tags :: bit_set[Tag;u8]

// The first entries repeat the owner statuses in the same order, so the
// service maps them one to one. The last three come from the transport.
Status :: enum u8 {
	None,
	Invalid,
	Denied,
	Bad_Scope,
	Bad_Key,
	Reserved_Key,
	Bad_Page,
	Bad_Value,
	Bad_Pattern,
	Too_Large,
	Conflict,
	Overflow,
	Cancelled,
	Busy,
	Work_Limit,
	Unknown_Outcome,
	In_Use,
	Not_Found,
	Unsafe,
	Corrupt,
	Resource,
	Io,
	Closed,
	Protocol, // the peer broke the frame rules, the channel is closed
	Timeout, // a bounded wait ended, the channel is closed
	Broken, // the channel failed, the channel is closed
}

Op :: enum u8 {
	Get,
	Head,
	List,
	Query,
	Set,
	Delete,
}

// One typed call. There is no channel, principal or path here. The service
// stamps the channel from the descriptor the frame came from.
Request :: struct {
	op:       Op,
	kind:     records.Kind,
	scope:    string,
	key:      string,
	prefix:   string,
	pattern:  string,
	value:    string,
	expected: u64,
	limit:    int,
	offset:   int,
}

Entry :: struct {
	key:      string,
	value:    string,
	created:  string,
	updated:  string,
	revision: u64,
}

Result :: struct {
	exists:   bool,
	live:     bool,
	revision: u64,
	applied:  bool,
	created:  bool,
	entry:    Entry,
	entries:  []Entry,
	more:     bool,
	complete: bool,
	reason:   records.Reason,
	visited:  int,
	scanned:  int,
	steps:    int,
	cost:     int,
}

destroy_entry :: proc(e: ^Entry, allocator := context.allocator) {
	delete(e.key, allocator)
	delete(e.value, allocator)
	delete(e.created, allocator)
	delete(e.updated, allocator)
	e^ = {}
}

// The one release of a decoded result.
destroy_result :: proc(r: ^Result, allocator := context.allocator) {
	destroy_entry(&r.entry, allocator)
	for &e in r.entries {
		destroy_entry(&e, allocator)
	}
	delete(r.entries, allocator)
	r^ = {}
}

status_of_records :: proc(e: records.Error) -> Status {
	switch e {
	case .None:
		return .None
	case .Bad_Scope:
		return .Bad_Scope
	case .Bad_Key:
		return .Bad_Key
	case .Reserved_Key:
		return .Reserved_Key
	case .Conflict:
		return .Conflict
	case .Overflow:
		return .Overflow
	case .Too_Large:
		return .Too_Large
	case .Bad_Page:
		return .Bad_Page
	}
	return .Invalid
}

@(private)
put_u32 :: proc(dst: []u8, v: u32) {
	dst[0] = u8(v >> 24)
	dst[1] = u8(v >> 16)
	dst[2] = u8(v >> 8)
	dst[3] = u8(v)
}

@(private)
get_u32 :: proc(src: []u8) -> u32 {
	return u32(src[0]) << 24 | u32(src[1]) << 16 | u32(src[2]) << 8 | u32(src[3])
}

@(private)
put_u64 :: proc(dst: []u8, v: u64) {
	for i in 0 ..< 8 {
		dst[i] = u8(v >> u64(56 - 8 * i))
	}
}

@(private)
get_u64 :: proc(src: []u8) -> (v: u64) {
	for i in 0 ..< 8 {
		v = v << 8 | u64(src[i])
	}
	return v
}

Header :: struct {
	tag:    Tag,
	id:     u32,
	length: int,
}

encode_header :: proc(dst: []u8, tag: Tag, id: u32, length: int) {
	dst[0] = MAGIC_0
	dst[1] = MAGIC_1
	dst[2] = VERSION
	dst[3] = u8(tag)
	put_u32(dst[4:], id)
	put_u32(dst[8:], u32(length))
}

// The length cap of each tag is checked here, before any body is read.
parse_header :: proc(src: []u8) -> (h: Header, st: Status) {
	if len(src) != HEADER_SIZE || src[0] != MAGIC_0 || src[1] != MAGIC_1 || src[2] != VERSION {
		return {}, .Protocol
	}
	if src[3] < u8(Tag.Request) || src[3] > u8(Tag.Cancel) {
		return {}, .Protocol
	}
	tag := Tag(src[3])
	id := get_u32(src[4:])
	if id == 0 {
		return {}, .Protocol
	}
	limit := 0
	switch tag {
	case .Request:
		limit = MAX_REQUEST_BODY
	case .Reply:
		limit = MAX_REPLY_BODY
	case .Cancel:
		limit = 0
	}
	n := int(get_u32(src[8:]))
	if n > limit {
		return {}, .Protocol
	}
	return Header{tag = tag, id = id, length = n}, .None
}

// Request field tags.
@(private)
F_OP :: 1
@(private)
F_KIND :: 2
@(private)
F_SCOPE :: 3
@(private)
F_KEY :: 4
@(private)
F_PREFIX :: 5
@(private)
F_PATTERN :: 6
@(private)
F_VALUE :: 7
@(private)
F_EXPECTED :: 8
@(private)
F_LIMIT :: 9
@(private)
F_OFFSET :: 10

// Reply field tags.
@(private)
RF_FLAGS :: 1
@(private)
RF_REVISION :: 2
@(private)
RF_REASON :: 3
@(private)
RF_VISITED :: 4
@(private)
RF_SCANNED :: 5
@(private)
RF_STEPS :: 6
@(private)
RF_COST :: 7
@(private)
RF_ENTRY :: 8
@(private)
RF_ENTRIES :: 9

@(private)
FLAG_EXISTS :: 1
@(private)
FLAG_LIVE :: 2
@(private)
FLAG_APPLIED :: 4
@(private)
FLAG_CREATED :: 8
@(private)
FLAG_MORE :: 16
@(private)
FLAG_COMPLETE :: 32

@(private)
Writer :: struct {
	buf: []u8,
	at:  int,
}

@(private)
Reader :: struct {
	buf: []u8,
	at:  int,
}

@(private)
field_size :: proc(n: int) -> int {
	return 5 + n
}

@(private)
put_head :: proc(w: ^Writer, tag: u8, n: int) {
	w.buf[w.at] = tag
	put_u32(w.buf[w.at + 1:], u32(n))
	w.at += 5
}

@(private)
put_text :: proc(w: ^Writer, tag: u8, data: string) {
	put_head(w, tag, len(data))
	copy(w.buf[w.at:], data)
	w.at += len(data)
}

@(private)
put_byte :: proc(w: ^Writer, tag: u8, v: u8) {
	put_head(w, tag, 1)
	w.buf[w.at] = v
	w.at += 1
}

@(private)
put_num32 :: proc(w: ^Writer, tag: u8, v: int) {
	put_head(w, tag, 4)
	put_u32(w.buf[w.at:], u32(v))
	w.at += 4
}

@(private)
put_num64 :: proc(w: ^Writer, tag: u8, v: u64) {
	put_head(w, tag, 8)
	put_u64(w.buf[w.at:], v)
	w.at += 8
}

@(private)
left :: proc(r: ^Reader) -> int {
	return len(r.buf) - r.at
}

@(private)
take :: proc(r: ^Reader, n: int) -> (data: []u8, ok: bool) {
	if n < 0 || n > left(r) {
		return nil, false
	}
	data = r.buf[r.at:r.at + n]
	r.at += n
	return data, true
}

// Tags must strictly ascend, which rejects duplicates and disorder.
@(private)
read_field :: proc(r: ^Reader, last: ^u8) -> (tag: u8, data: []u8, ok: bool) {
	head, hok := take(r, 5)
	if !hok {
		return 0, nil, false
	}
	if head[0] <= last^ {
		return 0, nil, false
	}
	last^ = head[0]
	body, bok := take(r, int(get_u32(head[1:])))
	if !bok {
		return 0, nil, false
	}
	return head[0], body, true
}

// Exact size of the encoded request body.
request_size :: proc(r: Request) -> int {
	n := field_size(1)
	if r.kind != .Ordinary {
		n += field_size(1)
	}
	for s in ([5]string{r.scope, r.key, r.prefix, r.pattern, r.value}) {
		if len(s) > 0 {
			n += field_size(len(s))
		}
	}
	if r.expected != 0 {
		n += field_size(8)
	}
	if r.limit != 0 {
		n += field_size(4)
	}
	if r.offset != 0 {
		n += field_size(4)
	}
	return n
}

// Write the request body into dst, which holds at least request_size bytes.
// Returns the bytes written. Callers have already checked the field ranges.
encode_request :: proc(r: Request, dst: []u8) -> int {
	w := Writer {
		buf = dst,
	}
	put_byte(&w, F_OP, u8(r.op))
	if r.kind != .Ordinary {
		put_byte(&w, F_KIND, u8(r.kind))
	}
	if len(r.scope) > 0 {
		put_text(&w, F_SCOPE, r.scope)
	}
	if len(r.key) > 0 {
		put_text(&w, F_KEY, r.key)
	}
	if len(r.prefix) > 0 {
		put_text(&w, F_PREFIX, r.prefix)
	}
	if len(r.pattern) > 0 {
		put_text(&w, F_PATTERN, r.pattern)
	}
	if len(r.value) > 0 {
		put_text(&w, F_VALUE, r.value)
	}
	if r.expected != 0 {
		put_num64(&w, F_EXPECTED, r.expected)
	}
	if r.limit != 0 {
		put_num32(&w, F_LIMIT, r.limit)
	}
	if r.offset != 0 {
		put_num32(&w, F_OFFSET, r.offset)
	}
	return w.at
}

@(private)
text_field :: proc(data: []u8) -> (s: string, ok: bool) {
	if len(data) == 0 || !utf8.valid_string(string(data)) {
		return "", false
	}
	return string(data), true
}

// Decode a whole request body. The strings borrow body.
decode_request :: proc(body: []u8) -> (req: Request, st: Status) {
	r := Reader {
		buf = body,
	}
	last: u8
	have_op := false
	for left(&r) > 0 {
		tag, data, ok := read_field(&r, &last)
		if !ok {
			return {}, .Protocol
		}
		switch tag {
		case F_OP:
			if len(data) != 1 || data[0] > u8(Op.Delete) {
				return {}, .Protocol
			}
			req.op = Op(data[0])
			have_op = true
		case F_KIND:
			if len(data) != 1 || data[0] != u8(records.Kind.Internal) {
				return {}, .Protocol
			}
			req.kind = .Internal
		case F_SCOPE, F_KEY, F_PREFIX, F_PATTERN, F_VALUE:
			s, sok := text_field(data)
			if !sok {
				return {}, .Protocol
			}
			switch tag {
			case F_SCOPE:
				req.scope = s
			case F_KEY:
				req.key = s
			case F_PREFIX:
				req.prefix = s
			case F_PATTERN:
				req.pattern = s
			case F_VALUE:
				req.value = s
			}
		case F_EXPECTED:
			if len(data) != 8 || get_u64(data) == 0 {
				return {}, .Protocol
			}
			req.expected = get_u64(data)
		case F_LIMIT, F_OFFSET:
			if len(data) != 4 || get_u32(data) == 0 || get_u32(data) > MAX_INT32 {
				return {}, .Protocol
			}
			if tag == F_LIMIT {
				req.limit = int(get_u32(data))
			} else {
				req.offset = int(get_u32(data))
			}
		case:
			return {}, .Protocol
		}
	}
	if !have_op {
		return {}, .Protocol
	}
	return req, .None
}

@(private)
entry_size :: proc(e: Entry) -> int {
	return 16 + len(e.key) + len(e.value) + len(e.created) + len(e.updated) + 8
}

@(private)
entry_empty :: proc(e: Entry) -> bool {
	return len(e.key) == 0 && len(e.value) == 0 && len(e.created) == 0 && len(e.updated) == 0 && e.revision == 0
}

@(private)
reply_flags :: proc(r: Result) -> (f: u8) {
	if r.exists {
		f |= FLAG_EXISTS
	}
	if r.live {
		f |= FLAG_LIVE
	}
	if r.applied {
		f |= FLAG_APPLIED
	}
	if r.created {
		f |= FLAG_CREATED
	}
	if r.more {
		f |= FLAG_MORE
	}
	if r.complete {
		f |= FLAG_COMPLETE
	}
	return f
}

@(private)
counts_of :: proc(r: Result) -> [4]int {
	return {max(r.visited, 0), max(r.scanned, 0), max(r.steps, 0), max(r.cost, 0)}
}

// Exact size of the encoded reply body.
reply_size :: proc(st: Status, r: Result) -> int {
	n := 1
	if reply_flags(r) != 0 {
		n += field_size(1)
	}
	if r.revision != 0 {
		n += field_size(8)
	}
	if r.reason != .None {
		n += field_size(1)
	}
	for v in counts_of(r) {
		if v != 0 {
			n += field_size(8)
		}
	}
	if !entry_empty(r.entry) {
		n += field_size(entry_size(r.entry))
	}
	if len(r.entries) > 0 {
		inner := 4
		for e in r.entries {
			inner += entry_size(e)
		}
		n += field_size(inner)
	}
	return n
}

@(private)
put_entry :: proc(w: ^Writer, e: Entry) {
	for s in ([4]string{e.key, e.value, e.created, e.updated}) {
		put_u32(w.buf[w.at:], u32(len(s)))
		w.at += 4
		copy(w.buf[w.at:], s)
		w.at += len(s)
	}
	put_u64(w.buf[w.at:], e.revision)
	w.at += 8
}

// Write the reply body into dst, which holds at least reply_size bytes.
encode_reply :: proc(st: Status, r: Result, dst: []u8) -> int {
	w := Writer {
		buf = dst,
	}
	w.buf[0] = u8(st)
	w.at = 1
	if f := reply_flags(r); f != 0 {
		put_byte(&w, RF_FLAGS, f)
	}
	if r.revision != 0 {
		put_num64(&w, RF_REVISION, r.revision)
	}
	if r.reason != .None {
		put_byte(&w, RF_REASON, u8(r.reason))
	}
	counts := counts_of(r)
	tags := [4]u8{RF_VISITED, RF_SCANNED, RF_STEPS, RF_COST}
	for v, i in counts {
		if v != 0 {
			put_num64(&w, tags[i], u64(v))
		}
	}
	if !entry_empty(r.entry) {
		put_head(&w, RF_ENTRY, entry_size(r.entry))
		put_entry(&w, r.entry)
	}
	if len(r.entries) > 0 {
		inner := 4
		for e in r.entries {
			inner += entry_size(e)
		}
		put_head(&w, RF_ENTRIES, inner)
		put_u32(w.buf[w.at:], u32(len(r.entries)))
		w.at += 4
		for e in r.entries {
			put_entry(&w, e)
		}
	}
	return w.at
}

// A whole reply frame in one buffer owned by the caller allocator. A reply
// above the cap is Too_Large and no buffer is allocated.
reply_frame :: proc(id: u32, st: Status, r: Result, allocator := context.allocator) -> (frame: []u8, fail: Status) {
	size := reply_size(st, r)
	if size > MAX_REPLY_BODY {
		return nil, .Too_Large
	}
	buf, err := make([]u8, HEADER_SIZE + size, allocator)
	if err != nil {
		return nil, .Resource
	}
	encode_header(buf, .Reply, id, size)
	encode_reply(st, r, buf[HEADER_SIZE:])
	return buf, .None
}

// A reply that carries only a status, built without allocation.
status_frame :: proc(id: u32, st: Status) -> (frame: [HEADER_SIZE + 1]u8) {
	encode_header(frame[:], .Reply, id, 1)
	frame[HEADER_SIZE] = u8(st)
	return frame
}

@(private)
dup_text :: proc(data: []u8, allocator: mem.Allocator) -> (s: string, st: Status) {
	if len(data) == 0 {
		return "", .None
	}
	if !utf8.valid_string(string(data)) {
		return "", .Protocol
	}
	buf, err := make([]u8, len(data), allocator)
	if err != nil {
		return "", .Resource
	}
	copy(buf, data)
	return string(buf), .None
}

@(private)
decode_entry :: proc(r: ^Reader, allocator: mem.Allocator) -> (e: Entry, st: Status) {
	fields := [4]^string{&e.key, &e.value, &e.created, &e.updated}
	for p in fields {
		lb, lok := take(r, 4)
		if !lok {
			destroy_entry(&e, allocator)
			return {}, .Protocol
		}
		raw, rok := take(r, int(get_u32(lb)))
		if !rok {
			destroy_entry(&e, allocator)
			return {}, .Protocol
		}
		s, sst := dup_text(raw, allocator)
		if sst != .None {
			destroy_entry(&e, allocator)
			return {}, sst
		}
		p^ = s
	}
	rb, rok := take(r, 8)
	if !rok {
		destroy_entry(&e, allocator)
		return {}, .Protocol
	}
	e.revision = get_u64(rb)
	return e, .None
}

@(private)
count_field :: proc(data: []u8) -> (v: int, ok: bool) {
	if len(data) != 8 {
		return 0, false
	}
	n := get_u64(data)
	if n == 0 || n > u64(max(int)) {
		return 0, false
	}
	return int(n), true
}

@(private)
apply_field :: proc(res: ^Result, tag: u8, data: []u8, allocator: mem.Allocator) -> Status {
	switch tag {
	case RF_FLAGS:
		if len(data) != 1 || data[0] == 0 || data[0] >= 64 {
			return .Protocol
		}
		f := data[0]
		res.exists = f & FLAG_EXISTS != 0
		res.live = f & FLAG_LIVE != 0
		res.applied = f & FLAG_APPLIED != 0
		res.created = f & FLAG_CREATED != 0
		res.more = f & FLAG_MORE != 0
		res.complete = f & FLAG_COMPLETE != 0
	case RF_REVISION:
		if len(data) != 8 || get_u64(data) == 0 {
			return .Protocol
		}
		res.revision = get_u64(data)
	case RF_REASON:
		if len(data) != 1 || data[0] == 0 || data[0] > u8(records.Reason.Interrupted) {
			return .Protocol
		}
		res.reason = records.Reason(data[0])
	case RF_VISITED, RF_SCANNED, RF_STEPS, RF_COST:
		v, ok := count_field(data)
		if !ok {
			return .Protocol
		}
		switch tag {
		case RF_VISITED:
			res.visited = v
		case RF_SCANNED:
			res.scanned = v
		case RF_STEPS:
			res.steps = v
		case RF_COST:
			res.cost = v
		}
	case RF_ENTRY:
		sub := Reader {
			buf = data,
		}
		e, st := decode_entry(&sub, allocator)
		if st != .None {
			return st
		}
		if left(&sub) != 0 || entry_empty(e) {
			destroy_entry(&e, allocator)
			return .Protocol
		}
		res.entry = e
	case RF_ENTRIES:
		sub := Reader {
			buf = data,
		}
		cb, cok := take(&sub, 4)
		if !cok {
			return .Protocol
		}
		count := int(get_u32(cb))
		if count == 0 || count > MAX_ENTRIES || count * MIN_ENTRY > left(&sub) {
			return .Protocol
		}
		table, err := make([]Entry, count, allocator)
		if err != nil {
			return .Resource
		}
		res.entries = table
		for i in 0 ..< count {
			e, st := decode_entry(&sub, allocator)
			if st != .None {
				return st
			}
			res.entries[i] = e
		}
		if left(&sub) != 0 {
			return .Protocol
		}
	case:
		return .Protocol
	}
	return .None
}

// Decode a whole reply body. status is the typed status of the call. fail is
// None, Protocol for a malformed body or Resource for a failed allocation, and
// then res is empty and nothing stays allocated.
decode_reply :: proc(body: []u8, allocator := context.allocator) -> (status: Status, res: Result, fail: Status) {
	if len(body) < 1 || body[0] > u8(Status.Closed) {
		return .None, {}, .Protocol
	}
	status = Status(body[0])
	r := Reader {
		buf = body,
		at  = 1,
	}
	last: u8
	for left(&r) > 0 {
		tag, data, ok := read_field(&r, &last)
		if !ok {
			destroy_result(&res, allocator)
			return .None, {}, .Protocol
		}
		if f := apply_field(&res, tag, data, allocator); f != .None {
			destroy_result(&res, allocator)
			return .None, {}, f
		}
	}
	return status, res, .None
}
