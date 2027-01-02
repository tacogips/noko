#+build darwin
package memorystore

import memory ".."
import "core:mem"

// Resolve the delivery inside the write transaction. A found receipt keeps
// its strings in the caller buffers.
@(private)
query_receipt :: proc(c: ^Conn, delivery: string, scope_buf, key_buf: ^[128]u8) -> (r: memory.Receipt, err: Error) {
	stmt, perr := prepare(c.db, "SELECT scope, key, verb, version, parent, state, digest FROM revisions WHERE delivery=?1")
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, delivery); e != .None {
		return {}, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, .None
	}
	if rc != SQLITE_ROW {
		return {}, rc_error(rc)
	}
	scope, ok1 := col_name(stmt, 0, scope_buf)
	key, ok2 := col_name(stmt, 1, key_buf)
	verb, ok3 := col_int(stmt, 2)
	rev, ok4 := read_revision(stmt, 3)
	if !ok1 || !ok2 || !ok3 || !ok4 || verb < 0 || verb > 2 || !memory.valid_name(scope) || !memory.valid_name(key) {
		return {}, .Corrupt
	}
	return memory.Receipt{found = true, scope = scope, key = key, verb = memory.Verb(verb), rev = rev}, .None
}

// Insert the immutable blob or verify the existing one equals the value.
@(private)
publish_blob :: proc(c: ^Conn, digest: memory.Digest, value: []u8) -> Error {
	stmt, perr := prepare(c.db, "SELECT size, bytes FROM blobs WHERE digest=?1")
	if perr != .None {
		return perr
	}
	d := digest
	if e := bind_bytes(stmt, 1, d[:]); e != .None {
		finish(stmt)
		return e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		size, ok := col_int(stmt, 0)
		view, vok := col_blob_view(stmt, 1, memory.MAX_VALUE)
		same := ok && vok && size == i64(len(view)) && len(view) == len(value) && memory.digest_of(view) == digest
		if same {
			for b, i in view {
				if b != value[i] {
					same = false
					break
				}
			}
		}
		more := sqlite3_step(stmt)
		finish(stmt)
		// Equal digests with unequal bytes are never replaced.
		if !same || more != SQLITE_DONE {
			return .Corrupt
		}
		return .None
	}
	finish(stmt)
	if rc != SQLITE_DONE {
		return rc_error(rc)
	}
	ins, ierr := prepare(c.db, "INSERT INTO blobs(digest, size, bytes) VALUES(?1, ?2, ?3)")
	if ierr != .None {
		return ierr
	}
	defer finish(ins)
	if e := bind_bytes(ins, 1, d[:]); e != .None {
		return e
	}
	if e := bind_int(ins, 2, u64(len(value))); e != .None {
		return e
	}
	if e := bind_bytes(ins, 3, value); e != .None {
		return e
	}
	return step_done(ins)
}

@(private)
insert_revision :: proc(c: ^Conn, req: memory.Request, rev: memory.Revision) -> Error {
	stmt, perr := prepare(c.db, "INSERT INTO revisions(scope, key, version, parent, verb, delivery, state, digest) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, req.scope); e != .None {
		return e
	}
	if e := bind_text(stmt, 2, req.key); e != .None {
		return e
	}
	if e := bind_int(stmt, 3, rev.version); e != .None {
		return e
	}
	if e := bind_int(stmt, 4, rev.parent); e != .None {
		return e
	}
	if e := bind_int(stmt, 5, u64(req.verb)); e != .None {
		return e
	}
	if e := bind_text(stmt, 6, req.delivery); e != .None {
		return e
	}
	if e := bind_int(stmt, 7, u64(rev.state)); e != .None {
		return e
	}
	if rev.state == .Live {
		d := rev.digest
		if e := bind_bytes(stmt, 8, d[:]); e != .None {
			return e
		}
	}
	return step_done(stmt)
}

// One write statement must finish with DONE and no row.
@(private)
step_done :: proc(stmt: rawptr) -> Error {
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return .None
	}
	e := rc_error(rc)
	if e == .None {
		return .Io
	}
	return e
}

// Apply one put, update or delete. The store computes the value digest.
// replayed is true when an identical earlier delivery answered the call.
mutate :: proc(root: string, input: memory.Request, value: []u8) -> (rev: memory.Revision, replayed: bool, err: Error) {
	req := input
	if !memory.valid_name(req.scope) || !memory.valid_name(req.key) || !memory.valid_name(req.delivery) {
		return {}, false, .Invalid
	}
	if len(value) > memory.MAX_VALUE || req.expected > memory.MAX_VERSION {
		return {}, false, .Invalid
	}
	if req.verb == .Delete {
		if len(value) != 0 {
			return {}, false, .Invalid
		}
		req.digest = {}
	} else {
		req.digest = memory.digest_of(value)
	}
	open_mode := Mode.Write
	if req.verb == .Put {
		open_mode = .Init
	}
	c, oerr := open_conn(root, open_mode)
	if oerr != .None {
		return {}, false, oerr
	}
	defer close_conn(&c)

	scope_buf, key_buf: [128]u8
	receipt, rerr := query_receipt(&c, req.delivery, &scope_buf, &key_buf)
	if rerr != .None {
		return {}, false, rerr
	}
	head, herr := query_head(&c, req.scope, req.key)
	if herr != .None {
		return {}, false, herr
	}
	d := memory.decide(req, head, receipt)
	switch d.outcome {
	case .Conflict:
		return {}, false, .Conflict
	case .Overflow:
		return {}, false, .Resource
	case .Replay:
		if d.rev.state == .Live {
			if _, e := check_blob(&c, d.rev.digest, false, mem.nil_allocator()); e != .None {
				return {}, false, e
			}
		}
		return d.rev, true, .None
	case .Append:
	}
	pending := memory.stage(req, d)
	if d.rev.state == .Live {
		if e := publish_blob(&c, d.rev.digest, value); e != .None {
			return {}, false, e
		}
	}
	if e := fault(.After_Blob); e != .None {
		return {}, false, e
	}
	// Selection needs the staged pair and parent to still be the head.
	again, aerr := query_head(&c, req.scope, req.key)
	if aerr != .None {
		return {}, false, aerr
	}
	if !memory.select(pending, req.scope, req.key, again) {
		return {}, false, .Conflict
	}
	if e := insert_revision(&c, req, d.rev); e != .None {
		return {}, false, e
	}
	// Each installed feature observes the append in the same commit. The scoped
	// ledger advances its epoch and the retention index loses validity.
	if e := bump_epoch(&c, req.scope); e != .None {
		return {}, false, e
	}
	if has_retention(&c) {
		if e := note_append(&c); e != .None {
			return {}, false, e
		}
	}
	if e := fault(.After_Row); e != .None {
		return {}, false, e
	}
	if e := exec(c.db, "COMMIT"); e != .None {
		// The commit result is uncertain. Retry by the same delivery resolves it.
		if e == .Busy {
			return {}, false, .Busy
		}
		return {}, false, .Io
	}
	c.in_txn = false
	if e := fault(.After_Commit); e != .None {
		return {}, false, e
	}
	return d.rev, false, .None
}

// The live bytes of the head or of one version. version zero selects the head.
// A deleted head or version is Not_Found.
get :: proc(root, scope, key: string, version: u64, allocator := context.allocator) -> (value: []u8, err: Error) {
	if !memory.valid_name(scope) || !memory.valid_name(key) || version > memory.MAX_VERSION {
		return nil, .Invalid
	}
	c, oerr := open_conn(root, .Read)
	if oerr != .None {
		return nil, oerr
	}
	defer close_conn(&c)
	target := version
	if target == 0 {
		head, herr := query_head(&c, scope, key)
		if herr != .None {
			return nil, herr
		}
		if !head.exists {
			return nil, .Not_Found
		}
		target = head.version
	}
	rev, found, qerr := query_revision(&c, scope, key, target)
	if qerr != .None {
		return nil, qerr
	}
	if !found || rev.state != .Live {
		return nil, .Not_Found
	}
	return check_blob(&c, rev.digest, true, allocator)
}

// Newest first revisions strictly below before (zero means no bound). The
// page is verified in one snapshot before any row is returned.
history :: proc(root, scope, key: string, before: u64, limit: int, allocator := context.allocator) -> (rows: []memory.Revision, err: Error) {
	if !memory.valid_name(scope) || !memory.valid_name(key) || before > memory.MAX_VERSION || limit < 1 || limit > memory.MAX_LIMIT {
		return nil, .Invalid
	}
	c, oerr := open_conn(root, .Read)
	if oerr != .None {
		return nil, oerr
	}
	defer close_conn(&c)
	head, herr := query_head(&c, scope, key)
	if herr != .None {
		return nil, herr
	}
	if !head.exists {
		return nil, .Not_Found
	}
	high := memory.MAX_VERSION if before == 0 else before - 1
	expected := min(head.version, high)
	stmt, perr := prepare(c.db, "SELECT version, parent, state, digest FROM revisions WHERE scope=?1 AND key=?2 AND version<=?3 ORDER BY version DESC LIMIT ?4")
	if perr != .None {
		return nil, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return nil, e
	}
	if e := bind_text(stmt, 2, key); e != .None {
		return nil, e
	}
	if e := bind_int(stmt, 3, high); e != .None {
		return nil, e
	}
	if e := bind_int(stmt, 4, u64(limit)); e != .None {
		return nil, e
	}
	page: [memory.MAX_LIMIT]memory.Revision
	n := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			if n < limit && expected != 0 {
				return nil, .Corrupt
			}
			break
		}
		if rc != SQLITE_ROW {
			return nil, rc_error(rc)
		}
		rev, ok := read_revision(stmt, 0)
		if !ok || n >= limit || (n > 0 && rev.version >= page[n - 1].version) || rev.version > high || rev.version != expected {
			return nil, .Corrupt
		}
		// A live row needs its blob before any row is returned.
		if rev.state == .Live {
			if _, e := check_blob(&c, rev.digest, false, mem.nil_allocator()); e != .None {
				return nil, e
			}
		}
		page[n] = rev
		n += 1
		expected = rev.parent
	}
	out, aerr := make([]memory.Revision, n, allocator)
	if aerr != nil {
		return nil, .Resource
	}
	copy(out, page[:n])
	return out, .None
}

// Two revisions of one stream and whether their content is the same.
diff :: proc(root, scope, key: string, from, to: u64) -> (a, b: memory.Revision, same: bool, err: Error) {
	if !memory.valid_name(scope) || !memory.valid_name(key) || from < 1 || to < 1 || from > memory.MAX_VERSION || to > memory.MAX_VERSION {
		return {}, {}, false, .Invalid
	}
	c, oerr := open_conn(root, .Read)
	if oerr != .None {
		return {}, {}, false, oerr
	}
	defer close_conn(&c)
	ra, fa, ea := query_revision(&c, scope, key, from)
	if ea != .None {
		return {}, {}, false, ea
	}
	rb, fb, eb := query_revision(&c, scope, key, to)
	if eb != .None {
		return {}, {}, false, eb
	}
	if !fa || !fb {
		return {}, {}, false, .Not_Found
	}
	for r in ([2]memory.Revision{ra, rb}) {
		if r.state == .Live {
			if _, e := check_blob(&c, r.digest, false, mem.nil_allocator()); e != .None {
				return {}, {}, false, e
			}
		}
	}
	return ra, rb, memory.same_content(ra, rb), .None
}
