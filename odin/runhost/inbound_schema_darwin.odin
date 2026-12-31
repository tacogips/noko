#+build darwin
package runhost

import lc "../localconfig"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:sys/posix"

INBOUND_DB :: "runtime-message-log.sqlite"

// A single serve owner keeps this value at a stable address until its custody
// handles have drained. A zero or closed store grants no access.
Inbound_Store :: struct {
	base, events, sessions, file: i32,
	ready: bool,
	root, database: string,
	allocator: mem.Allocator,
	commit_fault: Inbound_Commit_Fault,
}

Inbound_Status :: enum {
	Unavailable, Committed, Duplicate, Busy, Quota, Conflict, Denied, Unknown,
	Delivered, Rejected, No_Effect, Uncertain,
}

@(private)
inbound_close_fd :: proc(fd: i32) -> bool {
	return fd < 0 || posix.close(posix.FD(fd)) == .OK
}

inbound_close :: proc(store: ^Inbound_Store) -> bool {
	if !store.ready {return true}
	ok := inbound_close_fd(store.file)
	ok = inbound_close_fd(store.sessions) && ok
	ok = inbound_close_fd(store.events) && ok
	ok = inbound_close_fd(store.base) && ok
	delete(store.root, store.allocator)
	delete(store.database, store.allocator)
	store^ = {}
	return ok
}

@(private)
inbound_same :: proc(a, b: i32) -> bool {
	ad, ai, _, _, _, _, ao := fd_meta(a)
	bd, bi, _, _, _, _, bo := fd_meta(b)
	return ao && bo && ai != 0 && ai == bi && ad == bd
}

@(private)
inbound_private :: proc(s: posix.stat_t, kind: u32) -> bool {
	mode := u32(transmute(posix._mode_t)s.st_mode)
	return mode & 0o170000 == kind && mode & 0o7077 == 0 &&
		u32(s.st_uid) == u32(posix.geteuid()) && (kind != 0o100000 || s.st_nlink == 1)
}

@(private)
inbound_private_fd :: proc(fd: i32, kind: u32) -> bool {
	st: posix.stat_t
	return fd >= 0 && posix.fstat(posix.FD(fd), &st) == .OK && inbound_private(st, kind)
}

@(private)
INBOUND_DIR_FLAGS :: posix.O_Flags{.DIRECTORY, .CLOEXEC, .NOFOLLOW, .NONBLOCK}

@(private)
inbound_dir :: proc(parent: i32, name: cstring) -> i32 {
	return i32(posix.openat(posix.FD(parent), name, INBOUND_DIR_FLAGS))
}

// Walk from /, checking spelling even on a case-insensitive filesystem.
@(private)
inbound_base :: proc(root: string) -> i32 {
	fd := i32(posix.open("/", INBOUND_DIR_FLAGS))
	if fd < 0 {return -1}
	start := 1
	for end in 1 ..= len(root) {
		if end < len(root) && root[end] != '/' {continue}
		name: [256]u8
		copy(name[:], root[start:end])
		next := inbound_dir(fd, cstring(&name[0]))
		if !inbound_close_fd(fd) || !getpath_equals(next, root[:end]) {
			_ = inbound_close_fd(next)
			return -1
		}
		fd, start = next, end + 1
	}
	if !inbound_private_fd(fd, 0o040000) {
		_ = inbound_close_fd(fd)
		return -1
	}
	return fd
}

@(private)
inbound_match_leaf :: proc(parent: i32, name: cstring, fd: i32, kind: u32) -> bool {
	current, pinned: posix.stat_t
	return posix.fstatat(posix.FD(parent), name, &current, {.SYMLINK_NOFOLLOW}) == .OK &&
		posix.fstat(posix.FD(fd), &pinned) == .OK && inbound_private(current, kind) &&
		current.st_dev == pinned.st_dev && current.st_ino == pinned.st_ino
}

inbound_current :: proc(store: ^Inbound_Store) -> bool {
	if !store.ready {return false}
	again := inbound_base(store.root)
	if again < 0 {return false}
	same := inbound_same(again, store.base) &&
		inbound_match_leaf(again, "events", store.events, 0o040000) &&
		inbound_match_leaf(again, "sessions", store.sessions, 0o040000) &&
		inbound_match_leaf(store.sessions, INBOUND_DB, store.file, 0o100000)
	return inbound_close_fd(again) && same
}

// Check A's pinned events descriptor before E reads and validates the private
// grant. This is read-only, including when the sessions directory is absent.
inbound_events_current :: proc(events_root: string, events_fd: i32) -> bool {
	if !lc.valid_root(events_root) || !strings.has_suffix(events_root, "/events") {return false}
	root := events_root[:len(events_root)-len("/events")]
	if !lc.valid_root(root) {return false}
	base := inbound_base(root)
	if base < 0 {return false}
	exact := getpath_equals(events_fd, events_root) && inbound_match_leaf(base, "events", events_fd, 0o040000)
	return inbound_close_fd(base) && exact
}

// Borrow the verified events descriptor to open reply-grants.json with openat.
// The caller must recheck inbound_current after reading and at authority checks.
inbound_events_fd :: proc(store: ^Inbound_Store) -> i32 {
	return store.events if inbound_current(store) else -1
}

@(private)
inbound_journal_ok :: proc(store: ^Inbound_Store) -> bool {
	for leaf, i in ([]cstring{INBOUND_DB + "-wal", INBOUND_DB + "-shm", INBOUND_DB + "-journal"}) {
		st: posix.stat_t
		if posix.fstatat(posix.FD(store.sessions), leaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			if rh_errno()^ != ENOENT {return false}
		} else if i != 2 || !inbound_private(st, 0o100000) {
			return false
		}
	}
	header: [20]u8
	offset := 0
	for tries := 0; offset < len(header) && tries < 32; tries += 1 {
		got := posix.pread(posix.FD(store.file), &header[offset], uint(len(header) - offset), posix.off_t(offset))
		if got < 0 {
			if rh_errno()^ == EINTR {continue}
			return false
		}
		if got == 0 {return offset == 0}
		offset += int(got)
	}
	return offset == len(header) && string(header[:16]) == "SQLite format 3\x00" && header[18] == 1 && header[19] == 1
}

@(private)
inbound_connect :: proc(store: ^Inbound_Store, a: mem.Allocator) -> (rawptr, Inbound_Status) {
	if !inbound_current(store) || !inbound_journal_ok(store) {return nil, .Unavailable}
	name, allocation := strings.clone_to_cstring(store.database, a)
	if allocation != nil {return nil, .Unavailable}
	db: rawptr
	rc := sqlite3_open_v2(name, &db, 0x2 | 0x01000000, nil)
	if rc == 0 && inbound_current(store) && inbound_journal_ok(store) && writer_pragmas(db, "PRAGMA busy_timeout=0") && task_write(db, "PRAGMA temp_store=MEMORY") {
		mode, read := inbound_value(db, "PRAGMA journal_mode=DELETE", nil, a)
		if read && mode == "delete" && inbound_current(store) {return db, .Committed}
	}
	status := inbound_sql_status(db)
	if db != nil && sqlite3_close(db) != 0 {status = .Unknown}
	return nil, status
}

// Call only after explicit writable reply admission and grant validation using
// the stable serve root and descriptor. This is the sole entry that may create the database and schema.
inbound_open :: proc(store: ^Inbound_Store, events_root: string, events_fd: i32, allocator := context.allocator) -> Inbound_Status {
	if store.ready || !inbound_events_current(events_root, events_fd) {return .Denied}
	root := events_root[:len(events_root)-len("/events")]
	if !lc.valid_root(root) || len(root) + len("/sessions/" + INBOUND_DB) > lc.MAX_PATH_BYTES {return .Denied}
	next := Inbound_Store{base = -1, events = -1, sessions = -1, file = -1, ready = true, allocator = allocator}
	keep := false
	defer if !keep {_ = inbound_close(&next)}
	alloc: mem.Allocator_Error
	next.root, alloc = strings.clone(root, allocator)
	if alloc != nil {return .Unavailable}
	next.database, alloc = strings.concatenate({root, "/sessions/", INBOUND_DB}, allocator)
	if alloc != nil {return .Unavailable}
	next.base = inbound_base(root)
	if next.base < 0 {return .Denied}
	next.events = inbound_dir(next.base, "events")
	if !inbound_private_fd(next.events, 0o040000) || !inbound_same(next.events, events_fd) ||
	   !getpath_equals(next.events, events_root) {return .Denied}
	next.sessions = inbound_dir(next.base, "sessions")
	if next.sessions < 0 && rh_errno()^ == ENOENT {
		if !getpath_equals(next.base, root) || !inbound_match_leaf(next.base, "events", next.events, 0o040000) {return .Denied}
		if posix.mkdirat(posix.FD(next.base), "sessions", transmute(posix.mode_t)u16(0o700)) != .OK &&
		   rh_errno()^ != EEXIST {return .Unavailable}
		next.sessions = inbound_dir(next.base, "sessions")
	}
	if !inbound_private_fd(next.sessions, 0o040000) || !getpath_equals(next.sessions, next.database[:len(next.database)-len(INBOUND_DB)-1]) ||
	   !inbound_match_leaf(next.base, "sessions", next.sessions, 0o040000) {return .Denied}
	flags := posix.O_Flags{.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}
	next.file = i32(posix.openat(posix.FD(next.sessions), INBOUND_DB, flags))
	if next.file < 0 && rh_errno()^ == ENOENT {
		next.file = i32(posix.openat(posix.FD(next.sessions), INBOUND_DB, flags | {.CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
		if next.file < 0 && rh_errno()^ == EEXIST {
			next.file = i32(posix.openat(posix.FD(next.sessions), INBOUND_DB, flags))
		} else if next.file >= 0 && posix.fsync(posix.FD(next.sessions)) != .OK {
			return .Unavailable
		}
	}
	if !inbound_private_fd(next.file, 0o100000) || !getpath_equals(next.file, next.database) {return .Denied}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return .Unavailable}
	defer virtual.arena_destroy(&scratch)
	db, opened := inbound_connect(&next, virtual.arena_allocator(&scratch))
	if opened != .Committed {return opened}
	status := inbound_initialize(&next, db)
	if sqlite3_close(db) != 0 {return .Unknown}
	if status != .Committed {return status}
	store^ = next
	keep = true
	return .Committed
}

@(private)
INBOUND_TABLES := [?]cstring{
	`CREATE TABLE IF NOT EXISTS workflow_runtime_snapshots(session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL)`,
	`CREATE TABLE IF NOT EXISTS workflow_runtime_payloads(root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256))`,
	`CREATE TABLE IF NOT EXISTS workflow_runtime_payload_refs(root_session_id TEXT NOT NULL, parent_sha256 TEXT NOT NULL, child_sha256 TEXT NOT NULL, PRIMARY KEY(root_session_id,parent_sha256,child_sha256))`,
	`CREATE INDEX IF NOT EXISTS workflow_runtime_payload_refs_by_child ON workflow_runtime_payload_refs(root_session_id,child_sha256)`,
	`CREATE INDEX IF NOT EXISTS workflow_runtime_snapshots_by_parent ON workflow_runtime_snapshots(parent_session_id)`,
	`CREATE INDEX IF NOT EXISTS workflow_runtime_snapshots_by_root ON workflow_runtime_snapshots(root_session_id)`,
	`CREATE TABLE IF NOT EXISTS workflow_runtime_executions(session_id TEXT NOT NULL REFERENCES workflow_runtime_snapshots(session_id) ON DELETE CASCADE, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal), FOREIGN KEY(root_session_id,payload_sha256) REFERENCES workflow_runtime_payloads(root_session_id,sha256))`,
	`CREATE INDEX IF NOT EXISTS workflow_runtime_executions_by_payload ON workflow_runtime_executions(root_session_id,payload_sha256)`,
	`CREATE TABLE IF NOT EXISTS workflow_execution_owners(session_id TEXT PRIMARY KEY NOT NULL REFERENCES workflow_runtime_snapshots(session_id) ON DELETE CASCADE, owner TEXT NOT NULL, workflow_name TEXT NOT NULL)`,
	`CREATE TABLE IF NOT EXISTS workflow_execution_admissions(session_id TEXT PRIMARY KEY NOT NULL REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE, version INTEGER NOT NULL CHECK(version=1), admission_json BLOB NOT NULL CHECK(typeof(admission_json)='blob' AND length(admission_json) BETWEEN 2 AND 8388608))`,
	`CREATE TABLE IF NOT EXISTS workflow_claim_protocol(session_id TEXT PRIMARY KEY REFERENCES workflow_runtime_snapshots(session_id) ON DELETE CASCADE, version INTEGER NOT NULL CHECK(version=1))`,
	`CREATE TABLE IF NOT EXISTS workflow_session_claims(session_id TEXT NOT NULL REFERENCES workflow_runtime_snapshots(session_id) ON DELETE CASCADE, generation TEXT NOT NULL, owner TEXT NOT NULL, phase TEXT NOT NULL CHECK(phase IN ('reserved','active','released')), execution_id TEXT, PRIMARY KEY(session_id,generation))`,
	`CREATE TABLE IF NOT EXISTS workflow_attempt_proofs(session_id TEXT NOT NULL REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE, attempt_id TEXT NOT NULL, owner TEXT NOT NULL, settled INTEGER NOT NULL DEFAULT 0 CHECK(settled IN (0,1)), PRIMARY KEY(session_id,attempt_id))`,
	`CREATE UNIQUE INDEX IF NOT EXISTS workflow_one_live_claim ON workflow_session_claims(session_id) WHERE phase!='released'`,
	`CREATE UNIQUE INDEX IF NOT EXISTS workflow_attempt_one_unsettled ON workflow_attempt_proofs(session_id) WHERE settled=0`,
	`CREATE TABLE IF NOT EXISTS workflow_inbound_receipts(origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL, PRIMARY KEY(origin,workflow,receipt), CHECK(length(CAST(origin AS BLOB)) BETWEEN 1 AND 1024 AND length(CAST(workflow AS BLOB)) BETWEEN 1 AND 1024 AND length(CAST(receipt AS BLOB)) BETWEEN 1 AND 1024))`,
	`CREATE TABLE IF NOT EXISTS workflow_inbound_receipt_state(origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL, session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER, outcome TEXT NOT NULL DEFAULT 'uncertain' CHECK(outcome IN ('pending','uncertain','unknown','delivered','rejected','no_effect')), terminal_at INTEGER, PRIMARY KEY(origin,workflow,receipt), FOREIGN KEY(origin,workflow,receipt) REFERENCES workflow_inbound_receipts(origin,workflow,receipt))`,
	`CREATE INDEX IF NOT EXISTS workflow_inbound_state_session ON workflow_inbound_receipt_state(session_id)`,
	`CREATE INDEX IF NOT EXISTS workflow_inbound_retention_delivered ON workflow_inbound_receipt_state(origin,delivered_at) WHERE outcome='delivered'`,
	`CREATE INDEX IF NOT EXISTS workflow_inbound_retention_terminal ON workflow_inbound_receipt_state(origin,terminal_at) WHERE outcome IN ('rejected','no_effect')`,
	`CREATE TABLE IF NOT EXISTS workflow_inbound_receipt_counts(origin TEXT PRIMARY KEY, count INTEGER NOT NULL CHECK(count>=0))`,
	`CREATE TRIGGER IF NOT EXISTS inbound_receipt_count_insert AFTER INSERT ON workflow_inbound_receipts BEGIN INSERT INTO workflow_inbound_receipt_counts(origin,count) VALUES(NEW.origin,1) ON CONFLICT(origin) DO UPDATE SET count=count+1; END`,
	`CREATE TRIGGER IF NOT EXISTS inbound_receipt_count_delete AFTER DELETE ON workflow_inbound_receipts BEGIN UPDATE workflow_inbound_receipt_counts SET count=count-1 WHERE origin=OLD.origin; END`,
	`CREATE TABLE IF NOT EXISTS workflow_inbound_bindings(session_id TEXT PRIMARY KEY REFERENCES workflow_execution_admissions(session_id) ON DELETE CASCADE, origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL, binding TEXT NOT NULL, source TEXT NOT NULL, input TEXT NOT NULL, witness TEXT NOT NULL CHECK(length(witness)=64)) STRICT`,
	`CREATE TABLE IF NOT EXISTS workflow_inbound_attempts(session_id TEXT PRIMARY KEY REFERENCES workflow_inbound_bindings(session_id) ON DELETE CASCADE, attempt TEXT NOT NULL UNIQUE, generation TEXT NOT NULL, ordinal INTEGER NOT NULL, step TEXT NOT NULL, node TEXT NOT NULL, text TEXT NOT NULL, input TEXT NOT NULL, output TEXT NOT NULL, issued_at INTEGER NOT NULL, result TEXT NOT NULL CHECK(result IN ('uncertain','delivered','rejected')), FOREIGN KEY(session_id,attempt) REFERENCES workflow_attempt_proofs(session_id,attempt_id) ON DELETE CASCADE) STRICT`,
}

@(private)
inbound_initialize :: proc(store: ^Inbound_Store, db: rawptr) -> Inbound_Status {
	if !task_write(db, "BEGIN IMMEDIATE") {return inbound_sql_status(db)}
	counts_existed, read := history_has_table(db, "workflow_inbound_receipt_counts")
	ok := read
	if ok {ok = inbound_migrate_state(db)}
	for sql in INBOUND_TABLES {
		if !ok {break}
		ok = task_write(db, sql)
	}
	// An older store may have receipt claims with no state projection. They
	// suppress a second launch but are never delivery evidence or pruneable.
	ok = ok && task_write(db, `INSERT INTO workflow_inbound_receipt_state(origin,workflow,receipt,created_at,outcome)
		SELECT r.origin,r.workflow,r.receipt,unixepoch(),'uncertain' FROM workflow_inbound_receipts r
		WHERE NOT EXISTS (SELECT 1 FROM workflow_inbound_receipt_state s WHERE (s.origin,s.workflow,s.receipt)=(r.origin,r.workflow,r.receipt))`)
	if ok && !counts_existed {
		ok = task_write(db, `INSERT INTO workflow_inbound_receipt_counts SELECT origin,count(*) FROM workflow_inbound_receipts GROUP BY origin`)
	}
	if ok {
		for sql in INBOUND_VALIDATION {
			n, checked := task_count(db, sql)
			if !checked || n != 0 {ok = false; break}
		}
	}
	return inbound_end(store, db, ok, .Unavailable)
}

@(private)
inbound_migrate_state :: proc(db: rawptr) -> bool {
	present := history_has_table(db, "workflow_inbound_receipt_state") or_return
	if !present {return true}
	outcome := task_count(db, "SELECT count(*) FROM pragma_table_info('workflow_inbound_receipt_state') WHERE name='outcome'") or_return
	terminal := task_count(db, "SELECT count(*) FROM pragma_table_info('workflow_inbound_receipt_state') WHERE name='terminal_at'") or_return
	if outcome == 1 && terminal == 1 {return true}
	if outcome != 0 || terminal != 0 {return false}
	// A legacy timestamp alone is not confirmation. Preserve the recorded
	// timestamp and session, while making the receipt explicitly uncertain.
	return task_write(db, "ALTER TABLE workflow_inbound_receipt_state ADD COLUMN outcome TEXT NOT NULL DEFAULT 'uncertain'") &&
		task_write(db, "ALTER TABLE workflow_inbound_receipt_state ADD COLUMN terminal_at INTEGER")
}

@(private)
INBOUND_VALIDATION := [?]cstring{
	`SELECT 3-count(*) FROM pragma_table_list WHERE schema='main' AND type='table' AND wr=0 AND
		name IN ('workflow_inbound_receipts','workflow_inbound_receipt_state','workflow_inbound_receipt_counts')`,
	`SELECT 3-count(*) FROM pragma_table_info('workflow_inbound_receipts') WHERE
		(name='origin' AND pk=1 OR name='workflow' AND pk=2 OR name='receipt' AND pk=3) AND type='TEXT' AND "notnull"=1`,
	`SELECT 3-count(*) FROM pragma_table_info('workflow_inbound_receipt_state') WHERE
		(name='origin' AND pk=1 OR name='workflow' AND pk=2 OR name='receipt' AND pk=3) AND type='TEXT' AND "notnull"=1`,
	`SELECT count(*) FROM sqlite_schema WHERE type='trigger' AND tbl_name IN (
		'workflow_inbound_receipts','workflow_inbound_receipt_state','workflow_inbound_receipt_counts',
		'workflow_inbound_bindings','workflow_inbound_attempts') AND
		NOT (tbl_name='workflow_inbound_receipts' AND name IN ('inbound_receipt_count_insert','inbound_receipt_count_delete'))`,
	`SELECT count(*) FROM pragma_foreign_key_check`,
	`SELECT count(*) FROM pragma_quick_check WHERE quick_check<>'ok'`,
	`SELECT count(*) FROM workflow_inbound_receipt_counts c WHERE c.count<> (SELECT count(*) FROM workflow_inbound_receipts r WHERE r.origin=c.origin) OR typeof(c.count)<>'integer' OR c.count NOT BETWEEN 0 AND 65536`,
	`SELECT count(*) FROM workflow_inbound_receipts r LEFT JOIN workflow_inbound_receipt_counts c USING(origin)
		JOIN workflow_inbound_receipt_state s USING(origin,workflow,receipt) WHERE c.origin IS NULL OR typeof(s.created_at)<>'integer' OR
		length(CAST(r.origin AS BLOB)) NOT BETWEEN 1 AND 1024 OR length(CAST(r.workflow AS BLOB)) NOT BETWEEN 1 AND 1024 OR
		length(CAST(r.receipt AS BLOB)) NOT BETWEEN 1 AND 1024 OR
		s.outcome NOT IN ('pending','uncertain','unknown','delivered','rejected','no_effect') OR
		(s.delivered_at IS NOT NULL AND typeof(s.delivered_at)<>'integer') OR
		(s.outcome='delivered' AND s.delivered_at IS NULL) OR (s.outcome='pending' AND s.terminal_at IS NOT NULL) OR s.outcome IS NULL OR (s.terminal_at IS NOT NULL AND typeof(s.terminal_at)<>'integer')`,
	`SELECT count(*) FROM workflow_inbound_receipt_state s LEFT JOIN workflow_inbound_receipts r USING(origin,workflow,receipt) WHERE r.origin IS NULL`,
	`SELECT count(*) FROM workflow_runtime_snapshots WHERE NOT json_valid(header_json) OR json_extract(header_json,'$.sessionId') IS NOT session_id OR json_extract(header_json,'$.rootSessionId') IS NOT root_session_id`,
	`SELECT count(*) FROM workflow_runtime_executions e LEFT JOIN workflow_runtime_payloads p ON (p.root_session_id,p.sha256)=(e.root_session_id,e.payload_sha256) LEFT JOIN workflow_runtime_snapshots s ON s.session_id=e.session_id WHERE s.session_id IS NULL OR p.sha256 IS NULL`,
	`SELECT count(*) FROM workflow_inbound_bindings b LEFT JOIN workflow_execution_admissions a USING(session_id)
		LEFT JOIN workflow_execution_owners o USING(session_id) LEFT JOIN workflow_claim_protocol p USING(session_id)
		LEFT JOIN workflow_session_claims c ON c.session_id=b.session_id AND c.generation='1'
		WHERE a.version IS NOT 1 OR CAST(a.admission_json AS TEXT) IS NOT b.binding OR o.owner IS NOT 'local:owner' OR o.workflow_name IS NOT b.workflow OR p.version IS NOT 1 OR c.owner IS NOT 'local:owner' OR NOT json_valid(b.binding) OR NOT json_valid(b.input) OR NOT json_valid(b.source) OR b.witness GLOB '*[^0-9a-f]*'`,
	`SELECT count(*) FROM workflow_inbound_attempts a LEFT JOIN workflow_attempt_proofs p ON (p.session_id,p.attempt_id)=(a.session_id,a.attempt)
		WHERE p.owner IS NOT 'local:owner' OR p.settled IS NOT (a.result<>'uncertain') OR a.generation<>'1' OR NOT json_valid(a.input) OR NOT json_valid(a.output)`,
}

foreign import inbound_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign inbound_sqlite {
	@(private)
	sqlite3_errcode :: proc "c" (db: rawptr) -> i32 ---
}

@(private)
inbound_sql_status :: proc(db: rawptr) -> Inbound_Status {
	if db != nil {
		code := sqlite3_errcode(db) & 255
		if code == 5 || code == 6 {return .Busy}
	}
	return .Unavailable
}

@(private)
Inbound_Transaction :: enum u8 {None, Admission, Activation, Fence, Settlement, Recovery, Abandon}

@(private)
inbound_end :: proc(store: ^Inbound_Store, db: rawptr, ok: bool, failure: Inbound_Status,
	target: Inbound_Transaction = .None, key: Inbound_Key = {}) -> Inbound_Status {
	if !ok || !inbound_current(store) {
		return failure if task_write(db, "ROLLBACK") else .Unknown
	}
	when ODIN_TEST {
		if target != .None && inbound_fault_commit(store, db, target, key) {return .Unknown}
	}
	if task_write(db, "COMMIT") {return .Committed}
	// A failed COMMIT result never authorizes a send, even if a subsequent
	// exact lookup finds the admission or fence.
	_ = task_write(db, "ROLLBACK")
	return .Unknown
}

@(private)
Inbound_Fault_Mutex :: sync.Mutex

when ODIN_TEST {
	Inbound_Test_Transaction :: Inbound_Transaction
	Inbound_Test_Commit_Image :: enum u8 {None, Old, New}
	Inbound_Test_Commit_Result :: struct {
		hits: int,
		image_confirmed: bool,
	}

	@(private)
	Inbound_Commit_Fault :: struct {
		mutex: Inbound_Fault_Mutex,
		target: Inbound_Test_Transaction,
		key: Inbound_Key,
		image: Inbound_Test_Commit_Image,
		result: Inbound_Test_Commit_Result,
	}

	// The test owns the key bytes until a hit, clear, or store close. Arm
	// after open. Read the result after the targeted public call returns.
	inbound_test_fault_arm :: proc(store: ^Inbound_Store, target: Inbound_Test_Transaction, key: Inbound_Key,
		image: Inbound_Test_Commit_Image) -> bool {
		if !store.ready || target == .None || image == .None {return false}
		fault := &store.commit_fault
		sync.mutex_lock(&fault.mutex)
		defer sync.mutex_unlock(&fault.mutex)
		if fault.target != .None {return false}
		fault.target, fault.key, fault.image, fault.result = target, key, image, {}
		return true
	}

	inbound_test_fault_read :: proc(store: ^Inbound_Store) -> Inbound_Test_Commit_Result {
		fault := &store.commit_fault
		sync.mutex_lock(&fault.mutex)
		defer sync.mutex_unlock(&fault.mutex)
		return fault.result
	}

	inbound_test_fault_clear :: proc(store: ^Inbound_Store) {
		fault := &store.commit_fault
		sync.mutex_lock(&fault.mutex)
		defer sync.mutex_unlock(&fault.mutex)
		fault.target, fault.key, fault.image, fault.result = .None, {}, .None, {}
	}

	foreign inbound_sqlite {
		@(private)
		sqlite3_commit_hook :: proc "c" (db: rawptr, callback: proc "c" (rawptr) -> i32, user: rawptr) -> rawptr ---
		@(private)
		sqlite3_get_autocommit :: proc "c" (db: rawptr) -> i32 ---
	}

	// SQLite rolls back when its commit hook vetoes a write transaction.
	@(private)
	inbound_test_veto_commit :: proc "c" (user: rawptr) -> i32 {
		(^bool)(user)^ = true
		return 1
	}

	@(private)
	inbound_fault_commit :: proc(store: ^Inbound_Store, db: rawptr, target: Inbound_Transaction, key: Inbound_Key) -> bool {
		fault := &store.commit_fault
		sync.mutex_lock(&fault.mutex)
		defer sync.mutex_unlock(&fault.mutex)
		if fault.target != target || fault.key != key {return false}
		image := fault.image
		fault.target, fault.key, fault.image = .None, {}, .None
		vetoed := false
		// lifetime: COMMIT calls the veto synchronously and the hook is
		// removed before vetoed or the connection can go out of scope.
		if image == .Old {_ = sqlite3_commit_hook(db, inbound_test_veto_commit, &vetoed)}
		committed := task_write(db, "COMMIT")
		if image == .Old {_ = sqlite3_commit_hook(db, nil, nil)}
		ended := sqlite3_get_autocommit(db) != 0
		fault.result = {1, ended && (committed if image == .New else vetoed && !committed)}
		if !ended {_ = task_write(db, "ROLLBACK")}
		return true
	}
} else {
	@(private)
	Inbound_Commit_Fault :: struct {}
}

@(private)
inbound_value :: proc(db: rawptr, sql: cstring, args: []Task_Arg, a: mem.Allocator) -> (value: string, read: bool) {
	stmt := task_prepare(db, sql, args) or_return
	result := ""
	ok := false
	switch sqlite3_step(stmt) {
	case 101:
		ok = true
	case 100:
		if sqlite3_column_type(stmt, 0) == 3 {
			n := int(sqlite3_column_bytes(stmt, 0))
			bytes := sqlite3_column_text(stmt, 0)
			if bytes != nil && n >= 0 && n <= 2 * INBOUND_VALUE_LIMIT + 16 * 1024 {
				err: mem.Allocator_Error
				result, err = strings.clone(string(([^]u8)(bytes)[:n]), a)
				ok = err == nil && sqlite3_step(stmt) == 101
			}
		}
	}
	return result, sqlite3_finalize(stmt) == 0 && ok
}
