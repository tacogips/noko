#+build darwin
package eventhistory

// Reply summaries from the historical workflow_inbound_receipt_state table
// through Hako's pinned SQLite. A rollback-journal database is opened
// read-only under SQLite's own locks. A checkpointed write-ahead database is
// copied into memory, because opening it in place would create sidecars.

import "base:runtime"
import "core:unicode/utf8"
import policy "policy"

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"

@(private)
foreign sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
	sqlite3_deserialize :: proc "c" (db: rawptr, schema: cstring, data: [^]u8, size, capacity: i64, flags: u32) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_TEXT :: 3
@(private)
SQLITE_NULL :: 5
@(private)
OPEN_READONLY :: 0x1
@(private)
OPEN_READWRITE :: 0x2
@(private)
OPEN_CREATE :: 0x4
@(private)
OPEN_NOFOLLOW :: 0x01000000
@(private)
DESERIALIZE_READONLY :: 4
@(private)
LIMIT_LENGTH :: 0
@(private)
LENGTH_LIMIT :: 1 << 20
@(private)
BUSY_MS :: 1000

@(private)
sql_error :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
	case 1: return .Schema // SQLITE_ERROR: missing table or column
	case 5, 6: return .Busy
	case 7, 13, 18: return .Resource
	case 8: return .Unsupported_Journal // SQLITE_READONLY, including a hot journal
	case 11, 26: return .Corrupt
	}
	return .Io
}

@(private)
prepare :: proc(db: rawptr, sql: cstring) -> (stmt: rawptr, err: Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {
		_ = sqlite3_finalize(stmt)
		return nil, sql_error(rc)
	}
	return stmt, .None
}

@(private)
execute :: proc(db: rawptr, sql: cstring) -> Error {
	stmt := prepare(db, sql) or_return
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			return .None
		}
		if rc != SQLITE_ROW {
			return sql_error(rc)
		}
	}
}

// Exactly one ordinary table of this name. Views and virtual tables are refused.
@(private)
check_schema :: proc(db: rawptr) -> Error {
	stmt := prepare(
		db,
		"SELECT count(*), sum(type='table' AND substr(sql,1,13)='CREATE TABLE ') FROM sqlite_master WHERE name='workflow_inbound_receipt_state' COLLATE NOCASE",
	) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		return sql_error(rc)
	}
	if sqlite3_column_int64(stmt, 0) != 1 || sqlite3_column_int64(stmt, 1) != 1 {
		return .Schema
	}
	rc = sqlite3_step(stmt)
	return rc == SQLITE_DONE ? .None : sql_error(rc)
}

// A view of the current row's UTF-8 text, valid until the next step.
@(private)
column_string :: proc(stmt: rawptr, col: i32) -> (string, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return "", false
	}
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n < 0 || n > LENGTH_LIMIT {
		return "", false
	}
	text := string((([^]u8)(data))[:n])
	return text, utf8.valid_string(text)
}

@(private)
render_nullable :: proc(out: ^[dynamic]u8, stmt: rawptr, col: i32) -> (Error) {
	switch sqlite3_column_type(stmt, col) {
	case SQLITE_NULL:
		return put(out, "null") ? .None : .Resource
	case SQLITE_INTEGER:
		return render_int(out, sqlite3_column_int64(stmt, col)) ? .None : .Resource
	}
	return .Invalid_Value
}

// Columns: receipt, session_id, outcome, created_at, delivered_at,
// terminal_at, rowid. Output keys are emitted in sorted order.
@(private)
render_reply :: proc(out: ^[dynamic]u8, stmt: rawptr) -> Error {
	if sqlite3_column_type(stmt, 3) != SQLITE_INTEGER {
		return .Invalid_Value
	}
	if !put(out, `{"created_at":`) || !render_int(out, sqlite3_column_int64(stmt, 3)) || !put(out, `,"delivered_at":`) {
		return .Resource
	}
	render_nullable(out, stmt, 4) or_return
	receipt, receipt_ok := column_string(stmt, 0)
	if !receipt_ok {
		return .Invalid_Value
	}
	if !put(out, `,"receipt":`) || !render_string(out, receipt) || !put(out, `,"session_id":`) {
		return .Resource
	}
	if sqlite3_column_type(stmt, 1) == SQLITE_NULL {
		if !put(out, "null") {
			return .Resource
		}
	} else {
		session, session_ok := column_string(stmt, 1)
		if !session_ok {
			return .Invalid_Value
		}
		if !render_string(out, session) {
			return .Resource
		}
	}
	outcome, outcome_ok := column_string(stmt, 2)
	if !outcome_ok {
		return .Invalid_Value
	}
	if !put(out, `,"state":`) || !render_string(out, policy.summary_state(outcome)) || !put(out, `,"terminal_at":`) {
		return .Resource
	}
	render_nullable(out, stmt, 5) or_return
	return put(out, "}") ? .None : .Resource
}

@(private)
read_rows :: proc(db: rawptr, limit: int, rows: ^[dynamic]string, out: ^[dynamic]u8, allocator: runtime.Allocator) -> Error {
	_ = sqlite3_busy_timeout(db, BUSY_MS)
	_ = sqlite3_limit(db, LIMIT_LENGTH, LENGTH_LIMIT)
	execute(db, "PRAGMA temp_store=MEMORY") or_return
	execute(db, "PRAGMA trusted_schema=OFF") or_return
	execute(db, "BEGIN") or_return
	check_schema(db) or_return
	stmt := prepare(
		db,
		"SELECT receipt, session_id, outcome, created_at, delivered_at, terminal_at, rowid FROM workflow_inbound_receipt_state ORDER BY created_at DESC, rowid DESC LIMIT ?1",
	) or_return
	defer sqlite3_finalize(stmt)
	if rc := sqlite3_bind_int64(stmt, 1, i64(limit)); rc != SQLITE_OK {
		return sql_error(rc)
	}
	previous: policy.Key
	retained := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			return .None
		}
		if rc != SQLITE_ROW {
			return sql_error(rc)
		}
		clear(out)
		render_reply(out, stmt) or_return
		key := policy.Key{sqlite3_column_int64(stmt, 3), sqlite3_column_int64(stmt, 6)}
		if len(rows^) >= limit || (len(rows^) > 0 && !policy.precedes(previous, key)) {
			return .Invalid_Value
		}
		previous = key
		if len(out^) > MAX_RETAINED_BYTES - retained {
			return .Resource
		}
		retained += len(out^)
		copied, alloc_err := make([]u8, len(out^), allocator)
		if alloc_err != nil {
			return .Resource
		}
		copy(copied, out^[:])
		count := len(rows^)
		if _, e := append(rows, string(copied)); e != nil || len(rows^) != count + 1 {
			delete(copied, allocator)
			return .Resource
		}
	}
}

// Any sidecar that SQLite could replay, block on or be redirected through.
@(private)
sidecars_admitted :: proc(dir: i32) -> Error {
	_, wal_found, wal_ok := stat_at(dir, DATABASE_LEAF + "-wal")
	if !wal_ok {
		return .Io
	}
	if wal_found {
		return .Unsupported_Journal
	}
	for leaf in ([]string{DATABASE_LEAF + "-journal", DATABASE_LEAF + "-shm"}) {
		id, found, ok := stat_at(dir, leaf)
		if !ok {
			return .Io
		}
		if found && !regular_private(id) {
			return .Unsafe
		}
	}
	return .None
}

// The whole database image of a checkpointed write-ahead file, with its header
// versions rewritten to rollback so the memory copy can be opened.
@(private)
read_image :: proc(fd: i32, head: []u8, size: u64, allocator: runtime.Allocator) -> (image: []u8, err: Error) {
	if size > MAX_IMAGE_BYTES {
		return nil, .Too_Large
	}
	buf, alloc_err := make([]u8, int(size), allocator)
	if alloc_err != nil {
		return nil, .Resource
	}
	done := copy(buf, head)
	for done < len(buf) {
		n, ok := read_some(fd, buf[done:])
		if !ok || n == 0 {
			delete(buf, allocator)
			return nil, ok ? .Changed : .Io
		}
		done += n
	}
	buf[18], buf[19] = 1, 1
	return buf, .None
}

// The newest `limit` receipt summaries, ordered by creation time then rowid.
replies :: proc(root: string, limit: int, allocator := context.allocator) -> (result: Snapshot, err: Error) {
	if !policy.limit_ok(limit) {
		return {}, .Bad_Limit
	}
	dirs, absent := dirs_open(root, DATABASE_DIR) or_return
	defer dirs_close(&dirs)
	if absent {
		return {}, .Missing
	}
	// The descriptor stays open until SQLite has closed, because closing any
	// descriptor of a file drops this process's record locks on it.
	fd, before := open_leaf(dirs.data, DATABASE_LEAF) or_return
	defer close_fd(fd)
	sidecars_admitted(dirs.data) or_return

	head: [100]u8
	got := 0
	for got < len(head) {
		n, ok := read_some(fd, head[got:])
		if !ok {
			return {}, .Io
		}
		if n == 0 {
			return {}, .Corrupt
		}
		got += n
	}
	if string(head[:16]) != "SQLite format 3\x00" {
		return {}, .Corrupt
	}
	write_ahead := head[18] == 2 && head[19] == 2
	if !write_ahead && !(head[18] == 1 && head[19] == 1) {
		return {}, .Unsupported_Journal
	}

	rows, rows_err := make([dynamic]string, 0, 16, allocator)
	out, out_err := make([dynamic]u8, 0, 512, allocator)
	published := false
	defer {
		delete(out)
		if !published {
			for row in rows {
				delete(row, allocator)
			}
			delete(rows)
		}
	}
	if rows_err != nil || out_err != nil {
		return {}, .Resource
	}

	image: []u8
	defer delete(image, allocator)
	db: rawptr
	scan_err: Error
	if write_ahead {
		journal, journal_found, journal_ok := stat_at(dirs.data, DATABASE_LEAF + "-journal")
		if !journal_ok || (journal_found && journal.size > 0) {
			return {}, .Unsupported_Journal
		}
		image = read_image(fd, head[:], before.size, allocator) or_return
		scan_err = sql_error(sqlite3_open_v2(":memory:", &db, OPEN_READWRITE | OPEN_CREATE, nil))
		if scan_err == .None {
			scan_err = sql_error(
				sqlite3_deserialize(db, "main", raw_data(image), i64(len(image)), i64(len(image)), DESERIALIZE_READONLY),
			)
		}
	} else {
		path: [MAX_PATH_BYTES + 64]u8
		n := copy(path[:], root)
		n += copy(path[n:], "/" + DATABASE_DIR + "/" + DATABASE_LEAF)
		scan_err = sql_error(sqlite3_open_v2(cstring(&path[0]), &db, OPEN_READONLY | OPEN_NOFOLLOW, nil))
	}
	if scan_err == .None {
		scan_err = read_rows(db, limit, &rows, &out, allocator)
	}

	before_publish()
	after, after_ok := stat_fd(fd)
	named, found, named_ok := stat_at(dirs.data, DATABASE_LEAF)
	stable := after_ok && named_ok && found && same_identity(after, before) && same_identity(named, before) &&
		sidecars_admitted(dirs.data) == .None && dirs_unchanged(&dirs, root, DATABASE_DIR)
	// Closing ends the read transaction. Nothing was written.
	close_rc := sqlite3_close(db)
	if scan_err == .None && close_rc != SQLITE_OK {
		scan_err = .Io
	}
	if !policy.publishable(scan_err == .None, stable, scan_err != .None) {
		return {}, scan_err != .None ? scan_err : .Changed
	}
	published = true
	return Snapshot{rows = rows[:]}, .None
}
