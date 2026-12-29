package routine

// A bounded canonical byte form of records and commands. It is used for stored
// rows, receipt comparison and receipt results. Decoding borrows the input.

// Version 1 carries no metadata and keeps its exact bytes, so old rows and
// receipts still match. Version 2 appends metadata and requires some.
VERSION :: u8(1)
VERSION_METADATA :: u8(2)
VERSION_BOUND :: u8(3)
RECORD_MAX :: 32 * 1024
COMMAND_MAX :: 32 * 1024

@(private)
Writer :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

@(private)
put_bytes :: proc "contextless" (w: ^Writer, b: []u8) {
	if !w.ok || w.n + len(b) > len(w.buf) {
		w.ok = false
		return
	}
	w.n += copy(w.buf[w.n:], b)
}

@(private)
put_uint :: proc "contextless" (w: ^Writer, value: u64, width: int) {
	tmp: [8]u8
	for i in 0 ..< width { tmp[i] = u8(value >> uint(8 * i)) }
	put_bytes(w, tmp[:width])
}

@(private)
put_string :: proc "contextless" (w: ^Writer, s: string) {
	if len(s) > int(max(u16)) {
		w.ok = false
		return
	}
	put_uint(w, u64(len(s)), 2)
	put_bytes(w, transmute([]u8)s)
}

@(private)
Reader :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

@(private)
get_bytes :: proc "contextless" (r: ^Reader, count: int) -> []u8 {
	if !r.ok || count < 0 || r.n + count > len(r.buf) {
		r.ok = false
		return nil
	}
	out := r.buf[r.n:r.n + count]
	r.n += count
	return out
}

@(private)
get_uint :: proc "contextless" (r: ^Reader, width: int) -> u64 {
	b := get_bytes(r, width)
	v: u64
	for x, i in b { v |= u64(x) << uint(8 * i) }
	return v
}

@(private)
get_string :: proc "contextless" (r: ^Reader) -> string {
	n := int(get_uint(r, 2))
	return string(get_bytes(r, n))
}

@(private)
get_bool :: proc "contextless" (r: ^Reader) -> bool {
	v := get_uint(r, 1)
	if v > 1 { r.ok = false }
	return v == 1
}

@(private)
put_metadata :: proc "contextless" (w: ^Writer, m: Metadata) {
	if !metadata_present(m) { return }
	for s in ([]string{m.instruction, m.timezone, m.bot_id}) { put_string(w, s) }
	for flag in ([]bool{m.has_instruction, m.has_timezone, m.has_bot_id}) { put_uint(w, u64(flag), 1) }
}

@(private)
put_binding :: proc "contextless" (w: ^Writer, b: Project_Binding) {
	for id in ([]File_Identity{b.project, b.config, b.store}) {
		put_uint(w, id.device, 8)
		put_uint(w, id.inode, 8)
	}
}

@(private)
get_binding :: proc "contextless" (r: ^Reader) -> Project_Binding {
	out: [3]File_Identity
	for &id in out {
		id.device = get_uint(r, 8)
		id.inode = get_uint(r, 8)
	}
	return {out[0], out[1], out[2]}
}

encode_record :: proc "contextless" (r: Record, out: []u8) -> (int, bool) {
	w := Writer{buf = out, ok = true}
	put_uint(&w, u64(VERSION_BOUND if r.deactivate else VERSION_METADATA if metadata_present(r.meta) else VERSION), 1)
	for s in ([]string{r.owner, r.id, r.name, r.task, r.workflow, r.criteria, r.note}) { put_string(&w, s) }
	put_uint(&w, u64(r.has_criteria), 1)
	put_uint(&w, u64(r.has_note), 1)
	put_uint(&w, u64(r.step_minutes), 4)
	put_uint(&w, u64(r.status), 1)
	put_uint(&w, u64(r.policy), 1)
	put_uint(&w, u64(r.cap), 4)
	for v in ([]i64{r.created_ms, r.updated_ms, r.completed_ms, r.anchor_ms, r.revision, r.link.sequence}) { put_uint(&w, u64(v), 8) }
	put_uint(&w, u64(r.deleted), 1)
	link := r.link
	put_bytes(&w, link.authority[:])
	put_bytes(&w, link.revision[:])
	put_bytes(&w, link.instance[:])
	if r.deactivate {
		put_uint(&w, u64(Completion_Mode.Intent), 1)
		put_binding(&w, r.binding)
		put_uint(&w, u64(metadata_present(r.meta)), 1)
	}
	put_metadata(&w, r.meta)
	return w.n, w.ok
}

// Strings borrow data. Any malformed, trailing or invalid field refuses.
decode_record :: proc(data: []u8) -> (rec: Record, ok: bool) {
	d := Reader{buf = data, ok = true}
	version := get_uint(&d, 1)
	if version != u64(VERSION) && version != u64(VERSION_METADATA) && version != u64(VERSION_BOUND) { return {}, false }
	rec.owner = get_string(&d)
	rec.id = get_string(&d)
	rec.name = get_string(&d)
	rec.task = get_string(&d)
	rec.workflow = get_string(&d)
	rec.criteria = get_string(&d)
	rec.note = get_string(&d)
	rec.has_criteria = get_bool(&d)
	rec.has_note = get_bool(&d)
	rec.step_minutes = u32(get_uint(&d, 4))
	status := get_uint(&d, 1)
	policy := get_uint(&d, 1)
	if status > u64(max(Status)) || policy > u64(max(Policy)) { return {}, false }
	rec.status, rec.policy = Status(status), Policy(policy)
	rec.cap = u32(get_uint(&d, 4))
	rec.created_ms = i64(get_uint(&d, 8))
	rec.updated_ms = i64(get_uint(&d, 8))
	rec.completed_ms = i64(get_uint(&d, 8))
	rec.anchor_ms = i64(get_uint(&d, 8))
	rec.revision = i64(get_uint(&d, 8))
	rec.link.sequence = i64(get_uint(&d, 8))
	rec.deleted = get_bool(&d)
	copy(rec.link.authority[:], get_bytes(&d, 16))
	copy(rec.link.revision[:], get_bytes(&d, 32))
	copy(rec.link.instance[:], get_bytes(&d, 32))
	has_meta := version == u64(VERSION_METADATA)
	if version == u64(VERSION_BOUND) {
		if get_uint(&d, 1) != u64(Completion_Mode.Intent) { return {}, false }
		rec.deactivate = true
		rec.binding = get_binding(&d)
		has_meta = get_bool(&d)
	}
	if has_meta {
		rec.instruction = get_string(&d)
		rec.timezone = get_string(&d)
		rec.bot_id = get_string(&d)
		rec.has_instruction = get_bool(&d)
		rec.has_timezone = get_bool(&d)
		rec.has_bot_id = get_bool(&d)
		if !metadata_present(rec.meta) { return {}, false }
	}
	if !d.ok || d.n != len(data) || !record_valid(rec) { return {}, false }
	return rec, true
}

// The whole normalized command, including grants and the expected revision.
encode_command :: proc "contextless" (c: Command, out: []u8) -> (int, bool) {
	w := Writer{buf = out, ok = true}
	put_uint(&w, u64(VERSION_BOUND if c.mode != .Ordinary else VERSION_METADATA if metadata_present(c.meta) else VERSION), 1)
	put_uint(&w, u64(c.action), 1)
	put_string(&w, c.target)
	put_uint(&w, u64(c.expected), 8)
	for s in ([]string{c.name, c.task, c.workflow, c.criteria, c.note}) { put_string(&w, s) }
	put_uint(&w, u64(c.has_criteria), 1)
	put_uint(&w, u64(c.has_note), 1)
	put_uint(&w, u64(c.step_minutes), 4)
	put_uint(&w, u64(c.status), 1)
	put_uint(&w, u64(c.policy), 1)
	put_uint(&w, u64(c.cap), 4)
	authority := c.authority
	put_bytes(&w, authority[:])
	put_uint(&w, u64(c.sequence), 8)
	if c.mode != .Ordinary {
		put_uint(&w, u64(c.mode), 1)
		if c.mode == .Intent { put_binding(&w, c.binding) }
		if c.mode == .Bound { put_string(&w, c.grant_id) }
		put_uint(&w, u64(metadata_present(c.meta)), 1)
	}
	put_metadata(&w, c.meta)
	return w.n, w.ok
}
