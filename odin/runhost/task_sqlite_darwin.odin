#+build darwin
package runhost

// Private SQLite storage of task handover evidence over Hako's pinned archive.
// It holds only task generations, immutable source references, requests and
// sealed packets. Run state stays in the run journal and is never mirrored.

import th "../taskhandover"
import "core:crypto"
import "core:sys/posix"

foreign import task_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign task_sqlite {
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
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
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

@(private)
TASK_DB_LEAF :: "task.db"
@(private)
TASK_MARKER_LEAF :: "task.enrolled"
@(private)
TASK_MARKER_MAGIC :: "NOKOTSK1"
@(private)
TASK_MARKER_BYTES :: 72
@(private)
TASK_ROW_LIMIT :: th.MAX_TASKS * th.MAX_GENERATIONS

@(private)
TASK_SCHEMA := [?]cstring {
	"CREATE TABLE meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL CHECK(version=2), identity TEXT NOT NULL CHECK(length(identity)=32), heads INTEGER NOT NULL CHECK(heads>=0)) STRICT",
	"CREATE TABLE attempts (topic TEXT NOT NULL, task TEXT NOT NULL, generation INTEGER NOT NULL CHECK(generation BETWEEN 1 AND 16), phase INTEGER NOT NULL CHECK(phase BETWEEN 1 AND 3), run_id TEXT NOT NULL UNIQUE, question TEXT NOT NULL CHECK(length(question)=224), park_revision INTEGER NOT NULL CHECK(park_revision>0), head_revision INTEGER NOT NULL CHECK(head_revision>0), binding BLOB NOT NULL CHECK(length(binding)=32), chain BLOB NOT NULL CHECK(length(chain)=32), request_id TEXT NOT NULL, requested_at TEXT NOT NULL, handover_id TEXT NOT NULL, sealed_at TEXT NOT NULL, packet BLOB NOT NULL, digest TEXT NOT NULL, PRIMARY KEY(topic,task,generation), CHECK((phase=1 AND request_id='' AND requested_at='' AND handover_id='' AND sealed_at='' AND length(packet)=0 AND digest='') OR (phase=2 AND request_id!='' AND requested_at!='' AND handover_id='' AND sealed_at='' AND length(packet)=0 AND digest='') OR (phase=3 AND request_id!='' AND requested_at!='' AND handover_id!='' AND sealed_at!='' AND length(packet)>0 AND length(digest)=64))) STRICT",
	"CREATE UNIQUE INDEX attempts_request ON attempts(request_id) WHERE request_id!=''",
	"CREATE UNIQUE INDEX attempts_handover ON attempts(handover_id) WHERE handover_id!=''",
	// One durable head per task. It names the latest source generation.
	"CREATE TABLE heads (topic TEXT NOT NULL, task TEXT NOT NULL, source_generation INTEGER NOT NULL, fence INTEGER NOT NULL CHECK(fence>0), version INTEGER NOT NULL CHECK(version>0), revision INTEGER NOT NULL CHECK(revision BETWEEN 1 AND 5), PRIMARY KEY(topic,task), FOREIGN KEY(topic,task,source_generation) REFERENCES attempts(topic,task,generation)) STRICT",
	// One successor per spent seal. Phase 2 holds the immutable receipt.
	"CREATE TABLE successors (topic TEXT NOT NULL, task TEXT NOT NULL, generation INTEGER NOT NULL CHECK(generation BETWEEN 2 AND 16), source_generation INTEGER NOT NULL CHECK(source_generation=generation-1), handover_id TEXT NOT NULL UNIQUE, attempt TEXT NOT NULL UNIQUE, session TEXT NOT NULL UNIQUE, decision TEXT NOT NULL UNIQUE, actor TEXT NOT NULL, host TEXT NOT NULL, phase INTEGER NOT NULL CHECK(phase BETWEEN 1 AND 2), authorized_ms INTEGER NOT NULL CHECK(authorized_ms>0), expiry_ms INTEGER NOT NULL CHECK(expiry_ms>authorized_ms), verifier BLOB NOT NULL, lease_fence INTEGER NOT NULL CHECK(lease_fence>1), fence INTEGER NOT NULL CHECK(fence=lease_fence+phase-1), settle_decision TEXT NOT NULL, payload BLOB NOT NULL, receipt_verifier BLOB NOT NULL, receipt_revision INTEGER NOT NULL, settled_ms INTEGER NOT NULL, PRIMARY KEY(topic,task,generation), FOREIGN KEY(topic,task,source_generation) REFERENCES attempts(topic,task,generation), CHECK((phase=1 AND length(verifier)=32 AND settle_decision='' AND length(payload)=0 AND length(receipt_verifier)=0 AND receipt_revision=0 AND settled_ms=0) OR (phase=2 AND length(verifier)=0 AND settle_decision!='' AND length(payload)=32 AND length(receipt_verifier)=32 AND receipt_revision=5 AND settled_ms>0))) STRICT",
}

// Fixed owned text, so rows and results need no allocation.
Task_Text :: struct {
	n: int,
	b: [th.QUESTION_BYTES]u8,
}

task_text :: proc(t: ^Task_Text) -> string {
	return string(t.b[:t.n])
}

@(private)
task_set :: proc(t: ^Task_Text, s: string) -> bool {
	if len(s) > len(t.b) {return false}
	t^ = {}
	t.n = copy(t.b[:], s)
	return true
}

@(private)
Task_Row :: struct {
	task, question, request, requested_at, handover, sealed_at, digest: Task_Text,
	generation, run_id, park_revision, head_revision:                   u64,
	phase:                                                              th.Phase,
	binding, chain:                                                     [32]u8,
	packet_n:                                                           int,
}

@(private)
Task_Arg :: union {
	i64,
	string,
	[]u8,
}

@(private)
task_prepare :: proc(db: rawptr, sql: cstring, args: []Task_Arg) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != 0 || stmt == nil {
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		return nil, false
	}
	transient := rawptr(uintptr(max(uint)))
	empty: u8
	for arg, i in args {
		index := i32(i + 1)
		rc: i32 = 1
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, index, v)
		case string:
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_text(stmt, index, data, i32(len(v)), transient)
		case []u8:
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_blob(stmt, index, data, i32(len(v)), transient)
		}
		if rc != 0 {
			_ = sqlite3_finalize(stmt)
			return nil, false
		}
	}
	return stmt, true
}

// Runs one statement to completion and requires exactly `want` changed rows.
// A negative want skips the count, for schema and transaction statements.
@(private)
task_write :: proc(db: rawptr, sql: cstring, args: []Task_Arg = nil, want: i32 = -1) -> bool {
	if task_sql_fault() {return false}
	stmt, ok := task_prepare(db, sql, args)
	if !ok {return false}
	rc := sqlite3_step(stmt)
	for rc == 100 {
		rc = sqlite3_step(stmt)
	}
	changed := sqlite3_changes(db)
	fin := sqlite3_finalize(stmt)
	return rc == 101 && fin == 0 && (want < 0 || changed == want)
}

@(private)
task_count :: proc(db: rawptr, sql: cstring, args: []Task_Arg = nil) -> (value: i64, ok: bool) {
	stmt, prepared := task_prepare(db, sql, args)
	if !prepared {return 0, false}
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != 100 || sqlite3_column_type(stmt, 0) != 1 {return 0, false}
	value = sqlite3_column_int64(stmt, 0)
	return value, sqlite3_step(stmt) == 101
}

@(private)
task_column_text :: proc(stmt: rawptr, col: i32, out: ^Task_Text) -> bool {
	if sqlite3_column_type(stmt, col) != 3 {return false}
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > len(out.b) || (n > 0 && data == nil) {return false}
	out^ = {}
	if n > 0 {copy(out.b[:n], ([^]u8)(data)[:n])}
	out.n = n
	return true
}

@(private)
task_column_blob :: proc(stmt: rawptr, col: i32, out: []u8) -> (int, bool) {
	if sqlite3_column_type(stmt, col) != 4 {return 0, false}
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > len(out) {return 0, false}
	if n > 0 {copy(out[:n], ([^]u8)(sqlite3_column_blob(stmt, col))[:n])}
	return n, true
}

@(private)
task_column_u64 :: proc(stmt: rawptr, col: i32) -> (u64, bool) {
	if sqlite3_column_type(stmt, col) != 1 {return 0, false}
	v := sqlite3_column_int64(stmt, col)
	return u64(v), v >= 0
}

// Every row of one topic ordered by task and generation.
@(private)
task_load :: proc(db: rawptr, topic: string, rows: []Task_Row) -> (n: int, ok: bool) {
	stmt, prepared := task_prepare(db, "SELECT task,generation,phase,run_id,question,park_revision,head_revision,binding,chain,request_id,requested_at,handover_id,sealed_at,length(packet),digest FROM attempts WHERE topic=?1 ORDER BY task,generation", []Task_Arg{topic})
	if !prepared {return 0, false}
	defer _ = sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {return n, true}
		if rc != 100 || n >= len(rows) {return 0, false}
		r := &rows[n]
		r^ = {}
		run: Task_Text
		generation, g_ok := task_column_u64(stmt, 1)
		phase, p_ok := task_column_u64(stmt, 2)
		park, park_ok := task_column_u64(stmt, 5)
		head, head_ok := task_column_u64(stmt, 6)
		packet, packet_ok := task_column_u64(stmt, 13)
		bn, b_ok := task_column_blob(stmt, 7, r.binding[:])
		cn, c_ok := task_column_blob(stmt, 8, r.chain[:])
		texts := task_column_text(stmt, 0, &r.task) && task_column_text(stmt, 3, &run) &&
			task_column_text(stmt, 4, &r.question) && task_column_text(stmt, 9, &r.request) &&
			task_column_text(stmt, 10, &r.requested_at) && task_column_text(stmt, 11, &r.handover) &&
			task_column_text(stmt, 12, &r.sealed_at) && task_column_text(stmt, 14, &r.digest)
		if !texts || !g_ok || !p_ok || !park_ok || !head_ok || !packet_ok || !b_ok || !c_ok || bn != 32 || cn != 32 {return 0, false}
		id, id_ok := canonical_run_id(task_text(&run))
		if !id_ok || id == 0 || phase < 1 || phase > 3 || generation < 1 || generation > th.MAX_GENERATIONS ||
		   packet > th.MAX_PACKET_BYTES || !th.task_id_ok(task_text(&r.task)) || !th.question_id_ok(task_text(&r.question)) {
			return 0, false
		}
		r.generation, r.phase, r.run_id = generation, th.Phase(phase), id
		r.park_revision, r.head_revision, r.packet_n = park, head, int(packet)
		n += 1
	}
}

// The stored bytes of one sealed packet must equal the rebuilt bytes.
@(private)
task_packet_equals :: proc(db: rawptr, handover: string, want: []u8) -> bool {
	stmt, ok := task_prepare(db, "SELECT packet FROM attempts WHERE handover_id=?1", []Task_Arg{handover})
	if !ok {return false}
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != 100 {return false}
	buf: [th.MAX_PACKET_BYTES]u8
	n, read := task_column_blob(stmt, 0, buf[:])
	return read && n == len(want) && string(buf[:n]) == string(want) && sqlite3_step(stmt) == 101
}

@(private)
task_random_hex :: proc(out: []u8) -> bool {
	raw: [16]u8
	if len(out) != 32 {return false}
	crypto.rand_bytes(raw[:])
	return th.hex_encode(out, raw[:])
}

@(private)
Task_Mode :: enum u8 {
	Read,
	Write,
	Init,
}

@(private)
Task_Store :: struct {
	db:       rawptr,
	db_fd:    i32,
	pristine: bool, // neither the database nor the marker exists
	enrolled: bool,
	identity: [32]u8,
}

@(private)
task_store_close :: proc(s: ^Task_Store) {
	if s.db != nil {_ = sqlite3_close(s.db)}
	close_fd(s.db_fd)
	s^ = {db_fd = -1}
}

@(private)
task_marker :: proc(device, inode, db_inode: u64, identity: [32]u8) -> (out: [TASK_MARKER_BYTES]u8) {
	id := identity
	copy(out[:8], TASK_MARKER_MAGIC)
	put_le(out[8:16], device)
	put_le(out[16:24], inode)
	put_le(out[24:32], device)
	put_le(out[32:40], db_inode)
	copy(out[40:], id[:])
	return
}

// Publishes the enrollment marker after the first committed row.
@(private)
task_enroll :: proc(s: ^Task_Store, root_fd: i32, device, inode: u64) -> bool {
	_, db_inode, _, _, _, _, ok := fd_meta(s.db_fd)
	if !ok {return false}
	data := task_marker(device, inode, db_inode, s.identity)
	if write_immutable(root_fd, TASK_MARKER_LEAF, data[:], device) != .None {return false}
	s.enrolled = true
	return true
}

// Every query counts broken links. Each must return zero.
@(private)
TASK_CHECKS := [?]cstring {
	// History is consecutive across source and successor rows.
	"SELECT count(*) FROM (SELECT topic FROM (SELECT topic,task,generation FROM attempts UNION ALL SELECT topic,task,generation FROM successors) GROUP BY topic,task HAVING min(generation)!=1 OR max(generation)!=count(*) OR count(DISTINCT generation)!=count(*))",
	// Both directions between heads and source rows. A missing last or only
	// row leaves its head behind.
	"SELECT count(*) FROM heads h WHERE h.source_generation IS NOT (SELECT max(generation) FROM attempts a WHERE a.topic=h.topic AND a.task=h.task)",
	"SELECT count(*) FROM attempts a WHERE NOT EXISTS(SELECT 1 FROM heads h WHERE h.topic=a.topic AND h.task=a.task)",
	"SELECT abs((SELECT count(*) FROM heads)-(SELECT heads FROM meta WHERE singleton=1))",
	"SELECT count(*) FROM successors s WHERE NOT EXISTS(SELECT 1 FROM attempts a WHERE a.topic=s.topic AND a.task=s.task AND a.generation=s.source_generation AND a.phase=3 AND a.handover_id=s.handover_id)",
	// The head revision is the source phase, then the successor phase.
	"SELECT count(*) FROM heads h WHERE h.revision IS NOT coalesce((SELECT 3+s.phase FROM successors s WHERE s.topic=h.topic AND s.task=h.task AND s.source_generation=h.source_generation),(SELECT a.phase FROM attempts a WHERE a.topic=h.topic AND a.task=h.task AND a.generation=h.source_generation))",
}

// The database must be exactly this schema. All checks share one snapshot.
@(private)
task_validate :: proc(s: ^Task_Store) -> bool {
	if !task_write(s.db, "BEGIN") {return false}
	defer _ = task_write(s.db, "COMMIT")
	objects, a_ok := task_count(s.db, "SELECT count(*) FROM sqlite_master WHERE (type='table' AND name IN ('meta','attempts','heads','successors')) OR (type='index' AND name IN ('attempts_request','attempts_handover'))")
	foreign_objects, b_ok := task_count(s.db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','attempts','heads','successors'))")
	if !a_ok || !b_ok || objects != 6 || foreign_objects != 0 {return false}
	for query in TASK_CHECKS {
		broken, counted := task_count(s.db, query)
		if !counted || broken != 0 {return false}
	}
	stmt, ok := task_prepare(s.db, "SELECT identity FROM meta WHERE singleton=1 AND version=2", nil)
	if !ok {return false}
	defer _ = sqlite3_finalize(stmt)
	text: Task_Text
	if sqlite3_step(stmt) != 100 || !task_column_text(stmt, 0, &text) || text.n != 32 {return false}
	copy(s.identity[:], text.b[:32])
	return sqlite3_step(stmt) == 101
}

// Opens the store of one pinned root. Only Init creates anything. Init returns
// an unenrolled store when the first bind has not published its marker yet.
@(private)
task_store_open :: proc(s: ^Task_Store, root: string, root_fd: i32, device, inode: u64, mode: Task_Mode) -> bool {
	s^ = {db_fd = -1}
	db_exists, db_unsure := entry_exists(root_fd, TASK_DB_LEAF)
	marked, mark_unsure := entry_exists(root_fd, TASK_MARKER_LEAF)
	if db_unsure || mark_unsure {return false}
	if !db_exists && !marked {
		if mode != .Init {
			s.pristine = true
			return true
		}
		made := posix.openat(posix.FD(root_fd), TASK_DB_LEAF, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if made < 0 {return false}
		posix.close(made)
		if posix.fsync(posix.FD(root_fd)) != .OK {return false}
		db_exists = true
	}
	if !db_exists || (!marked && mode != .Init) {return false}
	s.db_fd = i32(posix.openat(posix.FD(root_fd), TASK_DB_LEAF, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if s.db_fd < 0 || !file_binding_ok(root_fd, TASK_DB_LEAF, s.db_fd, device) {return false}
	_, db_inode, _, size, _, _, meta_ok := fd_meta(s.db_fd)
	if !meta_ok {return false}
	path: [1100]u8
	if len(root) + len(TASK_DB_LEAF) + 2 > len(path) {return false}
	n := copy(path[:], root)
	n += copy(path[n:], "/")
	copy(path[n:], TASK_DB_LEAF)
	flags: i32 = 0x1 if mode == .Read else 0x2
	if sqlite3_open_v2(cstring(&path[0]), &s.db, flags, nil) != 0 {return false}
	if !task_write(s.db, "PRAGMA foreign_keys=ON") || !task_write(s.db, "PRAGMA trusted_schema=OFF") {return false}
	if mode == .Read {
		if !task_write(s.db, "PRAGMA query_only=ON") {return false}
	} else if !task_write(s.db, "PRAGMA synchronous=FULL") || !task_write(s.db, "PRAGMA fullfsync=ON") {
		return false
	}
	// The name must still be the pinned file after SQLite opened it.
	if !file_binding_ok(root_fd, TASK_DB_LEAF, s.db_fd, device) {return false}
	if marked {
		if !task_validate(s) {return false}
		got: [TASK_MARKER_BYTES]u8
		_, r := read_private_file(root_fd, TASK_MARKER_LEAF, got[:], TASK_MARKER_BYTES, device)
		if r != .None || got != task_marker(device, inode, db_inode, s.identity) {return false}
		s.enrolled = true
		return true
	}
	tables, counted := task_count(s.db, "SELECT count(*) FROM sqlite_master")
	if !counted {return false}
	if tables != 0 {return task_validate(s)}
	if size != 0 {return false}
	return true
}

// Creates the schema inside the caller's open transaction.
@(private)
task_create_schema :: proc(s: ^Task_Store) -> bool {
	tables, counted := task_count(s.db, "SELECT count(*) FROM sqlite_master")
	if !counted {return false}
	if tables != 0 {return true}
	for statement in TASK_SCHEMA {
		if !task_write(s.db, statement) {return false}
	}
	if !task_random_hex(s.identity[:]) {return false}
	return task_write(s.db, "INSERT INTO meta(singleton,version,identity,heads) VALUES(1,2,?1,0)", []Task_Arg{string(s.identity[:])}, 1)
}

// The counters of one task.
Task_Head :: struct {
	source_generation, fence, version, revision: u64,
}

@(private)
task_load_head :: proc(db: rawptr, topic, task: string) -> (head: Task_Head, found, ok: bool) {
	stmt, prepared := task_prepare(db, "SELECT source_generation,fence,version,revision FROM heads WHERE topic=?1 AND task=?2", []Task_Arg{topic, task})
	if !prepared {return}
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return {}, false, true}
	if rc != 100 {return}
	a, a_ok := task_column_u64(stmt, 0)
	b, b_ok := task_column_u64(stmt, 1)
	c, c_ok := task_column_u64(stmt, 2)
	d, d_ok := task_column_u64(stmt, 3)
	if !a_ok || !b_ok || !c_ok || !d_ok || sqlite3_step(stmt) != 101 {return}
	return {a, b, c, d}, true, true
}

@(private)
Task_Successor :: struct {
	handover, attempt, session, actor, host:                         Task_Text,
	generation, phase, authorized_ms, expiry_ms, lease_fence, fence: u64,
	receipt_revision:                                                u64,
	verifier, payload, receipt_verifier:                             [32]u8,
}

@(private)
SUCCESSOR_COLUMNS :: "SELECT handover_id,attempt,session,actor,host,generation,phase,authorized_ms,expiry_ms,lease_fence,fence,receipt_revision,verifier,payload,receipt_verifier FROM successors WHERE topic=?1 AND task=?2 "

// One successor, selected by its generation or by its attempt identity.
@(private)
task_load_successor :: proc(db: rawptr, topic, task: string, generation: u64, attempt := "") -> (row: Task_Successor, found, ok: bool) {
	sql: cstring = SUCCESSOR_COLUMNS + "AND generation=?3"
	key: Task_Arg = i64(generation)
	if attempt != "" {
		sql = SUCCESSOR_COLUMNS + "AND attempt=?3"
		key = attempt
	}
	stmt, prepared := task_prepare(db, sql, []Task_Arg{topic, task, key})
	if !prepared {return}
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return {}, false, true}
	if rc != 100 {return}
	texts := task_column_text(stmt, 0, &row.handover) && task_column_text(stmt, 1, &row.attempt) &&
		task_column_text(stmt, 2, &row.session) && task_column_text(stmt, 3, &row.actor) && task_column_text(stmt, 4, &row.host)
	numbers: [7]u64
	for &n, i in numbers {
		v, v_ok := task_column_u64(stmt, i32(5 + i))
		if !v_ok {return}
		n = v
	}
	_, a_ok := task_column_blob(stmt, 12, row.verifier[:])
	_, b_ok := task_column_blob(stmt, 13, row.payload[:])
	_, c_ok := task_column_blob(stmt, 14, row.receipt_verifier[:])
	if !texts || !a_ok || !b_ok || !c_ok || sqlite3_step(stmt) != 101 {return}
	row.generation, row.phase, row.authorized_ms = numbers[0], numbers[1], numbers[2]
	row.expiry_ms, row.lease_fence, row.fence, row.receipt_revision = numbers[3], numbers[4], numbers[5], numbers[6]
	return row, true, true
}
