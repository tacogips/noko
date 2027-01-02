// Package specialisthost keeps specialist jobs in one private SQLite file.
// Decisions come from odin/specialist. Every mutation runs in one immediate
// transaction with checked row counts.
package specialisthost

import sp "../specialist"
import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

DATABASE_NAME :: "runtime-message-log.sqlite"

@(private) APPLICATION_ID :: 1313756243
@(private) CORE_TABLE_COUNT :: 6
@(private) OPEN_READONLY :: i32(0x1)
@(private) OPEN_READWRITE :: i32(0x2)
@(private) OPEN_NOFOLLOW :: i32(0x01000000)

Status :: enum {
	Ok,
	Absent,
	Unsafe_Path,
	Foreign_Store,
	Store_Failed,
	Not_Found,
	Invalid_Transition,
	Conflict,
	Version_Conflict,
	Delivery_Fence,
	Lease_Held,
	Invalid_Launch_Phase,
}

Access :: enum {
	Read,
	Write,
	Create,
}

Store :: struct {
	db: rawptr,
}

// Opens one absolute private directory component by component. Missing parts are
// created with mode 0700 only when asked.
@(private)
walk :: proc(path: string, create: bool) -> Status {
	if len(path) < 2 || path[0] != '/' {return .Unsafe_Path}
	fd := posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if fd < 0 {return .Unsafe_Path}
	defer _ = posix.close(fd)
	rest := path[1:]
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." || strings.index_byte(part, 0) >= 0 {return .Unsafe_Path}
		// A nil name must not reach openat or mkdirat.
		name, unnamed := strings.clone_to_cstring(part, context.temp_allocator)
		if unnamed != nil {return .Store_Failed}
		next := posix.openat(fd, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
		if next < 0 {
			if posix.errno() != .ENOENT {return .Unsafe_Path}
			if !create {return .Absent}
			if posix.mkdirat(fd, name, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
				return .Unsafe_Path
			}
			next = posix.openat(fd, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
			if next < 0 {return .Unsafe_Path}
		}
		_ = posix.close(fd)
		fd = next
		st: posix.stat_t
		if posix.fstat(fd, &st) != .OK {return .Unsafe_Path}
		mode := transmute(u16)st.st_mode
		if (st.st_uid != posix.geteuid() && st.st_uid != 0) || mode & 0o022 != 0 {return .Unsafe_Path}
	}
	return .Ok
}

// A process holds one set of POSIX record locks per inode, and closing any
// descriptor of that inode drops them all. So one opener creates and closes a
// missing leaf while every other admission of this process waits: none of them
// can lock the database before the creator's close. SQLite runs outside it.
@(private)
leaf_gate: sync.Mutex

when ODIN_TEST {
	// A test pauses the creator before its close, or reports the close as failed
	// after it really closed. No product build has these.
	@(private, thread_local)
	before_leaf_close: proc()
	@(private, thread_local)
	fail_leaf_close: bool
}

// The database leaf must be a private regular file with one link.
@(private)
check_leaf :: proc(directory: i32, create: bool) -> Status {
	sync.mutex_lock(&leaf_gate)
	defer sync.mutex_unlock(&leaf_gate)
	name := cstring(DATABASE_NAME)
	st: posix.stat_t
	if posix.fstatat(posix.FD(directory), name, &st, {.SYMLINK_NOFOLLOW}) != {} {
		if posix.errno() != .ENOENT {return .Unsafe_Path}
		if !create {return .Absent}
		fd := posix.openat(posix.FD(directory), name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd >= 0 {
			when ODIN_TEST {if before_leaf_close != nil {before_leaf_close()}}
			closed := posix.close(fd) == .OK
			when ODIN_TEST {
				if fail_leaf_close {
					fail_leaf_close = false
					closed = false
				}
			}
			// Never retried: the descriptor is gone whatever close reports.
			if !closed {return .Store_Failed}
		} else if posix.errno() != .EEXIST {
			return .Unsafe_Path
		}
		if posix.fstatat(posix.FD(directory), name, &st, {.SYMLINK_NOFOLLOW}) != {} {return .Unsafe_Path}
	}
	mode := transmute(u16)st.st_mode
	if !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() || st.st_nlink != 1 || mode & 0o077 != 0 {
		return .Unsafe_Path
	}
	return .Ok
}

@(private)
SCHEMA := [?]cstring {
	"CREATE TABLE specialist_tasks (task_id TEXT PRIMARY KEY, principal TEXT NOT NULL, request_hash BLOB NOT NULL, owner TEXT, state TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL, capacity_wait INTEGER NOT NULL DEFAULT 0, event_at TEXT NOT NULL)",
	"CREATE TABLE specialist_dispatches (dispatch_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, child_session_id TEXT NOT NULL UNIQUE, state TEXT NOT NULL, launch_phase INTEGER NOT NULL)",
	"CREATE TABLE specialist_outbox (seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL, destination TEXT NOT NULL, payload TEXT NOT NULL, created_at TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'pending', generation INTEGER NOT NULL DEFAULT 0, next_retry_at TEXT, stale_after TEXT, event_id TEXT, account_id TEXT, actor_id TEXT, room_id TEXT, thread_id TEXT, operation TEXT NOT NULL DEFAULT 'lifecycle', remote_receipt_id TEXT)",
	"CREATE TABLE specialist_continuations (id TEXT PRIMARY KEY, task_id TEXT NOT NULL, payload TEXT NOT NULL)",
	"CREATE TABLE specialist_dispatch_reconciliations (dispatch_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, expected_version INTEGER NOT NULL, outcome TEXT NOT NULL, evidence TEXT NOT NULL)",
	"CREATE TABLE specialist_task_catalog_bindings (task_id TEXT PRIMARY KEY, catalog_config_root TEXT NOT NULL, catalog_store_root TEXT NOT NULL, catalog_authority TEXT NOT NULL, workflow_id TEXT NOT NULL, snapshot_sequence INTEGER NOT NULL, revision_digest TEXT NOT NULL, instance_digest TEXT NOT NULL)",
	"CREATE TRIGGER specialist_task_insert_event AFTER INSERT ON specialist_tasks BEGIN INSERT INTO specialist_outbox(task_id,destination,payload,created_at,operation) VALUES(NEW.task_id,NEW.principal,json_object('state',NEW.state,'version',NEW.version,'owner',NEW.owner),NEW.event_at,NEW.state); END",
	"CREATE TRIGGER specialist_task_update_event AFTER UPDATE OF version ON specialist_tasks BEGIN INSERT INTO specialist_outbox(task_id,destination,payload,created_at,operation) VALUES(NEW.task_id,NEW.principal,json_object('state',NEW.state,'version',NEW.version,'owner',NEW.owner),NEW.event_at,CASE WHEN OLD.owner IS NOT NEW.owner THEN 'ownership' ELSE NEW.state END); END",
}

// Added after the six core tables, so older stores are upgraded on first write.
// The trigger copies the recipient of a Matrix task into every outbox row. The
// partial indexes keep the head query small, and the last three keep the job
// looks away from ended tasks. See docs/migration/noko-matrix.md.
@(private)
Extension :: struct {
	name, kind: string,
	// SQLite stores an index or a trigger as exactly this text.
	ddl:        cstring,
}

@(private)
EXTENSIONS := [?]Extension {
	{CLASSIFIER_TABLE, "table", CLASSIFIER_DDL},
	{"specialist_provider_cursors", "table", "CREATE TABLE specialist_provider_cursors (provider TEXT PRIMARY KEY, cursor TEXT NOT NULL)"},
	{"specialist_service_leases", "table", "CREATE TABLE specialist_service_leases (name TEXT PRIMARY KEY, holder TEXT, generation INTEGER NOT NULL, stale_after TEXT NOT NULL)"},
	{"specialist_intake_metadata", "table", "CREATE TABLE specialist_intake_metadata (task_id TEXT PRIMARY KEY, account_id TEXT NOT NULL, actor_id TEXT NOT NULL, room_id TEXT NOT NULL, thread_id TEXT NOT NULL, route TEXT NOT NULL, source_event_id TEXT NOT NULL)"},
	{"specialist_matrix_sends", "table", "CREATE TABLE specialist_matrix_sends (seq INTEGER PRIMARY KEY, first_sent_at TEXT NOT NULL, latched INTEGER NOT NULL DEFAULT 0)"},
	{"specialist_outbox_recipient", "trigger", "CREATE TRIGGER specialist_outbox_recipient AFTER INSERT ON specialist_outbox WHEN EXISTS(SELECT 1 FROM specialist_intake_metadata WHERE task_id=NEW.task_id) BEGIN UPDATE specialist_outbox SET (account_id,actor_id,room_id,thread_id)=(SELECT account_id,actor_id,room_id,thread_id FROM specialist_intake_metadata WHERE task_id=NEW.task_id) WHERE seq=NEW.seq; END"},
	{"specialist_outbox_matrix_room", "index", "CREATE INDEX specialist_outbox_matrix_room ON specialist_outbox(room_id,account_id) WHERE room_id IS NOT NULL AND state NOT IN ('delivered','permanent_failure')"},
	{"specialist_outbox_matrix_task", "index", "CREATE INDEX specialist_outbox_matrix_task ON specialist_outbox(task_id) WHERE room_id IS NOT NULL AND state NOT IN ('delivered','permanent_failure')"},
	{"specialist_tasks_state", "index", "CREATE INDEX specialist_tasks_state ON specialist_tasks(state,task_id)"},
	{"specialist_continuations_task", "index", "CREATE INDEX specialist_continuations_task ON specialist_continuations(task_id,id)"},
	{"specialist_dispatches_task", "index", "CREATE INDEX specialist_dispatches_task ON specialist_dispatches(task_id,state)"},
	TRACKER_ENROLLMENTS, TRACKER_EVENTS, TRACKER_APPROVALS, TRACKER_MAPPINGS,
	TRACKER_CAPTURE, TRACKER_KEEP_EVENT, TRACKER_KEEP_SOURCE, TRACKER_FREEZE_EVENT, TRACKER_KEEP_APPROVAL,
}

@(private)
Missing :: bit_set[0 ..< len(EXTENSIONS)]

when ODIN_TEST {
	// A test lets a rival act before the upgrade takes the writer, or fails the
	// upgrade after that many objects. No product build has these.
	@(private, thread_local)
	before_upgrade: proc()
	@(private, thread_local)
	fail_upgrade_after: int
}

// Which extensions the store lacks. An index or trigger of an owned name with
// another definition, any owned name that is another kind of object, or a name
// that more than one object holds, refuses the store. SQLite keeps triggers
// apart from tables and indexes and matches names without regard to ASCII case,
// so every object of a name is counted. Tables of older writers are admitted by
// name.
@(private)
extensions_missing :: proc(db: rawptr) -> (missing: Missing, status: Status) {
	for extension, i in EXTENSIONS {
		// One row, also for a name that nothing holds.
		row, ok := query(db, "SELECT count(*),min(type),min(sql) FROM sqlite_master WHERE name=?1 COLLATE NOCASE", 3, extension.name)
		if !ok || !row.found {return {}, .Store_Failed}
		if row.integers[0] == 0 {
			missing += {i}
			continue
		}
		if row.integers[0] != 1 || row.texts[1] != extension.kind {return {}, .Foreign_Store}
		if (extension.kind != "table" || extension.name == CLASSIFIER_TABLE || strings.has_prefix(extension.name, "specialist_tracker_")) && row.texts[2] != string(extension.ddl) {return {}, .Foreign_Store}
	}
	return missing, .Ok
}

@(private)
extensions_present :: proc(db: rawptr) -> (present: bool, ok: bool) {
	missing, status := extensions_missing(db)
	return status == .Ok && missing == {}, status == .Ok
}

// The cursor table alone, so that an older store opened read only still shows
// its position. The name ignores ASCII case, as SQLite and the writer do.
@(private)
cursors_present :: proc(db: rawptr) -> (present: bool, ok: bool) {
	row := query(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='specialist_provider_cursors' COLLATE NOCASE", 1) or_return
	return row.integers[0] == 1, true
}

@(private)
// Inside the caller's writer transaction, which makes the look current: only
// what a rival did not add meanwhile is created.
create_extensions :: proc(db: rawptr) -> Status {
	missing, status := extensions_missing(db)
	if status != .Ok {return status}
	made := 0
	for extension, i in EXTENSIONS {
		if i not_in missing {continue}
		if _, done := execute(db, extension.ddl); !done {return .Store_Failed}
		made += 1
		when ODIN_TEST {if made == fail_upgrade_after {return .Store_Failed}}
	}
	missing, status = extensions_missing(db)
	if status != .Ok {return status}
	return .Ok if missing == {} else .Store_Failed
}

@(private)
begin :: proc(db: rawptr) -> bool {
	_, ok := execute(db, "BEGIN IMMEDIATE")
	return ok
}

// Commits an .Ok result and rolls back every other one.
@(private)
finish :: proc(db: rawptr, status: Status) -> Status {
	if status == .Ok {
		if _, ok := execute(db, "COMMIT"); ok {return .Ok}
		_, _ = execute(db, "ROLLBACK")
		return .Store_Failed
	}
	_, _ = execute(db, "ROLLBACK")
	return status
}

@(private)
identify :: proc(db: rawptr) -> (id: i64, objects: i64, ok: bool) {
	app := query(db, "PRAGMA application_id", 1) or_return
	count := query(db, "SELECT count(*) FROM sqlite_master", 1) or_return
	return app.integers[0], count.integers[0], app.found && count.found
}

@(private)
admit_schema :: proc(db: rawptr, access: Access) -> Status {
	id, objects, ok := identify(db)
	if !ok {return .Foreign_Store}
	if id == 0 && objects == 0 {
		if access != .Create {return .Absent}
		if !begin(db) {return .Store_Failed}
		// Another creator may have finished first.
		again, present, read := identify(db)
		if !read {return finish(db, .Store_Failed)}
		if again == 0 && present == 0 {
			for statement in SCHEMA {
				if _, done := execute(db, statement); !done {return finish(db, .Store_Failed)}
			}
			if made := create_extensions(db); made != .Ok {return finish(db, made)}
			// APPLICATION_ID as SQL text. PRAGMA takes no bound values.
			if _, done := execute(db, "PRAGMA application_id=1313756243"); !done {return finish(db, .Store_Failed)}
		}
		if status := finish(db, .Ok); status != .Ok {return status}
		id = APPLICATION_ID
		again_id, _, reread := identify(db)
		if !reread || again_id != APPLICATION_ID {return .Foreign_Store}
	}
	if id != APPLICATION_ID {return .Foreign_Store}
	tables, read := query(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('specialist_tasks','specialist_dispatches','specialist_outbox','specialist_continuations','specialist_dispatch_reconciliations','specialist_task_catalog_bindings')", 1)
	if !read || tables.integers[0] != CORE_TABLE_COUNT {return .Foreign_Store}
	if access == .Read {return .Ok}
	// A current store is only read.
	missing, status := extensions_missing(db)
	if status != .Ok {return status}
	if missing == {} {return .Ok}
	when ODIN_TEST {if before_upgrade != nil {before_upgrade()}}
	if !begin(db) {return .Store_Failed}
	return finish(db, create_extensions(db))
}

// root is an absolute clean directory path. Only .Create may add files.
open_store :: proc(root: string, access: Access, open_directory: proc(path: string) -> i32) -> (Store, Status) {
	create := access == .Create
	if status := walk(root, create); status != .Ok {return {}, status}
	directory := open_directory(root)
	if directory < 0 {return {}, .Unsafe_Path}
	defer _ = posix.close(posix.FD(directory))
	if status := check_leaf(directory, create); status != .Ok {return {}, status}
	// SQLite would open a private temporary database for a nil or empty name, so
	// both allocations are checked before it is called.
	full, unjoined := strings.concatenate({root, "/", DATABASE_NAME}, context.temp_allocator)
	if unjoined != nil {return {}, .Store_Failed}
	path, uncloned := strings.clone_to_cstring(full, context.temp_allocator)
	if uncloned != nil {return {}, .Store_Failed}
	flags := (OPEN_READONLY if access == .Read else OPEN_READWRITE) | OPEN_NOFOLLOW
	db: rawptr
	if sqlite3_open_v2(path, &db, flags, nil) != SQLITE_OK {
		if db != nil {_ = sqlite3_close(db)}
		return {}, .Store_Failed
	}
	status := Status.Store_Failed
	if _, ok := execute(db, "PRAGMA busy_timeout=2000"); ok {
		status = admit_schema(db, access)
	}
	if status != .Ok {
		_ = sqlite3_close(db)
		return {}, status
	}
	return Store{db}, .Ok
}

close_store :: proc(store: ^Store) {
	if store.db != nil {_ = sqlite3_close(store.db)}
	store.db = nil
}

@(private)
stamp :: proc(at: time.Time) -> (out: Stamp) {
	year, month, day := time.date(at)
	hour, minute, second := time.clock_from_time(at)
	_ = fmt.bprintf(out[:], "%04d-%02d-%02dT%02d:%02d:%02dZ", year, int(month), day, hour, minute, second)
	return
}

// SHA-256 over each part prefixed by its big-endian length.
request_hash :: proc(principal, payload: string) -> (digest: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in ([2]string{principal, payload}) {
		size := u64(len(part))
		prefix: [8]u8
		for i in 0 ..< 8 {
			prefix[i] = u8(size >> uint(56 - 8 * i))
		}
		sha2.update(&ctx, prefix[:])
		sha2.update(&ctx, transmute([]u8)part)
	}
	sha2.final(&ctx, digest[:])
	return
}

// Whether stored is the SQL hex() of digest: two uppercase digits for every
// byte. It allocates nothing, so a lack of memory is never taken for a conflict.
@(private)
same_request :: proc(stored: string, digest: [32]u8) -> bool {
	if len(stored) != 2 * len(digest) {return false}
	digits := "0123456789ABCDEF"
	for value, i in digest {
		if stored[2 * i] != digits[value >> 4] || stored[2 * i + 1] != digits[value & 0xf] {return false}
	}
	return true
}

// The admitted catalog identity of one submitted workflow.
Binding :: struct {
	config_root, store_root, authority, workflow: string,
	sequence:                                     i64,
	revision, instance:                           string,
}

// An equal request reuses its rows without resetting progress.
submit :: proc(store: ^Store, task, principal, payload: string, binding: Binding) -> (created: bool, status: Status) {
	db := store.db
	if !begin(db) {return false, .Store_Failed}
	digest := request_hash(principal, payload)
	row, ok := query(db, "SELECT hex(request_hash) FROM specialist_tasks WHERE task_id=?1", 1, task)
	if !ok {return false, finish(db, .Store_Failed)}
	switch sp.intake_decide(row.found, same_request(row.texts[0], digest)) {
	case .Reuse:
		return false, finish(db, .Ok)
	case .Conflict:
		return false, finish(db, .Conflict)
	case .Create:
	}
	now := stamp(time.now())
	tasks, tasks_ok := execute(db, "INSERT INTO specialist_tasks(task_id,principal,request_hash,state,created_at,event_at) VALUES(?1,?2,?3,?4,?5,?5)",
		task, principal, digest[:], sp.state_name(.Queued), now)
	next, next_ok := execute(db, "INSERT INTO specialist_continuations(id,task_id,payload) VALUES(?1,?1,?2)", task, payload)
	bound, bound_ok := execute(db, "INSERT INTO specialist_task_catalog_bindings VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
		task, binding.config_root, binding.store_root, binding.authority, binding.workflow, binding.sequence,
		binding.revision, binding.instance)
	if !tasks_ok || !next_ok || !bound_ok || tasks != 1 || next != 1 || bound != 1 {
		return false, finish(db, .Store_Failed)
	}
	status = finish(db, .Ok)
	return status == .Ok, status
}

// Text fields live in the temporary allocator.
Task :: struct {
	state:     string,
	owner:     string,
	has_owner: bool,
	version:   i64,
}

task_read :: proc(store: ^Store, task: string) -> (Task, Status) {
	row, ok := query(store.db, "SELECT state,owner,version FROM specialist_tasks WHERE task_id=?1", 3, task)
	if !ok {return {}, .Store_Failed}
	if !row.found {return {}, .Not_Found}
	if _, known := sp.parse_state(row.texts[0]); !known {return {}, .Foreign_Store}
	return Task{row.texts[0], row.texts[1], !row.null[1], row.integers[2]}, .Ok
}

// Asks an active task to stop, inside the caller's transaction. Nothing is
// written unless the result is .Ok or .Store_Failed.
@(private)
cancel_locked :: proc(store: ^Store, task: string) -> Status {
	current, status := task_read(store, task)
	if status != .Ok {return status}
	state, _ := sp.parse_state(current.state)
	next, fits := sp.next_version(current.version)
	if !sp.cancel_admit(state) || !fits {return .Invalid_Transition}
	changed, ok := execute(store.db, "UPDATE specialist_tasks SET state=?3,version=?4,event_at=?5 WHERE task_id=?1 AND version=?2",
		task, current.version, sp.state_name(.Cancel_Requested), next, stamp(time.now()))
	if !ok || changed != 1 {return .Store_Failed}
	return .Ok
}

cancel :: proc(store: ^Store, task: string) -> (Task, Status) {
	db := store.db
	if !begin(db) {return {}, .Store_Failed}
	if status := cancel_locked(store, task); status != .Ok {return {}, finish(db, status)}
	after, read := task_read(store, task)
	if read != .Ok {return {}, finish(db, read)}
	return after, finish(db, .Ok)
}

SMOKE_VERSION :: 2

// Claims and starts a synthetic task and removes every row before commit.
smoke :: proc(store: ^Store) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	now := stamp(time.now())
	id := fmt.tprintf("smoke-%d", time.to_unix_nanoseconds(time.now()))
	digest := request_hash("smoke", "synthetic")
	steps := [?]bool{false, false, false}
	n, ok := execute(db, "INSERT INTO specialist_tasks(task_id,principal,request_hash,state,created_at,event_at) VALUES(?1,'smoke',?2,'queued',?3,?3)", id, digest[:], now)
	steps[0] = ok && n == 1
	n, ok = execute(db, "UPDATE specialist_tasks SET owner='smoke',version=1 WHERE task_id=?1 AND version=0 AND owner IS NULL", id)
	steps[1] = ok && n == 1
	n, ok = execute(db, "UPDATE specialist_tasks SET state='running',version=2 WHERE task_id=?1 AND version=1", id)
	steps[2] = ok && n == 1
	task, status := task_read(store, id)
	if steps != {true, true, true} || status != .Ok || task.state != sp.state_name(.Running) || task.version != SMOKE_VERSION {
		return finish(db, .Store_Failed)
	}
	_, outbox_ok := execute(db, "DELETE FROM specialist_outbox WHERE task_id=?1", id)
	removed, removed_ok := execute(db, "DELETE FROM specialist_tasks WHERE task_id=?1", id)
	if !outbox_ok || !removed_ok || removed != 1 {return finish(db, .Store_Failed)}
	return finish(db, .Ok)
}

// The retry times of one send end with it. Non-Matrix sends have none.
@(private)
forget_send :: proc(db: rawptr, seq: i64) -> (removed: int, ok: bool) {
	return execute(db, "DELETE FROM specialist_matrix_sends WHERE seq=?1", seq)
}

// Fences expired deliveries and counts dispatches that still need recovery.
fence :: proc(store: ^Store) -> (fenced, running: i64, status: Status) {
	db := store.db
	if !begin(db) {return 0, 0, .Store_Failed}
	now := stamp(time.now())
	_, forgotten := execute(db, "DELETE FROM specialist_matrix_sends WHERE seq IN (SELECT seq FROM specialist_outbox WHERE state='delivering' AND stale_after<?1)", now)
	changed, ok := execute(db, "UPDATE specialist_outbox SET state='uncertain' WHERE state='delivering' AND stale_after<?1", now)
	row, read := query(db, "SELECT count(*) FROM specialist_dispatches WHERE state='running'", 1)
	if !forgotten || !ok || !read {return 0, 0, finish(db, .Store_Failed)}
	status = finish(db, .Ok)
	if status != .Ok {return 0, 0, status}
	return i64(changed), row.integers[0], .Ok
}

reconcile_delivery :: proc(store: ^Store, event: string, generation: i64, receipt: string) -> Status {
	db := store.db
	if !begin(db) {return .Store_Failed}
	row, ok := query(db, "SELECT count(*) FROM specialist_outbox WHERE event_id=?1 AND generation=?2 AND state='uncertain'", 1, event, generation)
	if !ok {return finish(db, .Store_Failed)}
	// The count joins state and generation, so one row carries both facts.
	exact := row.integers[0] == 1
	if !sp.delivery_admit(exact, exact, len(receipt) > 0) {return finish(db, .Delivery_Fence)}
	// A row that was fenced before the times were removed with it still has them.
	_, forgotten := execute(db, "DELETE FROM specialist_matrix_sends WHERE seq IN (SELECT seq FROM specialist_outbox WHERE event_id=?1 AND generation=?2 AND state='uncertain')",
		event, generation)
	if !forgotten {return finish(db, .Store_Failed)}
	changed, done := execute(db, "UPDATE specialist_outbox SET state='delivered',remote_receipt_id=?3 WHERE event_id=?1 AND generation=?2 AND state='uncertain'",
		event, generation, receipt)
	if !done || changed != 1 {return finish(db, .Store_Failed)}
	return finish(db, .Ok)
}

reconcile_dispatch :: proc(store: ^Store, task, request: string, version: i64, outcome, evidence: string) -> Status {
	if _, known := sp.parse_outcome(outcome); !known || !sp.evidence_admit(evidence) {return .Invalid_Transition}
	kept := sp.evidence_prefix(evidence)
	db := store.db
	if !begin(db) {return .Store_Failed}
	prior, prior_ok := query(db, "SELECT task_id,expected_version,outcome,evidence FROM specialist_dispatch_reconciliations WHERE dispatch_id=?1", 4, request)
	linked, linked_ok := query(db, "SELECT t.version,d.state FROM specialist_tasks t JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.task_id=?1 AND d.dispatch_id=?2", 2, task, request)
	if !prior_ok || !linked_ok {return finish(db, .Store_Failed)}
	decision := sp.reconcile_decide(sp.Reconcile_Facts {
		has_receipt       = prior.found,
		receipt_matches   = prior.texts[0] == task && prior.integers[1] == version && prior.texts[2] == outcome && prior.texts[3] == kept,
		linked            = linked.found,
		version_matches   = linked.integers[0] == version,
		recovery_required = linked.texts[1] == "recovery_required",
	})
	switch decision {
	case .Replay:
		// Nothing was written, so the rollback keeps the store unchanged.
		_, _ = execute(db, "ROLLBACK")
		return .Ok
	case .Conflict:
		return finish(db, .Conflict)
	case .Missing:
		return finish(db, .Not_Found)
	case .Version_Conflict:
		return finish(db, .Version_Conflict)
	case .Invalid_State:
		return finish(db, .Invalid_Transition)
	case .Apply:
	}
	next, fits := sp.next_version(version)
	if !fits {return finish(db, .Invalid_Transition)}
	dispatched, dispatched_ok := execute(db, "UPDATE specialist_dispatches SET state='completed' WHERE dispatch_id=?1 AND state='recovery_required'", request)
	failed, failed_ok := execute(db, "UPDATE specialist_tasks SET state=?3,version=?4,event_at=?5 WHERE task_id=?1 AND version=?2",
		task, version, sp.state_name(.Failed), next, stamp(time.now()))
	saved, saved_ok := execute(db, "INSERT INTO specialist_dispatch_reconciliations(dispatch_id,task_id,expected_version,outcome,evidence) VALUES(?1,?2,?3,?4,?5)",
		request, task, version, outcome, kept)
	if !dispatched_ok || !failed_ok || !saved_ok || dispatched != 1 || failed != 1 || saved != 1 {
		return finish(db, .Store_Failed)
	}
	return finish(db, .Ok)
}
