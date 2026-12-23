#+build darwin
package workdeliverables_store

// Record, list and verify local work deliverables. Every decision holds the
// work directory writer lock of odin/workboard/store, reloads the validated
// board through that store and decides the association from that image. The
// lock stays held through the SQLite commit or the read materialization.
// Nothing is trusted from a caller built board or a cached snapshot.

import wb "../../workboard"
import wbs "../../workboard/store"
import wd ".."
import "core:mem"
import "core:sync"

// Test control points of the real record path, counted from one. Zero turns
// them off. One fails before the insert and rolls back. Two fails after the
// insert and rolls back. Three commits and then reports an unknown outcome.
// Four rolls back and reports an unknown outcome.
CUT_POINTS :: 4

// A handle owns an independent lock description of the work directory.
// Calls on one handle are serialized.
Handle :: struct {
	allocator: mem.Allocator,
	board:     ^wbs.Store,
	mutex:     sync.Mutex,
	cut:       int,
}

// The descriptor stays the caller's. It must be the opened private work root.
open :: proc(root_fd: i32, allocator := context.allocator) -> (h: ^Handle, why: wd.Reason) {
	board, bwhy := wbs.open(root_fd, allocator)
	if bwhy != .None {return nil, board_reason(bwhy)}
	handle, err := new(Handle, allocator)
	if err != .None {
		wbs.close(board)
		return nil, .Out_Of_Memory
	}
	handle^ = Handle {
		allocator = allocator,
		board     = board,
	}
	return handle, .None
}

close :: proc(h: ^Handle) {
	if h == nil {return}
	wbs.close(h.board)
	allocator := h.allocator
	free(h, allocator)
}

Record_Request :: struct {
	fence:            wd.Fence,
	expected_version: u64,
	meta:             []u8, // typed JSON, borrowed
	payload:          []u8, // staged bytes, borrowed
}

Record_Result :: struct {
	reason:            wd.Reason,
	has_id:            bool, // the candidate ID is valid
	id:                wd.Digest,
	seq:               u64,
	digest:            wd.Digest,
	length:            u64,
	version:           u64, // board version observed at the original write
	duplicate:         bool,
	kind:              wd.Kind,
	checkpoint_failed: bool,
}

Item :: struct {
	id:      wd.Digest,
	seq:     u64,
	kind:    wd.Kind,
	digest:  wd.Digest,
	length:  u64,
	version: u64,
}

List_Request :: struct {
	fence: wd.Fence,
	after: u64,
	limit: int,
}

List_Result :: struct {
	reason:  wd.Reason,
	items:   []Item, // owned
	more:    bool,
	high:    u64, // highest committed sequence of the whole store
	version: u64, // current board version
}

list_release :: proc(r: ^List_Result, allocator: mem.Allocator) {
	if r.items != nil {delete(r.items, allocator)}
	r^ = {}
}

Verify_Request :: struct {
	fence:  wd.Fence,
	id:     wd.Digest,
	export: bool,
}

Verify_Result :: struct {
	reason:  wd.Reason,
	item:    Item,
	version: u64,
	payload: []u8, // owned, set only for an export
}

verify_release :: proc(r: ^Verify_Result, allocator: mem.Allocator) {
	if r.payload != nil {delete(r.payload, allocator)}
	r^ = {}
}

@(private)
Row :: struct {
	seq:     u64,
	id:      wd.Digest,
	fence:   wd.Fence,
	kind:    wd.Kind,
	meta:    []u8,
	digest:  wd.Digest,
	size:    u64,
	payload: []u8,
	version: u64,
}

@(private)
row_release :: proc(r: ^Row, allocator: mem.Allocator) {
	if r.meta != nil {delete(r.meta, allocator)}
	if r.payload != nil {delete(r.payload, allocator)}
	r^ = {}
}

@(private)
SELECT_COLS :: "seq, id, topic, task, revision, generation, attempt, delivery, accept, kind, meta, digest, size, payload, board_version"

@(private)
clone_bytes :: proc(src: []u8, allocator: mem.Allocator) -> ([]u8, bool) {
	if len(src) == 0 {return nil, true}
	out, err := make([]u8, len(src), allocator)
	if err != .None {return nil, false}
	copy(out, src)
	return out, true
}

@(private)
col_digest :: proc(stmt: rawptr, col: i32) -> (d: wd.Digest, ok: bool) {
	b, bok := col_blob(stmt, col, 32)
	if !bok || len(b) != 32 {return {}, false}
	copy(d[:], b)
	return d, true
}

// Decode the current row of a statement that selected SELECT_COLS.
@(private)
read_row :: proc(stmt: rawptr, allocator: mem.Allocator) -> (r: Row, why: wd.Reason) {
	seq, ok1 := col_int(stmt, 0)
	topic, ok2 := col_text(stmt, 2, 70)
	task, ok3 := col_int(stmt, 3)
	revision, ok4 := col_int(stmt, 4)
	generation, ok5 := col_int(stmt, 5)
	attempt, ok6 := col_int(stmt, 6)
	kind, ok7 := col_int(stmt, 9)
	size, ok8 := col_int(stmt, 12)
	version, ok9 := col_int(stmt, 14)
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8 && ok9) {return {}, .Corrupt}
	tid, tok := wb.topic_make(topic)
	if !tok || seq < 1 || task < 1 || revision < 0 || generation < 1 || attempt < 1 || kind < 1 || kind > 4 || size < 1 || size > wd.MAX_PAYLOAD || version < 0 {return {}, .Corrupt}
	id, i1 := col_digest(stmt, 1)
	delivery, i2 := col_digest(stmt, 7)
	accept, i3 := col_digest(stmt, 8)
	digest, i4 := col_digest(stmt, 11)
	if !(i1 && i2 && i3 && i4) {return {}, .Corrupt}
	meta, m_ok := col_blob(stmt, 10, wd.MAX_META)
	payload, p_ok := col_blob(stmt, 13, wd.MAX_PAYLOAD)
	if !m_ok || !p_ok || len(meta) < 2 || len(payload) != int(size) {return {}, .Corrupt}
	r = Row {
		seq     = u64(seq),
		id      = id,
		kind    = wd.Kind(kind),
		digest  = digest,
		size    = u64(size),
		version = u64(version),
		fence   = wd.Fence{topic = tid, task = wb.Task_ID(task), revision = u64(revision), generation = u64(generation), attempt = u64(attempt), delivery = delivery, accept = accept},
	}
	copied, c1 := clone_bytes(meta, allocator)
	if !c1 {return {}, .Out_Of_Memory}
	r.meta = copied
	copied, c1 = clone_bytes(payload, allocator)
	if !c1 {
		row_release(&r, allocator)
		return {}, .Out_Of_Memory
	}
	r.payload = copied
	return r, .None
}

// Recompute everything a row claims. The ID, the digest, the length and the
// canonical typed metadata must all agree with the stored bytes.
@(private)
row_valid :: proc(r: ^Row, allocator: mem.Allocator) -> bool {
	if wd.record_id(r.fence, r.kind, r.meta, r.digest, r.size) != r.id {return false}
	if u64(len(r.payload)) != r.size || wd.sha256_of(r.payload) != r.digest {return false}
	m, why := wd.meta_decode(r.meta, allocator)
	if why != .None {return false}
	defer wd.meta_release(&m, allocator)
	return m.kind == r.kind && mem.compare(m.canonical, r.meta) == 0
}

@(private)
row_equal :: proc(a, b: ^Row) -> bool {
	return a.id == b.id && a.fence == b.fence && a.kind == b.kind && a.digest == b.digest && a.size == b.size && mem.compare(a.meta, b.meta) == 0 && mem.compare(a.payload, b.payload) == 0
}

@(private)
bind_fence :: proc(stmt: rawptr, first: i32, f: wd.Fence) -> wd.Reason {
	t := f.topic
	topic := string(t.bytes[:t.n])
	d, a := f.delivery, f.accept
	if e := bind_text(stmt, first, topic); e != .None {return e}
	if e := bind_int(stmt, first + 1, u64(f.task)); e != .None {return e}
	if e := bind_int(stmt, first + 2, f.revision); e != .None {return e}
	if e := bind_int(stmt, first + 3, f.generation); e != .None {return e}
	if e := bind_int(stmt, first + 4, f.attempt); e != .None {return e}
	if e := bind_bytes(stmt, first + 5, d[:]); e != .None {return e}
	return bind_bytes(stmt, first + 6, a[:])
}

// One row by ID. found is false when no row has it.
@(private)
row_by_id :: proc(c: ^Conn, id: wd.Digest, allocator: mem.Allocator) -> (r: Row, found: bool, why: wd.Reason) {
	stmt, perr := prepare(c.db, "SELECT " + SELECT_COLS + " FROM deliverables WHERE id=?1")
	if perr != .None {return {}, false, perr}
	defer finish(stmt)
	key := id
	if e := bind_bytes(stmt, 1, key[:]); e != .None {return {}, false, e}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return {}, false, .None}
	if rc != SQLITE_ROW {return {}, false, rc_reason(rc)}
	r, why = read_row(stmt, allocator)
	if why != .None {return {}, false, why}
	if r.id != id || sqlite3_step(stmt) != SQLITE_DONE {
		row_release(&r, allocator)
		return {}, false, .Corrupt
	}
	return r, true, .None
}

// The state of one decision. Release it exactly once with end_decision.
@(private)
Decision :: struct {
	state: wb.State,
	assoc: wd.Association,
	id:    Binding_Id,
}

// Lock the work directory, reload the validated board and decide the fence.
// On any failure everything is released and the lock is dropped.
@(private)
begin_decision :: proc(h: ^Handle, f: wd.Fence) -> (d: Decision, why: wd.Reason) {
	if lw := wbs.lock(h.board); lw != .None {return {}, board_reason(lw)}
	state, swhy := wbs.snapshot(h.board, h.allocator)
	if swhy != .None {
		wbs.unlock(h.board)
		return {}, board_reason(swhy)
	}
	device, inode := wbs.identity(h.board)
	assoc, awhy := wd.associate(&state, device, inode, f)
	if awhy != .None {
		wb.state_release(&state)
		wbs.unlock(h.board)
		return {}, awhy
	}
	d = Decision {
		state = state,
		assoc = assoc,
		id    = Binding_Id{device = device, inode = inode, nonce = state.handover.nonce},
	}
	return d, .None
}

@(private)
end_decision :: proc(h: ^Handle, d: ^Decision) {
	wb.state_release(&d.state)
	wbs.unlock(h.board)
	d^ = {}
}

@(private)
item_of :: proc(r: ^Row) -> Item {
	return Item{id = r.id, seq = r.seq, kind = r.kind, digest = r.digest, length = r.size, version = r.version}
}

// Roll back a write after a proven refusal. A failed rollback makes the
// outcome unknown and so Indeterminate.
@(private)
refuse :: proc(c: ^Conn, why: wd.Reason) -> wd.Reason {
	if exec(c.db, "ROLLBACK") != .None {
		c.in_txn = false
		return .Indeterminate
	}
	c.in_txn = false
	return why
}

record :: proc(h: ^Handle, req: Record_Request) -> (r: Record_Result) {
	sync.mutex_guard(&h.mutex)
	if len(req.payload) == 0 {
		r.reason = .Invalid
		return
	}
	if len(req.payload) > wd.MAX_PAYLOAD {
		r.reason = .Limit
		return
	}
	meta, mwhy := wd.meta_decode(req.meta, h.allocator)
	if mwhy != .None {
		r.reason = mwhy
		return
	}
	defer wd.meta_release(&meta, h.allocator)
	r.kind, r.checkpoint_failed = meta.kind, meta.checkpoint_failed
	r.digest = wd.sha256_of(req.payload)
	r.length = u64(len(req.payload))
	id := wd.record_id(req.fence, meta.kind, meta.canonical, r.digest, r.length)

	d, dwhy := begin_decision(h, req.fence)
	if dwhy != .None {
		r.reason = dwhy
		return
	}
	defer end_decision(h, &d)
	r.version = d.state.version
	if !wd.payload_matches(d.assoc, req.payload) {
		r.reason = .Invalid
		return
	}
	if req.expected_version != d.state.version {
		r.reason = .Stale
		return
	}

	conn, found, cwhy := open_conn(wbs_dir(h), d.id, .Write)
	if cwhy != .None || !found {
		r.reason = cwhy != .None ? cwhy : .IO
		return
	}
	candidate := Row {
		id      = id,
		fence   = req.fence,
		kind    = meta.kind,
		meta    = meta.canonical,
		digest  = r.digest,
		size    = r.length,
		payload = req.payload,
		version = d.state.version,
	}
	existing, has, ewhy := row_by_id(&conn, id, h.allocator)
	if ewhy != .None {
		r.reason = refuse(&conn, ewhy)
		close_conn(&conn)
		return
	}
	if has {
		defer row_release(&existing, h.allocator)
		if !row_valid(&existing, h.allocator) || !row_equal(&existing, &candidate) {
			r.reason = refuse(&conn, .Corrupt)
		} else {
			r.reason = refuse(&conn, .None)
			r.duplicate, r.seq, r.version = true, existing.seq, existing.version
		}
		r.has_id, r.id = true, id
		close_conn(&conn)
		return
	}
	count, cerr := scalar(conn.db, "SELECT count(*) FROM deliverables")
	if cerr != .None || count < 0 {
		r.reason = refuse(&conn, cerr != .None ? cerr : .Corrupt)
		close_conn(&conn)
		return
	}
	if count >= wd.MAX_ROWS {
		r.reason = refuse(&conn, .Limit)
		close_conn(&conn)
		return
	}
	step := 0
	cut :: proc(h: ^Handle, step: ^int) -> bool {
		step^ += 1
		return h.cut != 0 && h.cut == step^
	}
	if cut(h, &step) {
		r.reason = refuse(&conn, .IO)
		close_conn(&conn)
		return
	}
	if ins := insert_row(&conn, &candidate); ins != .None {
		r.reason = refuse(&conn, ins)
		close_conn(&conn)
		return
	}
	stored, sfound, swhy := row_by_id(&conn, id, h.allocator)
	if swhy != .None || !sfound {
		r.reason = refuse(&conn, swhy != .None ? swhy : .Corrupt)
		close_conn(&conn)
		return
	}
	stored_ok := row_valid(&stored, h.allocator) && row_equal(&stored, &candidate)
	stored_seq := stored.seq
	row_release(&stored, h.allocator)
	if !stored_ok {
		r.reason = refuse(&conn, .Corrupt)
		close_conn(&conn)
		return
	}
	if cut(h, &step) {
		r.reason = refuse(&conn, .IO)
		close_conn(&conn)
		return
	}
	r.has_id, r.id = true, id
	if h.cut == CUT_POINTS {
		// Lost acknowledgement without a commit. The result is unknown.
		_ = refuse(&conn, .None)
		close_conn(&conn)
		r.reason = .Indeterminate
		return
	}
	commit_err := exec(conn.db, "COMMIT")
	if commit_err == .None {conn.in_txn = false}
	close_conn(&conn)
	if commit_err != .None || h.cut == CUT_POINTS - 1 {
		// The commit may or may not be durable. Never claim a rollback.
		r.reason = .Indeterminate
		return
	}

	// Confirm by a fresh reopen of the database.
	again, afound, awhy := open_conn(wbs_dir(h), d.id, .Read)
	if awhy != .None || !afound {
		r.reason = .Indeterminate
		return
	}
	back, bfound, bwhy := row_by_id(&again, id, h.allocator)
	close_conn(&again)
	if bwhy != .None || !bfound {
		r.reason = .Indeterminate
		return
	}
	good := back.seq == stored_seq && row_valid(&back, h.allocator) && row_equal(&back, &candidate)
	row_release(&back, h.allocator)
	if !good {
		r.reason = .Indeterminate
		return
	}
	r.seq = stored_seq
	r.reason = .None
	return
}

@(private)
wbs_dir :: proc(h: ^Handle) -> i32 {
	return wbs.dir_fd(h.board)
}

@(private)
insert_row :: proc(c: ^Conn, r: ^Row) -> wd.Reason {
	stmt, perr := prepare(c.db, "INSERT INTO deliverables(seq, id, topic, task, revision, generation, attempt, delivery, accept, kind, meta, digest, size, payload, board_version) VALUES((SELECT COALESCE(MAX(seq), 0) + 1 FROM deliverables), ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)")
	if perr != .None {return perr}
	defer finish(stmt)
	id, digest := r.id, r.digest
	err := bind_bytes(stmt, 1, id[:])
	if err == .None {err = bind_fence(stmt, 2, r.fence)}
	if err == .None {err = bind_int(stmt, 9, u64(r.kind))}
	if err == .None {err = bind_bytes(stmt, 10, r.meta)}
	if err == .None {err = bind_bytes(stmt, 11, digest[:])}
	if err == .None {err = bind_int(stmt, 12, r.size)}
	if err == .None {err = bind_bytes(stmt, 13, r.payload)}
	if err == .None {err = bind_int(stmt, 14, r.version)}
	if err != .None {return err}
	if rc := sqlite3_step(stmt); rc != SQLITE_DONE {return rc_reason(rc)}
	return .None
}

// List the rows of one exactly confirmed parent in ascending commit order.
// Contents never appear. Missing storage is an empty page.
list :: proc(h: ^Handle, req: List_Request) -> (r: List_Result) {
	sync.mutex_guard(&h.mutex)
	limit := req.limit
	if limit < 1 || limit > wd.MAX_PAGE {
		r.reason = .Invalid
		return
	}
	d, dwhy := begin_decision(h, req.fence)
	if dwhy != .None {
		r.reason = dwhy
		return
	}
	defer end_decision(h, &d)
	r.version = d.state.version
	conn, found, cwhy := open_conn(wbs_dir(h), d.id, .Read)
	if cwhy != .None {
		r.reason = cwhy
		return
	}
	if !found {return}
	defer close_conn(&conn)
	high, herr := scalar(conn.db, "SELECT COALESCE(MAX(seq), 0) FROM deliverables")
	if herr != .None || high < 0 {
		r.reason = herr != .None ? herr : .Corrupt
		return
	}
	stmt, perr := prepare(conn.db, "SELECT " + SELECT_COLS + " FROM deliverables WHERE topic=?1 AND task=?2 AND revision=?3 AND generation=?4 AND attempt=?5 AND delivery=?6 AND accept=?7 AND seq>?8 ORDER BY seq ASC LIMIT ?9")
	if perr != .None {
		r.reason = perr
		return
	}
	defer finish(stmt)
	err := bind_fence(stmt, 1, req.fence)
	if err == .None {err = bind_int(stmt, 8, req.after)}
	if err == .None {err = bind_int(stmt, 9, u64(limit + 1))}
	if err != .None {
		r.reason = err
		return
	}
	items := make([dynamic]Item, 0, limit, h.allocator)
	last: u64 = req.after
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {break}
		if rc != SQLITE_ROW {
			delete(items)
			r.reason = rc_reason(rc)
			return
		}
		row, rwhy := read_row(stmt, h.allocator)
		if rwhy != .None {
			delete(items)
			r.reason = rwhy
			return
		}
		good := row.seq > last && row_valid(&row, h.allocator) && row.fence.topic == req.fence.topic
		item := item_of(&row)
		row_release(&row, h.allocator)
		if !good {
			delete(items)
			r.reason = .Corrupt
			return
		}
		if len(items) == limit {
			r.more = true
			continue
		}
		last = item.seq
		append(&items, item)
	}
	r.high = u64(high)
	r.items = items[:]
	return
}

// Check one exact record of one confirmed parent against the persisted bytes
// and the signed delivery. Only a requested export returns the bytes.
verify :: proc(h: ^Handle, req: Verify_Request) -> (r: Verify_Result) {
	sync.mutex_guard(&h.mutex)
	d, dwhy := begin_decision(h, req.fence)
	if dwhy != .None {
		r.reason = dwhy
		return
	}
	defer end_decision(h, &d)
	r.version = d.state.version
	conn, found, cwhy := open_conn(wbs_dir(h), d.id, .Read)
	if cwhy != .None {
		r.reason = cwhy
		return
	}
	if !found {
		r.reason = .Absent
		return
	}
	defer close_conn(&conn)
	row, rfound, rwhy := row_by_id(&conn, req.id, h.allocator)
	if rwhy != .None {
		r.reason = rwhy
		return
	}
	if !rfound || row.fence != req.fence {
		r.reason = .Absent
		return
	}
	defer row_release(&row, h.allocator)
	if !row_valid(&row, h.allocator) {
		r.reason = .Corrupt
		return
	}
	if !wd.payload_matches(d.assoc, row.payload) {
		r.reason = .Corrupt
		return
	}
	r.item = item_of(&row)
	if req.export {
		out, ok := clone_bytes(row.payload, h.allocator)
		if !ok {
			r.reason = .Out_Of_Memory
			return
		}
		r.payload = out
	}
	return
}
