#+build darwin
package memorystore

// R5 retention on the same private Hako SQLite store: immutable scoped
// snapshots with pin and release, active staged outputs, a rebuildable head
// projection with a persisted watermark, and an explicit bounded collection
// of unreachable blob rows. Every operation is one transaction. No operation
// deletes a revision, receipt or manifest. Only gc --apply deletes, and only
// blob rows no root can reach. Decisions come from the pure package.

import memory ".."
import "core:mem"
import "core:sys/posix"
import "core:time"

SCHEMA_KEPT_SNAPSHOTS :: "CREATE TABLE snapshots (scope TEXT NOT NULL CHECK(length(scope) BETWEEN 1 AND 128), id TEXT NOT NULL CHECK(length(id) BETWEEN 1 AND 128), count INTEGER NOT NULL CHECK(count>=0), seal BLOB NOT NULL CHECK(length(seal)=32), pinned INTEGER NOT NULL CHECK(pinned IN (0,1)), PRIMARY KEY(scope,id)) STRICT"
SCHEMA_KEPT_MEMBERS :: "CREATE TABLE snapshot_members (scope TEXT NOT NULL, id TEXT NOT NULL, key TEXT NOT NULL CHECK(length(key) BETWEEN 1 AND 128), version INTEGER NOT NULL CHECK(version>0), state INTEGER NOT NULL CHECK(state IN (0,1)), digest BLOB REFERENCES blobs(digest), PRIMARY KEY(scope,id,key), FOREIGN KEY(scope,id) REFERENCES snapshots(scope,id), FOREIGN KEY(scope,key,version) REFERENCES revisions(scope,key,version), CHECK((state=1 AND digest IS NOT NULL AND length(digest)=32) OR (state=0 AND digest IS NULL))) STRICT"
SCHEMA_OUTPUTS :: "CREATE TABLE outputs (scope TEXT NOT NULL CHECK(length(scope) BETWEEN 1 AND 128), id TEXT NOT NULL CHECK(length(id) BETWEEN 1 AND 128), active INTEGER NOT NULL CHECK(active IN (0,1)), digest BLOB REFERENCES blobs(digest), PRIMARY KEY(scope,id), CHECK((active=1 AND digest IS NOT NULL AND length(digest)=32) OR (active=0 AND digest IS NULL))) STRICT"
SCHEMA_TIMES :: "CREATE TABLE blob_times (digest BLOB PRIMARY KEY REFERENCES blobs(digest), created INTEGER NOT NULL CHECK(created>=0)) STRICT"
SCHEMA_PROJECTION :: "CREATE TABLE projection (scope TEXT NOT NULL CHECK(length(scope) BETWEEN 1 AND 128), key TEXT NOT NULL CHECK(length(key) BETWEEN 1 AND 128), version INTEGER NOT NULL CHECK(version>0), state INTEGER NOT NULL CHECK(state IN (0,1)), digest BLOB, PRIMARY KEY(scope,key), CHECK((state=1 AND digest IS NOT NULL AND length(digest)=32) OR (state=0 AND digest IS NULL))) STRICT"
SCHEMA_RETENTION :: "CREATE TABLE retention (id INTEGER PRIMARY KEY CHECK(id=1), generation INTEGER NOT NULL CHECK(generation>=0), valid INTEGER NOT NULL CHECK(valid IN (0,1)), count INTEGER NOT NULL CHECK(count>=0), mark BLOB CHECK(mark IS NULL OR length(mark)=32), CHECK(valid=0 OR mark IS NOT NULL)) STRICT"
INDEX_REVISIONS :: "CREATE INDEX revisions_digest ON revisions(digest)"
INDEX_MEMBERS :: "CREATE INDEX members_digest ON snapshot_members(digest)"
INDEX_OUTPUTS :: "CREATE INDEX outputs_digest ON outputs(digest)"

// The exact additive inventory, listed in creation order.
@(private, rodata)
RETENTION_OBJECTS := [?]Object {
	{"table", "snapshots", "snapshots", SCHEMA_KEPT_SNAPSHOTS},
	{"table", "snapshot_members", "snapshot_members", SCHEMA_KEPT_MEMBERS},
	{"table", "outputs", "outputs", SCHEMA_OUTPUTS},
	{"table", "blob_times", "blob_times", SCHEMA_TIMES},
	{"table", "projection", "projection", SCHEMA_PROJECTION},
	{"table", "retention", "retention", SCHEMA_RETENTION},
	{"index", "revisions_digest", "revisions", INDEX_REVISIONS},
	{"index", "members_digest", "snapshot_members", INDEX_MEMBERS},
	{"index", "outputs_digest", "outputs", INDEX_OUTPUTS},
}

// Add the retention tables inside the open write transaction. A store that
// already has them is left as is. A scoped store takes the combined form: its
// header is renamed out of the way first and every row stays.
@(private)
upgrade :: proc(c: ^Conn) -> Error {
	if has_retention(c) {
		return .None
	}
	if e := check_existing(c); e != .None {
		return e
	}
	combined := has_scoped(c)
	if combined {
		if e := exec(c.db, "ALTER TABLE snapshots RENAME TO scoped_snapshots"); e != .None {
			return e
		}
		if e := exec(c.db, INDEX_SCOPED_MEMBERS); e != .None {
			return e
		}
	}
	for object in RETENTION_OBJECTS {
		if e := exec(c.db, object.sql); e != .None {
			return e
		}
	}
	if e := exec(c.db, "INSERT INTO retention(id, generation, valid, count, mark) VALUES(1, 0, 0, 0, NULL)"); e != .None {
		return e
	}
	return finish_upgrade(c, .Combined if combined else .Retention)
}

// Every retention record: each snapshot seal, each active output's bytes and
// the owner names.
@(private)
check_retention_records :: proc(c: ^Conn) -> Error {
	if e := require_none(c, "SELECT count(*) FROM outputs WHERE scope GLOB '*[^A-Za-z0-9_-]*' OR id GLOB '*[^A-Za-z0-9_-]*'"); e != .None {
		return e
	}
	outputs, oerr := prepare(c.db, "SELECT digest FROM outputs WHERE active=1")
	if oerr != .None {
		return oerr
	}
	defer finish(outputs)
	for {
		rc := sqlite3_step(outputs)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return rc_error(rc)
		}
		d, ok := col_digest(outputs, 0)
		if !ok {
			return .Corrupt
		}
		if _, e := check_blob(c, d, false, mem.nil_allocator()); e != .None {
			return e
		}
	}
	stmt, perr := prepare(c.db, "SELECT scope, id FROM snapshots ORDER BY scope, id")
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
		sb, ib: [128]u8
		scope, ok1 := col_name(stmt, 0, &sb)
		id, ok2 := col_name(stmt, 1, &ib)
		if !ok1 || !ok2 || !memory.valid_name(scope) || !memory.valid_name(id) {
			return .Corrupt
		}
		row, qerr := query_snapshot(c, scope, id)
		if qerr != .None {
			return qerr
		}
		if e := verify_snapshot(c, scope, id, row); e != .None {
			return e
		}
	}
}

// Sidecars are rollback journals only. A foreign, linked or wrongly owned
// sidecar is unsafe. A read-only caller also refuses any journal because it
// must not recover one.
@(private)
check_sidecars :: proc(dir: posix.FD, read_only: bool) -> Error {
	names := [3]cstring{"memory.sqlite-journal", "memory.sqlite-wal", "memory.sqlite-shm"}
	for name, i in names {
		st: posix.stat_t
		if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			if posix.errno() == .ENOENT {
				continue
			}
			return .Io
		}
		if i != 0 || sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
			return .Invalid
		}
		// Size is no proof a journal is cold. Any owned journal is Busy.
		if read_only {
			return .Busy
		}
	}
	return .None
}

@(private)
commit_txn :: proc(c: ^Conn) -> Error {
	if e := exec(c.db, "COMMIT"); e != .None {
		// The result is uncertain. The caller reopens and inspects committed state.
		if e == .Busy {
			return .Busy
		}
		return .Io
	}
	c.in_txn = false
	return .None
}

// Advance the durable generation, checked, and optionally clear index validity.
@(private)
bump :: proc(c: ^Conn, invalidate: bool) -> Error {
	g, gerr := scalar(c.db, "SELECT generation FROM retention WHERE id=1")
	if gerr != .None {
		return gerr
	}
	if g < 0 || g >= max(i64) {
		return .Resource
	}
	stmt, perr := prepare(c.db, "UPDATE retention SET generation=?1 WHERE id=1")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_int(stmt, 1, u64(g) + 1); e != .None {
		return e
	}
	if e := step_done(stmt); e != .None {
		return e
	}
	if invalidate {
		return exec(c.db, "UPDATE retention SET valid=0 WHERE id=1")
	}
	return .None
}

@(private)
note_append :: proc(c: ^Conn) -> Error {
	return bump(c, true)
}

// A checked UTC clock in whole seconds.
@(private)
now_unix :: proc() -> (i64, Error) {
	t := time.now()
	s := t._nsec / 1_000_000_000
	if s < 0 || s > i64(1) << 40 {
		return 0, .Io
	}
	return s, .None
}

@(private)
col_digest :: proc(stmt: rawptr, col: i32) -> (d: memory.Digest, ok: bool) {
	view, vok := col_blob_view(stmt, col, 32)
	if !vok || len(view) != 32 {
		return {}, false
	}
	copy(d[:], view)
	return d, true
}

@(private)
bind_digest :: proc(stmt: rawptr, index: i32, d: memory.Digest) -> Error {
	dd := d
	return bind_bytes(stmt, index, dd[:])
}

Snap_Row :: struct {
	exists: bool,
	count:  u64,
	seal:   memory.Digest,
	pinned: bool,
}

@(private)
query_snapshot :: proc(c: ^Conn, scope, id: string) -> (row: Snap_Row, err: Error) {
	stmt, perr := prepare(c.db, "SELECT count, seal, pinned FROM snapshots WHERE scope=?1 AND id=?2")
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return {}, e
	}
	if e := bind_text(stmt, 2, id); e != .None {
		return {}, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, .None
	}
	if rc != SQLITE_ROW {
		return {}, rc_error(rc)
	}
	count, ok1 := col_int(stmt, 0)
	seal, ok2 := col_digest(stmt, 1)
	pinned, ok3 := col_int(stmt, 2)
	if !ok1 || !ok2 || !ok3 || count < 0 || pinned < 0 || pinned > 1 || sqlite3_step(stmt) != SQLITE_DONE {
		return {}, .Corrupt
	}
	return Snap_Row{exists = true, count = u64(count), seal = seal, pinned = pinned == 1}, .None
}

// The members must equal the seal, link to exact revisions and resolve to
// verified blobs. A changed or corrupt manifest is never replaced.
@(private)
verify_snapshot :: proc(c: ^Conn, scope, id: string, row: Snap_Row) -> Error {
	cnt_stmt, cerr := prepare(c.db, "SELECT count(*) FROM snapshot_members WHERE scope=?1 AND id=?2")
	if cerr != .None {
		return cerr
	}
	if e := bind_text(cnt_stmt, 1, scope); e != .None {
		finish(cnt_stmt)
		return e
	}
	if e := bind_text(cnt_stmt, 2, id); e != .None {
		finish(cnt_stmt)
		return e
	}
	total: i64
	if rc := sqlite3_step(cnt_stmt); rc != SQLITE_ROW {
		finish(cnt_stmt)
		return rc_error(rc) if rc_error(rc) != .None else .Corrupt
	}
	total, _ = col_int(cnt_stmt, 0)
	finish(cnt_stmt)
	if total < 0 || u64(total) != row.count {
		return .Corrupt
	}
	stmt, perr := prepare(c.db, "SELECT m.key, m.version, m.state, m.digest, r.state, r.digest FROM snapshot_members m JOIN revisions r ON r.scope=m.scope AND r.key=m.key AND r.version=m.version WHERE m.scope=?1 AND m.id=?2 ORDER BY m.key")
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return e
	}
	if e := bind_text(stmt, 2, id); e != .None {
		return e
	}
	frame := memory.seal_start(scope, id, row.count)
	n: u64
	last: [128]u8
	last_len := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return rc_error(rc)
		}
		kbuf: [128]u8
		key, kok := col_name(stmt, 0, &kbuf)
		version, vok := col_int(stmt, 1)
		state, sok := col_int(stmt, 2)
		rstate, rok := col_int(stmt, 4)
		if !kok || !vok || !sok || !rok || version < 1 || state < 0 || state > 1 || rstate != state {
			return .Corrupt
		}
		if n > 0 && !(string(last[:last_len]) < key) {
			return .Corrupt
		}
		last_len = copy(last[:], key)
		m := memory.Member {
			key     = key,
			version = u64(version),
			state   = memory.State(state),
		}
		if m.state == .Live {
			d, dok := col_digest(stmt, 3)
			rd, rdok := col_digest(stmt, 5)
			if !dok || !rdok || d != rd {
				return .Corrupt
			}
			m.digest = d
			if _, e := check_blob(c, d, false, mem.nil_allocator()); e != .None {
				return e
			}
		} else if sqlite3_column_type(stmt, 3) != SQLITE_NULL || sqlite3_column_type(stmt, 5) != SQLITE_NULL {
			return .Corrupt
		}
		memory.seal_member(&frame, m)
		n += 1
	}
	if n != row.count || memory.frame_final(&frame) != row.seal {
		return .Corrupt
	}
	return .None
}

// Predicate of the current head of each key of one scope.
@(private)
HEADS_FROM :: "FROM revisions r WHERE r.scope=?1 AND r.version=(SELECT max(x.version) FROM revisions x WHERE x.scope=r.scope AND x.key=r.key)"

// Compute the capture seal of the current heads of one scope and verify blobs.
@(private)
capture_seal :: proc(c: ^Conn, scope, id: string) -> (count: u64, seal: memory.Digest, err: Error) {
	cs, cerr := prepare(c.db, "SELECT count(*) " + HEADS_FROM)
	if cerr != .None {
		return 0, {}, cerr
	}
	if e := bind_text(cs, 1, scope); e != .None {
		finish(cs)
		return 0, {}, e
	}
	if rc := sqlite3_step(cs); rc != SQLITE_ROW {
		finish(cs)
		return 0, {}, .Corrupt
	}
	n, ok := col_int(cs, 0)
	finish(cs)
	if !ok || n < 0 {
		return 0, {}, .Corrupt
	}
	stmt, perr := prepare(c.db, "SELECT r.key, r.version, r.version-1, r.state, r.digest " + HEADS_FROM + " ORDER BY r.key")
	if perr != .None {
		return 0, {}, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return 0, {}, e
	}
	frame := memory.seal_start(scope, id, u64(n))
	seen: i64
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return 0, {}, rc_error(rc)
		}
		kbuf: [128]u8
		key, kok := col_name(stmt, 0, &kbuf)
		rev, rok := read_revision(stmt, 1)
		if !kok || !rok {
			return 0, {}, .Corrupt
		}
		if rev.state == .Live {
			if _, e := check_blob(c, rev.digest, false, mem.nil_allocator()); e != .None {
				return 0, {}, e
			}
		}
		memory.seal_member(&frame, memory.Member{key = key, version = rev.version, state = rev.state, digest = rev.digest})
		seen += 1
	}
	if seen != n {
		return 0, {}, .Corrupt
	}
	return u64(n), memory.frame_final(&frame), .None
}

// Bind (scope, id) permanently to the sorted manifest of all heads of the scope.
// Returns the count and seal, and whether an identical capture already existed.
snapshot :: proc(root, scope, id: string) -> (count: u64, seal: memory.Digest, replayed: bool, err: Error) {
	if !memory.valid_name(scope) || !memory.valid_name(id) {
		return 0, {}, false, .Invalid
	}
	c, oerr := open_conn(root, .Write)
	if oerr != .None {
		return 0, {}, false, oerr
	}
	defer close_conn(&c)
	if e := upgrade(&c); e != .None {
		return 0, {}, false, e
	}
	existing, qerr := query_snapshot(&c, scope, id)
	if qerr != .None {
		return 0, {}, false, qerr
	}
	n, computed, serr := capture_seal(&c, scope, id)
	if serr != .None {
		return 0, {}, false, serr
	}
	switch memory.decide_capture(existing.exists, existing.seal, computed) {
	case .Conflict:
		return 0, {}, false, .Conflict
	case .Replay:
		if e := verify_snapshot(&c, scope, id, existing); e != .None {
			return 0, {}, false, e
		}
		if e := commit_txn(&c); e != .None {
			return 0, {}, false, e
		}
		return existing.count, existing.seal, true, .None
	case .Create:
	}
	ins, ierr := prepare(c.db, "INSERT INTO snapshots(scope, id, count, seal, pinned) VALUES(?1, ?2, ?3, ?4, 0)")
	if ierr != .None {
		return 0, {}, false, ierr
	}
	e1 := bind_text(ins, 1, scope)
	e2 := bind_text(ins, 2, id)
	e3 := bind_int(ins, 3, n)
	e4 := bind_digest(ins, 4, computed)
	if e1 != .None || e2 != .None || e3 != .None || e4 != .None {
		finish(ins)
		return 0, {}, false, .Invalid
	}
	serr2 := step_done(ins)
	finish(ins)
	if serr2 != .None {
		return 0, {}, false, serr2
	}
	mem_stmt, merr := prepare(c.db, "INSERT INTO snapshot_members(scope, id, key, version, state, digest) SELECT r.scope, ?2, r.key, r.version, r.state, r.digest " + HEADS_FROM)
	if merr != .None {
		return 0, {}, false, merr
	}
	b1 := bind_text(mem_stmt, 1, scope)
	b2 := bind_text(mem_stmt, 2, id)
	if b1 != .None || b2 != .None {
		finish(mem_stmt)
		return 0, {}, false, .Invalid
	}
	merr = step_done(mem_stmt)
	finish(mem_stmt)
	if merr != .None {
		return 0, {}, false, merr
	}
	if e := verify_snapshot(&c, scope, id, Snap_Row{exists = true, count = n, seal = computed}); e != .None {
		return 0, {}, false, e
	}
	if e := bump(&c, false); e != .None {
		return 0, {}, false, e
	}
	if e := fault(.After_Row); e != .None {
		return 0, {}, false, e
	}
	if e := commit_txn(&c); e != .None {
		return 0, {}, false, e
	}
	if e := fault(.After_Commit); e != .None {
		return 0, {}, false, e
	}
	return n, computed, false, .None
}

// The exact live bytes of one key of a verified snapshot.
snapshot_get :: proc(root, scope, id, key: string, allocator := context.allocator) -> (value: []u8, err: Error) {
	if !memory.valid_name(scope) || !memory.valid_name(id) || !memory.valid_name(key) {
		return nil, .Invalid
	}
	c, oerr := open_conn(root, .Read_Only, true)
	if oerr != .None {
		return nil, oerr
	}
	defer close_conn(&c)
	if !has_retention(&c) {
		return nil, .Not_Found
	}
	row, qerr := query_snapshot(&c, scope, id)
	if qerr != .None {
		return nil, qerr
	}
	if !row.exists {
		return nil, .Not_Found
	}
	if e := verify_snapshot(&c, scope, id, row); e != .None {
		return nil, e
	}
	stmt, perr := prepare(c.db, "SELECT state, digest FROM snapshot_members WHERE scope=?1 AND id=?2 AND key=?3")
	if perr != .None {
		return nil, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return nil, e
	}
	if e := bind_text(stmt, 2, id); e != .None {
		return nil, e
	}
	if e := bind_text(stmt, 3, key); e != .None {
		return nil, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return nil, .Not_Found
	}
	if rc != SQLITE_ROW {
		return nil, rc_error(rc)
	}
	state, sok := col_int(stmt, 0)
	if !sok || state < 0 || state > 1 {
		return nil, .Corrupt
	}
	if state == 0 {
		return nil, .Not_Found
	}
	d, dok := col_digest(stmt, 1)
	if !dok {
		return nil, .Corrupt
	}
	return check_blob(&c, d, true, allocator)
}

// Set or clear the durable pin of an existing snapshot. Idempotent.
set_pin :: proc(root, scope, id: string, pinned: bool) -> Error {
	if !memory.valid_name(scope) || !memory.valid_name(id) {
		return .Invalid
	}
	c, oerr := open_conn(root, .Write)
	if oerr != .None {
		return oerr
	}
	defer close_conn(&c)
	if !has_retention(&c) {
		return .Not_Found
	}
	row, qerr := query_snapshot(&c, scope, id)
	if qerr != .None {
		return qerr
	}
	if !row.exists {
		return .Not_Found
	}
	if e := verify_snapshot(&c, scope, id, row); e != .None {
		return e
	}
	if row.pinned == pinned {
		return .None
	}
	stmt, perr := prepare(c.db, "UPDATE snapshots SET pinned=?3 WHERE scope=?1 AND id=?2")
	if perr != .None {
		return perr
	}
	e1 := bind_text(stmt, 1, scope)
	e2 := bind_text(stmt, 2, id)
	e3 := bind_int(stmt, 3, 1 if pinned else 0)
	if e1 != .None || e2 != .None || e3 != .None {
		finish(stmt)
		return .Invalid
	}
	serr := step_done(stmt)
	finish(stmt)
	if serr != .None {
		return serr
	}
	if e := bump(&c, false); e != .None {
		return e
	}
	return commit_txn(&c)
}

@(private)
query_output :: proc(c: ^Conn, scope, id: string) -> (o: memory.Output, err: Error) {
	stmt, perr := prepare(c.db, "SELECT active, digest FROM outputs WHERE scope=?1 AND id=?2")
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	if e := bind_text(stmt, 1, scope); e != .None {
		return {}, e
	}
	if e := bind_text(stmt, 2, id); e != .None {
		return {}, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, .None
	}
	if rc != SQLITE_ROW {
		return {}, rc_error(rc)
	}
	active, ok := col_int(stmt, 0)
	if !ok || active < 0 || active > 1 {
		return {}, .Corrupt
	}
	if active == 0 {
		return memory.Output{state = .Released}, .None
	}
	d, dok := col_digest(stmt, 1)
	if !dok {
		return {}, .Corrupt
	}
	return memory.Output{state = .Active, digest = d}, .None
}

@(private)
blob_exists :: proc(c: ^Conn, d: memory.Digest) -> (bool, Error) {
	stmt, perr := prepare(c.db, "SELECT 1 FROM blobs WHERE digest=?1")
	if perr != .None {
		return false, perr
	}
	defer finish(stmt)
	if e := bind_digest(stmt, 1, d); e != .None {
		return false, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		return true, .None
	}
	if rc == SQLITE_DONE {
		return false, .None
	}
	return false, rc_error(rc)
}

// Publish the verified bytes and an active (scope, id, digest) root in one commit.
stage :: proc(root, scope, id: string, value: []u8) -> (digest: memory.Digest, err: Error) {
	if !memory.valid_name(scope) || !memory.valid_name(id) || len(value) > memory.MAX_VALUE {
		return {}, .Invalid
	}
	digest = memory.digest_of(value)
	c, oerr := open_conn(root, .Write)
	if oerr != .None {
		return {}, oerr
	}
	defer close_conn(&c)
	if e := upgrade(&c); e != .None {
		return {}, e
	}
	out, qerr := query_output(&c, scope, id)
	if qerr != .None {
		return {}, qerr
	}
	switch memory.decide_stage(out, digest) {
	case .Conflict:
		return {}, .Conflict
	case .Replay:
		if _, e := check_blob(&c, digest, false, mem.nil_allocator()); e != .None {
			return {}, e
		}
		if e := commit_txn(&c); e != .None {
			return {}, e
		}
		return digest, .None
	case .Publish:
	}
	existed, eerr := blob_exists(&c, digest)
	if eerr != .None {
		return {}, eerr
	}
	if e := publish_blob(&c, digest, value); e != .None {
		return {}, e
	}
	if e := fault(.After_Blob); e != .None {
		return {}, e
	}
	if !existed {
		now, terr := now_unix()
		if terr != .None {
			return {}, terr
		}
		ts, tperr := prepare(c.db, "INSERT INTO blob_times(digest, created) VALUES(?1, ?2)")
		if tperr != .None {
			return {}, tperr
		}
		e1 := bind_digest(ts, 1, digest)
		e2 := bind_int(ts, 2, u64(now))
		if e1 != .None || e2 != .None {
			finish(ts)
			return {}, .Invalid
		}
		terr2 := step_done(ts)
		finish(ts)
		if terr2 != .None {
			return {}, terr2
		}
	}
	os, oserr := prepare(c.db, "INSERT INTO outputs(scope, id, active, digest) VALUES(?1, ?2, 1, ?3)")
	if oserr != .None {
		return {}, oserr
	}
	o1 := bind_text(os, 1, scope)
	o2 := bind_text(os, 2, id)
	o3 := bind_digest(os, 3, digest)
	if o1 != .None || o2 != .None || o3 != .None {
		finish(os)
		return {}, .Invalid
	}
	oerr2 := step_done(os)
	finish(os)
	if oerr2 != .None {
		return {}, oerr2
	}
	if e := bump(&c, false); e != .None {
		return {}, e
	}
	if e := fault(.After_Row); e != .None {
		return {}, e
	}
	if e := commit_txn(&c); e != .None {
		return {}, e
	}
	if e := fault(.After_Commit); e != .None {
		return {}, e
	}
	return digest, .None
}

// End the active root of one output. The ID stays reserved. Idempotent.
release :: proc(root, scope, id: string) -> Error {
	if !memory.valid_name(scope) || !memory.valid_name(id) {
		return .Invalid
	}
	c, oerr := open_conn(root, .Write)
	if oerr != .None {
		return oerr
	}
	defer close_conn(&c)
	if !has_retention(&c) {
		return .Not_Found
	}
	out, qerr := query_output(&c, scope, id)
	if qerr != .None {
		return qerr
	}
	switch memory.decide_release(out) {
	case .Missing:
		return .Not_Found
	case .Replay:
		return .None
	case .End:
	}
	stmt, perr := prepare(c.db, "UPDATE outputs SET active=0, digest=NULL WHERE scope=?1 AND id=?2 AND active=1")
	if perr != .None {
		return perr
	}
	e1 := bind_text(stmt, 1, scope)
	e2 := bind_text(stmt, 2, id)
	if e1 != .None || e2 != .None {
		finish(stmt)
		return .Invalid
	}
	serr := step_done(stmt)
	finish(stmt)
	if serr != .None {
		return serr
	}
	if e := bump(&c, false); e != .None {
		return e
	}
	return commit_txn(&c)
}

// One pass over every committed revision in binary scope, key, version order.
// Build mode writes the head projection. Check mode compares it in both
// directions and collects one page of live keys of the requested scope.
@(private)
Scan_Mode :: enum u8 {
	Build,
	Check,
}

@(private)
Scan :: struct {
	mode:     Scan_Mode,
	ins_live: rawptr,
	ins_dead: rawptr,
	proj:     rawptr,
	scope:    string,
	after:    string,
	limit:    int,
	page:     []Key_Row,
	n:        int,
	mismatch: bool,
}

@(private)
emit_head :: proc(s: ^Scan, scope, key: string, rev: memory.Revision) -> Error {
	switch s.mode {
	case .Build:
		stmt := s.ins_live if rev.state == .Live else s.ins_dead
		_ = sqlite3_reset(stmt)
		if e := bind_text(stmt, 1, scope); e != .None {
			return e
		}
		if e := bind_text(stmt, 2, key); e != .None {
			return e
		}
		if e := bind_int(stmt, 3, rev.version); e != .None {
			return e
		}
		if e := bind_int(stmt, 4, u64(rev.state)); e != .None {
			return e
		}
		if rev.state == .Live {
			if e := bind_digest(stmt, 5, rev.digest); e != .None {
				return e
			}
		}
		return step_done(stmt)
	case .Check:
		if !s.mismatch {
			rc := sqlite3_step(s.proj)
			if rc != SQLITE_ROW {
				s.mismatch = true
			} else {
				sb, kb: [128]u8
				ps, ok1 := col_name(s.proj, 0, &sb)
				pk, ok2 := col_name(s.proj, 1, &kb)
				pv, ok3 := col_int(s.proj, 2)
				pst, ok4 := col_int(s.proj, 3)
				same := ok1 && ok2 && ok3 && ok4 && ps == scope && pk == key && u64(pv) == rev.version && pst == i64(rev.state)
				if same && rev.state == .Live {
					pd, dok := col_digest(s.proj, 4)
					same = dok && pd == rev.digest
				} else if same {
					same = sqlite3_column_type(s.proj, 4) == SQLITE_NULL
				}
				if !same {
					s.mismatch = true
				}
			}
		}
		if rev.state == .Live && scope == s.scope && s.n < s.limit && (len(s.after) == 0 || key > s.after) {
			row := &s.page[s.n]
			row.key_len = copy(row.key[:], key)
			row.version = rev.version
			row.digest = rev.digest
			s.n += 1
		}
	}
	return .None
}

// Verify every revision and blob while streaming. The mark is the revision
// count and the framed SHA-256 of every revision field including delivery.
@(private)
scan_revisions :: proc(c: ^Conn, s: ^Scan) -> (mark: memory.Mark, err: Error) {
	// Restore children are admitted only with matching records, checked here once.
	scoped := has_scoped(c)
	if scoped {
		if e := check_relations(c); e != .None {
			return {}, e
		}
	}
	stmt, perr := prepare(c.db, "SELECT scope, key, version, parent, state, digest, verb, delivery FROM revisions ORDER BY scope, key, version")
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	frame := memory.frame_start("noko.memory.revisions.v1")
	prev_scope, prev_key: [128]u8
	prev_scope_len, prev_key_len := 0, 0
	prev: memory.Revision
	have_prev := false
	count: u64
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return {}, rc_error(rc)
		}
		sb, kb, db: [128]u8
		scope, ok1 := col_name(stmt, 0, &sb)
		key, ok2 := col_name(stmt, 1, &kb)
		rev, ok3 := read_revision(stmt, 2)
		verb, ok4 := col_int(stmt, 6)
		delivery, ok5 := col_name(stmt, 7, &db)
		if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || verb < 0 || verb > 2 || !memory.valid_name(scope) || !memory.valid_name(key) {
			return {}, .Corrupt
		}
		if !memory.valid_name(delivery) {
			_, _, child := memory.parse_child_delivery(delivery)
			if !scoped || !child {
				return {}, .Corrupt
			}
		}
		same_stream :=have_prev && string(prev_scope[:prev_scope_len]) == scope && string(prev_key[:prev_key_len]) == key
		if same_stream {
			if rev.version != prev.version + 1 {
				return {}, .Corrupt
			}
		} else {
			if have_prev {
				if e := emit_head(s, string(prev_scope[:prev_scope_len]), string(prev_key[:prev_key_len]), prev); e != .None {
					return {}, e
				}
			}
			if rev.version != 1 {
				return {}, .Corrupt
			}
		}
		if rev.state == .Live {
			if _, e := check_blob(c, rev.digest, false, mem.nil_allocator()); e != .None {
				return {}, e
			}
		}
		memory.frame_text(&frame, scope)
		memory.frame_text(&frame, key)
		memory.frame_u64(&frame, rev.version)
		memory.frame_u64(&frame, rev.parent)
		memory.frame_u64(&frame, u64(verb))
		memory.frame_text(&frame, delivery)
		memory.frame_u64(&frame, u64(rev.state))
		memory.frame_digest(&frame, rev.digest)
		prev_scope_len = copy(prev_scope[:], scope)
		prev_key_len = copy(prev_key[:], key)
		prev = rev
		have_prev = true
		count += 1
	}
	if have_prev {
		if e := emit_head(s, string(prev_scope[:prev_scope_len]), string(prev_key[:prev_key_len]), prev); e != .None {
			return {}, e
		}
	}
	memory.frame_u64(&frame, count)
	return memory.Mark{count = count, digest = memory.frame_final(&frame)}, .None
}

// Replace the head projection and its watermark atomically. Rejection,
// interruption and rollback leave the previous committed state.
rebuild :: proc(root: string) -> (mark: memory.Mark, err: Error) {
	c, oerr := open_conn(root, .Write)
	if oerr != .None {
		return {}, oerr
	}
	defer close_conn(&c)
	if e := upgrade(&c); e != .None {
		return {}, e
	}
	if e := exec(c.db, "DELETE FROM projection"); e != .None {
		return {}, e
	}
	s := Scan{mode = .Build}
	live, e1 := prepare(c.db, "INSERT INTO projection(scope, key, version, state, digest) VALUES(?1, ?2, ?3, ?4, ?5)")
	if e1 != .None {
		return {}, e1
	}
	defer finish(live)
	dead, e2 := prepare(c.db, "INSERT INTO projection(scope, key, version, state) VALUES(?1, ?2, ?3, ?4)")
	if e2 != .None {
		return {}, e2
	}
	defer finish(dead)
	s.ins_live, s.ins_dead = live, dead
	m, serr := scan_revisions(&c, &s)
	if serr != .None {
		return {}, serr
	}
	upd, uerr := prepare(c.db, "UPDATE retention SET valid=1, count=?1, mark=?2 WHERE id=1")
	if uerr != .None {
		return {}, uerr
	}
	u1 := bind_int(upd, 1, m.count)
	u2 := bind_digest(upd, 2, m.digest)
	if u1 != .None || u2 != .None {
		finish(upd)
		return {}, .Invalid
	}
	uerr = step_done(upd)
	finish(upd)
	if uerr != .None {
		return {}, uerr
	}
	if e := fault(.After_Row); e != .None {
		return {}, e
	}
	if e := commit_txn(&c); e != .None {
		return {}, e
	}
	if e := fault(.After_Commit); e != .None {
		return {}, e
	}
	return m, .None
}

// One page of live keys in binary order, answered only from a fresh projection.
query :: proc(root, scope, after: string, limit: int, allocator := context.allocator) -> (rows: []Key_Row, err: Error) {
	if !memory.valid_name(scope) || (len(after) > 0 && !memory.valid_name(after)) || limit < 1 || limit > memory.MAX_LIMIT {
		return nil, .Invalid
	}
	c, oerr := open_conn(root, .Read_Only, true)
	if oerr != .None {
		return nil, oerr
	}
	defer close_conn(&c)
	if !has_retention(&c) {
		return nil, .Stale
	}
	ix_stmt, ierr := prepare(c.db, "SELECT valid, count, mark FROM retention WHERE id=1")
	if ierr != .None {
		return nil, ierr
	}
	if sqlite3_step(ix_stmt) != SQLITE_ROW {
		finish(ix_stmt)
		return nil, .Corrupt
	}
	valid, vok := col_int(ix_stmt, 0)
	count, cok := col_int(ix_stmt, 1)
	ix := memory.Index{}
	if sqlite3_column_type(ix_stmt, 2) != SQLITE_NULL {
		d, dok := col_digest(ix_stmt, 2)
		if !dok {
			finish(ix_stmt)
			return nil, .Corrupt
		}
		ix.present = true
		ix.mark.digest = d
	}
	finish(ix_stmt)
	if !vok || !cok || valid < 0 || valid > 1 || count < 0 {
		return nil, .Corrupt
	}
	ix.valid = valid == 1
	ix.mark.count = u64(count)
	proj, perr := prepare(c.db, "SELECT scope, key, version, state, digest FROM projection ORDER BY scope, key")
	if perr != .None {
		return nil, perr
	}
	defer finish(proj)
	page := make([]Key_Row, limit, allocator)
	if raw_data(page) == nil {
		return nil, .Resource
	}
	s := Scan {
		mode  = .Check,
		proj  = proj,
		scope = scope,
		after = after,
		limit = limit,
		page  = page,
	}
	computed, serr := scan_revisions(&c, &s)
	if serr != .None {
		delete(page, allocator)
		return nil, serr
	}
	// A longer projection holds rows no head explains.
	if !s.mismatch && sqlite3_step(proj) != SQLITE_DONE {
		s.mismatch = true
	}
	if !memory.fresh(ix, computed, !s.mismatch) {
		delete(page, allocator)
		return nil, .Stale
	}
	out, aerr := make([]Key_Row, s.n, allocator)
	if aerr != nil {
		delete(page, allocator)
		return nil, .Resource
	}
	copy(out, page[:s.n])
	delete(page, allocator)
	return out, .None
}

// Reachability. Each query asks whether one root kind references a digest in
// the primary scope or in any other scope. The primary scope is the smallest
// scope holding a revision of the digest. Bytes that only an output or a
// snapshot names have no primary scope, so all their roots belong to the others.
@(private)
Root_Query :: struct {
	root:    memory.Root,
	local:   cstring,
	others:  cstring,
}

@(private, rodata)
ROOT_QUERIES := [?]Root_Query {
	{
		.Head,
		"SELECT EXISTS(SELECT 1 FROM revisions r WHERE r.digest=?1 AND r.scope=?2 AND r.version=(SELECT max(x.version) FROM revisions x WHERE x.scope=r.scope AND x.key=r.key))",
		"SELECT EXISTS(SELECT 1 FROM revisions r WHERE r.digest=?1 AND r.scope<>?2 AND r.version=(SELECT max(x.version) FROM revisions x WHERE x.scope=r.scope AND x.key=r.key))",
	},
	{
		.Historical,
		"SELECT EXISTS(SELECT 1 FROM revisions r WHERE r.digest=?1 AND r.scope=?2 AND r.version<(SELECT max(x.version) FROM revisions x WHERE x.scope=r.scope AND x.key=r.key))",
		"SELECT EXISTS(SELECT 1 FROM revisions r WHERE r.digest=?1 AND r.scope<>?2 AND r.version<(SELECT max(x.version) FROM revisions x WHERE x.scope=r.scope AND x.key=r.key))",
	},
	{
		.Snapshot,
		"SELECT EXISTS(SELECT 1 FROM snapshot_members m JOIN snapshots s ON s.scope=m.scope AND s.id=m.id WHERE m.digest=?1 AND m.scope=?2 AND s.pinned=0)",
		"SELECT EXISTS(SELECT 1 FROM snapshot_members m JOIN snapshots s ON s.scope=m.scope AND s.id=m.id WHERE m.digest=?1 AND m.scope<>?2 AND s.pinned=0)",
	},
	{
		.Pinned,
		"SELECT EXISTS(SELECT 1 FROM snapshot_members m JOIN snapshots s ON s.scope=m.scope AND s.id=m.id WHERE m.digest=?1 AND m.scope=?2 AND s.pinned=1)",
		"SELECT EXISTS(SELECT 1 FROM snapshot_members m JOIN snapshots s ON s.scope=m.scope AND s.id=m.id WHERE m.digest=?1 AND m.scope<>?2 AND s.pinned=1)",
	},
	{
		.Active,
		"SELECT EXISTS(SELECT 1 FROM outputs WHERE digest=?1 AND active=1 AND scope=?2)",
		"SELECT EXISTS(SELECT 1 FROM outputs WHERE digest=?1 AND active=1 AND scope<>?2)",
	},
}

@(private)
exists_root :: proc(c: ^Conn, sql: cstring, d: memory.Digest, scope: string) -> (bool, Error) {
	stmt, perr := prepare(c.db, sql)
	if perr != .None {
		return false, perr
	}
	defer finish(stmt)
	if e := bind_digest(stmt, 1, d); e != .None {
		return false, e
	}
	if e := bind_text(stmt, 2, scope); e != .None {
		return false, e
	}
	if sqlite3_step(stmt) != SQLITE_ROW {
		return false, .Corrupt
	}
	v, ok := col_int(stmt, 0)
	if !ok {
		return false, .Corrupt
	}
	return v == 1, .None
}

// Collect everything known about one blob from every root table. A failed
// query leaves the evidence incomplete so the blob is kept.
@(private)
gather :: proc(c: ^Conn, d: memory.Digest) -> memory.Evidence {
	e := memory.Evidence {
		owned    = true,
		complete = true,
	}
	prim, perr := prepare(c.db, "SELECT min(scope) FROM revisions WHERE digest=?1")
	if perr != .None {
		e.complete = false
		return e
	}
	scope_buf: [128]u8
	primary := "-"
	if bind_digest(prim, 1, d) != .None || sqlite3_step(prim) != SQLITE_ROW {
		e.complete = false
	} else if sqlite3_column_type(prim, 0) != SQLITE_NULL {
		name, ok := col_name(prim, 0, &scope_buf)
		if ok {
			primary = name
		} else {
			e.owned = false
		}
	}
	finish(prim)
	if !e.complete {
		return e
	}
	// Referencing rows must name valid scopes, and manifests must have owners.
	bad, berr := prepare(c.db, "SELECT (SELECT count(*) FROM snapshot_members m WHERE m.digest=?1 AND (length(m.scope) NOT BETWEEN 1 AND 128 OR m.scope GLOB '*[^A-Za-z0-9_-]*' OR NOT EXISTS(SELECT 1 FROM snapshots s WHERE s.scope=m.scope AND s.id=m.id))) + (SELECT count(*) FROM revisions r WHERE r.digest=?1 AND r.scope GLOB '*[^A-Za-z0-9_-]*') + (SELECT count(*) FROM outputs o WHERE o.digest=?1 AND o.scope GLOB '*[^A-Za-z0-9_-]*')")
	if berr != .None {
		e.complete = false
		return e
	}
	if bind_digest(bad, 1, d) != .None || sqlite3_step(bad) != SQLITE_ROW {
		e.complete = false
	} else if n, ok := col_int(bad, 0); !ok || n != 0 {
		e.owned = false
	}
	finish(bad)
	for q in ROOT_QUERIES {
		add_root(c, &e, q, d, primary)
	}
	if has_scoped(c) {
		// Scoped members of every scope, expired ones included.
		add_root(c, &e, SCOPED_ROOT, d, primary)
		orphan, oerr := exists_root(c, "SELECT EXISTS(SELECT 1 FROM members m WHERE m.digest=?1 AND (m.scope GLOB ?2 OR NOT EXISTS(SELECT 1 FROM scoped_snapshots s WHERE s.scope=m.scope AND s.id=m.id)))", d, "*[^A-Za-z0-9_-]*")
		if oerr != .None {
			e.complete = false
		} else if orphan {
			e.owned = false
		}
	}
	return e
}

@(private, rodata)
SCOPED_ROOT := Root_Query {
	.Snapshot,
	"SELECT EXISTS(SELECT 1 FROM members WHERE digest=?1 AND scope=?2)",
	"SELECT EXISTS(SELECT 1 FROM members WHERE digest=?1 AND scope<>?2)",
}

@(private)
add_root :: proc(c: ^Conn, e: ^memory.Evidence, q: Root_Query, d: memory.Digest, primary: string) {
	local, e1 := exists_root(c, q.local, d, primary)
	other, e2 := exists_root(c, q.others, d, primary)
	if e1 != .None || e2 != .None {
		e.complete = false
		return
	}
	if local {
		e.local += {q.root}
	}
	if other {
		e.others += {q.root}
	}
}

@(private)
blob_time :: proc(c: ^Conn, d: memory.Digest) -> (t: i64, present: bool, err: Error) {
	stmt, perr := prepare(c.db, "SELECT created FROM blob_times WHERE digest=?1")
	if perr != .None {
		return 0, false, perr
	}
	defer finish(stmt)
	if e := bind_digest(stmt, 1, d); e != .None {
		return 0, false, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return 0, false, .None
	}
	if rc != SQLITE_ROW {
		return 0, false, rc_error(rc)
	}
	v, ok := col_int(stmt, 0)
	if !ok || v < 0 {
		return 0, false, .Corrupt
	}
	return v, true, .None
}

@(private)
roots_bits :: proc(r: memory.Roots) -> u64 {
	return u64(transmute(u8)r)
}

// Scan at most limit blob rows after the cursor. The token binds the store
// identity, generation, cursor, limit, every scanned fact and decision.
@(private)
plan_scan :: proc(c: ^Conn, after: memory.Digest, has_after: bool, limit: int, allocator: mem.Allocator) -> (plan: Gc_Plan, err: Error) {
	// A combined store plans only with every record of both features intact.
	if has_scoped(c) {
		if e := check_relations(c); e != .None {
			return {}, e
		}
		if e := check_scoped_headers(c); e != .None {
			return {}, e
		}
		if e := check_retention_records(c); e != .None {
			return {}, e
		}
	}
	gen, gerr := scalar(c.db, "SELECT generation FROM retention WHERE id=1")
	if gerr != .None {
		return {}, gerr
	}
	now, nerr := now_unix()
	if nerr != .None {
		return {}, nerr
	}
	frame := memory.frame_start("noko.memory.gc.v1")
	memory.frame_u64(&frame, u64(c.id.device))
	memory.frame_u64(&frame, c.id.inode)
	memory.frame_u64(&frame, u64(gen))
	memory.frame_u64(&frame, 1 if has_after else 0)
	memory.frame_digest(&frame, after if has_after else memory.Digest{})
	memory.frame_u64(&frame, u64(limit))
	stmt, perr := prepare(c.db, "SELECT digest, size, bytes FROM blobs WHERE digest>?1 ORDER BY digest LIMIT ?2")
	if perr != .None {
		return {}, perr
	}
	defer finish(stmt)
	if has_after {
		if e := bind_digest(stmt, 1, after); e != .None {
			return {}, e
		}
	} else if e := bind_bytes(stmt, 1, nil); e != .None {
		return {}, e
	}
	if e := bind_int(stmt, 2, u64(limit)); e != .None {
		return {}, e
	}
	cands := make([]memory.Digest, limit, allocator)
	if raw_data(cands) == nil {
		return {}, .Resource
	}
	defer delete(cands, allocator)
	ncand := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			return {}, rc_error(rc)
		}
		d, dok := col_digest(stmt, 0)
		size, sok := col_int(stmt, 1)
		view, vok := col_blob_view(stmt, 2, memory.MAX_VALUE)
		if !dok {
			return {}, .Corrupt
		}
		verified := sok && vok && size == i64(len(view)) && memory.digest_of(view) == d
		content := memory.digest_of(view) if vok else memory.Digest{}
		plan.checked += u64(len(view))
		ev := gather(c, d)
		ev.verified = verified
		// Pending bytes live only inside a writer transaction that the writer lock excludes.
		t, present, terr := blob_time(c, d)
		if terr != .None {
			ev.complete = false
		}
		ev.dated = terr == .None && present && t <= now
		cand := memory.collectable(ev)
		memory.frame_digest(&frame, d)
		memory.frame_u64(&frame, u64(size))
		memory.frame_u64(&frame, 1 if present else 0)
		memory.frame_u64(&frame, u64(t))
		memory.frame_digest(&frame, content)
		memory.frame_u64(&frame, roots_bits(ev.local))
		memory.frame_u64(&frame, roots_bits(ev.others))
		if has_scoped(c) {
			// Scoped and retention members share a root kind, so bind the table too.
			scoped, serr := exists_root(c, "SELECT EXISTS(SELECT 1 FROM members WHERE digest=?1 AND scope<>?2)", d, "-")
			if serr != .None {
				return {}, serr
			}
			memory.frame_u64(&frame, 1 if scoped else 0)
		}
		memory.frame_u64(&frame, (1 if ev.verified else 0) | (2 if ev.owned else 0) | (4 if ev.complete else 0) | (8 if cand else 0))
		if cand {
			cands[ncand] = d
			ncand += 1
		}
		plan.last = d
		plan.scanned += 1
	}
	memory.frame_u64(&frame, u64(ncand))
	for i in 0 ..< ncand {
		memory.frame_digest(&frame, cands[i])
	}
	plan.token = memory.frame_final(&frame)
	out, aerr := make([]memory.Digest, ncand, allocator)
	if aerr != nil {
		return {}, .Resource
	}
	copy(out, cands[:ncand])
	plan.candidates = out
	return plan, .None
}

// Dry run. Read-only open, no file or table created, no journal recovered.
gc_dry_run :: proc(root: string, after: memory.Digest, has_after: bool, limit: int, allocator := context.allocator) -> (plan: Gc_Plan, err: Error) {
	if limit < 1 || limit > memory.MAX_LIMIT {
		return {}, .Invalid
	}
	c, oerr := open_conn(root, .Read_Only, true)
	if oerr != .None {
		return {}, oerr
	}
	defer close_conn(&c)
	if !has_retention(&c) {
		return {}, .Not_Found
	}
	return plan_scan(&c, after, has_after, limit, allocator)
}

// Delete exactly the admitted candidates. The writer lock is taken first, the
// plan is recomputed and must equal the token, every candidate is checked
// again immediately before its guarded delete, and any drift aborts the batch.
gc_apply :: proc(root: string, token: memory.Digest, after: memory.Digest, has_after: bool, limit: int, allocator := context.allocator) -> (plan: Gc_Plan, err: Error) {
	if limit < 1 || limit > memory.MAX_LIMIT {
		return {}, .Invalid
	}
	c, oerr := open_conn(root, .Write, true)
	if oerr != .None {
		return {}, oerr
	}
	defer close_conn(&c)
	if !has_retention(&c) {
		return {}, .Not_Found
	}
	p, perr := plan_scan(&c, after, has_after, limit, allocator)
	if perr != .None {
		return {}, perr
	}
	if !memory.admit(token, p.token) {
		destroy_plan(p, allocator)
		return {}, .Conflict
	}
	for d, i in p.candidates {
		ev := gather(&c, d)
		if _, ve := check_blob(&c, d, false, mem.nil_allocator()); ve != .None {
			destroy_plan(p, allocator)
			return {}, .Conflict
		}
		ev.verified = true
		now, nerr := now_unix()
		t, present, terr := blob_time(&c, d)
		ev.dated = nerr == .None && terr == .None && present && t <= now
		if !memory.collectable(ev) {
			destroy_plan(p, allocator)
			return {}, .Conflict
		}
		if e := delete_blob(&c, d); e != .None {
			destroy_plan(p, allocator)
			return {}, e
		}
		if i == 0 {
			if e := fault(.After_Delete); e != .None {
				destroy_plan(p, allocator)
				return {}, e
			}
		}
		p.deleted += 1
	}
	if p.deleted > 0 {
		if e := bump(&c, false); e != .None {
			destroy_plan(p, allocator)
			return {}, e
		}
	}
	if e := commit_txn(&c); e != .None {
		destroy_plan(p, allocator)
		return {}, e
	}
	if e := fault(.After_Commit); e != .None {
		destroy_plan(p, allocator)
		return {}, e
	}
	return p, .None
}

@(private)
GUARDED_DELETE :: "DELETE FROM blobs WHERE digest=?1 AND NOT EXISTS(SELECT 1 FROM revisions WHERE digest=?1) AND NOT EXISTS(SELECT 1 FROM snapshot_members WHERE digest=?1) AND NOT EXISTS(SELECT 1 FROM outputs WHERE digest=?1)"
@(private)
GUARDED_DELETE_SCOPED :: GUARDED_DELETE + " AND NOT EXISTS(SELECT 1 FROM members WHERE digest=?1)"

// Guarded delete of one blob row and its time record. One row must change.
@(private)
delete_blob :: proc(c: ^Conn, d: memory.Digest) -> Error {
	t, terr := prepare(c.db, "DELETE FROM blob_times WHERE digest=?1")
	if terr != .None {
		return terr
	}
	if e := bind_digest(t, 1, d); e != .None {
		finish(t)
		return e
	}
	terr = step_done(t)
	finish(t)
	if terr != .None {
		return terr
	}
	// Both member tables guard the row wherever they exist.
	guard: cstring = GUARDED_DELETE
	if has_scoped(c) {
		guard = GUARDED_DELETE_SCOPED
	}
	stmt, perr := prepare(c.db, guard)
	if perr != .None {
		return perr
	}
	defer finish(stmt)
	if e := bind_digest(stmt, 1, d); e != .None {
		return e
	}
	if e := step_done(stmt); e != .None {
		return e
	}
	if sqlite3_changes(c.db) != 1 {
		return .Conflict
	}
	return .None
}
