#+build darwin
package callstep

// The private receipt store of catalog step calls, in its own directory and
// versioned schema over Hako's pinned SQLite amalgamation. No grant, prompt or
// input text is stored. Only the fingerprint of the input is kept.

import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import "decide"

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

MAX_OUTPUT :: 196_633
DATABASE_NAME :: "callstep-v1.sqlite"

@(private)
JOURNAL_NAME :: "callstep-v1.sqlite-journal"
@(private)
MAX_ROOT_BYTES :: 4096
@(private)
MAX_BINDING_BYTES :: 1024

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_BUSY :: 5
@(private)
SQLITE_LOCKED :: 6
@(private)
SQLITE_CORRUPT :: 11
@(private)
SQLITE_NOTADB :: 26
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_BLOB :: 4
@(private)
SQLITE_NULL :: 5
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_NOFOLLOW :: 0x01000000

@(private)
SCHEMA :: "CREATE TABLE receipts (run_id INTEGER PRIMARY KEY CHECK(run_id>0), ticket INTEGER NOT NULL, binding BLOB NOT NULL, phase INTEGER NOT NULL CHECK(phase BETWEEN 1 AND 3), status INTEGER NOT NULL CHECK(status BETWEEN 0 AND 4), issues INTEGER NOT NULL CHECK(issues IN (0,1)), output BLOB, seal BLOB NOT NULL CHECK(length(seal)=32)) STRICT"

// The private receipt root. The caller validated the directory chain and owns
// the descriptor, which must name the same directory as path.
Store_Root :: struct {
	fd:   i32,
	path: string,
}

Error :: enum u8 {None, Unsafe_Root, Busy, Reused, Storage, Corrupt, Out_Of_Memory, Refused}

@(private)
Stored_Phase :: enum i64 {Reserved = 1, Issued = 2, Terminal = 3}

@(private)
Row :: struct {
	ticket:     u64,
	phase:      Stored_Phase,
	status:     decide.Status,
	issues:     u32,
	has_output: bool,
	length:     int,
}

@(private)
Arg :: union {
	i64,
	[]u8,
}

@(private)
sql_status :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
	case SQLITE_BUSY, SQLITE_LOCKED: return .Busy
	case SQLITE_CORRUPT, SQLITE_NOTADB: return .Corrupt
	}
	return .Storage
}

@(private)
sql_prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (stmt: rawptr, err: Error) {
	if rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil); rc != SQLITE_OK {return nil, sql_status(rc)}
	empty: u8
	for a, i in args {
		rc: i32
		switch v in a {
		case i64: rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		case []u8:
			// A non-nil pointer keeps an empty blob distinct from NULL.
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			// SQLITE_TRANSIENT copies the bytes before returning.
			rc = sqlite3_bind_blob(stmt, i32(i + 1), data, i32(len(v)), rawptr(uintptr(max(uint))))
		case:
			// An unbound parameter stays NULL.
		}
		if rc != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, sql_status(rc)
		}
	}
	return stmt, .None
}

// One statement that must complete without a row.
@(private)
sql_run :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> Error {
	stmt := sql_prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	fin := sqlite3_finalize(stmt)
	if rc != SQLITE_DONE {return rc == SQLITE_ROW ? Error.Corrupt : sql_status(rc)}
	return sql_status(fin)
}

@(private)
sql_count :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> (value: i64, err: Error) {
	stmt := sql_prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW && sqlite3_column_type(stmt,0) == SQLITE_INTEGER {
		value = sqlite3_column_int64(stmt,0)
	} else {
		_ = sqlite3_finalize(stmt)
		return 0, .Corrupt if rc == SQLITE_ROW || rc == SQLITE_DONE else sql_status(rc)
	}
	return value,sql_status(sqlite3_finalize(stmt))
}

@(private)
private_directory :: proc(root: Store_Root) -> bool {
	if root.fd < 0 || len(root.path) < 2 || len(root.path) > MAX_ROOT_BYTES || root.path[0] != '/' {return false}
	path: [MAX_ROOT_BYTES + 1]u8
	copy(path[:], root.path)
	for c in transmute([]u8)root.path {if c == 0 {return false}}
	held, named: posix.stat_t
	if posix.fstat(posix.FD(root.fd), &held) != .OK || posix.lstat(cstring(&path[0]), &named) != .OK {return false}
	return posix.S_ISDIR(held.st_mode) && held.st_uid == posix.geteuid() &&
		transmute(u16)held.st_mode & 0o7777 == 0o700 &&
		held.st_dev == named.st_dev && held.st_ino == named.st_ino
}

// The directory holds only this store, so no other session layout is reused.
@(private)
only_store_files :: proc(fd: i32) -> bool {
	own := posix.openat(posix.FD(fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if own < 0 {return false}
	dir := posix.fdopendir(own)
	if dir == nil {
		posix.close(own)
		return false
	}
	defer _ = posix.closedir(dir)
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(dir)
		if item == nil {return posix.errno() == .NONE}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		if leaf != DATABASE_NAME && leaf != JOURNAL_NAME {return false}
	}
}

@(private)
private_database :: proc(fd: i32) -> bool {
	st: posix.stat_t
	if posix.fstatat(posix.FD(fd), DATABASE_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK {return false}
	return posix.S_ISREG(st.st_mode) && st.st_uid == posix.geteuid() && st.st_nlink == 1 &&
		transmute(u16)st.st_mode & 0o7777 == 0o600
}

@(private)
close_store :: proc(db: rawptr) -> Error {
	return sql_status(sqlite3_close(db))
}

// Open, validate and, for an empty file, create the schema.
@(private)
open_store :: proc(root: Store_Root, mode: Store_Mode = .Ordinary) -> (db: rawptr, err: Error) {
	if !private_directory(root) || !only_store_files(root.fd) {return nil, .Unsafe_Root}
	if mode != .Existing {
		made := posix.openat(posix.FD(root.fd), DATABASE_NAME, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if made >= 0 {
			chmod := posix.fchmod(made, transmute(posix.mode_t)u16(0o600))
			closed := posix.close(made)
			if chmod != .OK || closed != .OK {return nil, .Storage}
	}
	}
	if !private_database(root.fd) {return nil, .Unsafe_Root}
	full: [MAX_ROOT_BYTES + 64]u8
	n := copy(full[:], root.path)
	full[n] = '/'
	copy(full[n + 1:], DATABASE_NAME)
	if rc := sqlite3_open_v2(cstring(&full[0]), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil); rc != SQLITE_OK {
		if db != nil {_ = sqlite3_close(db)}
		return nil, sql_status(rc)
	}
	err = prepare_schema(db, mode)
	if err != .None {
		_ = sqlite3_close(db)
		return nil, err
	}
	return db, .None
}

@(private)
Store_Mode :: enum u8 {Ordinary, Conversation, Existing}

@(private)
prepare_schema :: proc(db: rawptr, mode: Store_Mode) -> (err: Error) {
	// PRAGMA busy_timeout returns a row.
	_ = sql_count(db, "PRAGMA busy_timeout=2000") or_return
	sql_run(db, "PRAGMA synchronous=FULL") or_return
	sql_run(db, "PRAGMA fullfsync=ON") or_return
	sql_run(db, "PRAGMA trusted_schema=OFF") or_return
	sql_run(db, "BEGIN" if mode == .Existing else "BEGIN IMMEDIATE") or_return
	defer if err != .None {_ = sql_run(db, "ROLLBACK")}
	app := sql_count(db, "PRAGMA application_id") or_return
	objects := sql_count(db, "SELECT count(*) FROM sqlite_master") or_return
	schema := SCHEMA
	if app == 0 && objects == 0 && mode != .Existing {
		sql_run(db, "PRAGMA application_id=1313555283") or_return
		sql_run(db, SCHEMA) or_return
	} else {
		matching := sql_count(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='receipts' AND CAST(sql AS BLOB)=?1", {transmute([]u8)schema}) or_return
		if app != 1313555283 || (objects != 1 && objects != 2) || matching != 1 {return .Corrupt}
		if objects == 2 {
			conversations := CONVERSATION_SCHEMA
			count := sql_count(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='conversations' AND CAST(sql AS BLOB)=?1",
				{transmute([]u8)conversations}) or_return
			if count != 1 {return .Corrupt}
		}
	}
	if mode == .Conversation && objects < 2 {sql_run(db, CONVERSATION_SCHEMA) or_return}
	return sql_run(db, "COMMIT")
}

// Length framed identity bytes. A binding that does not fit is refused.
@(private)
encode_binding :: proc(b: decide.Binding, out: []u8) -> (int, bool) {
	used := 0
	put :: proc(out: []u8, used: ^int, data: []u8) -> bool {
		if len(out) - used^ < 2 || len(data) > len(out) - used^ - 2 {return false}
		out[used^] = u8(len(data) >> 8)
		out[used^ + 1] = u8(len(data))
		copy(out[used^ + 2:], data)
		used^ += 2 + len(data)
		return true
	}
	put_number :: proc(out: []u8, used: ^int, v: u64) -> bool {
		word: [8]u8
		for i in 0 ..< 8 {word[i] = u8(v >> u64(56 - 8 * i))}
		if len(out) - used^ < 8 {return false}
		copy(out[used^:], word[:])
		used^ += 8
		return true
	}
	authority, revision, instance, input := b.authority, b.revision, b.instance, b.input
	ok := put(out, &used, authority[:]) && put(out, &used, transmute([]u8)b.workflow) &&
		put_number(out, &used, u64(b.sequence)) && put(out, &used, revision[:]) && put(out, &used, instance[:]) &&
		put(out, &used, transmute([]u8)b.step) && put_number(out, &used, u64(b.ordinal)) &&
		put(out, &used, transmute([]u8)b.node) && put_number(out, &used, u64(b.route)) && put(out, &used, input[:])
	return used, ok
}

@(private)
seal :: proc(run_id: u64, binding: []u8, row: Row, output: []u8) -> (out: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	number :: proc(h: ^sha2.Context_256, v: u64) {
		word: [8]u8
		for i in 0 ..< 8 {word[i] = u8(v >> u64(56 - 8 * i))}
		sha2.update(h, word[:])
	}
	number(&h, run_id)
	number(&h, row.ticket)
	number(&h, u64(len(binding)))
	sha2.update(&h, binding)
	number(&h, u64(row.phase))
	number(&h, u64(row.status))
	number(&h, u64(row.issues))
	number(&h, u64(int(row.has_output)))
	number(&h, u64(len(output)))
	sha2.update(&h, output)
	sha2.final(&h, out[:])
	return
}

// Insert the reservation. A run ID is used once for ever.
@(private)
store_reserve :: proc(db: rawptr, run_id, ticket: u64, binding: []u8, conversation: ^Conversation = nil) -> (err: Error) {
	sql_run(db, "BEGIN IMMEDIATE") or_return
	defer if err != .None {_ = sql_run(db, "ROLLBACK")}
	if conversation != nil && conversation.source.id.run != 0 {
		borrowed: [MAX_OUTPUT]u8
		defer _ = mem.zero_explicit(raw_data(borrowed[:]), len(borrowed))
		recheck: Conversation_Source
		defer _ = mem.zero_explicit(&recheck, size_of(recheck))
		read_conversation(db, conversation.source.id, conversation.scope, binding, borrowed[:], true, &recheck) or_return
		if recheck != conversation.source {return .Refused}
	}
	existing := sql_count(db, "SELECT count(*) FROM receipts WHERE run_id=?1", {i64(run_id)}) or_return
	if existing != 0 {return .Reused}
	row := Row{ticket = ticket, phase = .Reserved}
	digest := seal(run_id, binding, row, nil)
	sql_run(db, "INSERT INTO receipts(run_id,ticket,binding,phase,status,issues,output,seal) VALUES(?1,?2,?3,1,0,0,NULL,?4)",
		{i64(run_id), i64(ticket), binding, digest[:]}) or_return
	if sqlite3_changes(db) != 1 {return .Storage}
	return sql_run(db, "COMMIT")
}

// Move one row forward. Only the holder of the ticket and binding can.
@(private)
store_advance :: proc(db: rawptr, run_id: u64, binding: []u8, from: Stored_Phase, row: Row, output: []u8, conversation: ^Conversation = nil) -> (err: Error) {
	sql_run(db, "BEGIN IMMEDIATE") or_return
	defer if err != .None {_ = sql_run(db, "ROLLBACK")}
	digest := seal(run_id, binding, row, output)
	value: Arg
	if row.has_output {value = output}
	sql_run(db, "UPDATE receipts SET phase=?1,status=?2,issues=?3,output=?4,seal=?5 WHERE run_id=?6 AND ticket=?7 AND binding=?8 AND phase=?9",
		{i64(row.phase), i64(row.status), i64(row.issues), value, digest[:], i64(run_id), i64(row.ticket), binding, i64(from)}) or_return
	if sqlite3_changes(db) != 1 {return .Reused}
	if conversation != nil && row.phase == .Terminal && row.status == .Completed {
		write_conversation(db, run_id, conversation, digest) or_return
	}
	return sql_run(db, "COMMIT")
}

// Read one row and verify its seal and full binding.
@(private)
store_read :: proc(db: rawptr, run_id: u64, binding: []u8, output: []u8, compare_target_only: bool = false, receipt_seal: ^[32]u8 = nil) -> (row: Row, err: Error) {
	stmt := sql_prepare(db, "SELECT ticket,binding,phase,status,issues,output,seal FROM receipts WHERE run_id=?1", {i64(run_id)}) or_return
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {return {}, .Corrupt}
	for col in ([?]i32{0, 2, 3, 4}) {
		if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {return {}, .Corrupt}
	}
	if sqlite3_column_type(stmt, 1) != SQLITE_BLOB || sqlite3_column_type(stmt, 6) != SQLITE_BLOB {return {}, .Corrupt}
	n := int(sqlite3_column_bytes(stmt, 1))
	if n != len(binding) || n < 34 {return {}, .Corrupt}
	actual := (([^]u8)(sqlite3_column_blob(stmt, 1)))[:n]
	// Both bindings have a final framed 32-byte input digest. Continuation
	// compares the pinned target independently of the source call's message.
	compare := n-34 if compare_target_only else n
	if string(actual[:compare]) != string(binding[:compare]) {return {}, .Corrupt}
	phase := sqlite3_column_int64(stmt, 2)
	status := sqlite3_column_int64(stmt, 3)
	issues := sqlite3_column_int64(stmt, 4)
	if phase < 1 || phase > 3 || status < 0 || status > i64(max(decide.Status)) || issues < 0 || issues > 1 {return {}, .Corrupt}
	ticket := sqlite3_column_int64(stmt, 0)
	if ticket <= 0 {return {}, .Corrupt}
	row = {ticket = u64(ticket), phase = Stored_Phase(phase), status = decide.Status(status), issues = u32(issues)}
	switch sqlite3_column_type(stmt, 5) {
	case SQLITE_NULL:
	case SQLITE_BLOB:
		length := int(sqlite3_column_bytes(stmt, 5))
		if length < 0 || length > len(output) {return {}, .Corrupt}
		if length > 0 {copy(output, (([^]u8)(sqlite3_column_blob(stmt, 5)))[:length])}
		row.has_output, row.length = true, length
	case:
		return {}, .Corrupt
	}
	digest := seal(run_id, actual, row, output[:row.length])
	if sqlite3_column_bytes(stmt, 6) != 32 || string((([^]u8)(sqlite3_column_blob(stmt, 6)))[:32]) != string(digest[:]) {return {}, .Corrupt}
	if sqlite3_step(stmt) != SQLITE_DONE {return {}, .Corrupt}
	if receipt_seal != nil {receipt_seal^ = digest}
	return row, .None
}
