package workflowcall

// The frozen definitions of one run tree: the exact source bytes of every
// reachable callee, the grant that sealed the tree and what it needs.

// lifetime: id and source are slices of the bytes of the decoded file, or of
// the buffers the caller of callees_encode owns.
Callee :: struct {
	id:     string,
	source: []u8,
	digest: [32]u8,
	needs:  u16, // of this callee and everything below it
}

Callees :: struct {
	grant:     [32]u8,
	max_steps: u32,
	needs:     u16, // of the whole tree
	n:         int,
	rows:      [MAX_CALLEES]Callee,
}

// The stored need bits (odin/stepgrant bits): kind bytes 3, 4, 7, 8, 9, 11 and
// the push permission at 15. This package imports only core.
NEEDS_MASK :: 0x8B98

@(private)
NEEDS_GIT :: u16(1) << 11
@(private)
NEEDS_PUSH :: u16(1) << 15

@(private)
needs_ok :: proc(needs: u16) -> bool {
	return needs & ~u16(NEEDS_MASK) == 0 && (needs & NEEDS_PUSH == 0 || needs & NEEDS_GIT != 0)
}

@(private)
CALLEES_MAGIC :: "NOKOCLS1"
@(private)
CALLEES_HEADER :: 8 + 32 + 4 + 2 + 1
@(private)
ROW_HEADER :: 1 + 2 + 4
@(private)
MAX_SOURCE_BYTES :: 1 << 20
@(private)
MAX_STEPS_LIMIT :: 256

// The largest file callees_encode can produce.
MAX_FILE_BYTES :: MAX_TREE_BYTES + CALLEES_HEADER + MAX_CALLEES * (ROW_HEADER + MAX_ID)

// The rule of flowplan ids. This package imports only core.
@(private)
id_ok :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_ID {return false}
	for i in 0 ..< len(name) {
		c := name[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {continue}
		if i == 0 || (c != '.' && c != '-' && c != '_') || (c == '.' && name[i - 1] == '.') {return false}
	}
	return true
}

// The exact size of the file. False for any row that could not be read back.
callees_size :: proc(c: ^Callees) -> (int, bool) {
	if c == nil || c.n < 1 || c.n > MAX_CALLEES || c.max_steps < 1 || c.max_steps > MAX_STEPS_LIMIT {
		return 0, false
	}
	if !needs_ok(c.needs) {return 0, false}
	size, sources := CALLEES_HEADER, 0
	for row, i in c.rows[:c.n] {
		if !id_ok(row.id) || len(row.source) < 1 || len(row.source) > MAX_SOURCE_BYTES {return 0, false}
		if !needs_ok(row.needs) || row.needs & ~c.needs != 0 {return 0, false}
		for prior in c.rows[:i] {
			if prior.id == row.id {return 0, false}
		}
		sources += len(row.source)
		size += ROW_HEADER + len(row.id) + len(row.source)
	}
	if sources > MAX_TREE_BYTES {return 0, false}
	return size, true
}

callees_encode :: proc(c: ^Callees, dst: []u8) -> (n: int, ok: bool) {
	size, valid := callees_size(c)
	if !valid || len(dst) < size {return 0, false}
	copy(dst[0:8], CALLEES_MAGIC)
	copy(dst[8:40], c.grant[:])
	put_u32(dst[40:44], c.max_steps)
	dst[44], dst[45] = u8(c.needs), u8(c.needs >> 8)
	dst[46] = u8(c.n)
	n = CALLEES_HEADER
	for row in c.rows[:c.n] {
		dst[n] = u8(len(row.id))
		dst[n + 1], dst[n + 2] = u8(row.needs), u8(row.needs >> 8)
		put_u32(dst[n + 3:n + 7], u32(len(row.source)))
		n += ROW_HEADER
		n += copy(dst[n:], row.id)
		n += copy(dst[n:], row.source)
	}
	return n, true
}

// The rows borrow data.
callees_decode :: proc(data: []u8) -> (Callees, bool) {
	c: Callees
	if len(data) < CALLEES_HEADER || len(data) > MAX_FILE_BYTES || string(data[:8]) != CALLEES_MAGIC {
		return {}, false
	}
	copy(c.grant[:], data[8:40])
	c.max_steps = get_u32(data[40:44])
	c.needs = u16(data[44]) | u16(data[45]) << 8
	c.n = int(data[46])
	if c.n < 1 || c.n > MAX_CALLEES {return {}, false}
	at := CALLEES_HEADER
	for i in 0 ..< c.n {
		if len(data) - at < ROW_HEADER {return {}, false}
		id_n := int(data[at])
		needs := u16(data[at + 1]) | u16(data[at + 2]) << 8
		source_n := int(get_u32(data[at + 3:at + 7]))
		at += ROW_HEADER
		if source_n > MAX_SOURCE_BYTES || len(data) - at < id_n + source_n {return {}, false}
		row := &c.rows[i]
		row.needs = needs
		row.id = string(data[at:at + id_n])
		row.source = data[at + id_n:at + id_n + source_n]
		row.digest = digest(row.source)
		at += id_n + source_n
	}
	if at != len(data) {return {}, false}
	if _, ok := callees_size(&c); !ok {return {}, false}
	return c, true
}

// Writes the grant seal of an encoded file. The root seals once, after the
// preflights of the whole tree, and takes the digest of the sealed bytes.
callees_seal :: proc(file: []u8, grant: [32]u8) -> bool {
	if len(file) < CALLEES_HEADER || string(file[:8]) != CALLEES_MAGIC {return false}
	value := grant
	copy(file[8:40], value[:])
	return true
}
