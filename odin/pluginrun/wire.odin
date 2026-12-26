package pluginrun

// The messages between noko and the guard. Each is one tag byte, a u32
// little-endian length and a body. Pure.
//
//   guard to noko: 'H' HELLO before it reads anything; 'G' empty, just before
//                  the program starts; 'E' kind u8, code i32, then the output.
//   noko to guard: 'R' the whole request, once. Noko stops the program by
//                  closing the guard's stdin.

MESSAGE_HEAD    :: 5
END_HEAD        :: 5 // kind u8, code i32
MAX_REQUEST     :: 9 * 1024 * 1024
MAX_ARGS        :: 256
MAX_ARG_BYTES   :: 64 * 1024
MAX_WRITES      :: 8
MAX_ENV         :: 32
MAX_PATH        :: 1023
MAX_NAME        :: 128
MAX_VALUE       :: 4096
MAX_TIMEOUT_MS  :: 3_600_000

// Request body: home, program, digest (32 bytes), u32 argc and the arguments,
// working_dir, u32 writes and the paths, u32 envc and (name, value) pairs, the
// input, u64 timeout. Every text is a u32 length and its bytes.

@(private)
text_fits :: proc "contextless" (s: string, lo, hi: int) -> bool {
	if len(s) < lo || len(s) > hi {return false}
	for i in 0 ..< len(s) {
		if s[i] == 0 {return false}
	}
	return true
}

@(private)
absolute_fits :: proc "contextless" (s: string) -> bool {
	return text_fits(s, 1, MAX_PATH) && s[0] == '/'
}

@(private)
request_valid :: proc(r: Request) -> bool {
	if !absolute_fits(r.home) || !absolute_fits(r.program) || !absolute_fits(r.working_dir) {return false}
	if len(r.args) > MAX_ARGS || len(r.writes) > MAX_WRITES || len(r.env) > MAX_ENV {return false}
	bytes := 0
	for arg in r.args {
		if len(arg) > MAX_ARG_BYTES - bytes || !text_fits(arg, 0, MAX_ARG_BYTES) {return false}
		bytes += len(arg)
	}
	for path in r.writes {
		if !absolute_fits(path) {return false}
	}
	for e in r.env {
		if !text_fits(e.name, 1, MAX_NAME) || !text_fits(e.value, 0, MAX_VALUE) {return false}
		for i in 0 ..< len(e.name) {
			if e.name[i] == '=' {return false}
		}
	}
	return len(r.input) <= MAX_INPUT && r.timeout_ms > 0 && r.timeout_ms <= MAX_TIMEOUT_MS
}

// The length of the body, when the request passes every limit.
request_size :: proc(r: Request) -> (int, bool) {
	if !request_valid(r) {return 0, false}
	n := 4 + len(r.home) + 4 + len(r.program) + len(r.digest) + 4
	for a in r.args {n += 4 + len(a)}
	n += 4 + len(r.working_dir) + 4
	for w in r.writes {n += 4 + len(w)}
	n += 4
	for e in r.env {n += 4 + len(e.name) + 4 + len(e.value)}
	n += 4 + len(r.input) + 8
	return n, n <= MAX_REQUEST
}

store_u32 :: proc "contextless" (dst: []u8, v: u32) {
	dst[0] = u8(v)
	dst[1] = u8(v >> 8)
	dst[2] = u8(v >> 16)
	dst[3] = u8(v >> 24)
}

load_u32 :: proc "contextless" (src: []u8) -> u32 {
	return u32(src[0]) | u32(src[1]) << 8 | u32(src[2]) << 16 | u32(src[3]) << 24
}

message_head :: proc "contextless" (dst: ^[MESSAGE_HEAD]u8, tag: u8, size: int) {
	dst[0] = tag
	store_u32(dst[1:], u32(size))
}

@(private)
put_u32 :: proc(dst: []u8, n: ^int, v: u32) {
	store_u32(dst[n^:], v)
	n^ += 4
}

@(private)
put_text :: proc(dst: []u8, n: ^int, s: string) {
	put_u32(dst, n, u32(len(s)))
	n^ += copy(dst[n^:], s)
}

encode_request :: proc(dst: []u8, r: Request) -> (int, bool) {
	size, ok := request_size(r)
	if !ok || len(dst) < size {return 0, false}
	n := 0
	put_text(dst, &n, r.home)
	put_text(dst, &n, r.program)
	digest := r.digest
	n += copy(dst[n:], digest[:])
	put_u32(dst, &n, u32(len(r.args)))
	for a in r.args {put_text(dst, &n, a)}
	put_text(dst, &n, r.working_dir)
	put_u32(dst, &n, u32(len(r.writes)))
	for w in r.writes {put_text(dst, &n, w)}
	put_u32(dst, &n, u32(len(r.env)))
	for e in r.env {
		put_text(dst, &n, e.name)
		put_text(dst, &n, e.value)
	}
	put_text(dst, &n, string(r.input))
	put_u32(dst, &n, u32(r.timeout_ms))
	put_u32(dst, &n, u32(r.timeout_ms >> 32))
	return n, true
}

@(private)
Cursor :: struct {
	src: []u8,
	at:  int,
}

@(private)
take_u32 :: proc(c: ^Cursor) -> (u32, bool) {
	if len(c.src) - c.at < 4 {return 0, false}
	v := load_u32(c.src[c.at:])
	c.at += 4
	return v, true
}

@(private)
take_text :: proc(c: ^Cursor, hi: int) -> (string, bool) {
	size, ok := take_u32(c)
	if !ok || u64(size) > u64(hi) || int(size) > len(c.src) - c.at {return "", false}
	s := string(c.src[c.at:c.at + int(size)])
	c.at += int(size)
	return s, true
}

// Room for the three lists of a decoded request.
Decoded_Lists :: struct {
	args:   [MAX_ARGS]string,
	writes: [MAX_WRITES]string,
	env:    [MAX_ENV]Env_Entry,
}

// Exact length, all limits, no trailing byte. The result borrows src and lists
// and allocates nothing.
decode_request :: proc(src: []u8, lists: ^Decoded_Lists) -> (r: Request, ok: bool) {
	if len(src) > MAX_REQUEST {return {}, false}
	c := Cursor{src = src}
	found: Request
	found.home = take_text(&c, MAX_PATH) or_return
	found.program = take_text(&c, MAX_PATH) or_return
	if len(src) - c.at < len(found.digest) {return {}, false}
	c.at += copy(found.digest[:], src[c.at:])
	argc := take_u32(&c) or_return
	if argc > MAX_ARGS {return {}, false}
	for i in 0 ..< int(argc) {lists.args[i] = take_text(&c, MAX_ARG_BYTES) or_return}
	found.args = lists.args[:argc]
	found.working_dir = take_text(&c, MAX_PATH) or_return
	writes := take_u32(&c) or_return
	if writes > MAX_WRITES {return {}, false}
	for i in 0 ..< int(writes) {lists.writes[i] = take_text(&c, MAX_PATH) or_return}
	found.writes = lists.writes[:writes]
	envc := take_u32(&c) or_return
	if envc > MAX_ENV {return {}, false}
	for i in 0 ..< int(envc) {
		lists.env[i].name = take_text(&c, MAX_NAME) or_return
		lists.env[i].value = take_text(&c, MAX_VALUE) or_return
	}
	found.env = lists.env[:envc]
	input := take_text(&c, MAX_INPUT) or_return
	found.input = transmute([]u8)input
	low := take_u32(&c) or_return
	high := take_u32(&c) or_return
	found.timeout_ms = u64(low) | u64(high) << 32
	if c.at != len(src) || !request_valid(found) {return {}, false}
	return found, true
}

Read_Status :: enum u8 {Need_More, Ready, Bad}

// Assembles the messages of the guard into a buffer of the caller. A returned
// body borrows that buffer until the next push.
Reader :: struct {
	head:   [MESSAGE_HEAD]u8,
	head_n: int,
	body:   []u8, // lifetime: the caller's buffer
	body_n: int,
	size:   int,
}

@(private)
size_allowed :: proc "contextless" (tag: u8, size: u32, room: int) -> bool {
	if u64(size) > u64(room) {return false}
	switch tag {
	case 'H': return size == len(HELLO)
	case 'G': return size == 0
	case 'E': return size >= END_HEAD && size <= END_HEAD + MAX_OUTPUT
	}
	return false
}

// Consumes at most the bytes of one message.
reader_push :: proc(r: ^Reader, data: []u8) -> (used: int, tag: u8, body: []u8, status: Read_Status) {
	if r.head_n < MESSAGE_HEAD {
		take := min(MESSAGE_HEAD - r.head_n, len(data))
		copy(r.head[r.head_n:], data[:take])
		r.head_n += take
		used = take
		if r.head_n < MESSAGE_HEAD {return used, 0, nil, .Need_More}
		size := load_u32(r.head[1:])
		if !size_allowed(r.head[0], size, len(r.body)) {return used, r.head[0], nil, .Bad}
		r.size, r.body_n = int(size), 0
	}
	take := min(r.size - r.body_n, len(data) - used)
	copy(r.body[r.body_n:], data[used:used + take])
	r.body_n += take
	used += take
	if r.body_n < r.size {return used, r.head[0], nil, .Need_More}
	r.head_n = 0
	return used, r.head[0], r.body[:r.size], .Ready
}

// The first END_HEAD bytes of an 'E' body.
encode_end_head :: proc "contextless" (dst: ^[END_HEAD]u8, e: End) {
	dst[0] = u8(e.kind)
	store_u32(dst[1:], u32(e.code))
}

decode_end :: proc(body: []u8) -> (e: End, output: []u8, ok: bool) {
	if len(body) < END_HEAD || body[0] > u8(End_Kind.Not_Stopped) {return {}, nil, false}
	e = {kind = End_Kind(body[0]), code = i32(load_u32(body[1:]))}
	return e, body[END_HEAD:], true
}
