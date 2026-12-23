#+build darwin
package managerjournal

// The one private SQLite ledger of a run-store root: claims, publications,
// idempotency receipts and the local run inbox. The caller holds the run-store
// owner lock for the whole call and lends evidence read under that lock. Every
// decision comes from odin/managerpolicy. Nothing here resumes a run, answers a
// question or contacts anything outside this file.

import "core:fmt"
import "core:os"
import "core:sys/posix"
import mp "../managerpolicy"

foreign import libc_acl "system:c"
foreign libc_acl {
	@(private, link_name = "acl_get_fd_np")
	mj_acl_get_fd :: proc "c" (fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	mj_acl_free :: proc "c" (acl: rawptr) -> i32 ---
}

// Test drivers only. A production build never reads these variables.
MANAGER_DRIVER :: #config(MANAGER_DRIVER, false)

Stop :: enum u8 {None, Before_Publish, After_Publish, Before_Deliver, After_Deliver}

Faults :: struct {
	refuse: bool,
	stop:   Stop,
}

faults_from_env :: proc() -> (f: Faults) {
	when MANAGER_DRIVER {
		f.refuse = posix.getenv("NOKO_MANAGER_REFUSE") != nil
		if value := posix.getenv("NOKO_MANAGER_STOP"); value != nil {
			switch string(value) {
			case "before_publish": f.stop = .Before_Publish
			case "after_publish": f.stop = .After_Publish
			case "before_deliver": f.stop = .Before_Deliver
			case "after_deliver": f.stop = .After_Deliver
			}
		}
	}
	return
}

// Committed evidence of one local run. Borrowed for one call.
Evidence :: struct {
	root:        string,
	root_fd:     i32,
	root_device: u64,
	root_inode:  u64,
	run_id:      u64,
	revision:    u64,
	definition:  string, // lowercase hex
	binding:     []u8, // immutable header and binding bytes
	terminal:    bool,
	outstanding: bool,
	digests:     [][32]u8, // committed prefix digest, indexed by revision
	nodes:       []string, // committed node execution keys, 208 hex each
}

Message :: struct {
	id, source, successor, reason, body, node: string, // empty means absent
	order:      i64,
	op:         mp.Op,
	status:     mp.Status,
	attachment: u64, // zero means absent
	revision:   u64,
}

Reply :: struct {
	code:      mp.Code,
	found:     bool,
	duplicate: bool,
	has_more:  bool,
	message:   Message,
	messages:  [mp.PAGE_MAX]Message,
	count:     int,
	next:      i64,
}

@(private)
message_destroy :: proc(m: ^Message, allocator := context.allocator) {
	delete(m.id, allocator)
	delete(m.source, allocator)
	delete(m.successor, allocator)
	delete(m.reason, allocator)
	delete(m.body, allocator)
	delete(m.node, allocator)
	m^ = {}
}

destroy :: proc(r: ^Reply, allocator := context.allocator) {
	message_destroy(&r.message, allocator)
	for i in 0 ..< r.count {
		message_destroy(&r.messages[i], allocator)
	}
	r^ = {}
}

@(private)
LEDGER_DIR :: "noko-manager"
@(private)
LEDGER_DB :: "ledger.db"
@(private)
LEDGER_SIDECAR :: "ledger.db-journal"
@(private)
APPLICATION_ID :: 0x4e4b4d4d
@(private)
SQLITE_CONSTRAINT :: 19

@(private)
SCHEMA := [?]cstring{
	"CREATE TABLE meta (id INTEGER PRIMARY KEY CHECK(id=1), uid INTEGER NOT NULL, root_dev TEXT NOT NULL, root_ino TEXT NOT NULL, dir_ino TEXT NOT NULL, db_ino TEXT NOT NULL) STRICT",
	"CREATE TABLE claims (manager TEXT PRIMARY KEY, run TEXT NOT NULL UNIQUE, binding BLOB NOT NULL, last INTEGER NOT NULL CHECK(last>=0)) STRICT",
	"CREATE TABLE publications (id TEXT PRIMARY KEY, manager TEXT NOT NULL REFERENCES claims(manager), ord INTEGER NOT NULL CHECK(ord>0), op INTEGER NOT NULL CHECK(op BETWEEN 0 AND 2), source TEXT NOT NULL, reason TEXT NOT NULL, body TEXT NOT NULL, node TEXT NOT NULL, attach INTEGER NOT NULL CHECK(attach>=0), attach_chain BLOB NOT NULL, revision INTEGER NOT NULL CHECK(revision>0), chain BLOB NOT NULL, status INTEGER NOT NULL CHECK(status BETWEEN 0 AND 2), successor TEXT NOT NULL, UNIQUE(manager, ord)) STRICT",
	"CREATE TABLE receipts (manager TEXT NOT NULL, op INTEGER NOT NULL, key TEXT NOT NULL, request BLOB NOT NULL, publication TEXT NOT NULL UNIQUE REFERENCES publications(id), PRIMARY KEY(manager, op, key)) STRICT",
	"CREATE TABLE inbox (publication TEXT PRIMARY KEY REFERENCES publications(id), manager TEXT NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL) STRICT",
}

// Each count must be zero on every open.
@(private)
INVARIANTS := [?]cstring{
	"SELECT count(*) FROM pragma_foreign_key_check",
	"SELECT count(*) FROM publications p WHERE p.status=1 AND NOT EXISTS (SELECT 1 FROM inbox i WHERE i.publication=p.id AND i.manager=p.manager AND i.ord=p.ord AND i.body=p.body)",
	"SELECT count(*) FROM inbox i WHERE NOT EXISTS (SELECT 1 FROM publications p WHERE p.id=i.publication AND p.status=1)",
	"SELECT count(*) FROM publications p WHERE NOT EXISTS (SELECT 1 FROM receipts r WHERE r.publication=p.id AND r.manager=p.manager AND r.op=p.op)",
	"SELECT count(*) FROM claims c WHERE c.last != (SELECT count(*) FROM publications p WHERE p.manager=c.manager) OR c.last != coalesce((SELECT max(ord) FROM publications p WHERE p.manager=c.manager), 0)",
	"SELECT count(*) FROM publications p WHERE p.successor != '' AND (p.status != 2 OR NOT EXISTS (SELECT 1 FROM publications q WHERE q.id=p.successor AND q.source=p.id AND q.op=2))",
	"SELECT count(*) FROM publications q WHERE q.op=2 AND NOT EXISTS (SELECT 1 FROM publications p WHERE p.id=q.source AND p.successor=q.id)",
}

@(private)
Identity :: struct {
	device, inode: u64,
}

// Owned by the caller, private mode, one link for files and no extended ACL.
@(private)
private_entry :: proc(st: posix.stat_t, directory: bool, device: u64) -> (Identity, bool) {
	mode := u32(transmute(posix._mode_t)st.st_mode)
	want: u32 = 0o040700 if directory else 0o100600
	id := Identity{u64(u32(st.st_dev)), u64(st.st_ino)}
	ok := mode == want && u32(st.st_uid) == u32(posix.geteuid()) && id.device == device && (directory || st.st_nlink == 1)
	return id, ok
}

@(private)
no_acl :: proc(fd: posix.FD) -> bool {
	acl := mj_acl_get_fd(i32(fd), 0x100)
	if acl != nil {
		_ = mj_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

@(private)
named_entry :: proc(dir: posix.FD, name: cstring, directory: bool, device: u64) -> (id: Identity, found: bool, ok: bool) {
	st: posix.stat_t
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, false, posix.errno() == .ENOENT
	}
	id, ok = private_entry(st, directory, device)
	return id, true, ok
}

// Only the database and its rollback journal may exist.
@(private)
entries_ok :: proc(dir: posix.FD) -> bool {
	copied := posix.openat(dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if copied < 0 { return false }
	stream := posix.fdopendir(copied)
	if stream == nil {
		posix.close(copied)
		return false
	}
	defer _ = posix.closedir(stream)
	for {
		item := posix.readdir(stream)
		if item == nil { return true }
		name := string(cstring(rawptr(&item.d_name[0])))
		if name != "." && name != ".." && name != LEDGER_DB && name != LEDGER_SIDECAR { return false }
	}
}

@(private)
ledger_path :: proc(out: []u8, root: string) -> (cstring, bool) {
	suffix :: "/" + LEDGER_DIR + "/" + LEDGER_DB
	if len(root) + len(suffix) + 1 > len(out) { return nil, false }
	n := copy(out, root)
	n += copy(out[n:], suffix)
	out[n] = 0
	return cstring(raw_data(out)), true
}

@(private)
connect :: proc(path: cstring) -> (db: rawptr, ok: bool) {
	if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
		if db != nil { _ = sqlite3_close(db) }
		return nil, false
	}
	for setting in ([?]cstring{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		if !execute_sql(db, setting) {
			_ = sqlite3_close(db)
			return nil, false
		}
	}
	return db, true
}

@(private)
Ledger :: enum u8 {Absent, Ready, Bad}

@(private)
count_is :: proc(db: rawptr, sql: cstring, want: i64, args: []Arg = nil) -> bool {
	v, ok := query_int(db, sql, args)
	return ok && v == want
}

// An existing namespace must be complete and unchanged. It is never repaired.
@(private)
open_ledger :: proc(ev: ^Evidence) -> (db: rawptr, state: Ledger) {
	root := posix.FD(ev.root_fd)
	dir_id, found, dir_ok := named_entry(root, LEDGER_DIR, true, ev.root_device)
	if !found { return nil, .Absent if dir_ok else .Bad }
	if !dir_ok { return nil, .Bad }
	dir := posix.openat(root, LEDGER_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 { return nil, .Bad }
	defer posix.close(dir)
	if !no_acl(dir) || !entries_ok(dir) { return nil, .Bad }
	db_id, has_db, db_ok := named_entry(dir, LEDGER_DB, false, ev.root_device)
	if !has_db || !db_ok { return nil, .Bad }
	_, _, side_ok := named_entry(dir, LEDGER_SIDECAR, false, ev.root_device)
	if !side_ok { return nil, .Bad }
	path_buf: [1100]u8
	path, path_ok := ledger_path(path_buf[:], ev.root)
	if !path_ok { return nil, .Bad }
	conn, connected := connect(path)
	if !connected { return nil, .Bad }
	good := false
	defer if !good { _ = sqlite3_close(conn) }
	if !count_is(conn, "PRAGMA application_id", APPLICATION_ID) ||
	   !count_is(conn, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('meta','claims','publications','receipts','inbox')", 5) ||
	   !count_is(conn, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','claims','publications','receipts','inbox'))", 0) {
		return nil, .Bad
	}
	dev_buf, ino_buf, dir_buf, db_buf: [24]u8
	args := [?]Arg{
		i64(posix.geteuid()),
		fmt.bprintf(dev_buf[:], "%d", ev.root_device),
		fmt.bprintf(ino_buf[:], "%d", ev.root_inode),
		fmt.bprintf(dir_buf[:], "%d", dir_id.inode),
		fmt.bprintf(db_buf[:], "%d", db_id.inode),
	}
	if !count_is(conn, "SELECT count(*) FROM meta WHERE id=1 AND uid=?1 AND root_dev=?2 AND root_ino=?3 AND dir_ino=?4 AND db_ino=?5", 1, args[:]) {
		return nil, .Bad
	}
	for query in INVARIANTS {
		if !count_is(conn, query, 0) { return nil, .Bad }
	}
	after, still, after_ok := named_entry(dir, LEDGER_DB, false, ev.root_device)
	if !still || !after_ok || after != db_id { return nil, .Bad }
	good = true
	return conn, .Ready
}

// Exclusive creation for the first admitted send. A crash leaves an incomplete
// namespace that every later open refuses.
@(private)
initialize :: proc(ev: ^Evidence) -> bool {
	root := posix.FD(ev.root_fd)
	if posix.mkdirat(root, LEDGER_DIR, {.IRUSR, .IWUSR, .IXUSR}) != .OK { return false }
	dir := posix.openat(root, LEDGER_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 { return false }
	defer posix.close(dir)
	if posix.fchmod(dir, {.IRUSR, .IWUSR, .IXUSR}) != .OK { return false }
	fd := posix.openat(dir, LEDGER_DB, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 { return false }
	st: posix.stat_t
	created := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && posix.fstat(fd, &st) == .OK
	posix.close(fd)
	dst: posix.stat_t
	if !created || posix.fstat(dir, &dst) != .OK { return false }
	path_buf: [1100]u8
	path, path_ok := ledger_path(path_buf[:], ev.root)
	if !path_ok { return false }
	db, connected := connect(path)
	if !connected { return false }
	defer _ = sqlite3_close(db)
	if !execute_sql(db, "BEGIN IMMEDIATE") { return false }
	for statement in SCHEMA {
		if !execute_sql(db, statement) { return false }
	}
	if !execute_sql(db, "PRAGMA application_id=1313557837") { return false }
	dev_buf, ino_buf, dir_buf, db_buf: [24]u8
	args := [?]Arg{
		i64(posix.geteuid()),
		fmt.bprintf(dev_buf[:], "%d", ev.root_device),
		fmt.bprintf(ino_buf[:], "%d", ev.root_inode),
		fmt.bprintf(dir_buf[:], "%d", u64(dst.st_ino)),
		fmt.bprintf(db_buf[:], "%d", u64(st.st_ino)),
	}
	if !execute_sql(db, "INSERT INTO meta VALUES (1, ?1, ?2, ?3, ?4, ?5)", args[:], 1) { return false }
	if !execute_sql(db, "COMMIT") { return false }
	return posix.fsync(dir) == .OK && posix.fsync(root) == .OK
}

#assert(APPLICATION_ID == 1313557837)

// A stored revision must name the same committed prefix of this run.
@(private)
anchored :: proc(ev: ^Evidence, revision: i64, chain: []u8) -> bool {
	if revision < 1 || u64(revision) > ev.revision || int(revision) >= len(ev.digests) || len(chain) != 32 { return false }
	want := ev.digests[revision]
	return string(chain) == string(want[:])
}

@(private)
links_ok :: proc(db: rawptr, ev: ^Evidence, manager: string) -> bool {
	stmt, ok := prepare(db, "SELECT revision, chain, attach, attach_chain FROM publications WHERE manager=?1", {manager})
	if !ok { return false }
	defer _ = sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE { return true }
		if rc != SQLITE_ROW { return false }
		chain, chain_ok := column_bytes(stmt, 1, SQLITE_BLOB)
		if !chain_ok || !anchored(ev, sqlite3_column_int64(stmt, 0), chain) { return false }
		attach := sqlite3_column_int64(stmt, 2)
		linked, linked_ok := column_bytes(stmt, 3, SQLITE_BLOB)
		if !linked_ok || (attach == 0 && len(linked) != 0) || (attach != 0 && !anchored(ev, attach, linked)) { return false }
	}
}

@(private)
MESSAGE_COLUMNS :: "SELECT id, ord, op, source, successor, reason, body, node, attach, revision, status FROM publications "

@(private)
read_message :: proc(stmt: rawptr, allocator := context.allocator) -> (m: Message, ok: bool) {
	defer if !ok { message_destroy(&m, allocator) }
	id_ok, source_ok, successor_ok, reason_ok, body_ok, node_ok: bool
	m.id, _, id_ok = column_string(stmt, 0, mp.ID_MAX, allocator)
	m.source, _, source_ok = column_string(stmt, 3, mp.ID_MAX, allocator)
	m.successor, _, successor_ok = column_string(stmt, 4, mp.ID_MAX, allocator)
	m.reason, _, reason_ok = column_string(stmt, 5, mp.REASON_MAX, allocator)
	m.body, _, body_ok = column_string(stmt, 6, mp.BODY_MAX, allocator)
	m.node, _, node_ok = column_string(stmt, 7, mp.NODE_HEX, allocator)
	if !id_ok || !source_ok || !successor_ok || !reason_ok || !body_ok || !node_ok { return m, false }
	op := sqlite3_column_int64(stmt, 2)
	status := sqlite3_column_int64(stmt, 10)
	attach := sqlite3_column_int64(stmt, 8)
	revision := sqlite3_column_int64(stmt, 9)
	m.order = sqlite3_column_int64(stmt, 1)
	if op < 0 || op > 2 || status < 0 || status > 2 || attach < 0 || revision < 1 || m.order < 1 { return m, false }
	m.op, m.status = mp.Op(op), mp.Status(status)
	m.attachment, m.revision = u64(attach), u64(revision)
	return m, true
}

@(private)
load_message :: proc(db: rawptr, manager, id: string, allocator := context.allocator) -> (m: Message, ok: bool) {
	stmt, prepared := prepare(db, MESSAGE_COLUMNS + "WHERE manager=?1 AND id=?2", {manager, id})
	if !prepared { return {}, false }
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW { return {}, false }
	return read_message(stmt, allocator)
}

// The claim the authorized run already holds and the identity its history is
// recorded under. An unclaimed run records under a private identity.
@(private)
Scope :: struct {
	identity: string, // borrows the caller's buffer or the request
	stored:   bool,   // the run has a claim row
	adopt:    bool,   // a first public name takes over private history
}

// Durable facts for the policy, read inside the write transaction. A false
// result means the stored state cannot be trusted.
@(private)
gather :: proc(db: rawptr, ev: ^Evidence, req: mp.Request, frame: []u8, facts: ^mp.Facts, hit_id, identity_buf: []u8) -> (scope: Scope, hit_len: int, ok: bool) {
	run_buf: [24]u8
	run := fmt.bprintf(run_buf[:], "%d", ev.run_id)
	wire, legacy := req.wire.?
	named := !legacy || wire.named
	keyed := !legacy || wire.keyed
	holder := mp.Holder.None
	last: i64
	bound := false
	{
		stmt, prepared := prepare(db, "SELECT manager, binding, last FROM claims WHERE run=?1", {run})
		if !prepared { return {}, 0, false }
		defer _ = sqlite3_finalize(stmt)
		rc := sqlite3_step(stmt)
		if rc == SQLITE_ROW {
			manager, manager_ok := column_bytes(stmt, 0, SQLITE_TEXT)
			binding, binding_ok := column_bytes(stmt, 1, SQLITE_BLOB)
			if !manager_ok || !binding_ok || len(manager) == 0 || len(manager) > len(identity_buf) { return {}, 0, false }
			scope.identity = string(identity_buf[:copy(identity_buf, manager)])
			scope.stored = true
			bound = string(binding) == string(ev.binding)
			last = sqlite3_column_int64(stmt, 2)
			if named && scope.identity == req.manager {
				holder = .Same_Name
			} else if scope.identity[:1] == mp.PRIVATE_PREFIX {
				holder = .Private
			} else {
				holder = .Other_Name
			}
		} else if rc != SQLITE_DONE {
			return {}, 0, false
		}
	}
	elsewhere := false
	if named {
		taken, taken_ok := query_int(db, "SELECT count(*) FROM claims WHERE manager=?1 AND run<>?2", {req.manager, run})
		if !taken_ok { return {}, 0, false }
		elsewhere = taken != 0
	}
	facts.claim, scope.adopt = mp.resolve_claim(named, holder, elsewhere)
	if facts.claim == .Other { return scope, 0, true }
	if !scope.stored {
		scope.identity = req.manager if named else fmt.bprintf(identity_buf, "%s%d", mp.PRIVATE_PREFIX, ev.run_id)
		return scope, 0, true
	}
	if !bound || !links_ok(db, ev, scope.identity) { return {}, 0, false }
	facts.last_order = last
	if keyed {
		stmt, prepared := prepare(db, "SELECT request, publication FROM receipts WHERE manager=?1 AND op=?2 AND key=?3", {scope.identity, i64(req.op), req.key})
		if !prepared { return {}, 0, false }
		defer _ = sqlite3_finalize(stmt)
		rc := sqlite3_step(stmt)
		if rc == SQLITE_ROW {
			stored, stored_ok := column_bytes(stmt, 0, SQLITE_BLOB)
			id, id_ok := column_bytes(stmt, 1, SQLITE_TEXT)
			if !stored_ok || !id_ok || len(id) > len(hit_id) { return {}, 0, false }
			facts.hit = .Same if string(stored) == string(frame) else .Changed
			hit_len = copy(hit_id, id)
		} else if rc != SQLITE_DONE {
			return {}, 0, false
		}
	}
	if req.op != .Send {
		stmt, prepared := prepare(db, "SELECT status, successor FROM publications WHERE manager=?1 AND id=?2", {scope.identity, req.source})
		if !prepared { return {}, 0, false }
		defer _ = sqlite3_finalize(stmt)
		rc := sqlite3_step(stmt)
		if rc == SQLITE_ROW {
			successor, successor_ok := column_bytes(stmt, 1, SQLITE_TEXT)
			if !successor_ok { return {}, 0, false }
			switch sqlite3_column_int64(stmt, 0) {
			case 0: facts.source = .Pending
			case 1: facts.source = .Delivered
			case 2: facts.source = .Failed_Open if len(successor) == 0 else .Failed_Spent
			case: return {}, 0, false
			}
		} else if rc != SQLITE_DONE {
			return {}, 0, false
		}
	}
	return scope, hit_len, true
}

// Rename one run's private history to its first public name. Ordering, receipt
// keys, request bytes and payloads are unchanged.
@(private)
adopt :: proc(db: rawptr, private_name, name: string) -> bool {
	if !execute_sql(db, "PRAGMA defer_foreign_keys=ON") { return false }
	if !execute_sql(db, "UPDATE claims SET manager=?2 WHERE manager=?1", {private_name, name}, 1) { return false }
	for statement in ([?]cstring{
		"UPDATE publications SET manager=?2 WHERE manager=?1",
		"UPDATE receipts SET manager=?2 WHERE manager=?1",
		"UPDATE inbox SET manager=?2 WHERE manager=?1",
	}) {
		if !execute_sql(db, statement, {private_name, name}) { return false }
	}
	return true
}

// Commit claim, request, receipt, message, links, counter and pending state.
@(private)
publish :: proc(db: rawptr, ev: ^Evidence, req: mp.Request, frame: []u8, scope: ^Scope, order: i64, id: string) -> bool {
	run_buf: [24]u8
	run := fmt.bprintf(run_buf[:], "%d", ev.run_id)
	if !scope.stored {
		if !execute_sql(db, "INSERT INTO claims VALUES (?1, ?2, ?3, 0)", {scope.identity, run, ev.binding}, 1) { return false }
	} else if scope.adopt {
		if !adopt(db, scope.identity, req.manager) { return false }
		scope.identity = req.manager
	}
	manager := scope.identity
	source: Message
	defer message_destroy(&source)
	source_chain: [32]u8
	source_chain_len := 0
	body, node := req.body, ""
	if value, has := req.node.?; has { node = value }
	attach: u64
	if value, has := req.attachment.?; has { attach = value }
	if req.op != .Send {
		loaded: bool
		source, loaded = load_message(db, manager, req.source)
		if !loaded { return false }
		body, node, attach = source.body, source.node, source.attachment
		stmt, prepared := prepare(db, "SELECT attach_chain FROM publications WHERE id=?1", {req.source})
		if !prepared { return false }
		defer _ = sqlite3_finalize(stmt)
		if sqlite3_step(stmt) != SQLITE_ROW { return false }
		linked, linked_ok := column_bytes(stmt, 0, SQLITE_BLOB)
		if !linked_ok || len(linked) > 32 { return false }
		source_chain_len = copy(source_chain[:], linked)
	} else if attach != 0 {
		if int(attach) >= len(ev.digests) { return false }
		source_chain = ev.digests[attach]
		source_chain_len = 32
	}
	chain := ev.digests[ev.revision]
	reason := ""
	if value, has := req.reason.?; has { reason = value }
	row := [?]Arg{
		id, manager, order, i64(req.op), req.source, reason, body, node, i64(attach),
		source_chain[:source_chain_len], i64(ev.revision), chain[:],
	}
	if !execute_sql(db, "INSERT INTO publications VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, 0, '')", row[:], 1) { return false }
	// An absent key gets its own receipt identity, so every such call is fresh.
	key_buf: [32]u8
	key := req.key
	if wire, legacy := req.wire.?; legacy && !wire.keyed { key = fmt.bprintf(key_buf[:], "%s%d", mp.PRIVATE_PREFIX, order) }
	if !execute_sql(db, "INSERT INTO receipts VALUES (?1, ?2, ?3, ?4, ?5)", {manager, i64(req.op), key, frame, id}, 1) { return false }
	if !execute_sql(db, "UPDATE claims SET last=?2 WHERE manager=?1 AND last=?3", {manager, order, order - 1}, 1) { return false }
	if req.op == .Retry && !execute_sql(db, "UPDATE publications SET successor=?2 WHERE id=?1 AND status=2 AND successor=''", {req.source, id}, 1) { return false }
	return true
}

@(private)
rollback :: proc(db: rawptr) {
	_ = execute_sql(db, "ROLLBACK")
}

@(private)
halt :: proc(faults: Faults, at: Stop) {
	if faults.stop == at { os.exit(70) }
}

// The second guarded transaction. False leaves the outcome to a verified
// reopen. A constraint refusal by the inbox is a confirmed delivery refusal.
@(private)
dispatch :: proc(db: rawptr, id: string, faults: Faults) -> bool {
	refused := faults.refuse
	if !execute_sql(db, "BEGIN IMMEDIATE") { return false }
	if !refused {
		stmt, prepared := prepare(db, "INSERT INTO inbox SELECT id, manager, ord, body FROM publications WHERE id=?1 AND status=0", {id})
		if !prepared {
			rollback(db)
			return false
		}
		rc := sqlite3_step(stmt)
		changed := sqlite3_changes(db)
		_ = sqlite3_finalize(stmt)
		if rc == SQLITE_CONSTRAINT {
			refused = true
			rollback(db)
			if !execute_sql(db, "BEGIN IMMEDIATE") { return false }
		} else if rc != SQLITE_DONE || changed != 1 {
			rollback(db)
			return false
		}
	}
	status := mp.settle(.Pending, refused)
	if !execute_sql(db, "UPDATE publications SET status=?2 WHERE id=?1 AND status=0", {id, i64(status)}, 1) {
		rollback(db)
		return false
	}
	halt(faults, .Before_Deliver)
	if !execute_sql(db, "COMMIT") {
		rollback(db)
		return false
	}
	halt(faults, .After_Deliver)
	return true
}

// Publish, replay or retry once under the caller's store owner.
execute :: proc(ev: ^Evidence, req: mp.Request, faults: Faults, allocator := context.allocator, channel := mp.Channel.Command) -> (reply: Reply) {
	if code := mp.shape(req); code != .None { return {code = code} }
	if req.run_id != ev.run_id || req.workflow != ev.definition { return {code = .Session_Not_Found} }
	if ev.revision == 0 || ev.revision >= u64(len(ev.digests)) { return {code = .Unavailable} }
	frame_buf: [mp.CANONICAL_MAX]u8
	frame_len, framed := mp.canonical(req, frame_buf[:])
	if !framed { return {code = .Invalid_Input} }
	frame := frame_buf[:frame_len]
	facts := mp.Facts{head_revision = ev.revision, terminal = ev.terminal, outstanding = ev.outstanding, workflow_ok = true, node_ok = true, attachment_ok = true}
	if value, has := req.node.?; has {
		facts.node_ok = false
		for known in ev.nodes {
			if known == value { facts.node_ok = true }
		}
	}
	if value, has := req.attachment.?; has { facts.attachment_ok = value == req.revision }
	db, state := open_ledger(ev)
	if state == .Bad { return {code = .Unavailable} }
	if state == .Absent {
		// Only an admitted first send may create the namespace.
		first := mp.admit(channel, req, facts)
		if first.code != .None { return {code = first.code} }
		if !initialize(ev) { return {code = .Unavailable} }
		db, state = open_ledger(ev)
		if state != .Ready { return {code = .Unavailable} }
	}
	defer _ = sqlite3_close(db)
	if !execute_sql(db, "BEGIN IMMEDIATE") { return {code = .Unavailable} }
	hit_buf: [mp.ID_MAX]u8
	identity_buf: [mp.ID_MAX]u8
	scope, hit_len, trusted := gather(db, ev, req, frame, &facts, hit_buf[:], identity_buf[:])
	if !trusted {
		rollback(db)
		return {code = .Unavailable}
	}
	decision := mp.admit(channel, req, facts)
	if decision.code != .None {
		rollback(db)
		return {code = decision.code}
	}
	id_buf: [mp.ID_MAX]u8
	id := string(hit_buf[:hit_len])
	if decision.fresh {
		id = fmt.bprintf(id_buf[:], "comm-%d-%d", ev.run_id, decision.order)
		if !publish(db, ev, req, frame, &scope, decision.order, id) {
			rollback(db)
			return {code = .Unavailable}
		}
		halt(faults, .Before_Publish)
		if !execute_sql(db, "COMMIT") {
			rollback(db)
			return {code = .Unavailable}
		}
		halt(faults, .After_Publish)
	} else {
		rollback(db)
	}
	message, loaded := load_message(db, scope.identity, id, allocator)
	if !loaded { return {code = .Unavailable} }
	if mp.due(message.status, message.revision, ev.revision, ev.terminal, ev.outstanding) {
		settled := dispatch(db, id, faults)
		message_destroy(&message, allocator)
		if !settled { return {code = .Unavailable} }
		message, loaded = load_message(db, scope.identity, id, allocator)
		if !loaded { return {code = .Unavailable} }
	}
	if message.status == .Delivered &&
	   !count_is(db, "SELECT count(*) FROM inbox i JOIN publications p ON p.id=i.publication WHERE p.id=?1 AND i.manager=p.manager AND i.ord=p.ord AND i.body=p.body", 1, {id}) {
		message_destroy(&message, allocator)
		return {code = .Unavailable}
	}
	_, legacy := req.wire.?
	reply.code = mp.wire_outcome(message.status) if legacy else mp.outcome(message.status)
	reply.found = true
	reply.duplicate = decision.replayed
	reply.message = message
	return
}

// One snapshot of the session, ordered by publication. A missing claim for this
// run is found=false, never an error that reveals another run.
read :: proc(ev: ^Evidence, manager: string, after: i64, limit: int, allocator := context.allocator) -> (reply: Reply) {
	if !mp.opaque_ok(manager, mp.ID_MAX) || after < 0 || limit < 1 || limit > mp.PAGE_MAX { return {code = .Invalid_Input} }
	db, state := open_ledger(ev)
	if state == .Bad { return {code = .Unavailable} }
	if state == .Absent { return }
	defer _ = sqlite3_close(db)
	if !execute_sql(db, "BEGIN") { return {code = .Unavailable} }
	defer rollback(db)
	claimed, trusted := claim_held(db, ev, manager)
	if !trusted { return {code = .Unavailable} }
	if !claimed { return }
	stmt, prepared := prepare(db, MESSAGE_COLUMNS + "WHERE manager=?1 AND ord>?2 ORDER BY ord LIMIT ?3", {manager, after, i64(limit + 1)})
	if !prepared { return {code = .Unavailable} }
	defer _ = sqlite3_finalize(stmt)
	reply.found = true
	reply.next = after
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE { break }
		if rc == SQLITE_ROW && reply.count == limit {
			reply.has_more = true
			break
		}
		if rc != SQLITE_ROW {
			destroy(&reply, allocator)
			return {code = .Unavailable}
		}
		message, ok := read_message(stmt, allocator)
		if !ok {
			destroy(&reply, allocator)
			return {code = .Unavailable}
		}
		reply.messages[reply.count] = message
		reply.count += 1
		reply.next = message.order
	}
	return
}
