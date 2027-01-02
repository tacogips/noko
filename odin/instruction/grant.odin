package instruction

// The closed enrollment record of one authorized request. The body below is
// what the board task owner signs. It is followed by the 64 byte signature.
// Integers are little endian. A blob is a u32 length followed by its bytes.
//
//   "NKSEND01", u64 revision, u8 revoked, u64 expires,
//   u64 host device, inode, board device, inode, topics device, inode,
//   work directory device, inode, u64 bot, blob topic, blob operation,
//   u8 modes, u8 placement, 16 bytes drone, u64 task, generation, attempt,
//   epoch, u8 dependency count, 16 bytes per dependency, blob board path,
//   blob topics path, blob work path, blob instruction, blob run envelope,
//   64 bytes worker signature of the envelope

GRANT_MAGIC :: "NKSEND01"
MAX_GRANT :: 32 * 1024
MAX_PATH :: 900
MAX_ENVELOPE :: 16 * 1024
MAX_TOPIC :: 70
MAX_OPERATION :: 64
SIGNATURE_BYTES :: 64

Mode :: enum u8 {
	Ordinary,
	Detach,
	Immediate,
	Resume,
}
Modes :: bit_set[Mode;u8]

Placement :: enum u8 {
	Local, // an explicit --local is granted
	Default, // omission of a placement selects local
}
Placements :: bit_set[Placement;u8]

// Text and envelope fields borrow from the decoded buffer.
Grant :: struct {
	revision:                    u64,
	revoked:                     bool,
	expires:                     u64,
	host_device, host_inode:     u64,
	board_device, board_inode:   u64,
	topics_device, topics_inode: u64,
	work_device, work_inode:     u64,
	bot:                         u64,
	topic:                       string,
	operation:                   string,
	modes:                       Modes,
	placement:                   Placements,
	drone:                       ID,
	task, generation:            u64,
	attempt, epoch:              u64,
	after:                       [MAX_AFTER]ID,
	after_count:                 int,
	board_path, topics_path:     string,
	work_path:                   string,
	text:                        string,
	envelope:                    []u8,
	worker_signature:            [SIGNATURE_BYTES]u8,
}

@(private)
Writer :: struct {
	out: []u8,
	at:  int,
	bad: bool,
}

@(private)
put_bytes :: proc(w: ^Writer, b: []u8) {
	if w.bad || len(b) > len(w.out) - w.at {
		w.bad = true
		return
	}
	copy(w.out[w.at:], b)
	w.at += len(b)
}

@(private)
put_u8 :: proc(w: ^Writer, v: u8) {
	b := [1]u8{v}
	put_bytes(w, b[:])
}

@(private)
put_u64 :: proc(w: ^Writer, v: u64) {
	b: [8]u8
	for i in 0 ..< 8 {b[i] = u8(v >> (8 * u64(i)))}
	put_bytes(w, b[:])
}

@(private)
put_blob :: proc(w: ^Writer, v: []u8) {
	n := u32(len(v))
	b: [4]u8
	for i in 0 ..< 4 {b[i] = u8(n >> (8 * u32(i)))}
	put_bytes(w, b[:])
	put_bytes(w, v)
}

// Encode the body into caller storage. False when a bound is violated.
grant_encode :: proc(g: ^Grant, out: []u8) -> (n: int, ok: bool) {
	if !grant_admissible(g) {return 0, false}
	w := Writer{out = out}
	magic := GRANT_MAGIC
	put_bytes(&w, transmute([]u8)magic)
	put_u64(&w, g.revision)
	put_u8(&w, g.revoked ? 1 : 0)
	for v in ([]u64{g.expires, g.host_device, g.host_inode, g.board_device, g.board_inode, g.topics_device, g.topics_inode, g.work_device, g.work_inode, g.bot}) {
		put_u64(&w, v)
	}
	put_blob(&w, transmute([]u8)g.topic)
	put_blob(&w, transmute([]u8)g.operation)
	put_u8(&w, transmute(u8)g.modes)
	put_u8(&w, transmute(u8)g.placement)
	put_bytes(&w, g.drone[:])
	for v in ([]u64{g.task, g.generation, g.attempt, g.epoch}) {put_u64(&w, v)}
	put_u8(&w, u8(g.after_count))
	for i in 0 ..< g.after_count {put_bytes(&w, g.after[i][:])}
	put_blob(&w, transmute([]u8)g.board_path)
	put_blob(&w, transmute([]u8)g.topics_path)
	put_blob(&w, transmute([]u8)g.work_path)
	put_blob(&w, transmute([]u8)g.text)
	put_blob(&w, g.envelope)
	put_bytes(&w, g.worker_signature[:])
	if w.bad {return 0, false}
	return w.at, true
}

@(private)
grant_admissible :: proc(g: ^Grant) -> bool {
	between :: proc(n, low, high: int) -> bool {return n >= low && n <= high}
	if g.revision == 0 || g.expires == 0 || g.bot == 0 || g.task == 0 {return false}
	if !between(len(g.topic), 1, MAX_TOPIC) || !between(len(g.operation), 1, MAX_OPERATION) {return false}
	if !between(len(g.text), 1, MAX_TEXT) || !between(len(g.envelope), 1, MAX_ENVELOPE) {return false}
	if !between(len(g.board_path), 2, MAX_PATH) || !between(len(g.topics_path), 2, MAX_PATH) || !between(len(g.work_path), 2, MAX_PATH) {return false}
	if !id_valid(g.drone) || !between(g.after_count, 0, MAX_AFTER) {return false}
	for i in 0 ..< g.after_count {
		if !id_valid(g.after[i]) || g.after[i] == g.drone {return false}
		for k in 0 ..< i {
			if g.after[k] == g.after[i] {return false}
		}
	}
	return true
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
	return b == nil ? 0 : b[0]
}

@(private)
get_u64 :: proc(r: ^Reader) -> (v: u64) {
	b := take(r, 8)
	if b == nil {return 0}
	for i in 0 ..< 8 {v |= u64(b[i]) << (8 * u64(i))}
	return
}

@(private)
get_blob :: proc(r: ^Reader, limit: int) -> []u8 {
	b := take(r, 4)
	if b == nil {return nil}
	n := int(u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24)
	if n > limit {
		r.bad = true
		return nil
	}
	return take(r, n)
}

@(private)
get_fixed :: proc(r: ^Reader, out: []u8) {
	b := take(r, len(out))
	if b != nil {copy(out, b)}
}

// Strict inverse of grant_encode over a whole file. The body is everything but
// the trailing owner signature.
grant_decode :: proc(file: []u8) -> (g: Grant, body: []u8, signature: []u8, ok: bool) {
	if len(file) <= SIGNATURE_BYTES || len(file) > MAX_GRANT {return}
	cut := len(file) - SIGNATURE_BYTES
	body, signature = file[:cut], file[cut:]
	r := Reader{data = body}
	magic := take(&r, len(GRANT_MAGIC))
	if magic == nil || string(magic) != GRANT_MAGIC {return}
	g.revision = get_u64(&r)
	revoked := get_u8(&r)
	if revoked > 1 {return}
	g.revoked = revoked == 1
	for v in ([]^u64{&g.expires, &g.host_device, &g.host_inode, &g.board_device, &g.board_inode, &g.topics_device, &g.topics_inode, &g.work_device, &g.work_inode, &g.bot}) {
		v^ = get_u64(&r)
	}
	g.topic = string(get_blob(&r, MAX_TOPIC))
	g.operation = string(get_blob(&r, MAX_OPERATION))
	modes := get_u8(&r)
	placement := get_u8(&r)
	if modes & ~u8(0b1111) != 0 || placement & ~u8(0b11) != 0 {return}
	g.modes = transmute(Modes)modes
	g.placement = transmute(Placements)placement
	get_fixed(&r, g.drone[:])
	for v in ([]^u64{&g.task, &g.generation, &g.attempt, &g.epoch}) {v^ = get_u64(&r)}
	g.after_count = int(get_u8(&r))
	if g.after_count > MAX_AFTER {return}
	for i in 0 ..< g.after_count {get_fixed(&r, g.after[i][:])}
	g.board_path = string(get_blob(&r, MAX_PATH))
	g.topics_path = string(get_blob(&r, MAX_PATH))
	g.work_path = string(get_blob(&r, MAX_PATH))
	g.text = string(get_blob(&r, MAX_TEXT))
	g.envelope = get_blob(&r, MAX_ENVELOPE)
	get_fixed(&r, g.worker_signature[:])
	if r.bad || r.at != len(body) || !grant_admissible(&g) {return}
	ok = true
	return
}
