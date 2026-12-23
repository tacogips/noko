#+build darwin
package runhost

// One read-only snapshot of a session in the configured Hako SQLite store, in
// the historical layout of header row, ordered execution rows and payloads.
// Nothing here creates, migrates or writes a database or a lock file.

import sc "../sessioncli"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sys/posix"

foreign import history_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign history_sqlite {
	@(private = "file", link_name = "sqlite3_busy_timeout")
	history_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
}

@(private = "file")
HISTORY_BUSY_MS :: 5000
// Bounds every stored text, and their sum, well inside an int.
@(private = "file")
HISTORY_BYTE_LIMIT :: 64 * 1024 * 1024

History_Reason :: enum u8 {
	None,
	Unavailable,
	Corrupt,
	Invalid_Message,
}

// Everything is allocated with the caller's allocator.
History_Record :: struct {
	found:      bool,
	header:     json.Value,
	// The stored header bytes. A write is fenced on exactly these.
	header_text: string,
	payloads:  []string,
	executions: []json.Value,
	owner:      sc.Owner,
	retirement: sc.Retirement,
	locked:     bool,
	input:      sc.Input,
	message:    string, // the compact form of the supplied object
}

@(private = "file")
history_text :: proc(stmt: rawptr, col: i32, total: ^int, allocator: mem.Allocator) -> (value: string, ok: bool) {
	kind := sqlite3_column_type(stmt, col)
	if kind != 3 && kind != 4 {return "", false}
	data := sqlite3_column_blob(stmt, col) if kind == 4 else sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n <= 0 || n > HISTORY_BYTE_LIMIT - total^ {return "", false}
	total^ += n
	out, err := strings.clone(string(([^]u8)(data)[:n]), allocator)
	return out, err == nil
}

// At most one row with one text column.
@(private)
history_one ::proc(db: rawptr, sql: cstring, id: string, total: ^int, allocator: mem.Allocator) -> (value: string, found, ok: bool) {
	stmt := task_prepare(db, sql, []Task_Arg{id}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return "", false, true}
	if rc != 100 {return}
	value = history_text(stmt, 0, total, allocator) or_return
	return value, true, sqlite3_step(stmt) == 101
}

@(private)
history_has_table ::proc(db: rawptr, name: string) -> (present, ok: bool) {
	n := task_count(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1", []Task_Arg{name}) or_return
	return n == 1, true
}

// An absent table records no retirement.
@(private = "file")
history_listed :: proc(db: rawptr, table: string, sql: cstring, id: string) -> (listed, ok: bool) {
	present := history_has_table(db, table) or_return
	if !present {return false, true}
	n := task_count(db, sql, []Task_Arg{id}) or_return
	return n != 0, true
}

@(private = "file")
history_hex_equals :: proc(digest: [32]u8, text: string) -> bool {
	HEX := "0123456789abcdef"
	if len(text) != 64 {return false}
	for b, i in digest {
		if text[2 * i] != HEX[b >> 4] || text[2 * i + 1] != HEX[b & 15] {return false}
	}
	return true
}

// A private parent directory and an owned, singly linked regular file.
@(private)
history_database_ok ::proc(database: string, allocator: mem.Allocator) -> bool {
	slash := strings.last_index_byte(database, '/')
	if slash <= 0 {return false}
	file, parent: posix.stat_t
	name := strings.clone_to_cstring(database, allocator)
	directory := strings.clone_to_cstring(database[:slash], allocator)
	if posix.lstat(name, &file) != .OK || posix.lstat(directory, &parent) != .OK {return false}
	file_mode := u32(transmute(posix._mode_t)file.st_mode)
	parent_mode := u32(transmute(posix._mode_t)parent.st_mode)
	uid := u32(posix.geteuid())
	return file_mode & 0o170000 == 0o100000 && u32(file.st_uid) == uid && u64(file.st_nlink) == 1 && file_mode & 0o022 == 0 &&
		parent_mode & 0o170000 == 0o040000 && u32(parent.st_uid) == uid && parent_mode & 0o077 == 0
}

// Probes an existing execution lock. A missing lock file has no holder.
@(private)
history_lock_held :: proc(database, id: string, allocator: mem.Allocator) -> (held, ok: bool) {
	slash := strings.last_index_byte(database, '/')
	path := strings.concatenate({database[:slash], "/.noko/session-locks/", id, ".lock"}, allocator)
	name := strings.clone_to_cstring(path, allocator)
	st: posix.stat_t
	if posix.lstat(name, &st) != .OK {
		return false, rh_errno()^ == ENOENT
	}
	fd := posix.open(name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false, false}
	defer posix.close(fd)
	if sd_flock(i32(fd), 2 | 4) != 0 {return true, true} // LOCK_EX | LOCK_NB
	_ = sd_flock(i32(fd), 8) // LOCK_UN
	return false, true
}

// The historical message rule: one JSON object of at most 1 MiB serialized.
@(private = "file")
history_message :: proc(db: rawptr, message: string) -> (input: sc.Input, ok: bool) {
	args := []Task_Arg{message}
	valid := task_count(db, "SELECT json_valid(?1)", args) or_return
	if valid != 1 {return}
	shape := task_count(db, "SELECT CASE WHEN json_type(?1)<>'object' OR length(CAST(json(?1) AS BLOB))>1048576 THEN 0 WHEN json(?1)='{}' THEN 1 ELSE 2 END", args) or_return
	switch shape {
	case 1: return .Empty, true
	case 2: return .Nonempty, true
	}
	return
}

@(private)
history_load :: proc(db: rawptr, id: string, record: ^History_Record, allocator: mem.Allocator) -> History_Reason {
	total := 0
	header_text, found, read := history_one(db, "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1", id, &total, allocator)
	if !read {return .Unavailable}
	if !found {return .None}
	header, header_error := json.parse(transmute([]u8)header_text, .JSON, true, allocator)
	if header_error != .None {return .Corrupt}
	object, is_object := header.(json.Object)
	if !is_object {return .Corrupt}
	count, counted := object["_rielaExecutionCount"].(json.Integer)
	witness, witnessed := object["_rielaExecutionWitness"].(json.String)
	if !counted || !witnessed {return .Corrupt}

	stmt, prepared := task_prepare(db, "SELECT e.ordinal,e.payload_sha256,p.payload FROM workflow_runtime_executions e LEFT JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=?1 ORDER BY e.ordinal", []Task_Arg{id})
	if !prepared {return .Unavailable}
	defer _ = sqlite3_finalize(stmt)
	payloads := make([dynamic]string, allocator)
	executions := make([dynamic]json.Value, allocator)
	// Stored payloads are canonical, so their joined list is the witnessed form.
	chain: sha2.Context_256
	sha2.init_256(&chain)
	sha2.update(&chain, transmute([]u8)string("["))
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 {return .Unavailable}
		ordinal, ordered := task_column_u64(stmt, 0)
		if !ordered || ordinal != u64(len(payloads)) {return .Corrupt}
		digest, digest_ok := history_text(stmt, 1, &total, allocator)
		payload, payload_ok := history_text(stmt, 2, &total, allocator)
		if !digest_ok || !payload_ok {return .Corrupt}
		one: sha2.Context_256
		sum: [32]u8
		sha2.init_256(&one)
		sha2.update(&one, transmute([]u8)payload)
		sha2.final(&one, sum[:])
		if !history_hex_equals(sum, digest) {return .Corrupt}
		value, value_error := json.parse(transmute([]u8)payload, .JSON, true, allocator)
		if value_error != .None || !sc.execution_ok(value) {return .Corrupt}
		if len(payloads) > 0 {sha2.update(&chain, transmute([]u8)string(","))}
		sha2.update(&chain, transmute([]u8)payload)
		if _, err := append(&payloads, payload); err != nil {return .Unavailable}
		if _, err := append(&executions, value); err != nil {return .Unavailable}
	}
	sha2.update(&chain, transmute([]u8)string("]"))
	sum: [32]u8
	sha2.final(&chain, sum[:])
	if i64(count) != i64(len(payloads)) || !history_hex_equals(sum, string(witness)) {return .Corrupt}

	owned, owned_ok := history_has_table(db, "workflow_execution_owners")
	if !owned_ok {return .Unavailable}
	if owned {
		owner, recorded, owner_read := history_one(db, "SELECT owner FROM workflow_execution_owners WHERE session_id=?1", id, &total, allocator)
		if !owner_read {return .Unavailable}
		if recorded {record.owner = .Local if owner == sc.LOCAL_OWNER else .Other}
	}
	session, session_ok := history_listed(db, "session_retention_tombstones", "SELECT count(*) FROM session_retention_tombstones WHERE session_id=?1", id)
	messages, messages_ok := history_listed(db, "session_message_retention_tombstones", "SELECT count(*) FROM session_message_retention_tombstones WHERE session_id=?1", id)
	if !session_ok || !messages_ok {return .Unavailable}
	if session {
		record.retirement = .Session_Retired
	} else if messages {
		record.retirement = .Messages_Retired
	}
	record.found, record.header, record.header_text = true, header, header_text
	record.payloads, record.executions = payloads[:], executions[:]
	return .None
}

// `id` passed sc.session_id_ok, so it is one path component. `message` is read
// only when `has_message` is set.
session_history_read :: proc(database, id: string, probe_lock, has_message: bool, message: string, allocator: mem.Allocator) -> (record: History_Record, reason: History_Reason) {
	if !sc.session_id_ok(id) || !history_database_ok(database, allocator) {return {}, .Unavailable}
	db: rawptr
	name := strings.clone_to_cstring(database, allocator)
	// Read only and never following a link.
	opened := sqlite3_open_v2(name, &db, 0x1 | 0x01000000, nil)
	defer if db != nil {_ = sqlite3_close(db)}
	if opened != 0 || history_busy_timeout(db, HISTORY_BUSY_MS) != 0 {return {}, .Unavailable}
	// One read transaction, so every fact describes the same committed state.
	if !task_write(db, "BEGIN") {return {}, .Unavailable}
	defer _ = task_write(db, "ROLLBACK")
	if has_message {
		input, valid := history_message(db, message)
		if !valid {return {}, .Invalid_Message}
		record.input = input
		total := 0
		compact, found, read := history_one(db, "SELECT json(?1)", message, &total, allocator)
		if !found || !read {return {}, .Unavailable}
		record.message = compact
	}
	reason = history_load(db, id, &record, allocator)
	if reason != .None {return {}, reason}
	if record.found && probe_lock {
		held, probed := history_lock_held(database, id, allocator)
		if !probed {return {}, .Unavailable}
		record.locked = held
	}
	return record, .None
}
