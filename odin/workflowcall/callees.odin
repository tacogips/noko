package workflowcall

// The frozen definitions of one run tree: the exact source bytes of every
// reachable callee, the grant that sealed the tree and what it needs.

// lifetime: id and source are slices of the bytes of the decoded file, or of
// the buffers the caller of callees_encode owns.
Callee :: struct {
	id:     string,
	source: []u8,
	digest: [32]u8,
}

Callees :: struct {
	grant:            [32]u8,
	max_steps:        u32,
	agents, commands: bool,
	n:                int,
	rows:             [MAX_CALLEES]Callee,
}

@(private)
CALLEES_MAGIC :: "NOKOCLS1"
@(private)
CALLEES_HEADER :: 8 + 32 + 4 + 1 + 1
@(private)
MAX_SOURCE_BYTES :: 1 << 20
@(private)
MAX_STEPS_LIMIT :: 256

// The largest file callees_encode can produce.
MAX_FILE_BYTES :: MAX_TREE_BYTES + CALLEES_HEADER + MAX_CALLEES * (1 + 4 + MAX_ID)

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
	size, sources := CALLEES_HEADER, 0
	for row, i in c.rows[:c.n] {
		if !id_ok(row.id) || len(row.source) < 1 || len(row.source) > MAX_SOURCE_BYTES {return 0, false}
		for prior in c.rows[:i] {
			if prior.id == row.id {return 0, false}
		}
		sources += len(row.source)
		size += 1 + len(row.id) + 4 + len(row.source)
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
	dst[44] = (1 if c.agents else 0) | (2 if c.commands else 0)
	dst[45] = u8(c.n)
	n = CALLEES_HEADER
	for row in c.rows[:c.n] {
		dst[n] = u8(len(row.id))
		put_u32(dst[n + 1:n + 5], u32(len(row.source)))
		n += 5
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
	flags := data[44]
	if flags > 3 {return {}, false}
	c.agents, c.commands = flags & 1 != 0, flags & 2 != 0
	c.n = int(data[45])
	if c.n < 1 || c.n > MAX_CALLEES {return {}, false}
	at := CALLEES_HEADER
	for i in 0 ..< c.n {
		if len(data) - at < 5 {return {}, false}
		id_n := int(data[at])
		source_n := int(get_u32(data[at + 1:at + 5]))
		at += 5
		if source_n > MAX_SOURCE_BYTES || len(data) - at < id_n + source_n {return {}, false}
		row := &c.rows[i]
		row.id = string(data[at:at + id_n])
		row.source = data[at + id_n:at + id_n + source_n]
		row.digest = digest(row.source)
		at += id_n + source_n
	}
	if at != len(data) {return {}, false}
	if _, ok := callees_size(&c); !ok {return {}, false}
	return c, true
}
