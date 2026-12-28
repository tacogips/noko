#+build darwin
package store

// The only writer of delegated entries. It takes the topic policy shared lock
// first, then the board writer lock, and holds both through publication. The
// clock and the Literal runner are borrowed callbacks for one call.

import wb ".."
import tp "../../topics"
import topicstore "../../topics/store"
import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"

foreign import proposal_libc "system:c"

@(default_calling_convention = "c")
foreign proposal_libc {
	@(private, link_name = "mkdirat")
	proposal_mkdirat :: proc(dir: i32, path: cstring, mode: u16) -> i32 ---
	@(private, link_name = "fchmod")
	proposal_fchmod :: proc(fd: i32, mode: u16) -> i32 ---
}

// Hako's pinned archive, built by the locked mise task build:hako-sqlite.
foreign import proposal_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

@(default_calling_convention = "c")
foreign proposal_sqlite {
	@(private)
	sqlite3_open_v2 :: proc(name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc(db: rawptr) -> i32 ---
	@(private)
	sqlite3_busy_timeout :: proc(db: rawptr, ms: i32) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc(stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc(stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc(stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc(stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc(stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_text :: proc(stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc(stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc(stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc(db: rawptr) -> i32 ---
	@(private)
	sqlite3_get_autocommit :: proc(db: rawptr) -> i32 ---
}

PROPOSAL_DIR :: "bot"
PROPOSAL_DB :: "orchestrator.sqlite"

// Trusted wall seconds. False reports a clock failure.
Clock :: #type proc(ctx: rawptr) -> (seconds: u64, ok: bool)
// Run the pinned local operation. Writes at most len(out) bytes, retains
// neither slice.
Runner :: #type proc(ctx: rawptr, input: []u8, out: []u8) -> (n: int, ok: bool)

Delegation_Reply :: struct {
	result: wb.Result,
	// The policy layer refusal, when the board was never consulted.
	policy: tp.Reason,
}

@(private)
Delegation_Call :: struct {
	store:     ^Store,
	bot:       u64,
	expected:  u64,
	req:       wb.Request,
	sig:       wb.Signature,
	ctx:       rawptr,
	clock:     Clock,
	runner:    Runner,
	allocator: mem.Allocator,
	out:       wb.Result,
}

delegation_apply :: proc(s: ^Store, topic_dir: i32, expected_version: u64, req: wb.Request, sig: wb.Signature, ctx: rawptr, clock: Clock, runner: Runner, allocator := context.allocator) -> (reply: Delegation_Reply) {
	d := req.delegation
	if !d.present || clock == nil || runner == nil {
		reply.result.reason = .Invalid
		return
	}
	call := Delegation_Call{store = s, bot = d.bot, expected = expected_version, req = req, sig = sig, ctx = ctx, clock = clock, runner = runner, allocator = allocator}
	locked :: proc(ctx: rawptr, policy: topicstore.Scoped_Policy) {
		call := cast(^Delegation_Call)ctx
		// One directory cannot be both authorities.
		if policy.device == call.store.device && policy.inode == call.store.inode {
			call.out.reason = .Unsafe_Path
			return
		}
		// The same placement decision as preview. The signed model can only
		// run local work, so no caller value names a node here.
		settings := policy.policy
		if tp.placement(&settings, tp.Candidate{local = true}) != .Eligible {
			call.out.reason = .Not_Authorized
			return
		}
		facts := wb.Policy_Facts{device = policy.device, inode = policy.inode, bot = call.bot, revision = u64(policy.revision), active = policy.life == .Active}
		call.out = run_delegation(call, facts)
	}
	reply.policy = topicstore.with_policy(topic_dir, tp.MainBot_ID(d.bot), req.topic, &call, locked, allocator)
	reply.result = call.out
	return
}

// Run `use` on the committed board while the writer lock is held, so a caller
// can commit a dependent record before any board edit. The state is borrowed
// for the call, may be changed only in memory and is never published.
locked_state :: proc(s: ^Store, ctx: rawptr, use: proc(ctx: rawptr, state: ^wb.State), allocator := context.allocator) -> wb.Reason {
	if s.needs_reload {return .Indeterminate}
	if sys_flock(s.dir, 2 | 4) != 0 {
		return sys_errno()^ == EWOULDBLOCK ? wb.Reason.Busy : wb.Reason.IO
	}
	defer sys_flock(s.dir, 8)
	state, why := load(s, allocator)
	if why != .None {return why}
	defer wb.state_release(&state)
	use(ctx, &state)
	return .None
}

// Durability barriers before a repeated request is confirmed.
@(private)
image_barrier :: proc(s: ^Store) -> wb.Reason {
	fd := i32(posix_open_image(s.dir))
	if fd < 0 {return .Indeterminate}
	defer posix_close(fd)
	if !sync_fd(fd) || fullsync(fd) != .None || !sync_fd(s.dir) {return .Indeterminate}
	return .None
}

@(private)
run_delegation :: proc(call: ^Delegation_Call, facts: wb.Policy_Facts) -> (r: wb.Result) {
	s := call.store
	if s.needs_reload {
		r.reason = .Indeterminate
		return
	}
	if sys_flock(s.dir, 2 | 4) != 0 {
		r.reason = .IO
		if sys_errno()^ == EWOULDBLOCK {r.reason = .Busy}
		return
	}
	defer sys_flock(s.dir, 8)
	state, why := load(s, call.allocator)
	if why != .None {
		r.reason = why
		return
	}
	defer wb.state_release(&state)
	at, ok := call.clock(call.ctx)
	if !ok {
		r.reason = .Clock_Regressed
		return
	}
	// The candidate is checked and applied in memory only. Nothing is
	// visible until publication below.
	r = wb.delegation_apply(&state, call.expected, call.req, call.sig, at, facts)
	if r.replayed {
		if b := image_barrier(s); b != .None {r = wb.Result{reason = b}}
		return
	}
	if r.reason != .None || !r.changed {return}
	refuse :: proc(r: wb.Result, why: wb.Reason) -> wb.Result {
		return wb.Result{reason = why, version = r.version - 1}
	}
	if call.req.delegation.route == .Run {
		input, found := wb.delegation_input(&state, call.req.task)
		if !found {return refuse(r, .Bad_Evidence)}
		out: [wb.MAX_TEXT]u8
		n, ran := call.runner(call.ctx, input, out[:])
		if !ran || n < 1 || n > len(out) || string(out[:n]) != string(call.req.payload) || wb.sha256(out[:n]) != call.req.ref {
			return refuse(r, .Bad_Evidence)
		}
		sealed, sok := call.clock(call.ctx)
		if !sok || sealed < at {return refuse(r, .Clock_Regressed)}
		if sealed >= call.req.delegation.prior_deadline {return refuse(r, .Lease_Expired)}
	}
	image, ierr := encode_image(&state, call.allocator)
	if ierr != .None {return refuse(r, ierr)}
	defer delete(image, call.allocator)
	if pr := publish(s, image, state.version); pr != .None {
		r.reason = pr
		r.changed = pr == .Indeterminate
		if pr != .Indeterminate {r.version = state.version - 1}
	}
	return
}

// Local Drone proposal resolution in <root>/bot/orchestrator.sqlite. Every
// handle stays private, every value is bound and every call is one immediate
// transaction on a connection that closes before the call returns.

@(private)
PROPOSAL_OPEN_FLAGS :: 0x2 | 0x01000000 // read and write, no link following
@(private)
PROPOSAL_BUSY_MS :: 5000
@(private)
PROPOSAL_ROOT_MAX :: 900

@(private)
PROPOSAL_SCHEMA := [?]cstring {
	"CREATE TABLE IF NOT EXISTS proposals (proposal_id TEXT PRIMARY KEY, drone_id TEXT NOT NULL, digest TEXT NOT NULL, preview_json TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL, decided_at INTEGER, origin TEXT NOT NULL)",
	"CREATE TABLE IF NOT EXISTS approval_tokens (grant_id TEXT PRIMARY KEY, digest TEXT NOT NULL, issuer TEXT NOT NULL, origin TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0)",
	"CREATE TABLE IF NOT EXISTS inbox_commands (idempotency_key TEXT PRIMARY KEY, command_kind TEXT NOT NULL, proposal_id TEXT NOT NULL, created_at INTEGER NOT NULL)",
}

@(private)
PROPOSAL_STATUS_NAMES := [wb.Proposal_Status]string {
	.Pending  = "Pending",
	.Approved = "Approved",
	.Rejected = "Rejected",
	.Expired  = "Expired",
}

@(private)
Proposal_Value :: union {
	string,
	i64,
}

@(private)
proposal_path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > PROPOSAL_ROOT_MAX || path[0] != '/' {return false}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 {return false}
			continue
		}
		part := path[start:i]
		start = i + 1
		if len(part) == 0 || part == "." || part == ".." {return false}
	}
	return true
}

@(private)
proposal_private_dir :: proc(fd: i32) -> (Meta, bool) {
	m, ok := fd_meta(fd)
	return m, ok && dir_ok(m) && acl_private(fd)
}

// Walk from the filesystem root without following a link. Not_Found means a
// component is absent.
@(private)
proposal_open_root :: proc(root: string) -> (fd: i32, why: wb.Proposal_Error) {
	if !proposal_path_ok(root) {return -1, .Unsafe_Store}
	cur := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if cur < 0 {return -1, .IO}
	start := 1
	for i in 1 ..= len(root) {
		if i < len(root) && root[i] != '/' {continue}
		name, cerr := strings.clone_to_cstring(root[start:i], context.temp_allocator)
		start = i + 1
		if cerr != nil {
			posix.close(posix.FD(cur))
			return -1, .Out_Of_Memory
		}
		child := i32(posix.openat(posix.FD(cur), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		err := sys_errno()^
		posix.close(posix.FD(cur))
		if child < 0 {return -1, err == ENOENT ? .Not_Found : .Unsafe_Store}
		cur = child
	}
	if _, ok := proposal_private_dir(cur); !ok {
		posix.close(posix.FD(cur))
		return -1, .Unsafe_Store
	}
	return cur, .None
}

// The private bot directory and database. With create false nothing is made.
@(private)
proposal_open_files :: proc(root: string, create: bool) -> (dir: i32, file: Meta, why: wb.Proposal_Error) {
	root_fd := proposal_open_root(root) or_return
	defer posix.close(posix.FD(root_fd))
	dir = i32(posix.openat(posix.FD(root_fd), PROPOSAL_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {
		if sys_errno()^ != ENOENT {return -1, {}, .Unsafe_Store}
		if !create {return -1, {}, .Not_Found}
		if proposal_mkdirat(root_fd, PROPOSAL_DIR, 0o700) != 0 {return -1, {}, .IO}
		dir = i32(posix.openat(posix.FD(root_fd), PROPOSAL_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		if dir < 0 {return -1, {}, .Unsafe_Store}
		if proposal_fchmod(dir, 0o700) != 0 {
			posix.close(posix.FD(dir))
			return -1, {}, .IO
		}
	}
	held, dir_private := proposal_private_dir(dir)
	if !dir_private {
		posix.close(posix.FD(dir))
		return -1, {}, .Unsafe_Store
	}
	fd := i32(posix.openat(posix.FD(dir), PROPOSAL_DB, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		err := sys_errno()^
		if err != ENOENT {
			posix.close(posix.FD(dir))
			return -1, {}, .Unsafe_Store
		}
		if !create {
			posix.close(posix.FD(dir))
			return -1, {}, .Not_Found
		}
		fd = i32(posix.openat(posix.FD(dir), PROPOSAL_DB, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd < 0 || proposal_fchmod(fd, 0o600) != 0 {
			if fd >= 0 {posix.close(posix.FD(fd))}
			posix.close(posix.FD(dir))
			return -1, {}, .IO
		}
	}
	// Closed before SQLite opens the path so no close of ours drops its locks.
	found, ok := fd_meta(fd)
	safe := ok && file_ok(found, held.device) && acl_private(fd)
	posix.close(posix.FD(fd))
	journal, present, checked := named_meta(dir, PROPOSAL_DB + "-journal")
	if !safe || !checked || (present && !file_ok(journal, held.device)) {
		posix.close(posix.FD(dir))
		return -1, {}, .Unsafe_Store
	}
	return dir, found, .None
}

@(private)
proposal_rc :: proc(rc: i32) -> wb.Proposal_Error {
	switch rc & 255 {
	case 0, 100, 101: return .None
	case 5, 6: return .Busy
	case 7: return .Out_Of_Memory
	// A generic SQL error here means the stored layout is not the expected one.
	case 1, 11, 19, 26: return .Corrupt
	}
	return .IO
}

@(private)
proposal_prepare :: proc(db: rawptr, sql: cstring, args: []Proposal_Value) -> (stmt: rawptr, why: wb.Proposal_Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != 0 {
		if stmt != nil {sqlite3_finalize(stmt)}
		return nil, proposal_rc(rc)
	}
	for arg, i in args {
		switch v in arg {
		case string:
			// A non-nil pointer keeps empty text distinct from NULL. SQLite copies.
			empty: u8
			data: rawptr = raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_text(stmt, i32(i + 1), data, i32(len(v)), rawptr(~uintptr(0)))
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		}
		if rc != 0 {
			sqlite3_finalize(stmt)
			return nil, proposal_rc(rc)
		}
	}
	return stmt, .None
}

@(private)
proposal_exec :: proc(db: rawptr, sql: cstring, args: ..Proposal_Value) -> wb.Proposal_Error {
	stmt := proposal_prepare(db, sql, args) or_return
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {return .None}
		if rc != 100 {return proposal_rc(rc)}
	}
}

// Text borrowed until the statement steps or is finalized.
@(private)
proposal_text :: proc(stmt: rawptr, col: i32) -> (string, bool) {
	if sqlite3_column_type(stmt, col) != 3 {return "", false}
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n < 0 {return "", false}
	return string((cast([^]u8)data)[:n]), true
}

@(private)
Proposal_Conn :: struct {
	db:  rawptr,
	dir: i32,
	file: Meta,
}

// Rolls back whatever was not committed.
@(private)
proposal_close :: proc(c: ^Proposal_Conn) {
	if c.db != nil {
		if sqlite3_get_autocommit(c.db) == 0 {_ = proposal_exec(c.db, "ROLLBACK")}
		sqlite3_close(c.db)
		c.db = nil
	}
	if c.dir >= 0 {posix.close(posix.FD(c.dir))}
	c.dir = -1
}

// One checked connection inside an immediate transaction with the schema.
@(private)
proposal_open :: proc(root: string, create: bool) -> (c: Proposal_Conn, why: wb.Proposal_Error) {
	c.dir = -1
	defer if why != .None {proposal_close(&c)}
	dir, file := proposal_open_files(root, create) or_return
	c.dir, c.file = dir, file
	path, perr := strings.concatenate({root, "/", PROPOSAL_DIR, "/", PROPOSAL_DB}, context.temp_allocator)
	if perr != nil {return c, .Out_Of_Memory}
	name, nerr := strings.clone_to_cstring(path, context.temp_allocator)
	if nerr != nil {return c, .Out_Of_Memory}
	if rc := sqlite3_open_v2(name, &c.db, PROPOSAL_OPEN_FLAGS, nil); rc != 0 {return c, proposal_rc(rc)}
	named, found, ok := named_meta(c.dir, PROPOSAL_DB)
	if !ok || !found || named.inode != file.inode || named.device != file.device {return c, .Unsafe_Store}
	if sqlite3_busy_timeout(c.db, PROPOSAL_BUSY_MS) != 0 {return c, .IO}
	proposal_exec(c.db, "PRAGMA foreign_keys = ON") or_return
	proposal_exec(c.db, "PRAGMA trusted_schema = OFF") or_return
	proposal_exec(c.db, "PRAGMA synchronous = FULL") or_return
	proposal_exec(c.db, "BEGIN IMMEDIATE") or_return
	for sql in PROPOSAL_SCHEMA {
		proposal_exec(c.db, sql) or_return
	}
	return c, .None
}

@(private)
proposal_commit :: proc(c: ^Proposal_Conn) -> wb.Proposal_Error {
	why := proposal_exec(c.db, "COMMIT")
	// A commit that ended the transaction with an error cannot be classified.
	if why != .None && sqlite3_get_autocommit(c.db) != 0 {return .IO}
	return why
}

// Resolve one pending proposal at most once. A missing store, unknown or already
// resolved proposal changes nothing. Only an approval writes a human token and
// a continuation intent, in the same transaction as the status.
proposal_decide_store :: proc(root, proposal_id: string, decision: wb.Proposal_Decision, now_sec: i64) -> (outcome: wb.Proposal_Outcome) {
	if !wb.proposal_id_valid(proposal_id) {return {err = .Invalid_Proposal}}
	c, why := proposal_open(root, false)
	if why != .None {return {err = why}}
	defer proposal_close(&c)
	stmt, perr := proposal_prepare(c.db, "SELECT digest, status, created_at, decided_at, origin FROM proposals WHERE proposal_id = ?1", {proposal_id})
	if perr != .None {return {err = perr}}
	record: wb.Proposal_Record
	digest, origin: string
	found, corrupt, exhausted := false, false, false
	rc := sqlite3_step(stmt)
	if rc == 100 {
		found = true
		digest_view, digest_ok := proposal_text(stmt, 0)
		status_view, status_ok := proposal_text(stmt, 1)
		origin_view, origin_ok := proposal_text(stmt, 4)
		known := false
		for status in wb.Proposal_Status {
			if status_ok && PROPOSAL_STATUS_NAMES[status] == status_view {record.status, known = status, true}
		}
		record.created_at = sqlite3_column_int64(stmt, 2)
		record.has_decided_at = sqlite3_column_type(stmt, 3) == 1
		if record.has_decided_at {record.decided_at = sqlite3_column_int64(stmt, 3)}
		corrupt = !digest_ok || !origin_ok || !known || sqlite3_column_type(stmt, 2) != 1
		if !corrupt {
			derr, oerr: mem.Allocator_Error
			digest, derr = strings.clone(digest_view, context.temp_allocator)
			origin, oerr = strings.clone(origin_view, context.temp_allocator)
			exhausted = derr != nil || oerr != nil
		}
	}
	sqlite3_finalize(stmt)
	if rc != 100 && rc != 101 {return {err = proposal_rc(rc)}}
	if corrupt {return {err = .Corrupt}}
	if exhausted {return {err = .Out_Of_Memory}}
	if found {
		if guard := turn_legacy_guard(c.db, proposal_id, origin); guard != .None {return {err = guard}}
	}
	outcome = wb.proposal_decide(found, record, decision, now_sec)
	if outcome.err != .None && outcome.err != .Expired {return}
	if werr := proposal_exec(c.db, "UPDATE proposals SET status = ?2, decided_at = ?3 WHERE proposal_id = ?1 AND status = 'Pending'", proposal_id, PROPOSAL_STATUS_NAMES[outcome.next_status], outcome.decided_at); werr != .None {
		return {err = werr}
	}
	if sqlite3_changes(c.db) != 1 {return {err = .Already_Decided}}
	if outcome.issue_token {
		raw: [16]u8
		crypto.rand_bytes(raw[:])
		grant: [32]u8
		hex := "0123456789abcdef"
		for b, i in raw {
			grant[2 * i], grant[2 * i + 1] = hex[b >> 4], hex[b & 15]
		}
		if werr := proposal_exec(c.db, "INSERT INTO approval_tokens(grant_id, digest, issuer, origin, revoked) VALUES(?1, ?2, 'Human', ?3, 0)", string(grant[:]), digest, origin); werr != .None {
			return {err = werr}
		}
	}
	if outcome.enqueue_continuation {
		key, kerr := strings.concatenate({"continue-approved:", proposal_id}, context.temp_allocator)
		if kerr != nil {return {err = .Out_Of_Memory}}
		if werr := proposal_exec(c.db, "INSERT INTO inbox_commands(idempotency_key, command_kind, proposal_id, created_at) VALUES(?1, 'ContinueApproved', ?2, ?3)", key, proposal_id, now_sec); werr != .None {
			return {err = werr}
		}
	}
	if werr := proposal_commit(&c); werr != .None {return {err = werr}}
	return
}

// Add one pending proposal, creating the private store when it is absent. The
// producer side of the local store, used by fixtures under private roots.
proposal_seed_store :: proc(root, proposal_id, drone_id, digest, preview_json: string, created_at: i64, origin: string) -> wb.Proposal_Error {
	if !wb.proposal_id_valid(proposal_id) {return .Invalid_Proposal}
	c := proposal_open(root, true) or_return
	defer proposal_close(&c)
	proposal_exec(c.db, "INSERT INTO proposals(proposal_id, drone_id, digest, preview_json, status, created_at, decided_at, origin) VALUES(?1, ?2, ?3, ?4, 'Pending', ?5, NULL, ?6)", proposal_id, drone_id, digest, preview_json, created_at, origin) or_return
	return proposal_commit(&c)
}
