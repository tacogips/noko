package flowcore

Failure_Policy :: enum u8 {Fail_Fast, Collect_All, Collect_Partial}
Branch_Status :: enum u8 {Pending, Live, Completed, Failed, Skipped, Cancelled}

MAX_BRANCH_ID :: 128

Branch_Bits :: [4]u64

Dependency_Branch :: struct {
	parents: Branch_Bits,
	id: [MAX_BRANCH_ID]u8,
	id_len: u8,
	status: Branch_Status,
	retried: bool,
	success_serial: u16,
	worker: u8,
	mapped: bool,
}

Dependency_Graph :: [MAX_DYNAMIC_ITEMS]Dependency_Branch

branch_id :: proc "contextless" (b: ^Dependency_Branch) -> string {
	return string(b.id[:b.id_len])
}

branch_has :: proc "contextless" (bits: Branch_Bits, i: u32) -> bool {
	return i < MAX_DYNAMIC_ITEMS && bits[i / 64] & (u64(1) << (i % 64)) != 0
}

@(private)
branch_add :: proc "contextless" (bits: ^Branch_Bits, i: u32) {
	if i < MAX_DYNAMIC_ITEMS {bits[i / 64] |= u64(1) << (i % 64)}
}

@(private)
branch_ready :: proc "contextless" (parents, accepted: Branch_Bits) -> bool {
	for i in 0 ..< len(parents) {
		if parents[i] & ~accepted[i] != 0 {return false}
	}
	return true
}

@(private)
branch_named :: proc "contextless" (rows: []Dependency_Branch, name: string) -> (u32, bool) {
	for &row, i in rows {
		if branch_id(&row) == name {return u32(i), true}
	}
	return 0, false
}

@(private)
decode_name :: proc "contextless" (raw, out: []u8) -> (int, bool) {
	if len(raw) == 0 || raw[0] != '"' {return 0, false}
	n, fits := item_text(raw, out)
	if !fits || n == 0 {return 0, false}
	// items_find has already checked the JSON, including UTF-8.
	for b in out[:n] {
		if b == 0 {return 0, false}
	}
	return n, true
}

// Call with the raw spans found by items_find on the same unchanged source.
// graph is scratch. A refusal gives it no scheduling authority.
dependency_find :: proc(text: []u8, spans: []Span, id_from, parents_from: string, graph: ^Dependency_Graph) -> Items_Refusal {
	if len(spans) > MAX_DYNAMIC_ITEMS {return .Count}
	rows := graph[:len(spans)]
	for span, i in spans {
		if int(span.off) > len(text) || span.len == 0 || int(span.len) > len(text) - int(span.off) {return .Dependency_Id}
		item := text[span.off:][:span.len]
		at, found := pointer_find(item, id_from)
		if !found || item[at] != '"' {return .Dependency_Id}
		row := &rows[i]
		row^ = {}
		n, valid := decode_name(item[at:string_end(item, at)], row.id[:])
		if !valid {return .Dependency_Id}
		row.id_len = u8(n)
		if _, duplicate := branch_named(rows[:i], branch_id(row)); duplicate {return .Dependency_Id}
	}
	for span, i in spans {
		item := text[span.off:][:span.len]
		at, found := pointer_find(item, parents_from)
		if !found || item[at] != '[' {return .Dependency_Parents}
		parents := &rows[i].parents
		at = value_space(item, at + 1)
		for at < len(item) && item[at] != ']' {
			if item[at] != '"' {return .Dependency_Parents}
			end := string_end(item, at)
			name: [MAX_BRANCH_ID]u8
			n, valid := decode_name(item[at:end], name[:])
			if !valid {return .Dependency_Parents}
			parent, known := branch_named(rows, string(name[:n]))
			if !known || parent == u32(i) || branch_has(parents^, parent) {return .Dependency_Parents}
			branch_add(parents, parent)
			at = value_space(item, end)
			if at < len(item) && item[at] == ',' {at = value_space(item, at + 1)}
		}
	}
	removed: Branch_Bits
	left := len(rows)
	for left > 0 {
		before := left
		for &row, i in rows {
			if !branch_has(removed, u32(i)) && branch_ready(row.parents, removed) {
				branch_add(&removed, u32(i))
				left -= 1
			}
		}
		if left == before {return .Dependency_Cycle}
	}
	return .None
}
