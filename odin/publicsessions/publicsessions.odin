// Pure decisions of the public GraphQL session reads of
// docs/migration/noko-legacy-graphql-public-sessions.md: lifecycle and status
// filter mapping, failure kinds, list selection, the execution trail of one
// confirmed journal, lineage root resolution and the bounded child rollup.
// Nothing here reads a store, a clock or a socket.
package publicsessions

import "core:slice"
import sd "../sessiondirectory"

// Mirrors the durable terminal causes of runstate. runhost maps them with an
// exhaustive switch.
Cause :: enum u8 {
	None,
	Succeeded,
	Failed,
	Step_Limit,
	Timeout,
	Cancelled,
	Stalled,
	Ambiguous,
	Exhausted,
	Internal,
	Out_Of_Memory,
}

Status :: enum u8 {
	Created,
	Paused,
	Running,
	Completed,
	Cancelled,
	Failed,
}

Filter :: bit_set[Status; u8]

NONTERMINAL_STATUSES :: Filter{.Created, .Paused, .Running}

// The durable facts of one confirmed head.
Facts :: struct {
	cause:        Cause,
	revision:     u64,
	wait_pending: bool,
}

// A head of revision zero does not exist and is refused.
lifecycle_status :: proc "contextless" (f: Facts) -> (Status, bool) {
	if f.revision == 0 {return .Failed, false}
	switch f.cause {
	case .None:
		if f.revision == 1 {return .Created, true}
		if f.wait_pending {return .Paused, true}
		return .Running, true
	case .Succeeded:
		return .Completed, true
	case .Cancelled:
		return .Cancelled, true
	case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory:
		return .Failed, true
	}
	return .Failed, false
}

status_name :: proc "contextless" (s: Status) -> string {
	switch s {
	case .Created: return "created"
	case .Paused: return "paused"
	case .Running: return "running"
	case .Completed: return "completed"
	case .Cancelled: return "cancelled"
	case .Failed: return "failed"
	}
	return ""
}

// Exact lower case spellings only. Every other string is refused.
filter_parse :: proc "contextless" (text: string) -> (Filter, bool) {
	switch text {
	case "created": return {.Created}, true
	case "paused", "suspended": return {.Paused}, true
	case "running": return {.Running}, true
	case "nonterminal": return NONTERMINAL_STATUSES, true
	case "completed": return {.Completed}, true
	case "cancelled": return {.Cancelled}, true
	case "failed": return {.Failed}, true
	}
	return {}, false
}

cause_name :: proc "contextless" (c: Cause) -> string {
	switch c {
	case .None: return ""
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Step_Limit: return "step_limit"
	case .Timeout: return "timeout"
	case .Cancelled: return "cancelled"
	case .Stalled: return "stalled"
	case .Ambiguous: return "ambiguous"
	case .Exhausted: return "exhausted"
	case .Internal: return "internal"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return ""
}

// Empty means null.
failure_kind :: proc "contextless" (c: Cause) -> string {
	switch c {
	case .None, .Succeeded: return ""
	case .Step_Limit: return "maxStepsExceeded"
	case .Timeout: return "nodeTimeout"
	case .Stalled: return "stalled"
	case .Cancelled: return "cancelled"
	case .Failed, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory: return "adapterFailure"
	}
	return ""
}

// ---------------------------------------------------------------------------
// List selection
// ---------------------------------------------------------------------------

// One confirmed run. The workflow id is inline, so a row borrows nothing.
Row :: struct {
	run_id:       u64,
	start_ms:     u64,
	boot:         [16]u8,
	status:       Status,
	workflow_len: u8,
	workflow:     [sd.MAX_WORKFLOW]u8,
}

Page :: struct {
	count: int,
	items: [sd.MAX_PAGE]Row,
}

List_Request :: struct {
	workflow: Maybe(string), // borrowed for the call
	filter:   Maybe(Filter),
	limit:    int,
}

row_set_workflow :: proc "contextless" (row: ^Row, name: string) -> bool {
	if !sd.workflow_ok(name) {return false}
	row.workflow = {}
	copy(row.workflow[:], name)
	row.workflow_len = u8(len(name))
	return true
}

request_ok :: proc "contextless" (req: List_Request) -> bool {
	if req.limit < 0 || req.limit > sd.MAX_PAGE {return false}
	if name, given := req.workflow.?; given && !sd.workflow_ok(name) {return false}
	return true
}

// Boot bytes ascending, then start descending, then run id ascending.
@(private)
row_before :: proc "contextless" (a, b: ^Row) -> bool {
	for i in 0 ..< len(a.boot) {
		if a.boot[i] != b.boot[i] {return a.boot[i] < b.boot[i]}
	}
	if a.start_ms != b.start_ms {return a.start_ms > b.start_ms}
	return a.run_id < b.run_id
}

// Filter, order, then cut. Any refusal returns a zero page.
select :: proc "contextless" (rows: []Row, req: List_Request) -> (page: Page, ok: bool) {
	if !request_ok(req) || len(rows) > sd.MAX_ROWS {return {}, false}
	order: [sd.MAX_ROWS]u16
	matched := 0
	for i in 0 ..< len(rows) {
		row := &rows[i]
		if row.run_id == 0 || int(row.workflow_len) > sd.MAX_WORKFLOW {return {}, false}
		for j in 0 ..< i {
			if rows[j].run_id == row.run_id {return {}, false}
		}
		if name, given := req.workflow.?; given && string(row.workflow[:row.workflow_len]) != name {continue}
		if filter, given := req.filter.?; given && row.status not_in filter {continue}
		at := matched
		for at > 0 && row_before(row, &rows[order[at - 1]]) {
			order[at] = order[at - 1]
			at -= 1
		}
		order[at] = u16(i)
		matched += 1
	}
	page.count = min(matched, req.limit)
	for k in 0 ..< page.count {
		page.items[k] = rows[order[k]]
	}
	return page, true
}

// ---------------------------------------------------------------------------
// Execution trail
// ---------------------------------------------------------------------------

MAX_OPEN :: 8
// Every ticket plus every monitored replacement.
MAX_ATTEMPTS :: 288

Exec_Status :: enum u8 {
	Running,
	Completed,
	Failed,
	Cancelled,
}

exec_status_name :: proc "contextless" (s: Exec_Status) -> string {
	switch s {
	case .Running: return "running"
	case .Completed: return "completed"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	}
	return ""
}

Attempt :: struct {
	serial, step: u32,
	attempt:      u64,
	status:       Exec_Status,
}

Open_Entry :: struct {
	serial, step: u32,
}

// The dispatched attempts in first-dispatch order and the open entries. A
// journal that exceeds a bound marks the trail broken.
Trail :: struct {
	open:         [MAX_OPEN]Open_Entry, // serial zero is a free slot
	attempts:     [MAX_ATTEMPTS]Attempt,
	count:        int,
	parked:       u32, // serial of the pending question, zero without one
	broken:       bool,
}

@(private)
open_slot :: proc "contextless" (t: ^Trail, serial: u32) -> int {
	for entry, i in t.open {
		if entry.serial == serial {return i}
	}
	return -1
}

trail_issue :: proc "contextless" (t: ^Trail, serial, step: u32) {
	if serial == 0 {t.broken = true; return}
	i := open_slot(t, serial)
	if i < 0 {i = open_slot(t, 0)}
	if i < 0 {t.broken = true; return}
	t.open[i] = {serial, step}
}

// A later dispatch of the same ticket ends the replaced attempt.
trail_dispatch :: proc "contextless" (t: ^Trail, serial, step: u32, attempt: u64) {
	trail_issue(t, serial, step)
	for &a in t.attempts[:t.count] {
		if a.serial == serial && a.status == .Running {a.status = .Failed}
	}
	if t.count >= MAX_ATTEMPTS {t.broken = true; return}
	t.attempts[t.count] = {serial, step, attempt, .Running}
	t.count += 1
}

trail_park :: proc "contextless" (t: ^Trail, serial: u32) {
	t.parked = serial
}

trail_answer :: proc "contextless" (t: ^Trail) {
	t.parked = 0
}

trail_close :: proc "contextless" (t: ^Trail, serial: u32, result: Exec_Status) {
	for &a in t.attempts[:t.count] {
		if a.serial == serial && a.status == .Running {a.status = result}
	}
	if i := open_slot(t, serial); serial != 0 && i >= 0 {t.open[i] = {}}
	if t.parked == serial {t.parked = 0}
}

// A terminal head has no open entry, no question and no running attempt.
trail_finish :: proc "contextless" (t: ^Trail, cause: Cause) {
	if cause == .None {return}
	left: Exec_Status = .Cancelled if cause == .Cancelled else .Failed
	for &a in t.attempts[:t.count] {
		if a.status == .Running {a.status = left}
	}
	t.open = {}
	t.parked = 0
}

// The step of the open entry with the lowest ticket serial.
trail_current :: proc "contextless" (t: ^Trail) -> (step: u32, ok: bool) {
	best: u32
	for entry in t.open {
		if entry.serial != 0 && (!ok || entry.serial < best) {
			best, step, ok = entry.serial, entry.step, true
		}
	}
	return
}

// ---------------------------------------------------------------------------
// Lineage
// ---------------------------------------------------------------------------

MAX_LINEAGE_DEPTH :: 64

// The confirmed parent of one run. Zero names a root run.
Parent_Proc :: #type proc(ctx: rawptr, id: u64) -> (parent: u64, ok: bool)

// Follow parent links to the root. A self parent, a cycle, a missing ancestor
// or a chain longer than the depth cap is refused.
resolve_root :: proc(id, parent: u64, read: Parent_Proc, ctx: rawptr) -> (root: u64, ok: bool) {
	seen: [MAX_LINEAGE_DEPTH + 1]u64
	seen[0] = id
	count := 1
	root = id
	above := parent
	for above != 0 {
		if count > MAX_LINEAGE_DEPTH {return 0, false}
		for known in seen[:count] {
			if known == above {return 0, false}
		}
		seen[count] = above
		count += 1
		root = above
		above = read(ctx, above) or_return
	}
	return root, id != 0
}

// ---------------------------------------------------------------------------
// Child rollup
// ---------------------------------------------------------------------------

ROLLUP_DEFAULT_LIMIT :: 1000
ROLLUP_MAX_DEPTH :: 64

Child :: struct {
	id, parent: u64,
	boot:       [16]u8,
	start_ms:   u64,
}

// One visited node in preorder. `above` is the index of the parent entry and
// -1 for the root.
Entry :: struct {
	id:                 u64,
	above:              int,
	depth:              int,
	truncated_children: bool,
}

Rollup :: struct {
	count:     int,
	truncated: bool,
}

@(private)
child_before :: proc(a, b: Child) -> bool {
	for i in 0 ..< len(a.boot) {
		if a.boot[i] != b.boot[i] {return a.boot[i] < b.boot[i]}
	}
	if a.start_ms != b.start_ms {return a.start_ms < b.start_ms}
	return a.id < b.id
}

@(private)
rollup_visit :: proc(nodes: []Child, out: []Entry, limit, index: int, result: ^Rollup) {
	for node in nodes {
		if node.parent != out[index].id {continue}
		seen := false
		for entry in out[:result.count] {
			if entry.id == node.id {seen = true; break}
		}
		if seen {continue}
		if result.count >= limit || out[index].depth >= ROLLUP_MAX_DEPTH {
			out[index].truncated_children = true
			result.truncated = true
			continue
		}
		at := result.count
		out[at] = {id = node.id, above = index, depth = out[index].depth + 1}
		result.count += 1
		rollup_visit(nodes, out, limit, at, result)
	}
}

// Bounded, cycle safe preorder walk. Sorts `nodes` in place. `out` must hold
// min(limit, len(nodes) + 1) entries. A limit below one is refused.
rollup :: proc(nodes: []Child, root: u64, limit: int, out: []Entry) -> (result: Rollup, ok: bool) {
	if limit < 1 || root == 0 || len(out) < min(limit, len(nodes) + 1) {return {}, false}
	slice.sort_by(nodes, child_before)
	out[0] = {id = root, above = -1}
	result.count = 1
	rollup_visit(nodes, out, limit, 0, &result)
	return result, true
}
