package link

import "core:c"
import "core:crypto/sha2"
import px "core:sys/posix"

Digest :: [32]u8
Lane :: enum u8 {Owner = 1, Handoff, Approval, Custody}
Schema :: enum u8 {Historical = 1, Frozen_Handoff, Current}
Start :: enum u8 {Init = 1, Physical, Serial, Independent}
Kind :: enum u8 {Request = 1, Reply, Close, Closed}

Identity :: struct {
	lane: Lane,
	schema: Schema,
	start: Start,
	rows: u32,
	nonce, launch, inventory, entry, model, trace, build: Digest,
}

Error :: enum {
	Invalid, None, State, Identity, Record, Path, Size, Frame, Digest,
	Sequence, Trailing, EOF, Timeout, Read, Write, Close, Allocate,
	Spawn, Wait, Exit, Cleanup, Group, Parent, Remote,
}

MAX_FRAME :: 1_048_576
HEADER_SIZE :: 22 + 7 * len(Digest{})
MAX_BODY :: MAX_FRAME - HEADER_SIZE - len(Digest{})

Cursor :: struct {
	data: []u8,
	offset: int,
	bad: bool,
}

take :: proc(c: ^Cursor, n: int) -> []u8 {
	if c.bad || c.offset < 0 || c.offset > len(c.data) || n < 0 || n > len(c.data)-c.offset {
		c.bad = true
		return nil
	}
	at := c.offset
	c.offset += n
	return c.data[at:c.offset]
}

exact :: proc(c: ^Cursor) -> bool {
	return !c.bad && c.offset == len(c.data)
}

get_be :: proc(c: ^Cursor, $T: typeid) -> T where T == u8 || T == u16 || T == u32 || T == u64 {
	value: T
	for b in take(c, size_of(T)) {
		value = T((u64(value) << 8) | u64(b))
	}
	return value
}

put_be :: proc(c: ^Cursor, value: $T) where T == u8 || T == u16 || T == u32 || T == u64 {
	for &b, i in take(c, size_of(T)) {
		b = u8(value >> uint(8 * (size_of(T)-1-i)))
	}
}

get_bool :: proc(c: ^Cursor) -> bool {
	value := get_be(c, u8)
	if value > 1 do c.bad = true
	return value == 1
}

put_bool :: proc(c: ^Cursor, value: bool) { put_be(c, u8(value)) }
get_i64 :: proc(c: ^Cursor) -> i64 { return i64(get_be(c, u64)) }
put_i64 :: proc(c: ^Cursor, value: i64) { put_be(c, u64(value)) }
put_bytes :: proc(c: ^Cursor, data: []u8) { copy(take(c, len(data)), data) }

get_digest :: proc(c: ^Cursor) -> (out: Digest) {
	copy(out[:], take(c, len(out)))
	return
}

digest :: proc(bytes: []u8) -> (out: Digest) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, bytes)
	sha2.final(&h, out[:])
	return
}

@(private)
identity_valid :: proc(id: Identity) -> bool {
	if id.rows == 0 || id.lane < .Owner || id.lane > .Custody ||
	   id.start < .Init || id.start > .Independent ||
	   id.nonce == {} || id.launch == {} || id.inventory == {} || id.entry == {} ||
	   id.model == {} || id.trace == {} || id.build == {} {
		return false
	}
	if id.start >= .Serial && id.lane != .Handoff do return false
	if id.schema == .Historical && id.start != .Init do return false
	return id.schema == .Current ||
	       (id.lane == .Handoff && (id.schema == .Historical || id.schema == .Frozen_Handoff))
}

@(private)
put_identity_tail :: proc(c: ^Cursor, id: Identity) {
	digests := [7]Digest{id.nonce, id.launch, id.inventory, id.entry, id.model, id.trace, id.build}
	for &d in digests {
		put_bytes(c, d[:])
	}
}

@(private)
get_identity_tail :: proc(c: ^Cursor, id: ^Identity) {
	id.nonce = get_digest(c)
	id.launch = get_digest(c)
	id.inventory = get_digest(c)
	id.entry = get_digest(c)
	id.model = get_digest(c)
	id.trace = get_digest(c)
	id.build = get_digest(c)
}

@(private)
frame_header :: proc(c: ^Cursor, id: Identity, kind: Kind, index, size: u32) {
	put_be(c, u32(0x4e445046))
	put_be(c, u16(1))
	put_be(c, u8(kind))
	put_be(c, u8(id.lane))
	put_be(c, u8(id.schema))
	put_be(c, u8(id.start))
	put_be(c, id.rows)
	put_be(c, index)
	put_be(c, size)
	put_identity_tail(c, id)
}

@(private)
header_size :: proc(header: []u8, id: Identity, kind: Kind, index: u32) -> (int, Error) {
	c := Cursor{data = header}
	if get_be(&c, u32) != 0x4e445046 || get_be(&c, u16) != 1 do return 0, .Frame
	if get_be(&c, u8) != u8(kind) do return 0, .Sequence
	got := Identity{
		lane = Lane(get_be(&c, u8)), schema = Schema(get_be(&c, u8)),
		start = Start(get_be(&c, u8)), rows = get_be(&c, u32),
	}
	i := get_be(&c, u32)
	size := get_be(&c, u32)
	get_identity_tail(&c, &got)
	if !exact(&c) do return 0, .Frame
	if got != id do return 0, .Identity
	if i != index do return 0, .Sequence
	if size > MAX_BODY do return 0, .Size
	if (kind == .Close && size != 0) || (kind == .Closed && size != 12) do return 0, .Frame
	return int(size), .None
}

Frame :: struct {
	body: []u8,
	hash: Digest,
}

// The returned body borrows the caller's packet or session buffer.
decode_frame :: proc(packet: []u8, id: Identity, kind: Kind, index: u32) -> (Frame, Error) {
	if !identity_valid(id) || !frame_position(id, kind, index) do return {}, .Identity
	if len(packet) < HEADER_SIZE + len(Digest{}) do return {}, .EOF
	n, err := header_size(packet[:HEADER_SIZE], id, kind, index)
	if err != .None do return {}, err
	end := HEADER_SIZE + n
	if len(packet) < end + len(Digest{}) do return {}, .EOF
	if len(packet) != end + len(Digest{}) do return {}, .Trailing
	h := digest(packet[:end])
	tail := Cursor{data = packet[end:]}
	if get_digest(&tail) != h do return {}, .Digest
	return {packet[HEADER_SIZE:end], h}, .None
}

encode_frame :: proc(buf: []u8, id: Identity, kind: Kind, index: u32, body: []u8) -> ([]u8, Error) {
	if !identity_valid(id) || !frame_position(id, kind, index) do return nil, .Identity
	if len(body) > MAX_BODY do return nil, .Size
	if (kind == .Close && len(body) != 0) || (kind == .Closed && len(body) != 12) do return nil, .Frame
	end := HEADER_SIZE + len(body)
	if len(buf) < end + len(Digest{}) do return nil, .Size
	copy(buf[HEADER_SIZE:end], body)
	c := Cursor{data = buf[:HEADER_SIZE]}
	frame_header(&c, id, kind, index, u32(len(body)))
	h := digest(buf[:end])
	copy(buf[end:end+len(h)], h[:])
	return buf[:end+len(h)], .None
}

@(private)
frame_position :: proc(id: Identity, kind: Kind, index: u32) -> bool {
	switch kind {
	case .Request, .Reply: return index < id.rows
	case .Close, .Closed: return index == id.rows
	}
	return false
}

@(private) MAX_PATH :: 1024
Pin :: struct { device, inode: u64, uid, mode: u32 }
Path :: [MAX_PATH]u8
@(private) Image :: struct { path: Path, pin: Pin, sha: Digest }
@(private) Projection :: struct {
	id: Identity,
	sibling, worker: Image,
	root: Image,
	started, end, wait_budget: u64,
}
Plan :: struct {
	projection: Projection,
	runner, trace: Image,
	trace_size: u64,
	used: bool,
}

@(private)
read_pin :: proc(cur: ^Cursor) -> Pin {
	return {get_be(cur, u64), get_be(cur, u64), get_be(cur, u32), get_be(cur, u32)}
}

@(private)
read_path :: proc(cur: ^Cursor) -> (out: Path) {
	n := get_be(cur, u32)
	if n >= MAX_PATH {
		cur.bad = true
		return
	}
	copy(out[:], take(cur, int(n)))
	if len(path_text(&out)) != int(n) do cur.bad = true
	return
}

@(private)
read_image :: proc(cur: ^Cursor) -> Image {
	return {read_path(cur), read_pin(cur), get_digest(cur)}
}

@(private)
path_text :: proc(path: ^Path) -> string { return string(cstring(raw_data(path[:]))) }

@(private)
valid_pin :: proc(pin: Pin, mode: u32) -> bool {
	return pin.device <= u64(max(u32)) && pin.inode != 0 && pin.mode == mode
}

@(private)
valid_image :: proc(image: ^Image) -> bool {
	return path_text(&image.path) != "" && valid_pin(image.pin, 0o100500) && image.sha != {}
}

@(private)
plan_route :: proc(p: ^Plan) -> (bool, Error) {
	proj := &p.projection
	private_route := proj.sibling != (Image{})
	if !valid_image(&p.runner) || !valid_pin(proj.root.pin, 0o40700) ||
	   !valid_pin(p.trace.pin, 0o100400) || path_text(&proj.root.path) == "" ||
	   path_text(&p.trace.path) == "" || p.trace_size == 0 || p.trace_size >= u64(max(int)) {
		return false, .Record
	}
	if !private_route {
		if proj.worker != (Image{}) || proj.wait_budget != 0 do return false, .Record
		return false, .None
	}
	if !valid_image(&proj.sibling) || proj.id.schema == .Frozen_Handoff do return false, .Record
	if proj.id.lane == .Handoff {
		if !valid_image(&proj.worker) || proj.worker.path != worker_path(&proj.sibling.path) do return false, .Record
	} else if proj.worker != (Image{}) || proj.wait_budget != 0 {
		return false, .Record
	}
	return true, .None
}

@(private)
read_selectors :: proc(cur: ^Cursor) -> Identity {
	return {lane = Lane(get_be(cur, u8)), schema = Schema(get_be(cur, u8)),
	        start = Start(get_be(cur, u8)), rows = get_be(cur, u32)}
}

@(private)
read_budget :: proc(cur: ^Cursor, p: ^Projection) {
	p.started = get_be(cur, u64)
	p.end = get_be(cur, u64)
	p.wait_budget = get_be(cur, u64)
}

@(private)
decode_plan :: proc(raw: []u8) -> (Plan, Error) {
	cur := Cursor{data = raw}
	if get_be(&cur, u32) != 0x4e44504c || get_be(&cur, u16) != 1 do return {}, .Record
	p: Plan
	proj := &p.projection
	proj.id = read_selectors(&cur)
	proj.id.nonce = get_digest(&cur)
	proj.id.launch = digest(raw)
	proj.id.inventory = get_digest(&cur)
	proj.id.entry = get_digest(&cur)
	proj.id.model = get_digest(&cur)
	proj.id.trace = get_digest(&cur)
	proj.id.build = get_digest(&cur)
	p.runner = read_image(&cur)
	proj.sibling = read_image(&cur)
	proj.worker = read_image(&cur)
	proj.root = {path = read_path(&cur), pin = read_pin(&cur)}
	p.trace = {path = read_path(&cur), pin = read_pin(&cur), sha = proj.id.trace}
	p.trace_size = get_be(&cur, u64)
	read_budget(&cur, proj)
	if !exact(&cur) || !identity_valid(proj.id) || !budget_valid(proj) do return {}, .Record
	if _, err := plan_route(&p); err != .None do return {}, err
	return p, .None
}


hard_end :: proc(start: u64, rows: u32, wait_budget: u64) -> (u64, Error) {
	base := STEP_MS * (u64(rows)+3)
	if rows == 0 || wait_budget > u64(rows)*(MAX_LIFETIME_MS+EXPIRY_TAIL_MS) ||
	   start > max(u64)-base || wait_budget > max(u64)-start-base {
		return 0, .Timeout
	}
	return start+base+wait_budget, .None
}

// The caller attests the live slot, its generation and bracketing samples.
expiry_end :: proc(before, after, lifetime, original, limit: u64) -> (u64, Error) {
	if before > after || lifetime < 2001 || lifetime > MAX_LIFETIME_MS ||
	   after > max(u64)-lifetime || original < before+lifetime ||
	   original > after+lifetime || original > max(u64)-EXPIRY_TAIL_MS ||
	   original >= limit {
		return 0, .Timeout
	}
	return min(original+EXPIRY_TAIL_MS, limit), .None
}

@(private)
native_pin :: proc(st: px.stat_t) -> Pin {
	return {u64(u32(st.st_dev)), u64(st.st_ino), u32(st.st_uid), u32(transmute(u16)st.st_mode)}
}

@(private)
same_file :: proc(a, b: px.stat_t) -> bool {
	return native_pin(a) == native_pin(b) && a.st_size == b.st_size && a.st_nlink == b.st_nlink &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private)
private_mode :: proc(st: px.stat_t) -> bool {
	return st.st_uid == px.getuid() && st.st_uid == px.geteuid() && transmute(u16)st.st_mode & 0o7077 == 0
}

@(private)
walk :: proc(path: string, directory: bool, end: u64) -> (px.FD, px.stat_t, Error) {
	if len(path) < 2 || len(path) >= MAX_PATH || path[0] != '/' || path[len(path)-1] == '/' {
		return -1, {}, .Path
	}
	dir := px.open("/", {.DIRECTORY, .CLOEXEC})
	if dir < 0 do return -1, {}, .Path
	start := 1
	err := Error.Path
	for stop in 1 ..= len(path) {
		if stop < len(path) && path[stop] != '/' {
			if path[stop] == 0 {
				break
			}
			continue
		}
		leaf_text := path[start:stop]
		if leaf_text == "" || leaf_text == "." || leaf_text == ".." {
			break
		}
		if _, time_err := remaining(end); time_err != .None {
			err = time_err
			break
		}
		leaf: Path
		copy(leaf[:], transmute([]u8)leaf_text)
		name := cstring(raw_data(leaf[:]))
		last := stop == len(path)
		flags := px.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
		if !last || directory do flags += {.DIRECTORY}
		parent, opened, named: px.stat_t
		if last && (px.fstat(dir, &parent) != {} || !private_mode(parent) || native_pin(parent).mode != 0o40700) {
			break
		}
		if px.fstatat(dir, name, &named, {.SYMLINK_NOFOLLOW}) != {} ||
		   (last && !directory && !px.S_ISREG(named.st_mode)) {
			break
		}
		next := px.openat(dir, name, flags)
		if next < 0 {
			break
		}
		valid := px.fstat(next, &opened) == {} && same_file(named, opened)
		err = close_fd(&dir)
		if !valid || err != .None {
			close_err := close_fd(&next)
			return -1, {}, first_error(err, first_error(close_err, .Path))
		}
		dir = next
		if last {
			if _, time_err := remaining(end); time_err != .None {
				err = time_err
				break
			}
			actual, ok := fd_path(dir)
			if !ok || path_text(&actual) != path {
				err = .Path
				break
			}
			return dir, opened, .None
		}
		start = stop+1
		err = .Path
	}
	return -1, {}, first_error(close_fd(&dir), err)
}

@(private)
fd_path :: proc(fd: px.FD) -> (out: Path, ok: bool) {
	ok = px.fcntl(fd, px.FCNTL_Cmd(50), raw_data(out[:])) >= 0 && out[MAX_PATH-1] == 0
	return
}

@(private)
read_record :: proc(fd: px.FD, buf: []u8, end: u64) -> ([]u8, Error) {
	st: px.stat_t
	flags := px.fcntl(fd, .GETFL)
	if flags < 0 || flags & 3 != 0 || px.fstat(fd, &st) != {} || !private_mode(st) ||
	   native_pin(st).mode != 0o100400 || st.st_nlink != 1 || st.st_size <= 0 ||
	   st.st_size > px.off_t(len(buf)) || px.lseek(fd, 0, .CUR) != 0 {
		return nil, .Record
	}
	path, ok := fd_path(fd)
	if !ok do return nil, .Record
	named, name_st, err := walk(path_text(&path), false, end)
	if err != .None do return nil, err
	err = close_fd(&named)
	if err != .None || !same_file(st, name_st) do return nil, first_error(err, .Record)
	data := buf[:int(st.st_size)]
	if err = read_fd_exact(fd, data, 0, end); err != .None do return nil, err
	if err = file_end(fd, len(data), st, end); err != .None do return nil, err
	named, name_st, err = walk(path_text(&path), false, end)
	if err != .None do return nil, err
	err = close_fd(&named)
	if err != .None || !same_file(st, name_st) do return nil, first_error(err, .Record)
	return data, .None
}

@(private)
read_projection :: proc(fd: px.FD, end: u64) -> (Projection, Digest, Error) {
	buf: [MAX_RECORD]u8
	raw, err := read_record(fd, buf[:], end)
	if err != .None do return {}, {}, err
	cur := Cursor{data = raw}
	if get_be(&cur, u32) != 0x4e445050 || get_be(&cur, u16) != 1 do return {}, {}, .Record
	p: Projection
	p.id = read_selectors(&cur)
	get_identity_tail(&cur, &p.id)
	p.sibling = {pin = read_pin(&cur), sha = get_digest(&cur)}
	p.worker = {pin = read_pin(&cur), sha = get_digest(&cur)}
	p.root.pin = read_pin(&cur)
	read_budget(&cur, &p)
	if !exact(&cur) || !identity_valid(p.id) || !budget_valid(&p) do return {}, {}, .Record
	if p.id.schema == .Frozen_Handoff || !valid_pin(p.root.pin, 0o40700) ||
	   !valid_pin(p.sibling.pin, 0o100500) || p.sibling.sha == {} {
		return {}, {}, .Record
	}
	if p.id.lane == .Handoff {
		if !valid_pin(p.worker.pin, 0o100500) || p.worker.sha == {} do return {}, {}, .Record
	} else if p.worker != (Image{}) || p.wait_budget != 0 {
		return {}, {}, .Record
	}
	return p, digest(raw), .None
}

@(private)
matches_projection :: proc(actual, expected: ^Projection) -> bool {
	// The companion receives pins and digests, and derives names locally.
	want := expected^
	want.sibling.path, want.worker.path, want.root.path = {}, {}, {}
	return actual^ == want
}

@(private)
sealed_plan :: proc(plan: ^Plan, end: u64) -> Error {
	buf: [MAX_RECORD]u8
	raw, err := read_record(RECORD_FD, buf[:], end)
	if err != .None do return err
	found, plan_err := decode_plan(raw)
	found.used = true
	if plan_err != .None || found != plan^ do return first_error(plan_err, .Identity)
	return .None
}

@(private)
worker_path :: proc(sibling: ^Path) -> (out: Path) {
	path := path_text(sibling)
	for i := len(path)-1; i >= 0; i -= 1 {
		if path[i] != '/' do continue
		if i+5 < len(out) {
			copy(out[:], transmute([]u8)path[:i+1])
			copy(out[i+1:], transmute([]u8)string("noko"))
		}
		break
	}
	return
}

@(private)
request_fields :: proc(ch: ^Channel, body: []u8) -> bool {
	cur := Cursor{data = body}
	ch.action = get_be(&cur, u8)
	ch.op = get_be(&cur, u16)
	if ch.index == 0 do return ch.action == 1 && ch.op == 0 && exact(&cur)
	if ch.action == 3 do return ch.op == 0 && exact(&cur)
	return !cur.bad && ch.action == 2 && ch.op != 0
}

@(private)
reply_status :: proc(ch: ^Channel, body: []u8) -> u8 {
	cur := Cursor{data = body}
	if get_digest(&cur) != ch.request || get_be(&cur, u8) != ch.action ||
	   get_be(&cur, u16) != ch.op {
		return 0
	}
	status := get_be(&cur, u8)
	if cur.bad || status < 1 || status > 3 do return 0
	if status != 1 && len(body)-cur.offset != 14 do return 0
	return status
}

@(private)
at_fd :: proc(fd: px.FD, buf: []u8, offset: int, end: u64) -> (int, Error) {
	for {
		if _, err := remaining(end); err != .None {
			return 0, err
		}
		n := px.pread(fd, raw_data(buf), len(buf), px.off_t(offset))
		if n < 0 && (px.get_errno() == .EINTR) do continue
		if _, err := remaining(end); err != .None {
			return 0, err
		}
		if n < 0 {
			return 0, .Read
		}
		return int(n), .None
	}
}

@(private)
read_fd_exact :: proc(fd: px.FD, buf: []u8, offset: int, end: u64) -> Error {
	for i := 0; i < len(buf); {
		n, err := at_fd(fd, buf[i:], offset+i, end)
		if err != .None {
			return err
		}
		if n == 0 {
			return .EOF
		}
		i += n
	}
	return .None
}

@(private)
file_end :: proc(fd: px.FD, size: int, before: px.stat_t, end: u64) -> Error {
	probe: [1]u8
	n, err := at_fd(fd, probe[:], size, end)
	if err != .None do return err
	if n != 0 do return .Trailing
	after: px.stat_t
	if px.fstat(fd, &after) != {} || !same_file(before, after) do return .Path
	return .None
}

@(private)
check_image :: proc(fd: px.FD, st: px.stat_t, image: ^Image, executable: bool, size, end: u64) -> Error {
	if !private_mode(st) || native_pin(st) != image.pin || st.st_nlink != 1 ||
	   (executable && native_pin(st).mode != 0o100500) ||
	   (!executable && native_pin(st).mode != 0o100400) || st.st_size <= 0 ||
	   st.st_size >= px.off_t(max(int)) || (!executable && u64(st.st_size) != size) {
		return .Path
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	buf: [32768]u8
	total := int(st.st_size)
	for i := 0; i < total; {
		part := buf[:min(len(buf), total-i)]
		err := read_fd_exact(fd, part, i, end)
		if err != .None {
			return err
		}
		sha2.update(&h, part)
		i += len(part)
	}
	actual: Digest
	sha2.final(&h, actual[:])
	if actual != image.sha do return .Digest
	if err := file_end(fd, total, st, end); err != .None do return err
	named, after, err := walk(path_text(&image.path), false, end)
	if err != .None do return err
	err = close_fd(&named)
	if !same_file(st, after) do return first_error(err, .Path)
	return err
}

@(private)
verify_root :: proc(root: ^Image, end: u64) -> Error {
	fd, st, err := walk(path_text(&root.path), true, end)
	if err != .None do return err
	err = close_fd(&fd)
	if !private_mode(st) || native_pin(st).mode != 0o40700 || native_pin(st) != root.pin do return first_error(err, .Path)
	return err
}

@(private)
budget_valid :: proc(p: ^Projection) -> bool {
	want, err := hard_end(p.started, p.id.rows, p.wait_budget)
	now, clock_err := now_ms()
	return err == .None && clock_err == .None && p.end == want && p.started <= now && now < p.end-STEP_MS
}

@(private)
close_fd :: proc(fd: ^px.FD) -> Error {
	if fd^ < 0 do return .None
	old := fd^
	fd^ = -1
	// Darwin consumes the descriptor on close, including EINTR.
	return .None if px.close(old) == {} else .Close
}

@(private)
first_error :: proc(a, b: Error) -> Error { return b if a == .None else a }

@(private)
remaining :: proc(end: u64) -> (c.int, Error) {
	now, err := now_ms()
	if err != .None || now >= end do return 0, .Timeout
	return c.int(min(end-now, u64(max(c.int)))), .None
}
