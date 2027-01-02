#+build darwin
package memorystore

// Scope bound transactional snapshots over the MEM1 version 2 schema.
//
// Every statement binds the requested scope. A snapshot stores references to
// committed revisions and never value bytes or database images. Restore
// appends ordinary revisions through the production history decision and
// advances the scope epoch once in the same commit. Nothing is purged here.
// Retention owns reclamation and shares these transactions and its counters.

import memory ".."
import "core:mem"
import "core:time"

// One snapshot header. The ID is copied so the header owns its bytes.
Header :: struct {
	id_buf:   [memory.MAX_NAME]u8,
	id_len:   u8,
	epoch:    u64,
	expires:  u64,
	count:    u64,
	manifest: memory.Digest,
}

// Borrowed from the header, valid while it lives.
header_id :: proc(h: ^Header) -> string {
	return string(h.id_buf[:h.id_len])
}

Restored :: struct {
	expected:  u64,
	committed: u64,
	changed:   u64,
}

when FAULTS {
	// A nonzero value replaces the wall clock. Exists only in fault builds.
	clock_override: i64
}

destroy_headers :: proc(h: []Header, allocator := context.allocator) {
	delete(h, allocator)
}

destroy_entries :: proc(e: []memory.Entry, allocator := context.allocator) {
	delete(e, allocator)
}

@(private)
wall_now :: proc() -> (u64, bool) {
	when FAULTS {
		if clock_override != 0 {
			return u64(clock_override), clock_override > 0
		}
	}
	secs := time.time_to_unix(time.now())
	if secs <= 0 {
		return 0, false
	}
	return u64(secs), true
}

@(private)
commit :: proc(c: ^Conn) -> Error {
	if e := exec(c.db, "COMMIT"); e != .None {
		// The commit result is uncertain. Retry by the same delivery resolves it.
		if e == .Busy {
			return .Busy
		}
		return .Io
	}
	c.in_txn = false
	return .None
}

// Marks an absent numeric parameter. It is above every bindable value.
@(private)
NO_ARG :: max(u64)

// One integer from a statement over the scope with optional parameters 2 and 3.
@(private)
query_u64 :: proc(c: ^Conn, sql: cstring, scope: string, arg: u64 = NO_ARG, text: string = "") -> (u64, Error) {
	stmt, perr := prepare(c.db, sql)
	if perr != .None {
		return 0, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return 0, e
	}
	if len(text) > 0 {
		if e := bind_text(stmt, 2, text); e != .None {
			return 0, e
		}
	}
	if arg != NO_ARG {
		if e := bind_int(stmt, 3, arg); e != .None {
			return 0, e
		}
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return 0, .None
	}
	if rc != SQLITE_ROW {
		return 0, rc_error(rc)
	}
	v, ok := col_int(stmt, 0)
	if !ok || v < 0 || sqlite3_step(stmt) != SQLITE_DONE {
		return 0, .Corrupt
	}
	return u64(v), .None
}

// The scope epoch. Without scoped tables it is the committed revision count.
@(private)
get_epoch :: proc(c: ^Conn, scope: string) -> (u64, Error) {
	if !has_scoped(c) {
		return query_u64(c, "SELECT count(*) FROM revisions WHERE scope=?1", scope)
	}
	return query_u64(c, "SELECT epoch FROM epochs WHERE scope=?1", scope)
}

// Ordinary successful writes advance their own scope once in the same
// transaction. Stores without scoped tables have no epoch ledger.
@(private)
bump_epoch :: proc(c: ^Conn, scope: string) -> Error {
	if !has_scoped(c) {
		return .None
	}
	cur, e := get_epoch(c, scope)
	if e != .None {
		return e
	}
	next, ok := memory.next_epoch(cur)
	if !ok {
		return .Resource
	}
	return write_epoch(c, scope, next)
}

@(private)
write_epoch :: proc(c: ^Conn, scope: string, epoch: u64) -> Error {
	stmt, perr := prepare(c.db, "INSERT INTO epochs(scope, epoch, floor) VALUES(?1, ?2, 0) ON CONFLICT(scope) DO UPDATE SET epoch=excluded.epoch")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return e
	}
	if e := bind_int(stmt, 2, epoch); e != .None {
		return e
	}
	return step_done(stmt)
}

@(private)
ensure_epoch :: proc(c: ^Conn, scope: string) -> Error {
	stmt, perr := prepare(c.db, "INSERT OR IGNORE INTO epochs(scope, epoch, floor) VALUES(?1, 0, 0)")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return e
	}
	return step_done(stmt)
}

// Trusted time for the scope. The persisted floor never moves backwards, so a
// clock rollback cannot revive an expired pin.
@(private)
observe_time :: proc(c: ^Conn, scope: string) -> (now: u64, err: Error) {
	wall, ok := wall_now()
	if !ok {
		return 0, .Io
	}
	now = wall
	if !has_scoped(c) {
		return now, .None
	}
	floor, e := query_u64(c, "SELECT floor FROM epochs WHERE scope=?1", scope)
	if e != .None {
		return 0, e
	}
	if floor > now {
		return floor, .None
	}
	stmt, perr := prepare(c.db, "UPDATE epochs SET floor=?2 WHERE scope=?1 AND floor<?2")
	if perr != .None {
		return 0, perr
	}
	defer finish(stmt)
	if e2 := bind_text(stmt, 1, scope); e2 != .None {
		return 0, e2
	}
	if e2 := bind_int(stmt, 2, now); e2 != .None {
		return 0, e2
	}
	return now, step_done(stmt)
}

// A statement over the scoped header table, whose name depends on the format.
@(private)
scoped_sql :: proc(c: ^Conn, scoped, combined: cstring) -> cstring {
	return combined if c.format == .Combined else scoped
}

// Every query counts violations, so any nonzero answer is corruption.
@(private, rodata)
RELATION_CHECKS := [?]cstring {
	"SELECT count(*) FROM pragma_foreign_key_check",
	// Every restore child names its own key, scope, record and canonical delivery.
	"SELECT count(*) FROM restore_children k JOIN revisions r ON r.delivery=k.delivery JOIN restores s ON s.rec=k.rec WHERE r.key<>k.key OR r.scope<>s.scope OR k.delivery<>'.r'||k.rec||'.'||k.idx",
	// Every internal delivery belongs to such a child.
	"SELECT count(*) FROM revisions r WHERE r.delivery GLOB '.*' AND NOT EXISTS (SELECT 1 FROM restore_children k WHERE k.delivery=r.delivery)",
	// Children are contiguous from zero and ordered by key.
	"SELECT count(*) FROM restores s WHERE s.children<>(SELECT count(*) FROM restore_children k WHERE k.rec=s.rec) OR EXISTS (SELECT 1 FROM restore_children k WHERE k.rec=s.rec AND k.idx>=s.children)",
	"SELECT count(*) FROM restore_children a JOIN restore_children b ON b.rec=a.rec AND b.idx=a.idx+1 WHERE b.key<=a.key",
	// Records are numbered from one up to the sequence.
	"SELECT count(*) FROM meta m WHERE m.value<>(SELECT count(*) FROM restores) OR m.value<>(SELECT COALESCE(max(rec),0) FROM restores)",
	// Restore records and restore receipts match both ways.
	"SELECT count(*) FROM restores s JOIN receipts p ON p.scope=s.scope AND p.delivery=s.delivery WHERE p.verb<>1 OR p.count<>s.children",
	"SELECT count(*) FROM receipts p WHERE p.verb=1 AND NOT EXISTS (SELECT 1 FROM restores s WHERE s.scope=p.scope AND s.delivery=p.delivery)",
	// The epoch counts ordinary revisions plus restores.
	"SELECT count(*) FROM epochs e WHERE e.epoch<>(SELECT count(*) FROM revisions r WHERE r.scope=e.scope AND r.delivery NOT GLOB '.*')+(SELECT count(*) FROM restores s WHERE s.scope=e.scope)",
	"SELECT count(*) FROM revisions r WHERE NOT EXISTS (SELECT 1 FROM epochs e WHERE e.scope=r.scope)",
}

// Dangling references and every checked relation of the scoped tables.
@(private)
check_relations :: proc(c: ^Conn) -> Error {
	for sql in RELATION_CHECKS {
		if e := require_none(c, sql); e != .None {
			return e
		}
	}
	// Every acknowledgement names a header, which is never purged.
	return require_none(c, scoped_sql(c, "SELECT count(*) FROM receipts p WHERE NOT EXISTS (SELECT 1 FROM snapshots h WHERE h.scope=p.scope AND h.id=p.id)", "SELECT count(*) FROM receipts p WHERE NOT EXISTS (SELECT 1 FROM scoped_snapshots h WHERE h.scope=p.scope AND h.id=p.id)"))
}

@(private)
require_none :: proc(c: ^Conn, sql: cstring) -> Error {
	n, e := scalar(c.db, sql)
	if e != .None {
		return e
	}
	return .None if n == 0 else .Corrupt
}

// Before any schema change validate contiguous legal histories, names,
// deliveries, referenced bytes and every record of the installed feature.
@(private)
check_existing :: proc(c: ^Conn) -> Error {
	// Internal restore deliveries exist only beside their scoped records.
	deliveries: cstring = "SELECT count(*) FROM revisions WHERE delivery GLOB '*[^A-Za-z0-9_-]*'"
	if has_scoped(c) {
		deliveries = "SELECT count(*) FROM revisions WHERE delivery GLOB '*[^A-Za-z0-9_-]*' AND delivery NOT GLOB '.r*'"
	}
	checks := [?]cstring {
		"SELECT count(*) FROM pragma_foreign_key_check",
		// Contiguous histories from version one.
		"SELECT count(*) FROM (SELECT 1 FROM revisions GROUP BY scope, key HAVING count(*)<>max(version) OR min(version)<>1)",
		// Legal parents and states for every verb.
		"SELECT count(*) FROM revisions r LEFT JOIN revisions p ON p.scope=r.scope AND p.key=r.key AND p.version=r.version-1 WHERE (r.verb=0 AND p.version IS NOT NULL AND p.state=1) OR (r.verb IN (1,2) AND (p.version IS NULL OR p.state=0))",
		// Public names only.
		"SELECT count(*) FROM revisions WHERE scope GLOB '*[^A-Za-z0-9_-]*' OR key GLOB '*[^A-Za-z0-9_-]*'",
		"SELECT count(*) FROM revisions r WHERE r.state=1 AND NOT EXISTS (SELECT 1 FROM blobs b WHERE b.digest=r.digest)",
		deliveries,
	}
	for sql in checks {
		if e := require_none(c, sql); e != .None {
			return e
		}
	}
	// Every referenced blob hashes to its digest.
	if e := check_referenced_blobs(c); e != .None {
		return e
	}
	if has_scoped(c) {
		if e := check_relations(c); e != .None {
			return e
		}
		if e := check_scoped_headers(c); e != .None {
			return e
		}
	}
	if has_retention(c) {
		return check_retention_records(c)
	}
	return .None
}

// Every scoped manifest, expired ones included, equals its members.
@(private)
check_scoped_headers :: proc(c: ^Conn) -> Error {
	stmt, perr := prepare(c.db, scoped_sql(c, "SELECT id, epoch, expires, count, manifest, scope FROM snapshots ORDER BY scope, id", "SELECT id, epoch, expires, count, manifest, scope FROM scoped_snapshots ORDER BY scope, id"))
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			return .None
		}
		if rc != SQLITE_ROW {
			return rc_error(rc)
		}
		h: Header
		sb: [128]u8
		scope, ok := col_name(stmt, 5, &sb)
		if !ok || !read_header(stmt, &h) {
			return .Corrupt
		}
		members, e := load_verified(c, scope, &h, context.allocator)
		if e != .None {
			return e
		}
		delete(members)
	}
}

@(private)
check_referenced_blobs :: proc(c: ^Conn) -> Error {
	seen, perr := prepare(c.db, "SELECT DISTINCT digest FROM revisions WHERE digest IS NOT NULL")
	if perr != .None {
		return perr
	}
	defer finish(seen)
	for {
		rc := sqlite3_step(seen)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return rc_error(rc)
		}
		view, ok := col_blob_view(seen, 0, 32)
		if !ok || len(view) != 32 {
			return .Corrupt
		}
		d: memory.Digest
		copy(d[:], view)
		if _, e := check_blob(c, d, false, mem.nil_allocator()); e != .None {
			return e
		}
	}
	return .None
}

// Add the scoped tables inside the open write transaction. Rows, receipts and
// retention records stay. The epoch of a scope is its committed revision count.
// A retention store takes the combined form in the same commit.
@(private)
install_scoped :: proc(c: ^Conn) -> Error {
	if has_scoped(c) {
		return .None
	}
	if e := check_existing(c); e != .None {
		return e
	}
	combined := has_retention(c)
	objects := COMBINED_OBJECTS[:] if combined else SCOPED_OBJECTS[:]
	for object in objects {
		if e := exec(c.db, object.sql); e != .None {
			return e
		}
	}
	seeds := [?]cstring {
		"INSERT INTO epochs(scope, epoch, floor) SELECT scope, count(*), 0 FROM revisions GROUP BY scope",
		"INSERT INTO meta(name, value) VALUES('restore_seq', 0)",
	}
	for sql in seeds {
		if e := exec(c.db, sql); e != .None {
			return e
		}
	}
	return finish_upgrade(c, .Combined if combined else .Scoped)
}

// Tag the new catalog and validate the complete target before publication.
@(private)
finish_upgrade :: proc(c: ^Conn, target: Format) -> Error {
	tag: cstring = "PRAGMA user_version=3" if target == .Combined else "PRAGMA user_version=2"
	if e := exec(c.db, tag); e != .None {
		return e
	}
	if e := validate(c, false); e != .None {
		return e
	}
	return .None if c.format == target else .Corrupt
}

// ---- stored records ----

@(private)
Ack :: struct {
	found:    bool,
	verb:     memory.Snap_Verb,
	id_buf:   [memory.MAX_NAME]u8,
	id_len:   int,
	expected: u64,
	expires:  u64,
	epoch:    u64,
	count:    u64,
	manifest: memory.Digest,
}

@(private)
query_ack :: proc(c: ^Conn, scope, delivery: string, ack: ^Ack) -> Error {
	stmt, perr := prepare(c.db, "SELECT verb, id, expected, expires, epoch, count, manifest FROM receipts WHERE scope=?1 AND delivery=?2")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return e
	}
	if e := bind_text(stmt, 2, delivery); e != .None {
		return e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return .None
	}
	if rc != SQLITE_ROW {
		return rc_error(rc)
	}
	verb, ok1 := col_int(stmt, 0)
	id, ok2 := col_name(stmt, 1, &ack.id_buf)
	expected, ok3 := col_int(stmt, 2)
	expires, ok4 := col_int(stmt, 3)
	epoch, ok5 := col_int(stmt, 4)
	count, ok6 := col_int(stmt, 5)
	view, ok7 := col_blob_view(stmt, 6, 32)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 || !ok7 || len(view) != 32 || verb < 0 || verb > 1 || !memory.valid_name(id) {
		return .Corrupt
	}
	ack.found = true
	ack.verb = memory.Snap_Verb(verb)
	ack.id_len = len(id)
	ack.expected, ack.expires, ack.epoch, ack.count = u64(expected), u64(expires), u64(epoch), u64(count)
	copy(ack.manifest[:], view)
	if sqlite3_step(stmt) != SQLITE_DONE {
		return .Corrupt
	}
	return .None
}

@(private)
ack_receipt :: proc(a: ^Ack) -> memory.Snap_Receipt {
	if !a.found {
		return {}
	}
	return memory.Snap_Receipt{found = true, verb = a.verb, id = string(a.id_buf[:a.id_len]), expected = a.expected, expires = a.expires}
}

@(private)
insert_ack :: proc(c: ^Conn, scope, delivery: string, verb: memory.Snap_Verb, id: string, expected, expires, epoch, count: u64, manifest: memory.Digest) -> Error {
	stmt, perr := prepare(c.db, "INSERT INTO receipts(scope, delivery, verb, id, expected, expires, epoch, count, manifest) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return e
	}
	if e := bind_text(stmt, 2, delivery); e != .None {
		return e
	}
	if e := bind_int(stmt, 3, u64(verb)); e != .None {
		return e
	}
	if e := bind_text(stmt, 4, id); e != .None {
		return e
	}
	nums := [?]u64{expected, expires, epoch, count}
	for n, i in nums {
		if e := bind_int(stmt, i32(5 + i), n); e != .None {
			return e
		}
	}
	m := manifest
	if e := bind_bytes(stmt, 9, m[:]); e != .None {
		return e
	}
	return step_done(stmt)
}

@(private)
read_header :: proc(stmt: rawptr, h: ^Header) -> bool {
	id, ok1 := col_name(stmt, 0, &h.id_buf)
	epoch, ok2 := col_int(stmt, 1)
	expires, ok3 := col_int(stmt, 2)
	count, ok4 := col_int(stmt, 3)
	view, ok5 := col_blob_view(stmt, 4, 32)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || len(view) != 32 || epoch < 0 || expires < 1 || count < 0 || count > memory.MAX_ENTRIES || !memory.valid_name(id) {
		return false
	}
	h.id_len = u8(len(id))
	h.epoch, h.expires, h.count = u64(epoch), u64(expires), u64(count)
	copy(h.manifest[:], view)
	return true
}

@(private)
query_header :: proc(c: ^Conn, scope, id: string) -> (h: Header, found: bool, err: Error) {
	stmt, perr := prepare(c.db, scoped_sql(c, "SELECT id, epoch, expires, count, manifest FROM snapshots WHERE scope=?1 AND id=?2", "SELECT id, epoch, expires, count, manifest FROM scoped_snapshots WHERE scope=?1 AND id=?2"))
	if perr != .None {
		return {}, false, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return {}, false, e
	}
	if e := bind_text(stmt, 2, id); e != .None {
		return {}, false, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, false, .None
	}
	if rc != SQLITE_ROW {
		return {}, false, rc_error(rc)
	}
	if !read_header(stmt, &h) || header_id(&h) != id || sqlite3_step(stmt) != SQLITE_DONE {
		return {}, false, .Corrupt
	}
	return h, true, .None
}

// Members of one snapshot joined to their source revisions, in key order.
// Every row is checked against its revision, blob and the header count.
@(private)
load_members :: proc(c: ^Conn, scope: string, h: ^Header, allocator: mem.Allocator) -> (out: []memory.Entry, err: Error) {
	stmt, perr := prepare(c.db, "SELECT m.key, r.version, r.parent, r.state, r.digest, m.version, m.state, m.digest FROM members m JOIN revisions r ON r.scope=m.scope AND r.key=m.key AND r.version=m.version WHERE m.scope=?1 AND m.id=?2 ORDER BY m.key LIMIT 1025")
	if perr != .None {
		return nil, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return nil, e
	}
	if e := bind_text(stmt, 2, header_id(h)); e != .None {
		return nil, e
	}
	tmp, aerr := make([]memory.Entry, memory.MAX_ENTRIES + 1, allocator)
	if aerr != nil {
		return nil, .Resource
	}
	defer delete(tmp, allocator)
	n := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return nil, rc_error(rc)
		}
		if n >= memory.MAX_ENTRIES {
			return nil, .Corrupt
		}
		kb: [128]u8
		key, okk := col_name(stmt, 0, &kb)
		rev, okr := read_revision(stmt, 1)
		mver, ok1 := col_int(stmt, 5)
		mstate, ok2 := col_int(stmt, 6)
		if !okk || !okr || !ok1 || !ok2 || u64(mver) != rev.version || mstate != i64(rev.state) {
			return nil, .Corrupt
		}
		if rev.state == .Live {
			view, vok := col_blob_view(stmt, 7, 32)
			if !vok || len(view) != 32 {
				return nil, .Corrupt
			}
			for b, i in view {
				if b != rev.digest[i] {
					return nil, .Corrupt
				}
			}
		} else if sqlite3_column_type(stmt, 7) != SQLITE_NULL {
			return nil, .Corrupt
		}
		e, mok := memory.make_entry(key, rev)
		if !mok {
			return nil, .Corrupt
		}
		tmp[n] = e
		n += 1
	}
	if u64(n) != h.count || !memory.sorted_entries(tmp[:n]) {
		return nil, .Corrupt
	}
	for i in 0 ..< n {
		if tmp[i].state == .Live {
			if _, e := check_blob(c, tmp[i].digest, false, mem.nil_allocator()); e != .None {
				return nil, e
			}
		}
	}
	res, rerr := make([]memory.Entry, n, allocator)
	if rerr != nil {
		return nil, .Resource
	}
	copy(res, tmp[:n])
	return res, .None
}

// Load a header and verify its manifest commitment against the members.
@(private)
load_verified :: proc(c: ^Conn, scope: string, h: ^Header, allocator: mem.Allocator) -> (members: []memory.Entry, err: Error) {
	members, err = load_members(c, scope, h, allocator)
	if err != .None {
		return nil, err
	}
	if memory.manifest_digest(scope, header_id(h), h.epoch, h.expires, members) != h.manifest {
		delete(members, allocator)
		return nil, .Corrupt
	}
	return members, .None
}

// All heads of the scope in key order including tombstones. The sum of live
// bytes is returned for the quota. Blobs are verified.
@(private)
load_heads :: proc(c: ^Conn, scope: string, allocator: mem.Allocator) -> (out: []memory.Entry, live_bytes: u64, err: Error) {
	stmt, perr := prepare(c.db, "SELECT r.key, r.version, r.parent, r.state, r.digest, COALESCE(b.size, 0) FROM revisions r LEFT JOIN blobs b ON b.digest=r.digest WHERE r.scope=?1 AND r.version=(SELECT max(version) FROM revisions WHERE scope=r.scope AND key=r.key) ORDER BY r.key LIMIT 1025")
	if perr != .None {
		return nil, 0, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return nil, 0, e
	}
	tmp, aerr := make([]memory.Entry, memory.MAX_ENTRIES + 1, allocator)
	if aerr != nil {
		return nil, 0, .Resource
	}
	defer delete(tmp, allocator)
	n := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return nil, 0, rc_error(rc)
		}
		if n >= memory.MAX_ENTRIES {
			// One row beyond the bound. Never truncate.
			return nil, 0, .Resource
		}
		kb: [128]u8
		key, okk := col_name(stmt, 0, &kb)
		rev, okr := read_revision(stmt, 1)
		size, oks := col_int(stmt, 5)
		if !okk || !okr || !oks || size < 0 || size > memory.MAX_VALUE {
			return nil, 0, .Corrupt
		}
		if u64(size) > memory.MAX_MAP_BYTES - live_bytes {
			return nil, 0, .Resource
		}
		live_bytes += u64(size)
		e, mok := memory.make_entry(key, rev)
		if !mok {
			return nil, 0, .Corrupt
		}
		tmp[n] = e
		n += 1
	}
	for i in 0 ..< n {
		if tmp[i].state == .Live {
			if _, e := check_blob(c, tmp[i].digest, false, mem.nil_allocator()); e != .None {
				return nil, 0, e
			}
		}
	}
	res, rerr := make([]memory.Entry, n, allocator)
	if rerr != nil {
		return nil, 0, .Resource
	}
	copy(res, tmp[:n])
	return res, live_bytes, .None
}

@(private)
insert_member :: proc(c: ^Conn, scope, id: string, e: ^memory.Entry) -> Error {
	stmt, perr := prepare(c.db, "INSERT INTO members(scope, id, key, version, state, digest) VALUES(?1, ?2, ?3, ?4, ?5, ?6)")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if x := bind_text(stmt, 1, scope); x != .None {
		return x
	}
	if x := bind_text(stmt, 2, id); x != .None {
		return x
	}
	if x := bind_text(stmt, 3, memory.entry_key(e)); x != .None {
		return x
	}
	if x := bind_int(stmt, 4, e.version); x != .None {
		return x
	}
	if x := bind_int(stmt, 5, u64(e.state)); x != .None {
		return x
	}
	if e.state == .Live {
		d := e.digest
		if x := bind_bytes(stmt, 6, d[:]); x != .None {
			return x
		}
	}
	return step_done(stmt)
}

@(private)
open_snapshot :: proc(root, scope: string, mode: Mode) -> (c: Conn, err: Error) {
	if !memory.valid_name(scope) {
		return {}, .Invalid
	}
	// A read-only probe also refuses any journal instead of recovering it.
	return open_conn(root, mode, mode == .Read_Only)
}

// ---- operations ----

// Capture the heads of one scope at the expected epoch. A new capture leaves
// the epoch and every head unchanged.
snapshot_capture :: proc(root, scope, id: string, expected: u64, delivery: string, expires_at: u64, allocator := context.allocator) -> (h: Header, err: Error) {
	if !memory.valid_name(id) || !memory.valid_name(delivery) || expected > memory.MAX_EPOCH || expires_at > memory.MAX_EPOCH {
		return {}, .Invalid
	}
	c, oerr := open_snapshot(root, scope, .Write)
	if oerr != .None {
		return {}, oerr
	}
	defer close_conn(&c)
	if e := install_scoped(&c); e != .None {
		return {}, e
	}
	if e := check_relations(&c); e != .None {
		return {}, e
	}
	if e := ensure_epoch(&c, scope); e != .None {
		return {}, e
	}
	now, terr := observe_time(&c, scope)
	if terr != .None {
		return {}, terr
	}
	ack: Ack
	if e := query_ack(&c, scope, delivery, &ack); e != .None {
		return {}, e
	}
	epoch, eerr := get_epoch(&c, scope)
	if eerr != .None {
		return {}, eerr
	}
	used, uerr := query_u64(&c, scoped_sql(&c, "SELECT count(*) FROM snapshots WHERE scope=?1 AND id=?2", "SELECT count(*) FROM scoped_snapshots WHERE scope=?1 AND id=?2"), scope, NO_ARG, id)
	if uerr != .None {
		return {}, uerr
	}
	req := memory.Snap_Request{verb = .Capture, id = id, expected = expected, expires = expires_at}
	switch memory.decide_snapshot(req, epoch, ack_receipt(&ack), used > 0) {
	case .Conflict:
		return {}, .Conflict
	case .Overflow:
		return {}, .Resource
	case .Replay:
		// The stored acknowledgement is independent of payload lifetime.
		h.id_len = u8(ack.id_len)
		copy(h.id_buf[:], ack.id_buf[:ack.id_len])
		h.epoch, h.expires, h.count, h.manifest = ack.epoch, ack.expires, ack.count, ack.manifest
		if e := commit(&c); e != .None {
			return {}, e
		}
		return h, .None
	case .Apply:
	}
	if !memory.valid_expiry(now, expires_at) {
		return {}, .Invalid
	}
	// Bounded quotas. Excess is rejected without eviction.
	receipts, e1 := query_u64(&c, "SELECT count(*) FROM receipts WHERE scope=?1", scope)
	active, e2 := query_u64(&c, scoped_sql(&c, "SELECT count(*) FROM snapshots WHERE scope=?1 AND expires>?3", "SELECT count(*) FROM scoped_snapshots WHERE scope=?1 AND expires>?3"), scope, now)
	pinned, e3 := query_u64(&c, scoped_sql(&c, "SELECT COALESCE(sum(b.size), 0) FROM members m JOIN snapshots s ON s.scope=m.scope AND s.id=m.id LEFT JOIN blobs b ON b.digest=m.digest WHERE m.scope=?1 AND s.expires>?3", "SELECT COALESCE(sum(b.size), 0) FROM members m JOIN scoped_snapshots s ON s.scope=m.scope AND s.id=m.id LEFT JOIN blobs b ON b.digest=m.digest WHERE m.scope=?1 AND s.expires>?3"), scope, now)
	if e1 != .None || e2 != .None || e3 != .None {
		return {}, e1 if e1 != .None else (e2 if e2 != .None else e3)
	}
	heads, live, herr := load_heads(&c, scope, allocator)
	if herr != .None {
		return {}, herr
	}
	defer delete(heads, allocator)
	if receipts >= memory.MAX_SNAP_RECEIPTS || active >= memory.MAX_ACTIVE || pinned > memory.MAX_PIN_BYTES || live > memory.MAX_PIN_BYTES - pinned {
		return {}, .Resource
	}
	h.id_len = u8(len(id))
	copy(h.id_buf[:], id)
	h.epoch, h.expires, h.count = epoch, expires_at, u64(len(heads))
	h.manifest = memory.manifest_digest(scope, id, epoch, expires_at, heads)
	if e := insert_header(&c, scope, &h); e != .None {
		return {}, e
	}
	for i in 0 ..< len(heads) {
		if e := insert_member(&c, scope, id, &heads[i]); e != .None {
			return {}, e
		}
	}
	if e := insert_ack(&c, scope, delivery, .Capture, id, expected, expires_at, epoch, h.count, h.manifest); e != .None {
		return {}, e
	}
	if has_retention(&c) {
		// New members are new roots, so earlier collection plans drift.
		if e := bump(&c, false); e != .None {
			return {}, e
		}
	}
	if e := fault(.After_Row); e != .None {
		return {}, e
	}
	if e := commit(&c); e != .None {
		return {}, e
	}
	if e := fault(.After_Commit); e != .None {
		return {}, e
	}
	return h, .None
}

@(private)
insert_header :: proc(c: ^Conn, scope: string, h: ^Header) -> Error {
	stmt, perr := prepare(c.db, scoped_sql(c, "INSERT INTO snapshots(scope, id, epoch, expires, count, manifest) VALUES(?1, ?2, ?3, ?4, ?5, ?6)", "INSERT INTO scoped_snapshots(scope, id, epoch, expires, count, manifest) VALUES(?1, ?2, ?3, ?4, ?5, ?6)"))
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return e
	}
	if e := bind_text(stmt, 2, header_id(h)); e != .None {
		return e
	}
	if e := bind_int(stmt, 3, h.epoch); e != .None {
		return e
	}
	if e := bind_int(stmt, 4, h.expires); e != .None {
		return e
	}
	if e := bind_int(stmt, 5, h.count); e != .None {
		return e
	}
	m := h.manifest
	if e := bind_bytes(stmt, 6, m[:]); e != .None {
		return e
	}
	return step_done(stmt)
}

// Replace a read-only probe by the writer. open_conn validates the format again.
@(private)
relock :: proc(c: ^Conn, root, scope: string) -> (err: Error) {
	close_conn(c)
	c^, err = open_snapshot(root, scope, .Write)
	return err
}

// The current epoch and the active headers after the cursor in ID order. Only a
// scope with pins takes the write lock, to persist the monotone time floor.
snapshot_list :: proc(root, scope, after: string, limit: int, allocator := context.allocator) -> (epoch: u64, rows: []Header, err: Error) {
	if (len(after) > 0 && !memory.valid_name(after)) || limit < 1 || limit > memory.MAX_LIMIT {
		return 0, nil, .Invalid
	}
	c, oerr := open_snapshot(root, scope, .Read_Only)
	if oerr != .None {
		return 0, nil, oerr
	}
	defer close_conn(&c)
	epoch, err = get_epoch(&c, scope)
	if err != .None {
		return 0, nil, err
	}
	pins: u64
	if has_scoped(&c) {
		if e := check_relations(&c); e != .None {
			return 0, nil, e
		}
		pins, err = query_u64(&c, scoped_sql(&c, "SELECT count(*) FROM snapshots WHERE scope=?1", "SELECT count(*) FROM scoped_snapshots WHERE scope=?1"), scope)
		if err != .None {
			return 0, nil, err
		}
	}
	if pins == 0 {
		// Without pins there is nothing to observe and a read never migrates.
		empty, _ := make([]Header, 0, allocator)
		return epoch, empty, .None
	}
	if e := relock(&c, root, scope); e != .None {
		return 0, nil, e
	}
	epoch, err = get_epoch(&c, scope)
	if err != .None {
		return 0, nil, err
	}
	if e := check_relations(&c); e != .None {
		return 0, nil, e
	}
	now, terr := observe_time(&c, scope)
	if terr != .None {
		return 0, nil, terr
	}
	sql := scoped_sql(&c, "SELECT id, epoch, expires, count, manifest FROM snapshots WHERE scope=?1 AND expires>?3 ORDER BY id LIMIT ?4", "SELECT id, epoch, expires, count, manifest FROM scoped_snapshots WHERE scope=?1 AND expires>?3 ORDER BY id LIMIT ?4")
	if len(after) > 0 {
		sql = scoped_sql(&c, "SELECT id, epoch, expires, count, manifest FROM snapshots WHERE scope=?1 AND id>?2 AND expires>?3 ORDER BY id LIMIT ?4", "SELECT id, epoch, expires, count, manifest FROM scoped_snapshots WHERE scope=?1 AND id>?2 AND expires>?3 ORDER BY id LIMIT ?4")
	}
	stmt, perr := prepare(c.db, sql)
	if perr != .None {
		return 0, nil, perr
	}
	page: [memory.MAX_LIMIT]Header
	n := 0
	{
		defer finish(stmt)
		if e := bind_text(stmt, 1, scope); e != .None {
			return 0, nil, e
		}
		if len(after) > 0 {
			if e := bind_text(stmt, 2, after); e != .None {
				return 0, nil, e
			}
		}
		if e := bind_int(stmt, 3, now); e != .None {
			return 0, nil, e
		}
		if e := bind_int(stmt, 4, u64(limit)); e != .None {
			return 0, nil, e
		}
		for {
			rc := sqlite3_step(stmt)
			if rc == SQLITE_DONE {
				break
			}
			if rc != SQLITE_ROW {
				return 0, nil, rc_error(rc)
			}
			if n >= limit || !read_header(stmt, &page[n]) {
				return 0, nil, .Corrupt
			}
			if n > 0 && header_id(&page[n - 1]) >= header_id(&page[n]) {
				return 0, nil, .Corrupt
			}
			n += 1
		}
	}
	for i in 0 ..< n {
		members, e := load_verified(&c, scope, &page[i], allocator)
		if e != .None {
			return 0, nil, e
		}
		delete(members, allocator)
	}
	out, aerr := make([]Header, n, allocator)
	if aerr != nil {
		return 0, nil, .Resource
	}
	copy(out, page[:n])
	if e := commit(&c); e != .None {
		delete(out, allocator)
		return 0, nil, e
	}
	return epoch, out, .None
}

// One active header and its verified members in key order. A missing, expired
// or foreign ID is Not_Found. The time floor commits before the denial.
snapshot_inspect :: proc(root, scope, id: string, allocator := context.allocator) -> (h: Header, members: []memory.Entry, err: Error) {
	if !memory.valid_name(id) {
		return {}, nil, .Invalid
	}
	// Probe without writing. A missing snapshot leaves the store untouched.
	c, oerr := open_snapshot(root, scope, .Read_Only)
	if oerr != .None {
		return {}, nil, oerr
	}
	defer close_conn(&c)
	if !has_scoped(&c) {
		return {}, nil, .Not_Found
	}
	if e := check_relations(&c); e != .None {
		return {}, nil, e
	}
	_, present, perr := query_header(&c, scope, id)
	if perr != .None {
		return {}, nil, perr
	}
	if !present {
		return {}, nil, .Not_Found
	}
	// The time floor needs the writer. Everything is checked again under it.
	if e := relock(&c, root, scope); e != .None {
		return {}, nil, e
	}
	if e := check_relations(&c); e != .None {
		return {}, nil, e
	}
	now, terr := observe_time(&c, scope)
	if terr != .None {
		return {}, nil, terr
	}
	found: bool
	h, found, err = query_header(&c, scope, id)
	if err != .None {
		return {}, nil, err
	}
	if !found {
		return {}, nil, .Not_Found
	}
	if !memory.active(now, h.expires) {
		if e := commit(&c); e != .None {
			return {}, nil, e
		}
		return {}, nil, .Not_Found
	}
	members, err = load_verified(&c, scope, &h, allocator)
	if err != .None {
		return {}, nil, err
	}
	if e := commit(&c); e != .None {
		delete(members, allocator)
		return {}, nil, e
	}
	return h, members, .None
}

// Whole scope restore at the expected epoch. Children are ordinary revisions
// appended through the production history decision. History is never rolled
// back and nothing is overwritten. One commit publishes children, the restore
// record, the receipt and epoch plus one.
snapshot_restore :: proc(root, scope, id: string, expected: u64, delivery: string, allocator := context.allocator) -> (res: Restored, err: Error) {
	if !memory.valid_name(id) || !memory.valid_name(delivery) || expected > memory.MAX_EPOCH {
		return {}, .Invalid
	}
	c, oerr := open_snapshot(root, scope, .Write)
	if oerr != .None {
		return {}, oerr
	}
	defer close_conn(&c)
	if !has_scoped(&c) {
		return {}, .Not_Found
	}
	if e := check_relations(&c); e != .None {
		return {}, e
	}
	now, terr := observe_time(&c, scope)
	if terr != .None {
		return {}, terr
	}
	ack: Ack
	if e := query_ack(&c, scope, delivery, &ack); e != .None {
		return {}, e
	}
	epoch, eerr := get_epoch(&c, scope)
	if eerr != .None {
		return {}, eerr
	}
	req := memory.Snap_Request{verb = .Restore, id = id, expected = expected}
	switch memory.decide_snapshot(req, epoch, ack_receipt(&ack), true) {
	case .Conflict:
		return {}, .Conflict
	case .Overflow:
		return {}, .Resource
	case .Replay:
		// Never reapply. The restore record must still exist with all children.
		n, e := query_u64(&c, "SELECT count(*) FROM restores s WHERE s.scope=?1 AND s.delivery=?2 AND s.children=?3", scope, ack.count, delivery)
		if e != .None {
			return {}, e
		}
		if n != 1 || ack.expected != expected {
			return {}, .Corrupt
		}
		if e2 := commit(&c); e2 != .None {
			return {}, e2
		}
		return Restored{expected = ack.expected, committed = ack.epoch, changed = ack.count}, .None
	case .Apply:
	}
	h, found, herr := query_header(&c, scope, id)
	if herr != .None {
		return {}, herr
	}
	if !found {
		return {}, .Not_Found
	}
	if !memory.active(now, h.expires) {
		if e := commit(&c); e != .None {
			return {}, e
		}
		return {}, .Not_Found
	}
	captured, merr := load_verified(&c, scope, &h, allocator)
	if merr != .None {
		return {}, merr
	}
	defer delete(captured, allocator)
	current, live, cerr := load_heads(&c, scope, allocator)
	if cerr != .None {
		return {}, cerr
	}
	defer delete(current, allocator)
	_ = live
	if memory.union_size(captured, current) > memory.MAX_ENTRIES {
		return {}, .Resource
	}
	receipts, rcerr := query_u64(&c, "SELECT count(*) FROM receipts WHERE scope=?1", scope)
	if rcerr != .None {
		return {}, rcerr
	}
	committed, nok := memory.next_epoch(epoch)
	seq, serr := scalar(c.db, "SELECT value FROM meta WHERE name='restore_seq'")
	if serr != .None {
		return {}, serr
	}
	if !nok || receipts >= memory.MAX_SNAP_RECEIPTS || u64(seq) >= memory.MAX_EPOCH {
		return {}, .Resource
	}
	record := u64(seq) + 1
	steps, sterr := make([]memory.Step, len(captured) + len(current), allocator)
	if sterr != nil {
		return {}, .Resource
	}
	defer delete(steps, allocator)
	n, pok := memory.plan_restore(captured, current, steps)
	if !pok {
		return {}, .Corrupt
	}
	if e := insert_ack(&c, scope, delivery, .Restore, id, expected, 0, committed, u64(n), memory.Digest{}); e != .None {
		return {}, e
	}
	if e := insert_restore(&c, record, scope, delivery, u64(n)); e != .None {
		return {}, e
	}
	for i in 0 ..< n {
		step := &steps[i]
		key := memory.entry_key(&step.entry)
		dbuf: [44]u8
		child := memory.child_delivery(&dbuf, record, u64(i))
		head := memory.Head{}
		if step.entry.version > 0 {
			head = memory.Head{exists = true, version = step.entry.version, state = .Live if step.verb != .Put else .Deleted}
		}
		r := memory.Request{scope = scope, key = key, delivery = child, verb = step.verb, expected = step.entry.version, digest = step.entry.digest}
		d := memory.decide(r, head, memory.Receipt{})
		if d.outcome != .Append {
			return {}, .Corrupt
		}
		if e := insert_revision(&c, r, d.rev); e != .None {
			return {}, e
		}
		if e := insert_child(&c, record, u64(i), key, child); e != .None {
			return {}, e
		}
		if e := fault(.After_Row); e != .None {
			return {}, e
		}
	}
	if e := write_epoch(&c, scope, committed); e != .None {
		return {}, e
	}
	if e := set_restore_seq(&c, record); e != .None {
		return {}, e
	}
	if has_retention(&c) {
		// A childless restore keeps the revision set, so the index stays valid.
		if e := bump(&c, n > 0); e != .None {
			return {}, e
		}
	}
	if e := commit(&c); e != .None {
		return {}, e
	}
	if e := fault(.After_Commit); e != .None {
		return {}, e
	}
	return Restored{expected = expected, committed = committed, changed = u64(n)}, .None
}

@(private)
insert_restore :: proc(c: ^Conn, record: u64, scope, delivery: string, children: u64) -> Error {
	stmt, perr := prepare(c.db, "INSERT INTO restores(rec, scope, delivery, children) VALUES(?1, ?2, ?3, ?4)")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_int(stmt, 1, record); e != .None {
		return e
	}
	if e := bind_text(stmt, 2, scope); e != .None {
		return e
	}
	if e := bind_text(stmt, 3, delivery); e != .None {
		return e
	}
	if e := bind_int(stmt, 4, children); e != .None {
		return e
	}
	return step_done(stmt)
}

@(private)
insert_child :: proc(c: ^Conn, record, index: u64, key, delivery: string) -> Error {
	stmt, perr := prepare(c.db, "INSERT INTO restore_children(rec, idx, key, delivery) VALUES(?1, ?2, ?3, ?4)")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_int(stmt, 1, record); e != .None {
		return e
	}
	if e := bind_int(stmt, 2, index); e != .None {
		return e
	}
	if e := bind_text(stmt, 3, key); e != .None {
		return e
	}
	if e := bind_text(stmt, 4, delivery); e != .None {
		return e
	}
	return step_done(stmt)
}

@(private)
set_restore_seq :: proc(c: ^Conn, record: u64) -> Error {
	stmt, perr := prepare(c.db, "UPDATE meta SET value=?1 WHERE name='restore_seq'")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_int(stmt, 1, record); e != .None {
		return e
	}
	return step_done(stmt)
}
