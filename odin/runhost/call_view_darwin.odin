#+build darwin
package runhost

// The "calls" member of a report: one row per child run of a root
// (docs/migration/noko-workflow-calls.md section 10). Read only. Rows hold ids,
// fixed words and numbers.

import "core:slice"
import wc "../workflowcall"

@(private)
CALLS_SHOWN :: 16
@(private)
CALL_ROW_BYTES :: 452
// Room for the total, the shown rows and their commas.
CALLS_JSON_MAX :: 8192

#assert(CALLS_SHOWN * (CALL_ROW_BYTES + 1) + 64 <= CALLS_JSON_MAX)
// The render buffer: 212 is the longest receipt row.
#assert(256 * 212 + ACCESS_JSON_MAX + CALLS_JSON_MAX < 1 << 17)

@(private)
Call_Item :: struct {
	name:   wc.Call_Name,
	record: wc.Record,
	try:    int,
}

@(private)
Call_Items :: struct {
	tree:  ^Call_Tree,
	rows:  [wc.MAX_RUNS]Call_Item,
	n:     int,
	total: int, // every try record, also one that cannot be decoded
}

@(private)
call_collect :: proc(ctx: rawptr, leaf: string) {
	items := (^Call_Items)(ctx)
	prefix, name, ok := wc.entry_parse(leaf)
	if !ok || prefix != 'r' {return}
	items.total += 1
	if items.n == len(items.rows) {return}
	data: [wc.RECORD_BYTES + 1]u8
	n, reason := read_private_file(items.tree.calls_fd, leaf, data[:], 0, items.tree.device)
	if reason != .None {return}
	record, valid := wc.record_decode(name, data[:n])
	if !valid || int(record.callee) >= items.tree.callees.n {return}
	// The try is not stored: it is the one that gives this name.
	for t in 0 ..< wc.MAX_TRIES {
		expected, run_id := wc.call_name(record.parent, record.serial, u8(t))
		if expected == name && run_id == record.run_id {
			items.rows[items.n] = {name = name, record = record, try = t}
			items.n += 1
			return
		}
	}
}

// Depth, parent, serial, then try.
@(private)
call_item_less :: proc(a, b: Call_Item) -> bool {
	if a.record.depth != b.record.depth {return a.record.depth < b.record.depth}
	a_parent, b_parent := a.record.parent, b.record.parent
	if a_parent != b_parent {return string(a_parent[:]) < string(b_parent[:])}
	if a.record.serial != b.record.serial {return a.record.serial < b.record.serial}
	return a.try < b.try
}

// The state of one child as far as it is proven. No child is running: the pool
// was drained, or this process owns the root.
@(private)
call_status :: proc(tree: ^Call_Tree, item: ^Call_Item, root_terminal: bool) -> string {
	leaf: [34]u8
	child := wc.entry_name('c', item.name, &leaf)
	child_fd, child_reason := open_named_dir(tree.calls_fd, child)
	if child_reason == .Missing {return "not_started"}
	if child_reason != .None {return "unknown"}
	defer close_fd(child_fd)
	idname := id_hex(item.record.run_id)
	run_fd, run_reason := open_named_dir(child_fd, string(idname[:]))
	if run_reason == .Missing {return "not_started"}
	if run_reason != .None {return "unknown"}
	defer close_fd(run_fd)
	exists, uncertain := entry_exists(run_fd, "journal")
	if uncertain {return "unknown"}
	if !exists {return "not_started"}
	root: [1280]u8
	n := copy(root[:], tree.root[:tree.root_n])
	n += copy(root[n:], "/")
	n += copy(root[n:], child)
	receipt, reason := session_read(string(root[:n]), item.record.run_id)
	if reason != .None {return "unknown"}
	if receipt.terminal.cause != .None {return cause_name(receipt.terminal.cause)}
	return "interrupted" if root_terminal else "unfinished"
}

@(private)
call_render_row :: proc(b: ^Builder, tree: ^Call_Tree, item: ^Call_Item, status: string) {
	leaf: [34]u8
	r := &item.record
	bput(b, "{\"call\":\"")
	bput(b, wc.entry_name('c', item.name, &leaf))
	bput(b, "\",\"parent\":")
	if r.parent == {} {
		bput(b, "null")
	} else {
		bput_qstr(b, wc.entry_name('c', r.parent, &leaf))
	}
	bput(b, ",\"step\":\"")
	bput(b, string(r.step[:r.step_n]))
	bput(b, "\",\"item\":\"")
	bput_u64(b, u64(r.item))
	bput(b, "\",\"workflow\":\"")
	bput(b, tree.callees.rows[r.callee].id)
	bput(b, "\",\"sessionId\":\"")
	bput_u64(b, r.run_id)
	bput(b, "\",\"status\":\"")
	bput(b, status)
	bput(b, "\"}")
}

// Only the root of a run with calls has the member; a root that has tried no
// call yet shows a total of zero. On a terminal run the pool is drained first,
// so every child has committed its own end before it is read. False means the
// member could not be produced: `out` holds the error and there is no report.
// Nothing is retried and no effect is repeated.
@(private)
fill_calls :: proc(s: ^Session, v: ^View, out: ^Report) -> bool {
	tree := s.calls.tree
	if s.calls.frame != nil || tree == nil || tree.calls_fd < 0 {return true}
	terminal := is_terminal(s)
	if terminal {drain_slots(s)}
	items, err := new(Call_Items, s.a)
	if err != nil {
		report_error(out, "out_of_memory")
		return false
	}
	defer free(items, s.a)
	items.tree = tree
	entries := tree.entries if tree.entries != nil else call_entries
	if !entries(tree.calls_fd, items, call_collect) {
		set_store_error(out, .IO, .Read)
		return false
	}
	rows := items.rows[:items.n]
	slice.sort_by(rows, call_item_less)
	b := Builder{buf = v.calls[:], ok = true}
	bput(&b, "{\"total\":\"")
	bput_u64(&b, u64(items.total))
	bput(&b, "\",\"shown\":[")
	for i in 0 ..< min(len(rows), CALLS_SHOWN) {
		if i > 0 {bput(&b, ",")}
		call_render_row(&b, tree, &rows[i], call_status(tree, &rows[i], terminal))
	}
	bput(&b, "]}")
	if !b.ok {
		set_store_error(out, .Limit, .Validate)
		return false
	}
	v.calls_n = b.n
	return true
}
