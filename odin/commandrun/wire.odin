package commandrun

import "core:mem"
import "core:unicode/utf8"

// The guard protocol. Every frame is a tag byte, a u32 little-endian length and
// a payload.
//
//   guard to noko: 'H' HELLO once; 'O' 1 to 4096 stdout bytes; 'X' kind u8,
//                  stage u8, code i32, once, last. A probe guard may also send
//                  Timed_Out, None, 0 when it declines to start the program.
//   noko to guard: 'R' request, 'P' probe or 'C' directory-pinned request, once; 'T' with length 0,
//                  stop politely.

MAX_REQUEST :: 1 << 20
MAX_ARGS    :: 192
MAX_ENV     :: 32
MAX_ARG     :: 4096
MAX_PATH    :: 1023
MAX_NAME    :: 128
FRAME_HEAD  :: 5
FRAME_MAX   :: 4096
END_SIZE    :: 6
HELLO       :: "NOKOGRD1"
// The bytes a probe request puts before the ordinary payload.
PROBE_HEAD  :: 8
// A pinned request refused before fork uses Chdir with zero in the errno
// field. A system chdir failure carries its actual nonzero errno.
@(private)
PIN_REFUSED :: End{kind = .Spawn_Failed,stage = .Chdir}

// Request payload: u32 argc, argc strings, cwd, u32 envc, envc (name, value),
// stdin. Every string is a u32 length and its bytes.

@(private)
text_fits :: proc(s: string, lo, hi: int) -> bool {
	if len(s) < lo || len(s) > hi {return false}
	for i in 0 ..< len(s) {
		if s[i] == 0 {return false}
	}
	return true
}

@(private)
request_valid :: proc(r: Request) -> bool {
	if len(r.argv) < 1 || len(r.argv) > MAX_ARGS || len(r.env) > MAX_ENV {return false}
	if !text_fits(r.argv[0], 1, MAX_PATH) || r.argv[0][0] != '/' {return false}
	for a in r.argv[1:] {
		if !text_fits(a, 0, MAX_ARG) {return false}
	}
	if !text_fits(r.cwd, 1, MAX_ARG) || r.cwd[0] != '/' {return false}
	for e in r.env {
		if !text_fits(e.name, 1, MAX_NAME) || !text_fits(e.value, 0, MAX_SECRET) {return false}
		for i in 0 ..< len(e.name) {
			if e.name[i] == '=' {return false}
		}
	}
	return len(r.stdin) <= MAX_REQUEST
}

request_size :: proc(r: Request) -> (int, bool) {
	if !request_valid(r) {return 0, false}
	n := 4
	for a in r.argv {n += 4 + len(a)}
	n += 4 + len(r.cwd) + 4
	for e in r.env {n += 4 + len(e.name) + 4 + len(e.value)}
	n += 4 + len(r.stdin)
	return n, n <= MAX_REQUEST
}

@(private)
store_u32 :: proc "contextless" (dst: []u8, v: u32) {
	dst[0] = u8(v)
	dst[1] = u8(v >> 8)
	dst[2] = u8(v >> 16)
	dst[3] = u8(v >> 24)
}

@(private)
load_u32 :: proc "contextless" (src: []u8) -> u32 {
	return u32(src[0]) | u32(src[1]) << 8 | u32(src[2]) << 16 | u32(src[3]) << 24
}

@(private)
store_field :: proc(dst: []u8, n: ^int, s: string) {
	store_u32(dst[n^:], u32(len(s)))
	n^ += 4
	n^ += copy(dst[n^:], s)
}

encode_request :: proc(dst: []u8, r: Request) -> (int, bool) {
	size, ok := request_size(r)
	if !ok || len(dst) < size {return 0, false}
	n := 0
	store_u32(dst[n:], u32(len(r.argv)))
	n += 4
	for a in r.argv {store_field(dst, &n, a)}
	store_field(dst, &n, r.cwd)
	store_u32(dst[n:], u32(len(r.env)))
	n += 4
	for e in r.env {
		store_field(dst, &n, e.name)
		store_field(dst, &n, e.value)
	}
	store_field(dst, &n, string(r.stdin))
	return n, true
}

@(private)
take_u32 :: proc(src: []u8, at: ^int) -> (u32, bool) {
	if len(src) - at^ < 4 {return 0, false}
	v := load_u32(src[at^:])
	at^ += 4
	return v, true
}

@(private)
take_field :: proc(src: []u8, at: ^int, hi: int) -> (string, bool) {
	size, ok := take_u32(src, at)
	if !ok || u64(size) > u64(hi) || int(size) > len(src) - at^ {return "", false}
	s := string(src[at^:at^ + int(size)])
	at^ += int(size)
	return s, true
}

// Exact length, all limits, no trailing byte. The result borrows src; only the
// two vectors are allocated, after their counts passed the limits.
decode_request :: proc(src: []u8, a: mem.Allocator) -> (r: Request, ok: bool) {
	if len(src) > MAX_REQUEST {return {}, false}
	at := 0
	argc := take_u32(src, &at) or_return
	if argc < 1 || argc > MAX_ARGS {return {}, false}
	args: [MAX_ARGS]string
	for i in 0 ..< int(argc) {args[i] = take_field(src, &at, MAX_ARG) or_return}
	cwd := take_field(src, &at, MAX_ARG) or_return
	envc := take_u32(src, &at) or_return
	if envc > MAX_ENV {return {}, false}
	env: [MAX_ENV]Env_Entry
	for i in 0 ..< int(envc) {
		env[i].name = take_field(src, &at, MAX_NAME) or_return
		env[i].value = take_field(src, &at, MAX_SECRET) or_return
	}
	stdin := take_field(src, &at, MAX_REQUEST) or_return
	if at != len(src) {return {}, false}
	r = {argv = args[:argc], cwd = cwd, env = env[:envc], stdin = transmute([]u8)stdin}
	if !request_valid(r) {return {}, false}
	argv, aerr := make([]string, int(argc), a)
	if aerr != nil {return {}, false}
	vars, verr := make([]Env_Entry, int(envc), a)
	if verr != nil {
		delete(argv, a)
		return {}, false
	}
	copy(argv, args[:argc])
	copy(vars, env[:envc])
	r.argv, r.env = argv, vars
	return r, true
}

// A probe request payload: the deadline, a u64 little-endian in the guard's
// monotonic milliseconds and never zero, then an ordinary request payload.
decode_probe :: proc(src: []u8, a: mem.Allocator) -> (r: Request, deadline: u64, ok: bool) {
	if len(src) < PROBE_HEAD {return}
	deadline = u64(load_u32(src)) | u64(load_u32(src[4:])) << 32
	if deadline == 0 {return {}, 0, false}
	r, ok = decode_request(src[PROBE_HEAD:], a)
	return
}

// The tracked payload starts with the root spelling and the two descriptor
// identities, then uses the original request encoding.
@(private)
PIN_IDENTITIES_BYTES :: 32

@(private)
pin_prefix_size :: proc(r: Request) -> (int, bool) {
	p := r.pin
	if !text_fits(p.root, 2, MAX_PATH) || !pinned_path_spelling(p.root,MAX_PATH/2+1) ||
		p.root_identity.inode == 0 || p.cwd_identity.inode == 0 ||
		p.root_identity.device != p.cwd_identity.device {
		return 0, false
	}
	if r.cwd != p.root && (len(r.cwd) <= len(p.root)+1 || r.cwd[:len(p.root)] != p.root ||
		r.cwd[len(p.root)] != '/' || !pinned_path_spelling(r.cwd[len(p.root):],16)) {return 0, false}
	return 4 + len(p.root) + PIN_IDENTITIES_BYTES, true
}

@(private)
pinned_path_spelling :: proc(path: string, limit: int) -> bool {
	if len(path) < 2 || path[0] != '/' || !utf8.valid_string(path) {return false}
	start, count := 1,0
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 || path[i] == '\\' {return false}
			continue
		}
		part := path[start:i]
		count += 1
		if part == "" || part == "." || part == ".." || count > limit {return false}
		start = i+1
	}
	return true
}

@(private)
write_pin :: proc(dst: []u8, p: Directory_Pin) {
	at := 0
	store_field(dst,&at,p.root)
	for v in ([?]u64{p.root_identity.device,p.root_identity.inode,p.cwd_identity.device,p.cwd_identity.inode}) {
		store_u32(dst[at:],u32(v))
		store_u32(dst[at+4:],u32(v >> 32))
		at += 8
	}
}

@(private)
decode_pinned :: proc(src: []u8, a: mem.Allocator) -> (Request, bool) {
	if len(src) > MAX_REQUEST {return {}, false}
	at := 0
	root, ok := take_field(src,&at,MAX_PATH)
	if !ok || len(src)-at <= PIN_IDENTITIES_BYTES {return {}, false}
	words: [4]u64
	for &v in words {
		v = u64(load_u32(src[at:])) | u64(load_u32(src[at+4:])) << 32
		at += 8
	}
	r, decoded := decode_request(src[at:],a)
	if !decoded {return {}, false}
	r.pin = {root, {words[0],words[1]}, {words[2],words[3]}}
	if _, valid := pin_prefix_size(r); !valid {
		delete(r.argv,a)
		delete(r.env,a)
		return {}, false
	}
	return r,true
}

Frame :: struct {tag: u8, data: []u8}
Frame_Status :: enum u8 {Need_More, Ready, Bad}

// A fixed buffer for one frame of the guard. A returned payload borrows the
// buffer until the next push.
Frame_Reader :: struct {
	buf: [FRAME_HEAD + FRAME_MAX]u8,
	n:   int,
}

// Consumes at most the bytes of one frame.
frame_push :: proc(r: ^Frame_Reader, data: []u8) -> (used: int, frame: Frame, status: Frame_Status) {
	if r.n < FRAME_HEAD {
		take := min(FRAME_HEAD - r.n, len(data))
		copy(r.buf[r.n:], data[:take])
		r.n += take
		used = take
		if r.n < FRAME_HEAD {return used, {}, .Need_More}
		tag := r.buf[0]
		size := load_u32(r.buf[1:5])
		good := false
		switch tag {
		case 'H': good = size == len(HELLO)
		case 'O': good = size >= 1 && size <= FRAME_MAX
		case 'X': good = size == END_SIZE
		}
		if !good {return used, {}, .Bad}
	}
	size := int(load_u32(r.buf[1:5]))
	take := min(FRAME_HEAD + size - r.n, len(data) - used)
	copy(r.buf[r.n:], data[used:used + take])
	r.n += take
	used += take
	if r.n < FRAME_HEAD + size {return used, {}, .Need_More}
	frame = {r.buf[0], r.buf[FRAME_HEAD:r.n]}
	r.n = 0
	return used, frame, .Ready
}

// The payload of an 'X' frame.
encode_end :: proc "contextless" (dst: ^[END_SIZE]u8, e: End) {
	dst[0] = u8(e.kind)
	dst[1] = u8(e.stage)
	store_u32(dst[2:], u32(e.code))
}

// The end of a probe whose request was written whole: the guard may also have
// declined to start it, which is exactly Timed_Out, None, 0. Every other payload
// is checked like any end.
decode_probe_end :: proc(src: []u8) -> (End, bool) {
	if len(src) == END_SIZE && src[0] == u8(End_Kind.Timed_Out) && src[1] == u8(Spawn_Stage.None) && load_u32(src[2:]) == 0 {
		return {kind = .Timed_Out}, true
	}
	return decode_end(src)
}

decode_end :: proc(src: []u8) -> (End, bool) {
	if len(src) != END_SIZE || src[0] > u8(End_Kind.Spawn_Failed) || src[1] > u8(Spawn_Stage.Exec) {
		return {}, false
	}
	e := End{kind = End_Kind(src[0]), stage = Spawn_Stage(src[1]), code = i32(load_u32(src[2:]))}
	if (e.kind == .Spawn_Failed) != (e.stage != .None) {return {}, false}
	return e, true
}

frame_head :: proc "contextless" (dst: ^[FRAME_HEAD]u8, tag: u8, size: int) {
	dst[0] = tag
	store_u32(dst[1:], u32(size))
}

Guard_Phase  :: enum u8 {Reading, Running, Stopping, Done}
Guard_Event  :: enum u8 {Request_Ok, Request_Bad, Owner_Gone, Stop, Spawn_Failed, Grace_Over, Child_Ended}
Guard_Action :: enum u8 {None, Spawn, Term_Group, Kill_Group, Report, Exit}

// Every decision of the guard. An unlisted pair kills the group.
guard_step :: proc "contextless" (p: Guard_Phase, e: Guard_Event) -> (Guard_Phase, Guard_Action) {
	#partial switch p {
	case .Reading:
		#partial switch e {
		case .Request_Ok: return .Running, .Spawn
		case .Request_Bad, .Owner_Gone, .Stop: return .Done, .Exit
		}
	case .Running:
		#partial switch e {
		case .Spawn_Failed, .Child_Ended: return .Done, .Report
		case .Stop: return .Stopping, .Term_Group
		case .Owner_Gone: return .Done, .Kill_Group
		}
	case .Stopping:
		#partial switch e {
		case .Child_Ended: return .Done, .Report
		case .Stop: return .Stopping, .None
		case .Owner_Gone, .Grace_Over: return .Done, .Kill_Group
		}
	}
	return .Done, .Kill_Group
}
