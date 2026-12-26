#+build darwin
package eventstore

// Private storage of the RC4 claim store. It reuses the descriptor checks, the
// exclusive lock, the pinned SQLite binding and the durable settings of the
// event ledger with its own fixed schema and database name. Neither opener
// accepts the other layout.
//
// Layout of a claim store directory (mode 0700):
//   lock          advisory lock file
//   claim.db      authority, queue, effects and receipts (mode 0600)

import "core:crypto"
import "core:math/rand"
import "core:strconv"
import "core:sys/posix"
import policy "./policy"

@(private)
CLAIM_DB_LEAF :: "claim.db"
@(private)
CLAIM_ENTRIES := [?]string{"lock", "claim.db", "claim.db-journal"}
@(private)
CLAIM_APPLICATION_ID :: 1313555276

@(private)
CLAIM_SCHEMA := [?]cstring {
	"CREATE TABLE meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), instance TEXT NOT NULL CHECK(length(instance) BETWEEN 1 AND 64), version INTEGER NOT NULL CHECK(version=1)) STRICT",
	"CREATE TABLE bindings (routine TEXT NOT NULL CHECK(length(routine) BETWEEN 1 AND 64), generation INTEGER NOT NULL CHECK(generation>=1), owner TEXT NOT NULL CHECK(length(owner) BETWEEN 1 AND 64), execution TEXT NOT NULL CHECK(length(execution) BETWEEN 1 AND 64), revision TEXT NOT NULL CHECK(length(revision) BETWEEN 1 AND 64), deadline INTEGER NOT NULL CHECK(deadline>0), route INTEGER NOT NULL CHECK(route IN (0,1)), PRIMARY KEY(routine,generation), UNIQUE(routine,execution)) STRICT",
	"CREATE TABLE candidates (candidate_id INTEGER PRIMARY KEY, routine TEXT NOT NULL, occurrence TEXT NOT NULL CHECK(length(occurrence) BETWEEN 1 AND 64), generation INTEGER NOT NULL, state INTEGER NOT NULL CHECK(state BETWEEN 0 AND 3), closed_by TEXT, UNIQUE(routine,occurrence,generation), FOREIGN KEY(routine,generation) REFERENCES bindings(routine,generation)) STRICT",
	"CREATE TABLE effects (routine TEXT NOT NULL, occurrence TEXT NOT NULL, candidate_id INTEGER NOT NULL UNIQUE, generation INTEGER NOT NULL, owner TEXT NOT NULL, execution TEXT NOT NULL, revision TEXT NOT NULL, PRIMARY KEY(routine,occurrence), FOREIGN KEY(candidate_id) REFERENCES candidates(candidate_id)) STRICT",
	"CREATE TABLE receipts (request_id TEXT PRIMARY KEY CHECK(length(request_id) BETWEEN 1 AND 64), args BLOB NOT NULL, outcome INTEGER NOT NULL CHECK(outcome BETWEEN 1 AND 6), reason INTEGER NOT NULL CHECK(reason BETWEEN 0 AND 3), routine TEXT NOT NULL, generation INTEGER NOT NULL CHECK(generation>=1), candidate INTEGER NOT NULL CHECK(candidate>=0), winner_generation INTEGER NOT NULL CHECK(winner_generation>=0)) STRICT",
}

// Invariants checked on every open, each as a count that must be zero.
@(private)
CLAIM_INVARIANTS := [?]cstring {
	// Generations of one routine are contiguous.
	"SELECT count(*) FROM (SELECT routine FROM bindings GROUP BY routine HAVING max(generation)-min(generation)+1 != count(*))",
	"SELECT count(*) FROM candidates c WHERE NOT EXISTS (SELECT 1 FROM bindings b WHERE b.routine=c.routine AND b.generation=c.generation)",
	// Only the current generation may still be queued.
	"SELECT count(*) FROM candidates c WHERE c.state=0 AND c.generation != (SELECT max(b.generation) FROM bindings b WHERE b.routine=c.routine)",
	// Every effect is exactly one won candidate with its pinned binding.
	"SELECT count(*) FROM effects e WHERE NOT EXISTS (SELECT 1 FROM candidates c JOIN bindings b ON b.routine=c.routine AND b.generation=c.generation WHERE c.candidate_id=e.candidate_id AND c.routine=e.routine AND c.occurrence=e.occurrence AND c.state=1 AND e.generation=b.generation AND e.owner=b.owner AND e.execution=b.execution AND e.revision=b.revision)",
	"SELECT count(*) FROM candidates c WHERE c.state=1 AND NOT EXISTS (SELECT 1 FROM effects e WHERE e.candidate_id=c.candidate_id)",
}

// Test builds with -define:EVENTSTORE_FAULTS=true read NOKO_CLAIM_FAULT as
// ACTION@POINT. Shipped builds have no fault point and read nothing.
//
//   hold    write "reached POINT" to stdout and wait for one byte on stdin
//   crash   leave the process at once with status 86
//   cancel  raise the cancellation flag
//   fail    report failure at the point
//
// Points: before-lock, before-commit, after-commit.
@(private)
claim_fault :: proc(point: string) -> bool {
	when EVENTSTORE_FAULTS {
		return claim_fault_act(point)
	} else {
		return false
	}
}

@(private = "file")
claim_fault_act :: proc(point: string) -> bool {
	env := posix.getenv("NOKO_CLAIM_FAULT")
	if env == nil {
		return false
	}
	spec := string(env)
	at := -1
	for i in 0 ..< len(spec) {
		if spec[i] == '@' {
			at = i
			break
		}
	}
	if at < 0 || spec[at + 1:] != point {
		return false
	}
	switch spec[:at] {
	case "crash":
		ev_exit(86)
	case "cancel":
		request_cancel()
	case "fail":
		return true
	case "hold":
		line: [64]u8
		n := copy(line[:], "reached ")
		n += copy(line[n:], point)
		n += copy(line[n:], "\n")
		_ = write_all(1, line[:n])
		release: [1]u8
		_ = ev_read(0, &release[0], 1)
	}
	return false
}

@(private)
claim_error :: proc "contextless" (e: Error) -> Claim_Error {
	#partial switch e {
	case .None:
		return .None
	case .Invalid_Input:
		return .Invalid_Input
	case .Missing_Store:
		return .Missing_Store
	case .Unsafe_Store:
		return .Unsafe_Store
	case .Busy:
		return .Busy
	case .Full:
		return .Full
	case .Out_Of_Memory:
		return .Out_Of_Memory
	case .Corrupt, .Conflict:
		// A conditional row count that does not match means inconsistent rows.
		return .Corrupt
	}
	return .Storage
}

@(private)
claim_bound :: proc(h: ^Handle) -> Claim_Error {
	return claim_error(root_bound_leaf(h, CLAIM_DB_LEAF))
}

// Opens and locks a claim store directory. On error nothing stays open. Only
// Init creates files.
@(private)
claim_open :: proc(h: ^Handle, root: string, mode: Mode) -> Claim_Error {
	h^ = {}
	h.root_fd, h.lock_fd, h.inbox_fd, h.sink_fd = -1, -1, -1, -1
	h.mode = mode
	if !path_ok(root) {
		return .Unsafe_Store
	}
	fd, id, res := walk_dir(root)
	switch res {
	case .Missing:
		return .Missing_Store
	case .Unsafe:
		return .Unsafe_Store
	case .Ok:
	}
	h.root_fd, h.root_id = fd, id
	h.root_len = copy(h.root[:], root)
	e := claim_open_files(h)
	if e != .None {
		close_handle(h)
	}
	return e
}

@(private)
claim_open_files :: proc(h: ^Handle) -> Claim_Error {
	allowed: []string
	if h.mode != .Init {
		allowed = CLAIM_ENTRIES[:]
	}
	clean, listed := dir_clean(h.root_fd, allowed)
	if !listed {
		return .Storage
	}
	if !clean {
		return .Unsafe_Store
	}
	if h.mode == .Init {
		fd, made := create_leaf(h.root_fd, "lock")
		if !made {
			return .Storage
		}
		h.lock_fd = fd
	} else {
		fd, errno := open_leaf(h.root_fd, "lock", O_RDWR)
		if fd < 0 {
			return .Missing_Store if errno == ENOENT else .Unsafe_Store
		}
		h.lock_fd = fd
		if _, _, fine := private_file_ok(fd); !fine {
			return .Unsafe_Store
		}
	}
	if lock_fd(h.lock_fd, h.mode != .Read) != .None {
		return .Busy
	}
	journal, jlisted := leaf_exists(h.root_fd, "claim.db-journal")
	if !jlisted {
		return .Storage
	}
	if journal {
		// A killed writer may leave a journal. A writer recovers it. A read-only
		// connection ignores an unsynced one and SQLite refuses a hot one, so
		// inspection stays possible without any repair.
		if h.mode == .Init {
			return .Unsafe_Store
		}
		jfd, _ := open_leaf(h.root_fd, "claim.db-journal", O_RDONLY)
		if jfd < 0 {
			return .Unsafe_Store
		}
		_, _, jfine := private_file_ok(jfd)
		ev_close(jfd)
		if !jfine {
			return .Unsafe_Store
		}
	}
	dbfd: i32
	if h.mode == .Init {
		created: bool
		dbfd, created = create_leaf(h.root_fd, CLAIM_DB_LEAF)
		if !created {
			return .Storage
		}
	} else {
		dberrno: i32
		dbfd, dberrno = open_leaf(h.root_fd, CLAIM_DB_LEAF, O_RDONLY)
		if dbfd < 0 {
			return .Missing_Store if dberrno == ENOENT else .Unsafe_Store
		}
	}
	size, dbid, dbfine := private_file_ok(dbfd)
	ev_close(dbfd)
	if !dbfine || (h.mode == .Init && size != 0) {
		return .Unsafe_Store
	}
	h.db_id = dbid
	n := copy(h.db_path[:PATH_MAX - 1], string(h.root[:h.root_len]))
	n += copy(h.db_path[n:PATH_MAX - 1], "/claim.db")
	if n != h.root_len + 1 + len(CLAIM_DB_LEAF) {
		return .Unsafe_Store
	}
	db, serr := sql_open(cstring(&h.db_path[0]), h.mode == .Read)
	if serr != .None {
		return claim_error(serr)
	}
	h.db = db
	return claim_bound(h)
}

// Checks the structure and invariants and loads the authority and instance.
@(private)
claim_validate :: proc(h: ^Handle) -> Claim_Error {
	if e := sql_expect(h.db, "PRAGMA application_id", CLAIM_APPLICATION_ID); e != .None {
		return claim_error(e)
	}
	if e := sql_expect(h.db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('meta','bindings','candidates','effects','receipts')", 5); e != .None {
		return claim_error(e)
	}
	if e := sql_expect(h.db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','bindings','candidates','effects','receipts'))", 0); e != .None {
		return claim_error(e)
	}
	stmt, perr := sql_prepare(h.db, "SELECT authority, instance, version FROM meta WHERE singleton=1")
	if perr != .None {
		return .Corrupt
	}
	defer _ = sql_finish(stmt)
	if rc := sqlite3_step(stmt); rc != SQLITE_ROW {
		if rc == SQLITE_DONE {
			return .Corrupt
		}
		return claim_error(sql_error(rc))
	}
	an, aok := column_blob(stmt, 0, h.authority[:])
	tn, tok := column_text(stmt, 1, h.instance[:])
	if !aok || an != 16 || !tok || tn == 0 || !column_is_int(stmt, 2) || sqlite3_column_int64(stmt, 2) != 1 {
		return .Corrupt
	}
	h.instance_len = tn
	if sqlite3_step(stmt) != SQLITE_DONE {
		return .Corrupt
	}
	for q in CLAIM_INVARIANTS {
		if e := sql_expect(h.db, q, 0); e != .None {
			return claim_error(e)
		}
	}
	return .None
}

// Creates a claim store in an empty private directory and returns its new
// authority.
claim_store_init :: proc(root, instance: string) -> (authority: [16]u8, err: Claim_Error) {
	if !policy.valid_id(instance) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := claim_open(&h, root, .Init); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if e := sql_execute(h.db, "BEGIN IMMEDIATE"); e != .None {
		return {}, claim_error(e)
	}
	done := false
	defer if !done {
		rollback(&h)
	}
	for statement in CLAIM_SCHEMA {
		if e := sql_execute(h.db, statement); e != .None {
			return {}, claim_error(e)
		}
	}
	half := rand.uint64(crypto.random_generator())
	other := rand.uint64(crypto.random_generator())
	for i in 0 ..< 8 {
		h.authority[i] = u8(half >> (u64(i) * 8))
		h.authority[8 + i] = u8(other >> (u64(i) * 8))
	}
	if e := sql_write(h.db, "INSERT INTO meta(singleton,authority,instance,version) VALUES(1,?1,?2,1)", []Arg{h.authority[:], instance}, 1); e != .None {
		return {}, claim_error(e)
	}
	// A PRAGMA takes no bound parameter. Its statement is written from the one
	// constant into a zeroed stack buffer whose last byte stays the terminator.
	PREFIX :: "PRAGMA application_id="
	// SQLite stores the ID as a signed 32-bit integer of at most ten digits.
	ID_LIMIT :: max(i32)
	DIGITS :: 10
	#assert(CLAIM_APPLICATION_ID > 0 && CLAIM_APPLICATION_ID <= ID_LIMIT)
	pragma: [len(PREFIX) + DIGITS + 1]u8
	copy(pragma[:], PREFIX)
	if _, ok := strconv.write_uint(pragma[len(PREFIX):len(pragma) - 1], u64(CLAIM_APPLICATION_ID), 10); !ok {
		return {}, .Storage
	}
	if e := sql_execute(h.db, cstring(&pragma[0])); e != .None {
		return {}, claim_error(e)
	}
	if e := claim_validate(&h); e != .None {
		return {}, e
	}
	if e := sql_execute(h.db, "COMMIT"); e != .None {
		return {}, .Uncertain
	}
	done = true
	return h.authority, .None
}

// Opens an existing store and binds it to the caller scope.
@(private)
claim_attach :: proc(h: ^Handle, root: string, scope: Claim_Scope, mode: Mode) -> Claim_Error {
	if e := claim_open(h, root, mode); e != .None {
		return e
	}
	if e := claim_validate(h); e != .None {
		return e
	}
	if string(h.instance[:h.instance_len]) != scope.instance {
		return .Wrong_Instance
	}
	if h.authority != scope.authority {
		return .Wrong_Authority
	}
	return .None
}

// One integer row. Missing is found=false. Every column must be an integer and
// there is at most one row.
@(private)
claim_ints :: proc(h: ^Handle, sql: cstring, args: []Arg, out: []i64) -> (found: bool, err: Claim_Error) {
	stmt, perr := sql_prepare(h.db, sql)
	if perr != .None {
		return false, claim_error(perr)
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, args); e != .None {
		return false, claim_error(e)
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return false, .None
	}
	if rc != SQLITE_ROW {
		return false, claim_error(sql_error(rc))
	}
	for i in 0 ..< len(out) {
		if !column_is_int(stmt, i32(i)) {
			return false, .Corrupt
		}
		out[i] = sqlite3_column_int64(stmt, i32(i))
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return false, .Corrupt
	}
	return true, .None
}

@(private)
claim_write :: proc(h: ^Handle, sql: cstring, args: []Arg, want: i32) -> Claim_Error {
	return claim_error(sql_write(h.db, sql, args, want))
}

// Copy of one stored binding.
@(private)
Claim_Row :: struct {
	found:      bool,
	ids:        [3][ID_MAX]u8,
	lens:       [3]int,
	generation: i64,
	deadline:   i64,
	route:      Claim_Route,
}

// The strings of the result point into row.
@(private)
claim_row_binding :: proc(row: ^Claim_Row) -> Claim_Binding {
	return Claim_Binding {
		owner = string(row.ids[0][:row.lens[0]]),
		execution = string(row.ids[1][:row.lens[1]]),
		revision = string(row.ids[2][:row.lens[2]]),
		generation = row.generation,
		deadline = row.deadline,
		route = row.route,
	}
}

@(private)
claim_binding_equal :: proc(a, b: Claim_Binding) -> bool {
	return a.owner == b.owner && a.execution == b.execution && a.revision == b.revision && a.generation == b.generation && a.deadline == b.deadline && a.route == b.route
}

// Loads one generation of a routine. Generation zero selects the latest.
@(private)
claim_load :: proc(h: ^Handle, routine: string, generation: i64, row: ^Claim_Row) -> Claim_Error {
	row^ = {}
	stmt, perr := sql_prepare(h.db, "SELECT owner, execution, revision, generation, deadline, route FROM bindings WHERE routine=?1 AND (?2=0 OR generation=?2) ORDER BY generation DESC LIMIT 1")
	if perr != .None {
		return claim_error(perr)
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{routine, generation}); e != .None {
		return claim_error(e)
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return .None
	}
	if rc != SQLITE_ROW {
		return claim_error(sql_error(rc))
	}
	for i in 0 ..< 3 {
		n, ok := column_text(stmt, i32(i), row.ids[i][:])
		if !ok || !policy.valid_id(string(row.ids[i][:n])) {
			return .Corrupt
		}
		row.lens[i] = n
	}
	if !column_is_int(stmt, 3) || !column_is_int(stmt, 4) || !column_is_int(stmt, 5) {
		return .Corrupt
	}
	row.generation = sqlite3_column_int64(stmt, 3)
	row.deadline = sqlite3_column_int64(stmt, 4)
	route := sqlite3_column_int64(stmt, 5)
	if row.generation < 1 || row.deadline <= 0 || route < 0 || route > 1 {
		return .Corrupt
	}
	row.route = Claim_Route(u8(route))
	if sqlite3_step(stmt) != SQLITE_DONE {
		return .Corrupt
	}
	row.found = true
	return .None
}
