// Bounded wire codec shared by the host, the worker and replay.
// See docs/migration/noko-storage-soko.md. Pure bytes in and out, no descriptors.
//
// One frame is a four byte big endian body length, then the body. The body starts with
// the version and kind bytes, then fixed order fields with fixed width unsigned numbers.
// Raw bytes follow their typed metadata inside the same frame. There are no optional,
// repeated or unknown fields. Decoding rejects truncation and trailing data.
//
// Decoded strings and byte slices borrow the frame. The caller keeps the frame alive.
package storage

import "core:crypto/sha2"

WIRE_VERSION :: u8(1)
FRAME_HEADER :: 4
FRAME_MAX :: 2 << 20
ETAG_MAX :: 64
DIGEST_HEX :: 64
CURSOR_MAX :: DIGEST_HEX + MAX_NAME
NAME_FIELD_MAX :: MAX_NAME
VERB_MASK :: u8(0x1f)

Kind :: enum u8 {
	Grant = 1,
	Request,
	Start,
	Reply,
}

Wire_Error :: enum u8 {
	None,
	Truncated,
	Trailing,
	Bad_Length,
	Bad_Version,
	Bad_Kind,
	Bad_Field,
	Mismatch,
	No_Memory, // the decoder could not allocate; the frame was not judged
}

// Stable result categories. Error replies carry no text, path or payload.
Status :: enum u8 {
	Ok,
	Invalid_Input,
	Denied,
	Not_Found,
	Limit,
	Cancelled,
	Timeout,
	Unavailable,
	Protocol,
	Storage,
	Cleanup_Failed,
	Unknown_Mutation,
}

// The directory identity and the deadline ride beside the pure grant.
Grant_Frame :: struct {
	grant:       Grant,
	dir_dev:     u64,
	dir_ino:     u64,
	deadline_ns: u64,
}

Request_Frame :: struct {
	attempt: u64,
	req:     Request,
	cursor:  string,
	payload: []u8,
}

Start_Frame :: struct {
	attempt: u64,
	go:      bool,
}

Entry :: struct {
	key:  string,
	size: u64,
	etag: string,
}

// A reply binds to the attempt, generation, operation and target of its request.
Reply :: struct {
	attempt:    u64,
	generation: u64,
	verb:       Verb,
	target:     string,
	status:     Status,
	cause:      Status, // only with Cleanup_Failed and Unknown_Mutation
	size:       u64, // put and head
	etag:       string, // put and head
	data:       []u8, // get
	entries:    []Entry, // list
	next:       string, // list continuation, empty on the last page
}

Expect :: struct {
	attempt:    u64,
	generation: u64,
	verb:       Verb,
	target:     string,
}

status_for :: proc(d: Decision) -> Status {
	switch d {
	case .Allow:
		return .Ok
	case .Not_Live, .Stopped, .Already_Started, .Wrong_Owner, .Wrong_Generation, .Wrong_Bucket, .Verb_Denied, .Outside_Prefix:
		return .Denied
	case .Bad_Name, .Bad_Length, .Bad_Limit:
		return .Invalid_Input
	case .Too_Large:
		return .Limit
	}
	return .Invalid_Input
}

status_slug :: proc(s: Status) -> string {
	switch s {
	case .Ok:
		return "ok"
	case .Invalid_Input:
		return "invalid-input"
	case .Denied:
		return "denied"
	case .Not_Found:
		return "not-found"
	case .Limit:
		return "limit"
	case .Cancelled:
		return "cancelled"
	case .Timeout:
		return "timeout"
	case .Unavailable:
		return "unavailable"
	case .Protocol:
		return "protocol"
	case .Storage:
		return "storage"
	case .Cleanup_Failed:
		return "cleanup-failed"
	case .Unknown_Mutation:
		return "unknown-mutation"
	}
	return "protocol"
}

// ---------------------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------------------

// One encoder runs twice: without a buffer it only counts, then it fills a buffer of
// exactly that size. So a frame is allocated once and its length is its allocation.
@(private)
Writer :: struct {
	buf: []u8, // nil while counting
	n:   int,
	bad: bool,
}

@(private)
w_raw :: proc(w: ^Writer, data: []u8) {
	if w.bad {
		return
	}
	if len(data) > FRAME_HEADER + FRAME_MAX - w.n {
		w.bad = true
		return
	}
	if w.buf != nil {
		if len(data) > len(w.buf) - w.n {
			w.bad = true
			return
		}
		copy(w.buf[w.n:], data)
	}
	w.n += len(data)
}

@(private)
w_u8 :: proc(w: ^Writer, v: u8) {
	b := [1]u8{v}
	w_raw(w, b[:])
}

@(private)
w_u16 :: proc(w: ^Writer, v: u16) {
	b := [2]u8{u8(v >> 8), u8(v)}
	w_raw(w, b[:])
}

@(private)
w_u32 :: proc(w: ^Writer, v: u32) {
	b := [4]u8{u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)}
	w_raw(w, b[:])
}

@(private)
w_u64 :: proc(w: ^Writer, v: u64) {
	b: [8]u8
	for i in 0 ..< 8 {
		b[i] = u8(v >> u64(56 - 8 * i))
	}
	w_raw(w, b[:])
}

// A string field with a 16 bit length that must not exceed `ceiling`.
@(private)
w_str :: proc(w: ^Writer, s: string, ceiling: int) {
	if len(s) > ceiling || len(s) > 0xffff {
		w.bad = true
		return
	}
	w_u16(w, u16(len(s)))
	w_raw(w, transmute([]u8)s)
}

@(private)
w_int :: proc(w: ^Writer, v: int, ceiling: int) {
	if v < 0 || v > ceiling {
		w.bad = true
		return
	}
	w_u32(w, u32(v))
}

@(private)
frame_head :: proc(w: ^Writer, kind: Kind, body: u32) {
	w_u32(w, body)
	w_u8(w, WIRE_VERSION)
	w_u8(w, u8(kind))
}

// The whole frame in one allocation of its exact size, which the caller frees with
// `delete`. A refused field, size or allocation gives nil and publishes nothing.
@(private)
frame_encode :: proc(kind: Kind, value: $T, body: proc(w: ^Writer, value: T), allocator := context.allocator) -> []u8 {
	counted: Writer
	frame_head(&counted, kind, 0)
	body(&counted, value)
	if counted.bad || counted.n - FRAME_HEADER > FRAME_MAX {
		return nil
	}
	buf, err := make([]u8, counted.n, allocator)
	if err != nil {
		return nil
	}
	w := Writer{buf = buf}
	frame_head(&w, kind, u32(counted.n - FRAME_HEADER))
	body(&w, value)
	if w.bad || w.n != len(buf) {
		delete(buf, allocator)
		return nil
	}
	return buf
}

@(private)
grant_body :: proc(w: ^Writer, f: Grant_Frame) {
	g := f.grant
	w_str(w, g.bucket, NAME_FIELD_MAX)
	w_str(w, g.prefix, NAME_FIELD_MAX)
	w_u8(w, transmute(u8)g.verbs)
	if g.max_bytes < 0 {
		w.bad = true
	}
	w_u64(w, u64(max(g.max_bytes, 0)))
	w_u64(w, g.owner)
	w_u64(w, g.generation)
	w_u64(w, f.dir_dev)
	w_u64(w, f.dir_ino)
	w_u64(w, f.deadline_ns)
}

encode_grant :: proc(f: Grant_Frame, allocator := context.allocator) -> []u8 {
	return frame_encode(.Grant, f, grant_body, allocator)
}

@(private)
request_body :: proc(w: ^Writer, f: Request_Frame) {
	r := f.req
	w_u64(w, f.attempt)
	w_u64(w, r.owner)
	w_u64(w, r.generation)
	w_u8(w, u8(r.verb))
	w_int(w, r.length, MAX_CONTENT)
	w_int(w, r.limit, MAX_PAGE)
	w_str(w, r.bucket, NAME_FIELD_MAX)
	w_str(w, r.name, NAME_FIELD_MAX)
	w_str(w, f.cursor, CURSOR_MAX)
	w_int(w, len(f.payload), MAX_CONTENT)
	w_raw(w, f.payload)
}

encode_request :: proc(f: Request_Frame, allocator := context.allocator) -> []u8 {
	return frame_encode(.Request, f, request_body, allocator)
}

@(private)
start_body :: proc(w: ^Writer, f: Start_Frame) {
	w_u64(w, f.attempt)
	w_u8(w, f.go ? 1 : 0)
}

encode_start :: proc(f: Start_Frame, allocator := context.allocator) -> []u8 {
	return frame_encode(.Start, f, start_body, allocator)
}

@(private)
reply_body :: proc(w: ^Writer, rep: Reply) {
	w_u64(w, rep.attempt)
	w_u64(w, rep.generation)
	w_u8(w, u8(rep.verb))
	w_str(w, rep.target, NAME_FIELD_MAX)
	w_u8(w, u8(rep.status))
	if rep.status != .Ok {
		w_u8(w, u8(rep.cause))
		return
	}
	switch rep.verb {
	case .Put, .Head:
		w_u64(w, rep.size)
		w_str(w, rep.etag, ETAG_MAX)
	case .Get:
		w_int(w, len(rep.data), MAX_CONTENT)
		w_raw(w, rep.data)
	case .List:
		if len(rep.entries) > MAX_PAGE {
			w.bad = true
		} else {
			w_u16(w, u16(len(rep.entries)))
			for e in rep.entries {
				w_str(w, e.key, NAME_FIELD_MAX)
				w_u64(w, e.size)
				w_str(w, e.etag, ETAG_MAX)
			}
		}
		w_str(w, rep.next, CURSOR_MAX)
	case .Delete:
	}
}

encode_reply :: proc(rep: Reply, allocator := context.allocator) -> []u8 {
	return frame_encode(.Reply, rep, reply_body, allocator)
}

// ---------------------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------------------

@(private)
Reader :: struct {
	data: []u8,
	pos:  int,
	err:  Wire_Error,
}

@(private)
r_fail :: proc(r: ^Reader, e: Wire_Error) {
	if r.err == .None {
		r.err = e
	}
}

@(private)
r_take :: proc(r: ^Reader, n: int) -> []u8 {
	if r.err != .None {
		return nil
	}
	if n < 0 || n > len(r.data) - r.pos {
		r_fail(r, .Truncated)
		return nil
	}
	out := r.data[r.pos:r.pos + n]
	r.pos += n
	return out
}

@(private)
r_u8 :: proc(r: ^Reader) -> u8 {
	b := r_take(r, 1)
	if len(b) != 1 {
		return 0
	}
	return b[0]
}

@(private)
r_u16 :: proc(r: ^Reader) -> u16 {
	b := r_take(r, 2)
	if len(b) != 2 {
		return 0
	}
	return u16(b[0]) << 8 | u16(b[1])
}

@(private)
r_u32 :: proc(r: ^Reader) -> u32 {
	b := r_take(r, 4)
	if len(b) != 4 {
		return 0
	}
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

@(private)
r_u64 :: proc(r: ^Reader) -> u64 {
	b := r_take(r, 8)
	if len(b) != 8 {
		return 0
	}
	v: u64
	for x in b {
		v = v << 8 | u64(x)
	}
	return v
}

@(private)
r_str :: proc(r: ^Reader, ceiling: int) -> string {
	n := int(r_u16(r))
	if r.err != .None {
		return ""
	}
	if n > ceiling {
		r_fail(r, .Bad_Field)
		return ""
	}
	return string(r_take(r, n))
}

// A 32 bit length bounded by `ceiling`.
@(private)
r_int :: proc(r: ^Reader, ceiling: int) -> int {
	v := r_u32(r)
	if r.err != .None {
		return 0
	}
	if u64(v) > u64(ceiling) {
		r_fail(r, .Bad_Field)
		return 0
	}
	return int(v)
}

@(private)
r_verb :: proc(r: ^Reader) -> Verb {
	b := r_u8(r)
	if b > u8(Verb.Delete) {
		r_fail(r, .Bad_Field)
		return .Put
	}
	return Verb(b)
}

@(private)
r_done :: proc(r: ^Reader) -> Wire_Error {
	if r.err == .None && r.pos != len(r.data) {
		return .Trailing
	}
	return r.err
}

// Checks a four byte header and returns the body length a stream reader must read next.
frame_body_length :: proc(header: []u8) -> (n: int, ok: bool) {
	if len(header) != FRAME_HEADER {
		return 0, false
	}
	v := u32(header[0]) << 24 | u32(header[1]) << 16 | u32(header[2]) << 8 | u32(header[3])
	if v < 2 || u64(v) > u64(FRAME_MAX) {
		return 0, false
	}
	return int(v), true
}

// `frame` is the whole frame with its length prefix. The reader starts after the kind byte.
@(private)
frame_open :: proc(frame: []u8, kind: Kind) -> (Reader, Wire_Error) {
	if len(frame) < FRAME_HEADER + 2 {
		return {}, .Truncated
	}
	n, ok := frame_body_length(frame[:FRAME_HEADER])
	if !ok {
		return {}, .Bad_Length
	}
	if len(frame) - FRAME_HEADER < n {
		return {}, .Truncated
	}
	if len(frame) - FRAME_HEADER > n {
		return {}, .Trailing
	}
	if frame[FRAME_HEADER] != WIRE_VERSION {
		return {}, .Bad_Version
	}
	if frame[FRAME_HEADER + 1] != u8(kind) {
		return {}, .Bad_Kind
	}
	return Reader{data = frame, pos = FRAME_HEADER + 2}, .None
}

decode_grant :: proc(frame: []u8) -> (f: Grant_Frame, err: Wire_Error) {
	r: Reader
	r, err = frame_open(frame, .Grant)
	if err != .None {
		return {}, err
	}
	f.grant.bucket = r_str(&r, NAME_FIELD_MAX)
	f.grant.prefix = r_str(&r, NAME_FIELD_MAX)
	verbs := r_u8(&r)
	if verbs & ~VERB_MASK != 0 {
		r_fail(&r, .Bad_Field)
	}
	f.grant.verbs = transmute(Verbs)verbs
	ceiling := r_u64(&r)
	if ceiling > u64(max(int)) {
		r_fail(&r, .Bad_Field)
	}
	f.grant.max_bytes = int(min(ceiling, u64(max(int))))
	f.grant.owner = r_u64(&r)
	f.grant.generation = r_u64(&r)
	f.dir_dev = r_u64(&r)
	f.dir_ino = r_u64(&r)
	f.deadline_ns = r_u64(&r)
	f.grant.live = true
	if err = r_done(&r); err != .None {
		return {}, err
	}
	return f, .None
}

decode_request :: proc(frame: []u8) -> (f: Request_Frame, err: Wire_Error) {
	r: Reader
	r, err = frame_open(frame, .Request)
	if err != .None {
		return {}, err
	}
	f.attempt = r_u64(&r)
	f.req.owner = r_u64(&r)
	f.req.generation = r_u64(&r)
	f.req.verb = r_verb(&r)
	f.req.length = r_int(&r, MAX_CONTENT)
	f.req.limit = r_int(&r, MAX_PAGE)
	f.req.bucket = r_str(&r, NAME_FIELD_MAX)
	f.req.name = r_str(&r, NAME_FIELD_MAX)
	f.cursor = r_str(&r, CURSOR_MAX)
	n := r_int(&r, MAX_CONTENT)
	f.payload = r_take(&r, n)
	if err = r_done(&r); err != .None {
		return {}, err
	}
	// The payload belongs to put alone, the cursor to list alone.
	if len(f.payload) != (f.req.verb == .Put ? f.req.length : 0) {
		return {}, .Bad_Field
	}
	if len(f.cursor) != 0 && f.req.verb != .List {
		return {}, .Bad_Field
	}
	return f, .None
}

decode_start :: proc(frame: []u8) -> (f: Start_Frame, err: Wire_Error) {
	r: Reader
	r, err = frame_open(frame, .Start)
	if err != .None {
		return {}, err
	}
	f.attempt = r_u64(&r)
	flag := r_u8(&r)
	if flag > 1 {
		r_fail(&r, .Bad_Field)
	}
	f.go = flag == 1
	if err = r_done(&r); err != .None {
		return {}, err
	}
	return f, .None
}

// The entries of a list reply are allocated with `allocator`. Free them with `reply_destroy`.
// Everything else borrows the frame.
decode_reply :: proc(frame: []u8, want: Expect, allocator := context.allocator) -> (rep: Reply, err: Wire_Error) {
	r: Reader
	r, err = frame_open(frame, .Reply)
	if err != .None {
		return {}, err
	}
	rep.attempt = r_u64(&r)
	rep.generation = r_u64(&r)
	rep.verb = r_verb(&r)
	rep.target = r_str(&r, NAME_FIELD_MAX)
	status := r_u8(&r)
	if status > u8(Status.Unknown_Mutation) {
		r_fail(&r, .Bad_Field)
	}
	rep.status = Status(status)
	if r.err == .None &&
	   (rep.attempt != want.attempt || rep.generation != want.generation || rep.verb != want.verb || rep.target != want.target) {
		return {}, .Mismatch
	}
	if rep.status != .Ok {
		cause := r_u8(&r)
		if cause > u8(Status.Unknown_Mutation) {
			r_fail(&r, .Bad_Field)
		}
		rep.cause = Status(cause)
		cause_allowed := rep.status == .Cleanup_Failed || rep.status == .Unknown_Mutation
		if rep.cause == .Ok && cause_allowed {
			r_fail(&r, .Bad_Field)
		}
		if rep.cause != .Ok && !cause_allowed {
			r_fail(&r, .Bad_Field)
		}
		if err = r_done(&r); err != .None {
			return {}, err
		}
		return rep, .None
	}
	switch rep.verb {
	case .Put, .Head:
		rep.size = r_u64(&r)
		rep.etag = r_str(&r, ETAG_MAX)
		if r.err == .None && len(rep.etag) == 0 {
			r_fail(&r, .Bad_Field)
		}
	case .Get:
		n := r_int(&r, MAX_CONTENT)
		rep.data = r_take(&r, n)
		rep.size = u64(len(rep.data))
	case .List:
		count := int(r_u16(&r))
		if count > MAX_PAGE {
			r_fail(&r, .Bad_Field)
		}
		if r.err == .None && count > 0 {
			entries, aerr := make([]Entry, count, allocator)
			if aerr != nil {
				return {}, .No_Memory
			}
			for &e in entries {
				e.key = r_str(&r, NAME_FIELD_MAX)
				e.size = r_u64(&r)
				e.etag = r_str(&r, ETAG_MAX)
				if r.err == .None && len(e.etag) == 0 {
					r_fail(&r, .Bad_Field)
				}
			}
			rep.entries = entries
		}
		rep.next = r_str(&r, CURSOR_MAX)
	case .Delete:
	}
	if err = r_done(&r); err != .None {
		delete(rep.entries, allocator)
		return {}, err
	}
	return rep, .None
}

reply_destroy :: proc(rep: ^Reply, allocator := context.allocator) {
	delete(rep.entries, allocator)
	rep^ = {}
}

// ---------------------------------------------------------------------------------------
// Pages and continuation tokens
// ---------------------------------------------------------------------------------------

// The identity a continuation token binds to. All text is borrowed.
Binding :: struct {
	dir_dev:     u64,
	dir_ino:     u64,
	owner:       u64,
	generation:  u64,
	bucket:      string,
	grant_pfx:   string,
	list_prefix: string,
	limit:       int,
}

@(private)
digest_u64 :: proc(ctx: ^sha2.Context_256, v: u64) {
	b: [8]u8
	for i in 0 ..< 8 {
		b[i] = u8(v >> u64(56 - 8 * i))
	}
	sha2.update(ctx, b[:])
}

@(private)
digest_text :: proc(ctx: ^sha2.Context_256, s: string) {
	digest_u64(ctx, u64(len(s)))
	sha2.update(ctx, transmute([]u8)s)
}

@(private)
binding_hex :: proc(b: Binding, out: ^[DIGEST_HEX]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	digest_text(&ctx, "noko-storage-cursor-1")
	digest_u64(&ctx, b.dir_dev)
	digest_u64(&ctx, b.dir_ino)
	digest_u64(&ctx, b.owner)
	digest_u64(&ctx, b.generation)
	digest_text(&ctx, b.bucket)
	digest_text(&ctx, b.grant_pfx)
	digest_text(&ctx, b.list_prefix)
	digest_u64(&ctx, u64(max(b.limit, 0)))
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for x, i in sum {
		out[2 * i] = digits[x >> 4]
		out[2 * i + 1] = digits[x & 0xf]
	}
}

// The marker is an untrusted seek position. It must be a key inside both prefixes.
marker_ok :: proc(b: Binding, marker: string) -> bool {
	return valid_name(marker, false) && owns(b.grant_pfx, marker, true) && owns(b.list_prefix, marker, true)
}

// Writes the token into the caller buffer and returns the used part.
cursor_seal :: proc(b: Binding, marker: string, buf: []u8) -> (token: string, ok: bool) {
	if !marker_ok(b, marker) || len(buf) < DIGEST_HEX + len(marker) {
		return "", false
	}
	hex: [DIGEST_HEX]u8
	binding_hex(b, &hex)
	copy(buf, hex[:])
	copy(buf[DIGEST_HEX:], marker)
	return string(buf[:DIGEST_HEX + len(marker)]), true
}

// Returns the enclosed marker when the token binds to exactly this identity.
cursor_open :: proc(b: Binding, token: string) -> (marker: string, ok: bool) {
	if len(token) <= DIGEST_HEX || len(token) > CURSOR_MAX {
		return "", false
	}
	hex: [DIGEST_HEX]u8
	binding_hex(b, &hex)
	if token[:DIGEST_HEX] != string(hex[:]) {
		return "", false
	}
	marker = token[DIGEST_HEX:]
	if !marker_ok(b, marker) {
		return "", false
	}
	return marker, true
}

// Checks one page. Rows are in the listing prefix, strictly ordered and strictly after the
// marker. A continuation must equal the final row and fit the limit.
page_ok :: proc(list_prefix, marker: string, limit: int, entries: []Entry, next: string) -> bool {
	if limit < 1 || limit > MAX_PAGE || len(entries) > limit {
		return false
	}
	last := marker
	for e in entries {
		if !valid_name(e.key, false) || !owns(list_prefix, e.key, true) {
			return false
		}
		if len(e.etag) == 0 || len(e.etag) > ETAG_MAX {
			return false
		}
		if len(last) != 0 && e.key <= last {
			return false
		}
		last = e.key
	}
	if len(next) == 0 {
		return true
	}
	return len(entries) > 0 && next == entries[len(entries) - 1].key
}
