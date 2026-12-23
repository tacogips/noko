#+build darwin
package recordsowner

import records ".."
import memory "../../memory"
import "core:encoding/json"
import "core:mem"

// Run one typed call. The channel grant is checked first, then the request
// is admitted, then the database is touched. Every statement is finalized
// and every transaction rolled back or committed before this returns.
// A failed call returns a zero result, except Conflict and Overflow which
// carry the stream head so a typed reader can see the fence.
call :: proc(o: ^Owner, req: Request, allocator := context.allocator) -> (res: Result, err: Error) {
	if o == nil {
		return {}, .Closed
	}
	scope := authorize(o, req) or_return
	admit(req) or_return
	if polled(req.cancel) {
		return {}, .Cancelled
	}
	verify_directory(o) or_return
	ensure_database(o) or_return
	o.guard = Guard {
		cancel = req.cancel,
	}
	sqlite3_progress_handler(o.db, SQL_STEPS, sql_progress, &o.guard)
	defer if o.db != nil {
		sqlite3_progress_handler(o.db, 0, nil, nil)
	}
	switch req.op {
	case .Get:
		return read_stream(o, scope, req, true, allocator)
	case .Head:
		return read_stream(o, scope, req, false, allocator)
	case .List:
		return list_rows(o, scope, req, allocator)
	case .Query:
		return query_rows(o, scope, req, allocator)
	case .Set, .Delete:
		return mutate(o, scope, req)
	}
	return {}, .Invalid
}

@(private)
authorize :: proc(o: ^Owner, req: Request) -> (scope: string, err: Error) {
	if req.channel < 0 || req.channel >= len(o.channels) {
		return "", .Denied
	}
	ch := o.channels[req.channel]
	need: Permission
	switch req.op {
	case .Get, .Head:
		need = .Get
	case .List:
		need = .List
	case .Query:
		need = .Query
	case .Set:
		need = .Set
	case .Delete:
		need = .Delete
	}
	if need not_in ch.allowed || (req.kind == .Internal && .Page not_in ch.allowed) {
		return "", .Denied
	}
	if len(req.scope) == 0 {
		return ch.workflow, .None
	}
	if !records.valid_scope(req.scope) || !valid_text(req.scope) {
		return "", .Bad_Scope
	}
	if req.scope == ch.workflow {
		return ch.workflow, .None
	}
	for s in ch.shared {
		if s == req.scope {
			return s, .None
		}
	}
	return "", .Denied
}

// Admit the request shape and the bytes it carries. Nothing is decoded or
// normalized. Embedded NUL is an ordinary byte.
@(private)
admit :: proc(req: Request) -> Error {
	switch req.op {
	case .Get, .Head, .Set, .Delete:
		if req.kind == .Internal {
			if req.op == .Delete {
				return .Bad_Page
			}
			from_records(records.admit_page_key(req.key)) or_return
		} else {
			from_records(records.admit_key(req.key)) or_return
		}
		if !valid_text(req.key) {
			return .Bad_Key
		}
		if req.op == .Set {
			admit_value(req.value) or_return
		}
		if req.op == .Set || req.op == .Delete {
			if req.expected > memory.MAX_VERSION {
				return .Invalid
			}
		}
	case .List:
		if req.kind != .Ordinary {
			return .Invalid
		}
		if len(req.prefix) > records.MAX_KEY || !valid_text(req.prefix) {
			return .Bad_Key
		}
		_, _, perr := records.admit_page(req.limit, req.offset)
		from_records(perr) or_return
	case .Query:
		if req.kind != .Ordinary || !valid_text(req.pattern) {
			return .Invalid
		}
	}
	return .None
}

@(private)
admit_value :: proc(value: string) -> Error {
	if len(value) > records.MAX_JSON {
		return .Too_Large
	}
	if len(value) == 0 || !valid_text(value) || !json_depth_ok(value) {
		return .Bad_Value
	}
	return strict_json(value)
}

// Parse with the strict JSON specification, then require that only the end
// of input follows the single root value. Size and depth are bounded by the
// caller. All parser memory lives in one arena that is always destroyed.
@(private)
strict_json :: proc(value: string) -> Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	p := json.make_parser(transmute([]u8)value, .JSON, false, mem.dynamic_arena_allocator(&arena))
	_, perr := json.parse_value(&p)
	if perr != .None {
		return .Bad_Value
	}
	if p.curr_token.kind != .EOF {
		return .Bad_Value
	}
	return .None
}

// Container nesting may reach the template depth bound plus the root.
@(private)
json_depth_ok :: proc(s: string) -> bool {
	depth := 0
	in_string, escaped := false, false
	for c in transmute([]u8)s {
		if in_string {
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				in_string = false
			}
			continue
		}
		switch c {
		case '"':
			in_string = true
		case '[', '{':
			depth += 1
			if depth > records.MAX_DEPTH + 1 {
				return false
			}
		case ']', '}':
			depth -= 1
		}
	}
	return true
}

@(private)
build_entry :: proc(key, value, created, updated: string, revision: u64, allocator: mem.Allocator) -> (e: Entry, ok: bool) {
	k, v, c, u: bool
	e.key, k = dup_string(key, allocator)
	e.value, v = dup_string(value, allocator)
	e.created, c = dup_string(created, allocator)
	e.updated, u = dup_string(updated, allocator)
	e.revision = revision
	if !(k && v && c && u) {
		destroy_entry(&e, allocator)
		return {}, false
	}
	return e, true
}

@(private)
bind_stream :: proc(stmt: rawptr, scope: string, kind: records.Kind, key: string) -> Error {
	bind_bytes(stmt, 1, scope) or_return
	bind_int(stmt, 2, u64(kind)) or_return
	bind_bytes(stmt, 3, key) or_return
	return .None
}

// Get and Head. A deleted stream reads as a miss with its fence. Lengths
// are checked before the value column is touched.
@(private)
read_stream :: proc(o: ^Owner, scope: string, req: Request, with_value: bool, allocator: mem.Allocator) -> (res: Result, err: Error) {
	stmt, perr := prepare(o.db, "SELECT revision, live, created, updated, length(value), value FROM streams WHERE scope=?1 AND kind=?2 AND key=?3")
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	bind_stream(stmt, scope, req.kind, req.key) or_return
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, .None
	}
	if rc != SQLITE_ROW {
		return {}, step_error(&o.guard, rc)
	}
	revision, ok1 := col_int(stmt, 0)
	live, ok2 := col_int(stmt, 1)
	created, ok3 := col_str(stmt, 2, MAX_STAMP)
	updated, ok4 := col_str(stmt, 3, MAX_STAMP)
	size, ok5 := col_int(stmt, 4)
	if !(ok1 && ok2 && ok3 && ok4 && ok5) || revision < 1 || live < 0 || live > 1 || size < 0 || size > records.MAX_JSON {
		return {}, .Corrupt
	}
	res.exists, res.live, res.revision = true, live == 1, u64(revision)
	if !res.live {
		return res, .None
	}
	text := ""
	if with_value {
		// The stored cost sums raw key, encoded value and both timestamps.
		res.cost = len(req.key) + int(size) + len(created) + len(updated)
		if res.cost > records.MAX_JSON {
			return {}, .Too_Large
		}
		view, vok := col_view(stmt, 5, records.MAX_JSON)
		if !vok || len(view) != int(size) {
			return {}, .Corrupt
		}
		text = string(view)
	}
	entry, built := build_entry(req.key, text, created, updated, res.revision, allocator)
	if !built {
		return {}, .Resource
	}
	res.entry = entry
	return res, .None
}

// Upper bound of a literal prefix in binary order, in a caller-owned buffer.
@(private)
prefix_bound :: proc(prefix: string, allocator: mem.Allocator) -> (buf: []u8, bound: []u8, ok: bool) {
	end := len(prefix)
	for end > 0 && prefix[end - 1] == 0xFF {
		end -= 1
	}
	if end == 0 {
		return nil, nil, true
	}
	b, err := make([]u8, end, allocator)
	if err != nil {
		return nil, nil, false
	}
	copy(b, prefix[:end])
	b[end - 1] += 1
	return b, b, true
}

@(private)
free_entries :: proc(entries: []Entry, allocator: mem.Allocator) {
	for &e in entries {
		destroy_entry(&e, allocator)
	}
}

// Live ordinary rows under a literal prefix in ascending byte order. Hidden
// rows never count toward the offset, the page or the more flag.
@(private)
list_rows :: proc(o: ^Owner, scope: string, req: Request, allocator: mem.Allocator) -> (res: Result, err: Error) {
	limit, offset, _ := records.admit_page(req.limit, req.offset)
	bound_buf, bound, bok := prefix_bound(req.prefix, allocator)
	if !bok {
		return {}, .Resource
	}
	defer delete(bound_buf, allocator)
	stmt, perr := prepare(
		o.db,
		"SELECT key, length(value), revision, created, updated, value FROM streams WHERE scope=?1 AND kind=0 AND live=1 AND key>=?2 AND (?3 IS NULL OR key<?3) ORDER BY key LIMIT ?4 OFFSET ?5",
	)
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	bind_bytes(stmt, 1, scope) or_return
	bind_bytes(stmt, 2, req.prefix) or_return
	if bound != nil {
		bind_bytes(stmt, 3, string(bound)) or_return
	} else {
		bind_null(stmt, 3) or_return
	}
	bind_int(stmt, 4, u64(limit + 1)) or_return
	bind_int(stmt, 5, u64(offset)) or_return
	rows := make([dynamic]Entry, allocator)
	done := false
	defer if !done {
		free_entries(rows[:], allocator)
		delete(rows)
	}
	cost := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return {}, step_error(&o.guard, rc)
		}
		if len(rows) == limit {
			res.more = true
			break
		}
		key, ok1 := col_view(stmt, 0, records.MAX_KEY)
		size, ok2 := col_int(stmt, 1)
		revision, ok3 := col_int(stmt, 2)
		created, ok4 := col_str(stmt, 3, MAX_STAMP)
		updated, ok5 := col_str(stmt, 4, MAX_STAMP)
		if !(ok1 && ok2 && ok3 && ok4 && ok5) || len(key) < 1 || revision < 1 || size < 1 || size > records.MAX_JSON {
			return {}, .Corrupt
		}
		// Check the running cost before the value column is fetched.
		cost += len(key) + int(size) + len(created) + len(updated)
		if cost > records.MAX_JSON {
			return {}, .Too_Large
		}
		view, vok := col_view(stmt, 5, records.MAX_JSON)
		if !vok || len(view) != int(size) {
			return {}, .Corrupt
		}
		entry, built := build_entry(string(key), string(view), created, updated, u64(revision), allocator)
		if !built {
			return {}, .Resource
		}
		if _, aerr := append(&rows, entry); aerr != nil {
			destroy_entry(&entry, allocator)
			return {}, .Resource
		}
	}
	res.cost = cost
	res.entries = rows[:]
	done = true
	return res, .None
}

@(private)
poll_cancel :: proc(data: rawptr, visited: int) -> bool {
	return polled((^Cancel)(data))
}

@(private)
release_store :: proc(s: ^records.Store, allocator: mem.Allocator) {
	for e in s.entries {
		delete(e.key, allocator)
		delete(e.value, allocator)
	}
	delete(s.entries)
	s^ = {}
}

// Scan the live ordinary rows of one scope. The rows are loaded under the
// row and byte caps with lengths checked before the value column is read,
// then matched by the pure matcher under its transition cap. A stop before
// the last row is an explicit incomplete result, never a complete miss.
@(private)
query_rows :: proc(o: ^Owner, scope: string, req: Request, allocator: mem.Allocator) -> (res: Result, err: Error) {
	// The pure matcher does not check its own allocations, so it runs on the
	// scratch allocator and the owner verifies that no alternative was lost.
	alts, qerr := records.parse_pattern(req.pattern, context.temp_allocator)
	if qerr != .None {
		return {}, .Bad_Pattern
	}
	bars := 0
	for c in transmute([]u8)req.pattern {
		if c == '|' {
			bars += 1
		}
	}
	if len(alts) != bars + 1 {
		return {}, .Resource
	}
	stmt, perr := prepare(o.db, "SELECT key, length(value), value FROM streams WHERE scope=?1 AND kind=0 AND live=1 ORDER BY key")
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	bind_bytes(stmt, 1, scope) or_return
	store: records.Store
	store.entries = make([dynamic]records.Entry, allocator)
	defer release_store(&store, allocator)
	stopped := records.Reason.None
	visited, scanned := 0, 0
	for {
		if polled(req.cancel) {
			stopped = .Interrupted
			break
		}
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			e := step_error(&o.guard, rc)
			if e == .Cancelled {
				stopped = .Interrupted
				break
			}
			if e == .Work_Limit {
				stopped = .Transitions
				break
			}
			return {}, e
		}
		if visited >= records.MAX_ROWS {
			stopped = .Rows
			break
		}
		key, ok1 := col_view(stmt, 0, records.MAX_KEY)
		size, ok2 := col_int(stmt, 1)
		if !ok1 || !ok2 || len(key) < 1 || size < 1 || size > records.MAX_JSON {
			return {}, .Corrupt
		}
		if scanned + int(size) > records.MAX_SCAN_BYTES {
			stopped = .Bytes
			break
		}
		view, vok := col_view(stmt, 2, records.MAX_JSON)
		if !vok || len(view) != int(size) {
			return {}, .Corrupt
		}
		k, kok := dup_string(string(key), allocator)
		v, vdup := dup_string(string(view), allocator)
		entry := records.Entry {
			scope = scope,
			kind  = .Ordinary,
			key   = k,
			value = v,
			live  = true,
		}
		if !kok || !vdup {
			delete(k, allocator)
			delete(v, allocator)
			return {}, .Resource
		}
		if _, aerr := append(&store.entries, entry); aerr != nil {
			delete(k, allocator)
			delete(v, allocator)
			return {}, .Resource
		}
		visited += 1
		scanned += int(size)
	}
	budget := records.default_budget()
	budget.poll = poll_cancel
	budget.data = req.cancel
	found := records.query(&store, scope, alts, budget, context.temp_allocator)
	rows, merr := make([]Entry, len(found.keys), allocator)
	if merr != nil {
		return {}, .Resource
	}
	for key, i in found.keys {
		e, built := build_entry(key, "", "", "", 0, allocator)
		if !built {
			free_entries(rows[:i], allocator)
			delete(rows, allocator)
			return {}, .Resource
		}
		rows[i] = e
	}
	res.entries = rows
	res.complete = found.complete && stopped == .None
	res.reason = found.reason if !found.complete else stopped
	res.visited, res.scanned, res.steps = found.visited, found.scanned, found.steps
	return res, .None
}

// Wait for the write lock in short polls. Cancellation and the bounded wait
// are checked between attempts.
@(private)
begin_write :: proc(o: ^Owner, c: ^Cancel) -> Error {
	waited := 0
	for {
		if polled(c) {
			return .Cancelled
		}
		e := exec(o.db, "BEGIN IMMEDIATE")
		if e == .None {
			o.in_txn = true
			return .None
		}
		if e != .Busy {
			return e
		}
		if waited >= o.wait_ms {
			return .Busy
		}
		sleep_ms(POLL_MS)
		waited += POLL_MS
	}
}

// The full head of one stream. created aliases the caller buffer.
@(private)
read_head :: proc(o: ^Owner, scope: string, kind: records.Kind, key: string, buf: ^[MAX_STAMP]u8) -> (h: records.Head, created: string, err: Error) {
	stmt, perr := prepare(o.db, "SELECT revision, live, created FROM streams WHERE scope=?1 AND kind=?2 AND key=?3")
	if perr != .None {
		return {}, "", perr
	}
	defer finish(stmt)
	bind_stream(stmt, scope, kind, key) or_return
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, "", .None
	}
	if rc != SQLITE_ROW {
		return {}, "", step_error(&o.guard, rc)
	}
	revision, ok1 := col_int(stmt, 0)
	live, ok2 := col_int(stmt, 1)
	text, ok3 := col_str(stmt, 2, MAX_STAMP)
	if !(ok1 && ok2 && ok3) || revision < 1 || live < 0 || live > 1 {
		return {}, "", .Corrupt
	}
	n := copy(buf[:], text)
	return records.Head{exists = true, live = live == 1, revision = u64(revision)}, string(buf[:n]), .None
}

// One checked Set or Delete. The expected revision was pinned by the caller.
// The stream head, the decision and the write happen in one immediate
// transaction. Nothing is published before commit.
@(private)
mutate :: proc(o: ^Owner, scope: string, req: Request) -> (res: Result, err: Error) {
	op := records.Op.Set if req.op == .Set else records.Op.Delete
	digest: memory.Digest
	if op == .Set {
		digest = memory.digest_of(transmute([]u8)req.value)
	}
	begin_write(o, req.cancel) or_return
	defer if o.in_txn {
		_ = exec(o.db, "ROLLBACK")
		o.in_txn = false
	}
	buf: [MAX_STAMP]u8
	head, created, herr := read_head(o, scope, req.kind, req.key, &buf)
	if herr != .None {
		return {}, herr
	}
	d := records.decide(op, head, req.expected, digest)
	switch d.verdict {
	case .Conflict:
		return Result{exists = head.exists, live = head.live, revision = head.revision}, .Conflict
	case .Overflow:
		return Result{exists = head.exists, live = head.live, revision = head.revision}, .Overflow
	case .Noop:
		return Result{exists = head.exists, live = false, revision = head.revision}, .None
	case .Applied:
	}
	now := o.clock()
	if len(now) < 1 || len(now) > MAX_STAMP || !valid_text(now) {
		return {}, .Invalid
	}
	value := req.value if op == .Set else ""
	if op == .Set {
		// Refuse before any write when the stored record could not be read back.
		stamp := now if (!head.exists || d.created) else created
		if len(req.key) + len(value) + len(stamp) + len(now) > records.MAX_JSON {
			return {}, .Too_Large
		}
	}
	if !head.exists {
		write_insert(o, scope, req, d.revision, value, now) or_return
	} else {
		stamp := now if d.created else created
		write_update(o, scope, req, head.revision, d.revision, value, stamp, now) or_return
	}
	if sqlite3_changes(o.db) != 1 {
		return {}, .Corrupt
	}
	if e := fault(.Before_Commit); e != .None {
		return {}, e
	}
	if e := exec(o.db, "COMMIT"); e != .None {
		// The commit is uncertain. Drop the handle, which rolls back or leaves
		// a hot journal, and let the next call recover under the same lock.
		drop_database(o)
		return {}, .Unknown_Outcome
	}
	o.in_txn = false
	if e := fault(.After_Commit); e != .None {
		return {}, .Unknown_Outcome
	}
	return Result{exists = true, live = op == .Set, revision = d.revision, applied = true, created = d.created}, .None
}

@(private)
write_insert :: proc(o: ^Owner, scope: string, req: Request, revision: u64, value, now: string) -> Error {
	stmt, perr := prepare(o.db, "INSERT INTO streams(scope, kind, key, revision, live, value, created, updated) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7)")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	bind_stream(stmt, scope, req.kind, req.key) or_return
	bind_int(stmt, 4, revision) or_return
	bind_int(stmt, 5, 1 if req.op == .Set else 0) or_return
	bind_bytes(stmt, 6, value) or_return
	bind_text(stmt, 7, now) or_return
	return step_done(&o.guard, stmt)
}

// The old revision is part of the match, so a concurrent change cannot be
// overwritten even if the transaction logic were wrong.
@(private)
write_update :: proc(o: ^Owner, scope: string, req: Request, old, revision: u64, value, created, now: string) -> Error {
	stmt, perr := prepare(
		o.db,
		"UPDATE streams SET revision=?4, live=?5, value=?6, created=?7, updated=?8 WHERE scope=?1 AND kind=?2 AND key=?3 AND revision=?9",
	)
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	bind_stream(stmt, scope, req.kind, req.key) or_return
	bind_int(stmt, 4, revision) or_return
	bind_int(stmt, 5, 1 if req.op == .Set else 0) or_return
	bind_bytes(stmt, 6, value) or_return
	bind_text(stmt, 7, created) or_return
	bind_text(stmt, 8, now) or_return
	bind_int(stmt, 9, old) or_return
	return step_done(&o.guard, stmt)
}
