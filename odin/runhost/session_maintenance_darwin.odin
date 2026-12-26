#+build darwin
package runhost

// `noko session reconcile` and `noko session prune` over one explicitly located
// local profile. Each run is reopened exactly as status confirms it, under an
// existing store owner, and odin/sessionmaintenance decides. Run history is
// always retained. Only an owned artifact directory is ever removed.
// See docs/migration/noko-session-maintenance.md.

import fpl "../flowplan"
import fr "../flowrun"
import lc "../localconfig"
import rs "../runstate"
import st "../runstore"
import sc "../sessioncli"
import sd "../sessiondirectory"
import sm "../sessionmaintenance"
import tr "../taskreconcile"
import "core:encoding/json"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import maint_libc "system:c"

@(default_calling_convention = "c")
foreign maint_libc {
	@(private, link_name = "renameatx_np")
	maint_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
MAINT_RENAME_EXCL :: 4
@(private)
MAINT_MARKER :: ".noko-artifact-owner.json"
@(private)
MAINT_MARKER_BYTES :: 64 * 1024
@(private)
MAINT_MARKER_VERSION :: 1
@(private)
MAINT_KEPT_PREFIX :: ".noko-kept-"
@(private)
MAINT_CLEANUP_PREFIX :: ".noko-cleanup-"
@(private)
MAINT_STAGE_PREFIX :: ".noko-quarantine-"
@(private)
MAINT_RECORD_BYTES :: 2048
@(private)
MAINT_TREE_DEPTH :: 8
@(private)
MAINT_TREE_ENTRIES :: 1024
@(private)
MAINT_MAX_WORKFLOWS :: 64
@(private)
MAINT_OUTPUT_BYTES :: 1 << 19

@(private)
MAINT_ERROR :: "noko session: error: "

// A session or owner release that did not succeed. Nothing is done after it.
@(private)
MAINT_RELEASE_FAILURE :: "release failed"

@(private)
MAINT_SCOPE_MESSAGE :: MAINT_ERROR + "session prune does not accept --scope. Remove --scope to process only the configured database store.\n"

@(private)
MAINT_RECONCILE_HELP :: "usage: noko session reconcile --profile-dir ROOT --profile NAME [--session ID]... [--abandoned-after-hours H] [--apply] [--output json|text]\n" +
	"Stops an idle local literal run whose deadline has expired. Without --apply nothing changes.\n" +
	"Without --profile-dir and --profile it marks abandoned running sessions of the configured database as stalled.\n"
@(private)
MAINT_PRUNE_HELP :: "usage: noko session prune --profile-dir ROOT --profile NAME [--dry-run] [--retention-hours H] [--max-families N] [--workflow-id ID]... [--output json]\n" +
	"Removes only artifact directories owned by the configured store. Run history is retained.\n" +
	"Kept directories are listed in skippedArtifacts. --scope is not accepted.\n"

// Private fault and race seam. False fails the step as an IO failure would.
@(private)
Maint_Point :: enum u8 {
	Before_Owner, // after discovery, before the owner is taken
	After_Intent, // cleanup intent is durable, nothing moved
	After_Stage, // the directory is renamed, not yet synced
	Before_Delete, // the rename is durable, nothing unlinked
	Before_Record, // a kept location is about to be written or cleared
}

@(private)
Maint_Hook :: #type proc(ctx: rawptr, point: Maint_Point, run_id: u64) -> bool

@(private)
Maint_Args :: struct {
	prune, apply, text:   bool,
	root, name:           string,
	hours, max_families:  u64,
	sessions:             [sd.MAX_ROWS]u64,
	session_n:            int,
	database:             bool, // reconcile the configured database, not a profile
	opaque:               [sd.MAX_ROWS]string, // session ids of the database form
	workflows:            [MAINT_MAX_WORKFLOWS]string,
	workflow_n:           int,
}

@(private)
Maint :: struct {
	args:        Maint_Args,
	platform:    Platform,
	a:           mem.Allocator,
	hook:        Maint_Hook,
	hook_ctx:    rawptr,
	loc:         lc.Locator,
	revision:    u64,
	store_buf:   [lc.MAX_PATH_BYTES + 1]u8,
	arts_buf:    [lc.MAX_PATH_BYTES + 1]u8,
	store, arts: string,
	exclusive:   bool, // both leaves are the profile defaults
	store_fd:    i32,
	device:      u64,
	inode:       u64,
	independent: bool,
}

session_maintenance_main :: proc(args: []string) -> int {
	return session_maintenance_run(args, native_platform(), context.allocator)
}

@(private)
maint_write :: proc(platform: Platform, stream: fr.Stream, data: string) -> bool {
	return platform.write != nil && platform.write(platform.ctx, stream, data)
}

@(private)
maint_usage :: proc(platform: Platform, detail: string) -> int {
	storage: [512]u8
	b := Builder{buf = storage[:], ok = true}
	bput(&b, MAINT_ERROR)
	bput(&b, "usage")
	if detail != "" {
		bput(&b, " ")
		bput(&b, detail)
	}
	bput(&b, "\n")
	_ = maint_write(platform, .Err, string(storage[:b.n]))
	return 2
}

@(private)
maint_fail :: proc(platform: Platform, reason: string) -> int {
	storage: [256]u8
	b := Builder{buf = storage[:], ok = true}
	bput(&b, MAINT_ERROR)
	bput(&b, reason)
	bput(&b, "\n")
	_ = maint_write(platform, .Err, string(storage[:b.n]))
	return 1
}

// Parses the whole argv before any IO. A nonzero code is already reported.
@(private)
maint_parse :: proc(args: []string, platform: Platform, out: ^Maint_Args) -> (code: int, done: bool) {
	out.prune = args[0] == "prune"
	out.apply = out.prune
	out.hours, out.max_families = sm.DEFAULT_HOURS, sm.DEFAULT_MAX_FAMILIES
	seen_root, seen_name, seen_hours, seen_max, seen_flag, seen_output := false, false, false, false, false, false
	if len(args) == 2 && args[1] == "--help" {
		if !maint_write(platform, .Out, MAINT_PRUNE_HELP if out.prune else MAINT_RECONCILE_HELP) {
			return maint_fail(platform, "write failed"), true
		}
		return 0, true
	}
	out.database = !out.prune
	for arg in args[1:] {
		if arg == "--profile-dir" || arg == "--profile" {out.database = false}
	}
	for i := 1; i < len(args); i += 1 {
		flag := args[i]
		if out.prune && (flag == "--scope" || (len(flag) > 8 && flag[:8] == "--scope=")) {
			_ = maint_write(platform, .Err, MAINT_SCOPE_MESSAGE)
			return 2, true
		}
		if flag == "--session-store" || flag == "--artifact-root" {return maint_usage(platform, flag), true}
		if flag == "--apply" && !out.prune {
			if seen_flag {return maint_usage(platform, flag), true}
			seen_flag, out.apply = true, true
			continue
		}
		if flag == "--dry-run" && out.prune {
			if seen_flag {return maint_usage(platform, flag), true}
			seen_flag, out.apply = true, false
			continue
		}
		if i + 1 >= len(args) {return maint_usage(platform, ""), true}
		i += 1
		value := args[i]
		ok := false
		switch flag {
		case "--profile-dir":
			ok, seen_root, out.root = !seen_root, true, value
		case "--profile":
			ok, seen_name, out.name = !seen_name, true, value
		case "--output":
			ok = !seen_output && (value == "json" || (value == "text" && !out.prune))
			seen_output, out.text = true, value == "text"
		case "--abandoned-after-hours", "--retention-hours":
			v, parsed := canonical_u64(value)
			_, fits := sm.hours_ms(v)
			ok = parsed && fits && !seen_hours && out.prune == (flag == "--retention-hours")
			seen_hours, out.hours = true, v
		case "--max-families":
			v, parsed := canonical_u64(value)
			ok = out.prune && parsed && !seen_max && v > 0 && v <= sd.MAX_ROWS
			seen_max, out.max_families = true, v
		case "--session":
			if out.database {
				ok = sc.session_id_ok(value) && out.session_n < len(out.opaque)
				for j in 0 ..< out.session_n {ok = ok && out.opaque[j] != value}
				if ok {
					out.opaque[out.session_n] = value
					out.session_n += 1
				}
				break
			}
			id, parsed := canonical_run_id(value)
			ok = !out.prune && parsed && out.session_n < len(out.sessions)
			for j in 0 ..< out.session_n {ok = ok && out.sessions[j] != id}
			if ok {
				out.sessions[out.session_n] = id
				out.session_n += 1
			}
		case "--workflow-id":
			ok = out.prune && sd.workflow_ok(value) && out.workflow_n < len(out.workflows)
			for j in 0 ..< out.workflow_n {ok = ok && out.workflows[j] != value}
			if ok {
				out.workflows[out.workflow_n] = value
				out.workflow_n += 1
			}
		}
		if !ok {return maint_usage(platform, ""), true}
	}
	if !out.database && (!seen_root || !seen_name) {return maint_usage(platform, ""), true}
	return 0, false
}

@(private)
Maint_Database_Row :: struct {
	id:      string,
	applied: bool,
	reason:  string,
}

// What one read of a stored row shows.
@(private)
Maint_Stored :: struct {
	header, status, updated: string,
	local, present:          bool,
}

@(private)
maint_stored :: proc(db: rawptr, id: string, a: mem.Allocator) -> (out: Maint_Stored, ok: bool) {
	total := 0
	header, found, read := history_one(db, "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1", id, &total, a)
	if !read {return}
	if !found {return out, true}
	value, error := json.parse(transmute([]u8)header, .JSON, true, a)
	if error != .None {return}
	object := value.(json.Object) or_return
	status := object["status"].(json.String) or_return
	updated := object["updatedAt"].(json.String) or_return
	out = {header = header, status = string(status), updated = string(updated), present = true, local = true}
	owned := history_has_table(db, "workflow_execution_owners") or_return
	if owned {
		n := task_count(db, "SELECT count(*) FROM workflow_execution_owners WHERE session_id=?1 AND owner=?2", []Task_Arg{id, sc.LOCAL_OWNER}) or_return
		out.local = n == 1
	}
	return out, true
}

@(private)
maint_retired :: proc(db: rawptr, id: string) -> (retired, ok: bool) {
	for table, i in ([]string{"session_retention_tombstones", "session_message_retention_tombstones"}) {
		present := history_has_table(db, table) or_return
		if !present {continue}
		query: cstring = "SELECT count(*) FROM session_retention_tombstones WHERE session_id=?1" if i == 0 else "SELECT count(*) FROM session_message_retention_tombstones WHERE session_id=?1"
		n := task_count(db, query, []Task_Arg{id}) or_return
		if n != 0 {return true, true}
	}
	return false, true
}

@(private)
maint_database_facts :: proc(m: ^Maint, seen, fresh: Maint_Stored, cutoff: tr.Instant, locked, retired: bool) -> sm.Sqlite_Reconcile_Facts {
	updated, parsed := tr.parse_rfc3339(fresh.updated)
	return {
		local_owner = fresh.local,
		locked = locked,
		retired = retired,
		expected_running = seen.status == sc.STATUS_NAMES[.Running],
		observed_running = fresh.status == sc.STATUS_NAMES[.Running],
		status_unchanged = fresh.status == seen.status,
		updated_at_unchanged = fresh.updated == seen.updated,
		old_enough_utc = parsed && !tr.before(cutoff, updated),
		apply = m.args.apply,
	}
}

// One selected row. The write is fenced on the header bytes read in the same
// transaction.
@(private)
maint_database_one :: proc(m: ^Maint, db: rawptr, database, id: string, seen: Maint_Stored, cutoff: tr.Instant) -> (row: Maint_Database_Row, ok: bool) {
	row = {id = id, reason = "protected"}
	locked := false
	fd := posix.FD(-1)
	defer if fd >= 0 {posix.close(fd)}
	if m.args.apply {
		taken, held, opened := lock_session(database, id, m.a)
		if !opened {return}
		fd, locked = taken, held
	} else {
		held, probed := history_lock_held(database, id, m.a)
		if !probed {return}
		locked = held
	}
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Owner, 0) {return}
	if !task_write(db, "BEGIN IMMEDIATE" if m.args.apply else "BEGIN") {return}
	committed := false
	defer if !committed {_ = task_write(db, "ROLLBACK")}
	fresh := maint_stored(db, id, m.a) or_return
	retired := maint_retired(db, id) or_return
	decision := sm.sqlite_reconcile_decide(maint_database_facts(m, seen, fresh, cutoff, locked, retired))
	switch decision.reason {
	case .Protected:         row.reason = "protected"
	case .Candidate:         row.reason = "candidate"
	case .Changed:           row.reason = "changed"
	case .Locked_Or_Retired: row.reason = "locked or retired"
	}
	if !decision.commit {return row, true}
	now := tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
	if updated, parsed := tr.parse_rfc3339(fresh.updated); parsed && tr.before(now, updated) {now = updated}
	buf: [tr.TIMESTAMP_BYTES]u8
	stamp := strings.clone(tr.format_rfc3339(now, .Millis, &buf), m.a)
	if !task_write(db, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.status','failed','$.failureKind','stalled','$.updatedAt',?3) WHERE session_id=?1 AND header_json=?2", []Task_Arg{id, fresh.header, stamp}, 1) {
		return
	}
	task_write(db, "COMMIT") or_return
	committed = true
	row.applied, row.reason = true, "reconciled"
	return row, true
}

// `database` is the configured Hako SQLite file. The allocator of m is an arena.
@(private)
maint_database :: proc(m: ^Maint, database: string) -> int {
	platform := m.platform
	if !history_database_ok(database, m.a) {return maint_fail(platform, "session store unavailable")}
	db: rawptr
	defer if db != nil {_ = sqlite3_close(db)}
	flags: i32 = 0x01000000 | (0x2 if m.args.apply else 0x1)
	if sqlite3_open_v2(strings.clone_to_cstring(database, m.a), &db, flags, nil) != 0 {return maint_fail(platform, "session store unavailable")}
	for pragma in ([]cstring{"PRAGMA busy_timeout=5000", "PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		if !task_write(db, pragma) {return maint_fail(platform, "session store unavailable")}
	}
	requested := m.args.opaque[:m.args.session_n]
	for id in requested {
		stored, ok := maint_stored(db, id, m.a)
		if !ok {return maint_fail(platform, "session store unavailable")}
		if !stored.present || !stored.local {return maint_fail(platform, "session not found")}
	}

	ids := make([dynamic]string, m.a)
	stmt, prepared := task_prepare(db, "SELECT session_id FROM workflow_runtime_snapshots WHERE json_extract(header_json,'$.status')='running' ORDER BY session_id", nil)
	if !prepared {return maint_fail(platform, "session store unavailable")}
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 || len(ids) == sd.MAX_ROWS {
			_ = sqlite3_finalize(stmt)
			return maint_fail(platform, "incomplete or oversized session store")
		}
		id := strings.clone(string(cstring(sqlite3_column_text(stmt, 0))), m.a)
		selected := len(requested) == 0
		for want in requested {selected = selected || want == id}
		if selected && sc.session_id_ok(id) {append(&ids, id)}
	}
	_ = sqlite3_finalize(stmt)

	now := tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
	cutoff := now
	// An age beyond the epoch selects nothing.
	cutoff.seconds -= i64(min(m.args.hours, u64(max(i32)))) * 3600

	out := strings.builder_make(m.a)
	if !m.args.text {strings.write_string(&out, `{"sessions":[`)}
	code, written := 0, 0
	failure := ""
	for id in ids {
		seen, read := maint_stored(db, id, m.a)
		if !read {
			failure = "session store unavailable"
			break
		}
		updated, parsed := tr.parse_rfc3339(seen.updated)
		if !seen.local || !parsed || tr.before(cutoff, updated) {continue}
		row, ok := maint_database_one(m, db, database, id, seen, cutoff)
		if !ok {
			// Earlier committed rows stay reported.
			failure = "reconcile failed"
			break
		}
		if row.reason == "locked or retired" || row.reason == "changed" {code = 1}
		if written > 0 && !m.args.text {strings.write_byte(&out, ',')}
		strings.write_string(&out, `{"applied":`)
		strings.write_string(&out, "true" if row.applied else "false")
		strings.write_string(&out, `,"reason":`)
		sc.write_json_string(&out, row.reason)
		strings.write_string(&out, `,"sessionId":`)
		sc.write_json_string(&out, row.id)
		strings.write_byte(&out, '}')
		if m.args.text {strings.write_byte(&out, '\n')}
		written += 1
	}
	if !m.args.text {strings.write_string(&out, "]}\n")}
	if strings.builder_len(out) > 0 && !maint_write(platform, .Out, strings.to_string(out)) {return maint_fail(platform, "write failed")}
	if failure != "" {return maint_fail(platform, failure)}
	return code
}

// Locates the configured database. A nonempty message is a refusal.
Session_Database_Resolver :: #type proc(allocator: mem.Allocator) -> (database, message: string)

// Installed once by the command package, which owns configuration reading.
session_database_resolver: Session_Database_Resolver

// The configured database is located exactly as the other session verbs do.
@(private)
maint_configured :: proc(m: ^Maint) -> int {
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {return maint_fail(m.platform, "out of memory")}
	defer virtual.arena_destroy(&storage)
	m.a = virtual.arena_allocator(&storage)
	defer m.a = {} // the arena dies with this call
	if session_database_resolver == nil {return maint_fail(m.platform, "session store unavailable")}
	database, invalid := session_database_resolver(m.a)
	if invalid != "" {return maint_fail(m.platform, invalid)}
	return maint_database(m, database)
}

// Read-only admission of the located profile, as `environment session` does.
@(private)
maint_profile :: proc(m: ^Maint, revision: ^u64, store_buf, arts_buf: []u8) -> (store, arts: string, exclusive, ok: bool) {
	state := lc.open_state(m.loc)
	if lc.reload(&state) != .None {return}
	snap, admitted := lc.current(&state)
	if !admitted {return}
	base_buf: [lc.MAX_PATH_BYTES + 1]u8
	base, based := lc.data_root(&m.loc, base_buf[:])
	if !based {return}
	run_leaf, _ := lc.effective(&snap.settings, .Run_Store)
	art_leaf, _ := lc.effective(&snap.settings, .Artifact_Root)
	s_ok, a_ok: bool
	store, s_ok = lc.join_path(store_buf, base, lc.locator_name(&m.loc), run_leaf)
	arts, a_ok = lc.join_path(arts_buf, base, lc.locator_name(&m.loc), art_leaf)
	revision^ = snap.settings.revision
	exclusive = run_leaf == lc.DEFAULT_RUN_STORE && art_leaf == lc.DEFAULT_ARTIFACT_ROOT
	return store, arts, exclusive, s_ok && a_ok && store != arts
}

// The settings, both paths and the store directory must be unchanged.
@(private)
maint_unchanged :: proc(m: ^Maint) -> bool {
	store_buf, arts_buf: [lc.MAX_PATH_BYTES + 1]u8
	revision: u64
	store, arts, exclusive, ok := maint_profile(m, &revision, store_buf[:], arts_buf[:])
	if !ok || revision != m.revision || store != m.store || arts != m.arts || exclusive != m.exclusive {return false}
	fd, device, inode, reason := walk_root(m.store)
	if reason != .None {return false}
	close_fd(fd)
	return device == m.device && inode == m.inode
}

@(private)
Maint_Load :: enum u8 {
	Ready,
	Locked,
	Unsupported,
	Failed,
	Unreleased, // a locked or unsupported run whose release did not succeed
}

@(private)
maint_host_name :: proc(buf: ^[18]u8, id: u64) -> string {
	copy(buf[:2], "h-")
	hex := id_hex(id)
	copy(buf[2:], hex[:])
	return string(buf[:])
}

// A binding family this command never changes.
@(private)
maint_foreign_binding :: proc(binding: []u8) -> bool {
	return binding_is_review(binding) || binding_is_window(binding) || binding_is_v5(binding) ||
		binding_is_derived(binding) || catalog_binding_kind(binding) != .Invalid
}

// Discovery, then ownership, then a full rebuild of one ordinary literal run.
// The caller releases a Ready session with cleanup_session. discovered is the
// revision seen before the owner was taken.
@(private)
maint_load :: proc(m: ^Maint, id: u64) -> (s: ^Session, discovered: u64, state: Maint_Load) {
	name: [18]u8
	host_name := maint_host_name(&name, id)
	host, hr := open_named_dir(m.store_fd, host_name)
	if hr != .None {return nil, 0, .Failed}
	binding: [BINDING_BYTES]u8
	n, br := read_private_file(host, "binding", binding[:], BINDING_BYTES, m.device)
	close_fd(host)
	if br != .None || n != BINDING_BYTES {return nil, 0, .Failed}
	if maint_foreign_binding(binding[:]) {return nil, 0, .Unsupported}
	receipt, sr := session_read(m.store, id)
	if sr != .None {return nil, 0, .Failed}
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Owner, id) {return nil, 0, .Failed}

	session, err := new(Session, m.a)
	if err != nil {return nil, 0, .Failed}
	session.a, session.platform = m.a, m.platform
	session.root_fd, session.host_fd, session.lock_fd = -1, -1, -1
	session.result_ctx.host_fd = -1
	session.req = {root = m.store, run_id = id, op = .Status}
	session.clock_ctx = {platform = m.platform}
	state = maint_open(m, session, host_name, id)
	if state != .Ready {
		// A failed load keeps its own error. Any other result is refused when
		// its release does not succeed.
		if !cleanup_session(session) && state != .Failed {state = .Unreleased}
		return nil, 0, state
	}
	return session, receipt.revision, .Ready
}

@(private)
maint_open :: proc(m: ^Maint, s: ^Session, host_name: string, id: u64) -> Maint_Load {
	root_fd, device, inode, wr := walk_root(m.store)
	if wr != .None || device != m.device || inode != m.inode {
		close_fd(root_fd)
		return .Failed
	}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	// Never creates owner.lock.
	if status := acquire_existing_owner(s); status.reason != .None {
		return .Locked if status.reason == .Busy else .Failed
	}
	host, hr := open_named_dir(root_fd, host_name)
	if hr != .None {return .Failed}
	s.host_fd = host
	binding: [BINDING_BYTES]u8
	n, br := read_private_file(host, "binding", binding[:], BINDING_BYTES, device)
	if br != .None || n != BINDING_BYTES || maint_foreign_binding(binding[:]) {return .Failed}
	info, pin, vr := verify_binding_any(host, device, &binding)
	if vr != .None || info.header.identity.run_id != id {return .Failed}
	_, _, _, contract, declared := decode_binding_contract(binding[:])
	if !declared {return .Failed}
	if info.kind != .Ordinary || info.header.monitored || info.header.commands || contract != .V1 {return .Unsupported}
	s.contract, s.boot, s.binding_fp, s.binding_bytes = contract, info.boot, info.fingerprint, binding
	s.identity, s.header = info.header.identity, info.header
	s.result_ctx = {host_fd = host, device = device, identity = s.identity}
	if stored, has := pin.?; has {s.has_pin, s.pin = true, stored}
	if !progress_mode_ok(binding[:], info.header) {return .Failed}

	summary, inspected := st.inspect(&s.owner, s.token, s.identity, 0, {})
	if inspected.reason != .None || summary.identity != s.identity {return .Failed}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {return .Failed}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, s.a)
	}
	sn, reason := read_private_file(host, "source", source, 0, device)
	if reason != .None || sha256(source[:sn]) != s.identity.definition {return .Failed}
	ad, qplan, code := admit_or_question(source[:sn], true, s.a, info.version)
	if len(code) != 0 {return .Failed}
	s.admitted, s.qplan = ad, qplan
	if qplan != nil {return .Unsupported}
	if info.version == .Plan_1 && info.header.limit > s.admitted.max_issues {return .Failed}
	if check_admitted_pin(info, pin, &s.admitted) != .None {return .Failed}
	s.plan = admitted_plan(&s.admitted)
	// Grant dependent runs are out of scope.
	if s.plan.agents != 0 {return .Unsupported}
	if !recheck_plan_material(s) {return .Failed}

	ws_err: mem.Allocator_Error
	s.ws_a, ws_err = new(rs.Workspace, s.a)
	if ws_err != nil {return .Failed}
	s.ws_b, ws_err = new(rs.Workspace, s.a)
	if ws_err != nil {return .Failed}
	s.binding = {plan = s.plan, identity = s.identity, contract = contract}
	head, stamp, rebuilt := st.rebuild(
		&s.owner, s.token, s.header, s.binding, summary.revision, summary.digest,
		result_reader, &s.result_ctx, s.ws_a, s.ws_b,
	)
	if rebuilt.reason != .None {return .Failed}
	s.head, s.stamp = head, stamp
	s.scratch = s.ws_b if head == s.ws_a else s.ws_a
	// A stale receipt needs the existing guarded repair first.
	if !control_receipt_exact(s) {return .Failed}
	return .Ready
}

// True only when the task database proves no attempt or successor names the
// run. Absence of both task files is pristine.
@(private)
maint_task_free :: proc(m: ^Maint, id: u64) -> (unlinked, ok: bool) {
	store: Task_Store
	defer task_store_close(&store)
	if !task_store_open(&store, m.store, m.store_fd, m.device, m.inode, .Read) {return false, false}
	if store.pristine {return true, true}
	if !store.enrolled {return false, false}
	digits: [20]u8
	b := Builder{buf = digits[:], ok = true}
	bput_u64(&b, id)
	text := string(digits[:b.n])
	attempts, a_ok := task_count(store.db, "SELECT count(*) FROM attempts WHERE run_id=?1", []Task_Arg{text})
	successors, s_ok := task_count(store.db, "SELECT count(*) FROM successors WHERE session=?1", []Task_Arg{text})
	return attempts == 0 && successors == 0, a_ok && s_ok
}

// Recovery must be able to commit exactly the terminal Timeout Poll.
@(private)
maint_timeout_next :: proc(s: ^Session, sample: rs.Sample) -> bool {
	if is_terminal(s) {return false}
	decision := rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample, {event = {op = .Recover}}, s.scratch)
	next := decision.status == .Prepared && decision.record.event.op == .Poll &&
		decision.record.revision == s.head.revision + 1 && s.scratch.terminal.cause == .Timeout
	mem.zero_explicit(s.scratch, size_of(rs.Workspace))
	return next
}

@(private)
Reconcile_Row :: struct {
	id:      u64,
	applied: bool,
	reason:  string,
}

@(private)
maint_reconcile_one :: proc(m: ^Maint, id: u64) -> (row: Reconcile_Row, failure: string) {
	row = {id = id, reason = "protected"}
	s, discovered, state := maint_load(m, id)
	switch state {
	case .Locked:
		row.reason = "locked"
		return
	case .Unsupported:
		return
	case .Failed:
		return row, "confirmed run unavailable"
	case .Unreleased:
		return row, MAINT_RELEASE_FAILURE
	case .Ready:
	}
	row, failure = maint_reconcile_loaded(m, s, id, discovered)
	// An earlier failure stands. A confirmed row stays applied.
	if !cleanup_session(s) && failure == "" {failure = MAINT_RELEASE_FAILURE}
	return
}

// The decision and, when it says so, the one recovery commit under s.
@(private)
maint_reconcile_loaded :: proc(m: ^Maint, s: ^Session, id, discovered: u64) -> (row: Reconcile_Row, failure: string) {
	row = {id = id, reason = "protected"}
	no_task, known := maint_task_free(m, id)
	if !known {return row, "task evidence unavailable"}
	// The one sample that authorizes the decision is the one recovery commits.
	sample, lost := current_sample(s)
	decision := sm.reconcile_decide({
		fence = {owner_held = true, expected_revision = discovered, revision = u64(s.stamp.revision)},
		clock = {same_boot = !lost, now_ms = sample.now_ms, tick_ms = s.head.last_ms},
		hours = m.args.hours,
		terminal = is_terminal(s),
		supported = true,
		idle = len(rs.active_view(s.head)) == 0 && !rs.wait_is_pending(s.head),
		task_free = no_task,
		timeout_next = !lost && maint_timeout_next(s, sample),
		apply = m.args.apply,
	})
	switch decision.reason {
	case .Protected: row.reason = "protected"
	case .Candidate: row.reason = "candidate"
	case .Changed: row.reason = "changed"
	case .Locked: row.reason = "locked"
	}
	if !decision.commit {return}
	if !maint_unchanged(m) {
		row.reason = "changed"
		return
	}
	result, successor := st.recover(&s.owner, s.token, s.stamp, s.head, s.binding, sample, s.scratch)
	// An uncertain commit is never retried. The next run reads the selected head.
	if result.status.reason != .None || result.outcome != .Committed {return row, "uncertain or failed commit"}
	s.head, s.scratch = s.scratch, s.head
	s.stamp = successor
	if publish_receipt(s) != .None || !control_receipt_exact(s) {return row, "committed but receipt unconfirmed"}
	confirmed, cr := session_read(m.store, id)
	if cr != .None || confirmed.revision != u64(successor.revision) || confirmed.terminal.cause != .Timeout {
		return row, "committed but receipt unconfirmed"
	}
	row.applied, row.reason = true, "reconciled"
	return
}

@(private)
maint_reconcile :: proc(m: ^Maint, set: ^Directory_Set, b: ^Builder) -> (code: int, failure: string) {
	ids := m.args.sessions[:m.args.session_n]
	for id in ids {
		found := false
		for i in 0 ..< set.count {found = found || set.ids[i] == id}
		if !found {return 1, "session not found"}
	}
	if !m.args.text {bput(b, "{\"sessions\":[")}
	written := 0
	for i in 0 ..< set.count {
		id := set.ids[i]
		selected := len(ids) == 0
		for want in ids {selected = selected || want == id}
		if !selected {continue}
		row, failed := maint_reconcile_one(m, id)
		if failed != "" {
			// Earlier committed rows stay reported, and so does this one when
			// its commit was confirmed.
			failure = failed
			code = 1
			if !row.applied {break}
		}
		if row.reason == "locked" || row.reason == "changed" {code = 1}
		if written > 0 && !m.args.text {bput(b, ",")}
		bput(b, "{\"sessionId\":\"")
		bput_u64(b, row.id)
		bput(b, "\",\"applied\":")
		bput(b, "true" if row.applied else "false")
		bput(b, ",\"reason\":\"")
		bput(b, row.reason)
		bput(b, "\"}")
		if m.args.text {bput(b, "\n")}
		written += 1
		if failed != "" {break}
	}
	if !m.args.text {bput(b, "]}\n")}
	return
}

@(private)
maint_record_name :: proc(buf: ^[64]u8, prefix: string, id: u64) -> string {
	n := copy(buf[:], prefix)
	hex := id_hex(id)
	n += copy(buf[n:], hex[:])
	return string(buf[:n])
}

@(private)
maint_unlink :: proc(dir: i32, name: string, directory := false) -> bool {
	nbuf, ok := name_buffer(name)
	if !ok {return false}
	if directory {return posix.unlinkat(posix.FD(dir), cname_of(&nbuf), {.REMOVEDIR}) == .OK}
	return posix.unlinkat(posix.FD(dir), cname_of(&nbuf), {}) == .OK
}

@(private)
maint_record_drop :: proc(m: ^Maint, name: string) -> bool {
	exists, unsure := entry_exists(m.store_fd, name)
	if unsure {return false}
	if !exists {return true}
	return maint_unlink(m.store_fd, name) && posix.fsync(posix.FD(m.store_fd)) == .OK
}

@(private)
maint_rename :: proc(dir: i32, from, to: string) -> bool {
	a, a_ok := name_buffer(from)
	b, b_ok := name_buffer(to)
	return a_ok && b_ok && maint_renameatx(dir, cname_of(&a), dir, cname_of(&b), MAINT_RENAME_EXCL) == 0
}

// Identity of one named directory without following it.
@(private)
maint_dir_identity :: proc(dir: i32, name: string) -> (device, inode: u64, exists, ok: bool) {
	present, unsure := entry_exists(dir, name)
	if unsure {return}
	if !present {return 0, 0, false, true}
	nbuf, valid := name_buffer(name)
	if !valid {return}
	d, i, _, _, uid, mode, mok, found := named_meta(dir, cname_of(&nbuf))
	if !mok || !found || mode & 0o170000 != 0o040000 || uid != u32(posix.geteuid()) {return 0, 0, true, false}
	return d, i, true, true
}

// Bounded walk relative to pinned descriptors. Without remove it only proves
// that every entry is an owned, unshared regular file or directory on the same
// device. With remove it unlinks them.
@(private)
maint_tree :: proc(dir: i32, device: u64, depth: int, budget: ^int, remove: bool) -> bool {
	if depth > MAINT_TREE_DEPTH {return false}
	fd := sys_openat(posix.FD(dir), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	note_scan(i32(fd))
	stream := posix.fdopendir(fd)
	if stream == nil {
		posix.close(fd)
		return false
	}
	defer _ = posix.closedir(stream)
	for {
		rh_errno()^ = 0
		item := posix.readdir(stream)
		if item == nil {return rh_errno()^ == 0}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		budget^ -= 1
		if budget^ < 0 {return false}
		nbuf, valid := name_buffer(leaf)
		if !valid {return false}
		d, inode, links, _, uid, mode, mok, found := named_meta(dir, cname_of(&nbuf))
		if !mok || !found || d != device || uid != u32(posix.geteuid()) || mode & 0o022 != 0 {return false}
		switch mode & 0o170000 {
		case 0o100000:
			if links != 1 {return false}
			if remove && !maint_unlink(dir, leaf) {return false}
		case 0o040000:
			child := i32(sys_openat(posix.FD(dir), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
			if child < 0 {return false}
			cd, ci, _, _, _, _, cok := fd_meta(child)
			walked := cok && cd == d && ci == inode && maint_tree(child, device, depth + 1, budget, remove)
			close_fd(child)
			if !walked {return false}
			if remove && !maint_unlink(dir, leaf, true) {return false}
		case:
			return false
		}
	}
}

// Removes the verified staged directory and its intent.
@(private)
maint_finish_staged :: proc(m: ^Maint, arts_fd: i32, id: u64, staged, record: string) -> bool {
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Delete, id) {return false}
	nbuf, ok := name_buffer(staged)
	if !ok {return false}
	fd := i32(sys_openat(posix.FD(arts_fd), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return false}
	defer close_fd(fd)
	device, _, _, _, _, _, mok := fd_meta(fd)
	if !mok {return false}
	budget := MAINT_TREE_ENTRIES
	if !maint_tree(fd, device, 0, &budget, true) || !maint_unlink(arts_fd, staged, true) {return false}
	return posix.fsync(posix.FD(arts_fd)) == .OK && maint_record_drop(m, record)
}

// Durable intent, exclusive same parent rename, then unlinking. A failure
// before the rename is durable restores the exact directory.
@(private)
maint_remove :: proc(m: ^Maint, arts_fd: i32, id: u64, leaf: string) -> bool {
	device, inode, exists, ok := maint_dir_identity(arts_fd, leaf)
	if !ok || !exists {return false}
	nbuf, valid := name_buffer(leaf)
	if !valid {return false}
	fd := i32(sys_openat(posix.FD(arts_fd), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return false}
	budget := MAINT_TREE_ENTRIES
	adev, _, _, _, _, _, aok := fd_meta(arts_fd)
	safe := aok && device == adev && maint_tree(fd, device, 0, &budget, false)
	close_fd(fd)
	if !safe {return false}

	record_buf, staged_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_CLEANUP_PREFIX, id)
	staged := maint_record_name(&staged_buf, MAINT_STAGE_PREFIX, id)
	data: [MAINT_RECORD_BYTES]u8
	b := Builder{buf = data[:], ok = true}
	bput_u64(&b, device)
	bput(&b, " ")
	bput_u64(&b, inode)
	bput(&b, "\n")
	bput(&b, m.arts)
	if !b.ok || write_immutable(m.store_fd, record, data[:b.n], m.device) != .None {return false}
	if m.hook != nil && !m.hook(m.hook_ctx, .After_Intent, id) {
		_ = maint_record_drop(m, record)
		return false
	}
	d2, i2, still, ok2 := maint_dir_identity(arts_fd, leaf)
	if !ok2 || !still || d2 != device || i2 != inode || !maint_rename(arts_fd, leaf, staged) {
		_ = maint_record_drop(m, record)
		return false
	}
	synced := m.hook == nil || m.hook(m.hook_ctx, .After_Stage, id)
	if !synced || posix.fsync(posix.FD(arts_fd)) != .OK {
		// Precommit rollback. The intent stays unless the restore is durable.
		if maint_rename(arts_fd, staged, leaf) && posix.fsync(posix.FD(arts_fd)) == .OK {
			_ = maint_record_drop(m, record)
		}
		return false
	}
	return maint_finish_staged(m, arts_fd, id, staged, record)
}

@(private)
Maint_Intent :: enum u8 {
	None, // no cleanup is pending
	Finished, // staged remnants were removed now
	Pending, // still pending, nothing may be decided for this entry
}

// Resolves a stored cleanup intent. A replacement is never removed.
@(private)
maint_resume :: proc(m: ^Maint, arts_fd: i32, id: u64, leaf: string) -> Maint_Intent {
	record_buf, staged_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_CLEANUP_PREFIX, id)
	staged := maint_record_name(&staged_buf, MAINT_STAGE_PREFIX, id)
	exists, unsure := entry_exists(m.store_fd, record)
	if unsure {return .Pending}
	if !exists {return .None}
	data: [MAINT_RECORD_BYTES]u8
	n, reason := read_private_file(m.store_fd, record, data[:], 0, m.device)
	if reason != .None || arts_fd < 0 {return .Pending}
	line := 0
	for line < n && data[line] != '\n' {line += 1}
	space := 0
	for space < line && data[space] != ' ' {space += 1}
	device, inode: u64
	parsed := false
	if line < n && space < line {
		d_ok, i_ok: bool
		device, d_ok = canonical_u64(string(data[:space]))
		inode, i_ok = canonical_u64(string(data[space + 1:line]))
		parsed = d_ok && i_ok && string(data[line + 1:n]) == m.arts
	}
	// An intent for another artifact root, or one that cannot be read, proves
	// nothing about this root. It stays pending.
	if !parsed {return .Pending}
	sdev, sino, has_staged, staged_ok := maint_dir_identity(arts_fd, staged)
	odev, oino, has_original, original_ok := maint_dir_identity(arts_fd, leaf)
	if !staged_ok || !original_ok {return .Pending}
	if !has_staged {
		// Nothing was moved, or removal completed before the record was cleared.
		untouched := has_original && odev == device && oino == inode
		if !has_original || untouched {
			if m.args.apply && !maint_record_drop(m, record) {return .Pending}
			return .None
		}
		return .Pending
	}
	if !m.args.apply || sdev != device || sino != inode {return .Pending}
	return .Finished if maint_finish_staged(m, arts_fd, id, staged, record) else .Pending
}

@(private)
maint_marker :: proc(m: ^Maint, arts_fd: i32, leaf: string) -> sm.Marker {
	nbuf, ok := name_buffer(leaf)
	if !ok {return .Unreadable}
	fd := i32(sys_openat(posix.FD(arts_fd), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Unreadable}
	defer close_fd(fd)
	present, unsure := entry_exists(fd, MAINT_MARKER)
	if unsure {return .Unreadable}
	if !present {return .Absent}
	device, _, _, _, _, _, mok := fd_meta(fd)
	data, err := make([]u8, MAINT_MARKER_BYTES, m.a)
	if err != nil {return .Unreadable}
	defer delete(data, m.a)
	if !mok {return .Unreadable}
	n, reason := read_private_file(fd, MAINT_MARKER, data, 0, device)
	if reason != .None {return .Unreadable}
	// Duplicate keys are refused before typed decoding.
	for key in ([]string{"\"version\"", "\"sessionId\"", "\"sessionStore\""}) {
		count := 0
		for i in 0 ..= n - len(key) {
			if string(data[i:i + len(key)]) == key {count += 1}
		}
		if count != 1 {return .Unreadable}
	}
	marker: struct {
		version:      int `json:"version"`,
		sessionId:    string `json:"sessionId"`,
		sessionStore: string `json:"sessionStore"`,
	}
	defer {
		delete(marker.sessionId, m.a)
		delete(marker.sessionStore, m.a)
	}
	if json.unmarshal(data[:n], &marker, .JSON, m.a) != nil {return .Unreadable}
	if marker.version != MAINT_MARKER_VERSION || marker.sessionId != leaf || marker.sessionStore == "" {return .Unreadable}
	return .Match if marker.sessionStore == m.store else .Foreign
}

@(private)
Maint_Candidate :: struct {
	id, tick, revision: u64,
}

@(private)
Maint_Skip :: struct {
	id:   u64,
	keep: sm.Keep,
	path: [lc.MAX_PATH_BYTES + 32]u8,
	n:    int,
}

@(private)
Prune_Totals :: struct {
	selected, removed, failed: u64,
	skips:                     []Maint_Skip,
	skip_n:                    int,
}

// The facts of one run, read under ownership. Artifact facts are filled by the
// caller. locked is contention, which is reported as a failure.
@(private)
maint_prune_facts :: proc(m: ^Maint, id: u64) -> (facts: sm.Prune_Facts, failure: string) {
	s, discovered, state := maint_load(m, id)
	switch state {
	case .Locked: return facts, "store is locked"
	case .Unsupported: return {fence = {owner_held = true}}, ""
	case .Failed: return facts, "confirmed run unavailable"
	case .Unreleased: return facts, MAINT_RELEASE_FAILURE
	case .Ready:
	}
	facts, failure = maint_loaded_facts(m, s, id, discovered)
	// Facts read by a session that did not release authorize nothing.
	if !cleanup_session(s) && failure == "" {failure = MAINT_RELEASE_FAILURE}
	if failure != "" {facts = {}}
	return
}

@(private)
maint_loaded_facts :: proc(m: ^Maint, s: ^Session, id, discovered: u64) -> (facts: sm.Prune_Facts, failure: string) {
	no_task, known := maint_task_free(m, id)
	if !known {return facts, "task evidence unavailable"}
	sample, lost := current_sample(s)
	summary, summarized := fpl.summary(&s.admitted.handle)
	selected := m.args.workflow_n == 0
	for i in 0 ..< m.args.workflow_n {selected = selected || (summarized && summary.id == m.args.workflows[i])}
	facts = {
		fence = {owner_held = true, expected_revision = discovered, revision = u64(s.stamp.revision)},
		clock = {same_boot = !lost, now_ms = sample.now_ms, tick_ms = s.head.last_ms},
		hours = m.args.hours,
		terminal = is_terminal(s),
		supported = true,
		independent = m.independent,
		task_free = no_task,
		selected = selected,
		apply = m.args.apply,
	}
	return
}

@(private)
maint_arts_path :: proc(m: ^Maint, skip: ^Maint_Skip, id: u64) {
	b := Builder{buf = skip.path[:], ok = true}
	bput(&b, m.arts)
	bput(&b, "/")
	bput_u64(&b, id)
	skip.n = b.n
	skip.id = id
}

@(private)
maint_keep_of :: proc(text: string) -> sm.Keep {
	for k in sm.Keep {
		if k != .None && sm.keep_text(k) == text {return k}
	}
	return .None
}

// The stored kept location of one run, if any.
@(private)
maint_kept :: proc(m: ^Maint, id: u64, out: ^Maint_Skip) -> (found, ok: bool) {
	record_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_KEPT_PREFIX, id)
	exists, unsure := entry_exists(m.store_fd, record)
	if unsure {return false, false}
	if !exists {return false, true}
	data: [MAINT_RECORD_BYTES]u8
	n, reason := read_private_file(m.store_fd, record, data[:], 0, m.device)
	if reason != .None {return false, false}
	line := 0
	for line < n && data[line] != '\n' {line += 1}
	if line + 1 >= n || n - line - 1 > len(out.path) {return false, false}
	out.keep = maint_keep_of(string(data[:line]))
	out.n = copy(out.path[:], data[line + 1:n])
	out.id = id
	return true, out.keep != .None && out.path[0] == '/'
}

// Clears the record and report row of a location that was just removed. A
// record of another location stays.
@(private)
maint_forget_removed :: proc(m: ^Maint, t: ^Prune_Totals, id: u64) -> bool {
	removed, old: Maint_Skip
	maint_arts_path(m, &removed, id)
	found, ok := maint_kept(m, id, &old)
	if !ok {return false}
	if !found || string(old.path[:old.n]) != string(removed.path[:removed.n]) {return true}
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Record, id) {return false}
	record_buf: [64]u8
	if !maint_record_drop(m, maint_record_name(&record_buf, MAINT_KEPT_PREFIX, id)) {return false}
	for k in 0 ..< t.skip_n {
		if t.skips[k].id != id {continue}
		for j in k ..< t.skip_n - 1 {t.skips[j] = t.skips[j + 1]}
		t.skip_n -= 1
		break
	}
	return true
}

@(private)
maint_keep_store :: proc(m: ^Maint, skip: ^Maint_Skip) -> bool {
	record_buf: [64]u8
	record := maint_record_name(&record_buf, MAINT_KEPT_PREFIX, skip.id)
	data: [MAINT_RECORD_BYTES]u8
	b := Builder{buf = data[:], ok = true}
	bput(&b, sm.keep_text(skip.keep))
	bput(&b, "\n")
	bput(&b, string(skip.path[:skip.n]))
	if !b.ok {return false}
	old: Maint_Skip
	found, ok := maint_kept(m, skip.id, &old)
	if !ok {return false}
	if found {
		same := string(old.path[:old.n]) == string(skip.path[:skip.n])
		if same && old.keep == skip.keep {return true}
		// One durable location per run. An earlier one that still exists stays.
		if !same && !maint_path_absent(old.path[:old.n]) {return true}
	}
	if m.hook != nil && !m.hook(m.hook_ctx, .Before_Record, skip.id) {return false}
	if found && !maint_record_drop(m, record) {return false}
	return write_immutable(m.store_fd, record, data[:b.n], m.device) == .None
}

// Confirmed absence of a stored absolute location. Unknown is not absence.
@(private)
maint_path_absent :: proc(path: []u8) -> bool {
	buf: [lc.MAX_PATH_BYTES + 33]u8
	if len(path) >= len(buf) {return false}
	copy(buf[:], path)
	meta: posix.stat_t
	return posix.lstat(cstring(&buf[0]), &meta) != .OK && rh_errno()^ == ENOENT
}

@(private)
maint_add_skip :: proc(t: ^Prune_Totals, skip: Maint_Skip) {
	at := 0
	for at < t.skip_n && t.skips[at].id < skip.id {at += 1}
	if at < t.skip_n && t.skips[at].id == skip.id {
		t.skips[at] = skip
		return
	}
	if t.skip_n >= len(t.skips) {
		t.failed += 1
		return
	}
	for k := t.skip_n; k > at; k -= 1 {t.skips[k] = t.skips[k - 1]}
	t.skips[at] = skip
	t.skip_n += 1
}

@(private)
maint_leaf :: proc(buf: ^[20]u8, id: u64) -> string {
	b := Builder{buf = buf[:], ok = true}
	bput_u64(&b, id)
	return string(buf[:b.n])
}

// Pending cleanups and kept locations stay visible whatever the selectors.
// The store owner is held while their metadata and staged files change.
@(private)
maint_sweep :: proc(m: ^Maint, set: ^Directory_Set, arts_fd: i32, t: ^Prune_Totals) -> (failure: string) {
	owner: st.Owner
	token, status := maint_acquire(m, &owner)
	if status.reason != .None {return "store is locked" if status.reason == .Busy else "store ownership unavailable"}
	failure = maint_sweep_owned(m, set, arts_fd, t)
	if st.close(&owner, token).reason != .None && failure == "" {failure = MAINT_RELEASE_FAILURE}
	return
}

// The owner of the sweep and of a kept record. Only a test build has a probe.
@(private)
maint_acquire :: proc(m: ^Maint, owner: ^st.Owner) -> (u64, st.Status) {
	token, status := st.acquire_existing(owner, m.store_fd, m.device, m.inode)
	when st.RELEASE_FAULTS {
		if status.reason == .None {owner.release_probe = m.platform.release_probe}
	}
	return token, status
}

@(private)
maint_sweep_owned :: proc(m: ^Maint, set: ^Directory_Set, arts_fd: i32, t: ^Prune_Totals) -> (failure: string) {
	for i in 0 ..< set.count {
		id := set.ids[i]
		digits: [20]u8
		leaf := maint_leaf(&digits, id)
		switch maint_resume(m, arts_fd, id, leaf) {
		case .None:
		case .Finished: t.removed += 1
		case .Pending: t.failed += 1
		}
		kept: Maint_Skip
		found, ok := maint_kept(m, id, &kept)
		if !ok {return "cleanup metadata unreadable"}
		if !found {continue}
		if maint_path_absent(kept.path[:kept.n]) {
			record_buf: [64]u8
			if m.args.apply && !maint_record_drop(m, maint_record_name(&record_buf, MAINT_KEPT_PREFIX, id)) {
				return "cleanup metadata not cleared"
			}
			continue
		}
		maint_add_skip(t, kept)
	}
	return ""
}

@(private)
maint_prune_run :: proc(m: ^Maint, set: ^Directory_Set, arts_fd: i32, t: ^Prune_Totals) -> (failure: string) {
	// Eligibility first, so the family limit follows tick then id order.
	candidates: [sd.MAX_ROWS]Maint_Candidate
	count := 0
	for i in 0 ..< set.count {
		id := set.ids[i]
		facts, failed := maint_prune_facts(m, id)
		if failed != "" {return failed}
		facts.present, facts.marker, facts.remaining = true, .Match, 1
		if sm.prune_decide(facts).reason != .Eligible {continue}
		c := Maint_Candidate{id = id, tick = facts.clock.tick_ms, revision = facts.fence.revision}
		at := count
		for at > 0 && sm.candidate_before(c.tick, c.id, candidates[at - 1].tick, candidates[at - 1].id) {
			candidates[at] = candidates[at - 1]
			at -= 1
		}
		candidates[at] = c
		count += 1
	}

	if set.count > 0 {
		if failed := maint_sweep(m, set, arts_fd, t); failed != "" {return failed}
	}

	remaining := m.args.max_families
	for i in 0 ..< count {
		c := candidates[i]
		digits: [20]u8
		leaf := maint_leaf(&digits, c.id)
		record_buf: [64]u8
		pending, unsure := entry_exists(m.store_fd, maint_record_name(&record_buf, MAINT_CLEANUP_PREFIX, c.id))
		if unsure {return "cleanup metadata unreadable"}
		if pending || arts_fd < 0 {continue}
		facts, failed := maint_prune_facts(m, c.id)
		if failed != "" {return failed}
		// The head must still be the one that made it eligible.
		facts.fence.expected_revision = c.revision
		_, _, present, ok := maint_dir_identity(arts_fd, leaf)
		facts.present = present
		facts.marker = .Unreadable if !ok else maint_marker(m, arts_fd, leaf) if present else .Absent
		facts.exclusive_layout = m.exclusive
		facts.remaining = remaining
		decision := sm.prune_decide(facts)
		remaining = decision.remaining
		#partial switch decision.reason {
		case .Changed:
			return "run changed during prune"
		case .Kept:
			skip := Maint_Skip{keep = decision.keep}
			maint_arts_path(m, &skip, c.id)
			if m.args.apply {
				owner: st.Owner
				token, status := maint_acquire(m, &owner)
				if status.reason != .None {return "ownership lost before cleanup metadata"}
				stored := maint_keep_store(m, &skip)
				released := st.close(&owner, token).reason == .None
				if !stored {return "cleanup metadata not stored"}
				if !released {
					// The record is stored, so its row stays in the report.
					maint_add_skip(t, skip)
					return MAINT_RELEASE_FAILURE
				}
			}
			maint_add_skip(t, skip)
		case .Absent:
		case .Eligible:
			t.selected += 1
			if !decision.remove {continue}
			// Recheck profile, marker bytes and owner right before the rename.
			s, _, state := maint_load(m, c.id)
			if state != .Ready {return "ownership lost before cleanup"}
			// Ownership covers the removal and the metadata that records it.
			removed := maint_unchanged(m) && u64(s.stamp.revision) == c.revision &&
				sm.ownership(maint_marker(m, arts_fd, leaf), m.exclusive) == .None &&
				maint_remove(m, arts_fd, c.id, leaf)
			cleared := true
			if removed {
				t.removed += 1
				cleared = maint_forget_removed(m, t, c.id)
			} else {
				t.failed += 1
			}
			released := cleanup_session(s)
			if !cleared {return "cleanup metadata not cleared"}
			if !released {return MAINT_RELEASE_FAILURE}
		}
	}
	return ""
}

@(private)
maint_json_string :: proc(b: ^Builder, s: string) {
	digits := "0123456789abcdef"
	bput(b, "\"")
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"' || c == '\\':
			bput(b, "\\")
			bput(b, s[i:i + 1])
		case c < 0x20:
			bput(b, "\\u00")
			bput(b, digits[c >> 4:][:1])
			bput(b, digits[c & 15:][:1])
		case:
			bput(b, s[i:i + 1])
		}
	}
	bput(b, "\"")
}

@(private)
maint_prune :: proc(m: ^Maint, set: ^Directory_Set, b: ^Builder) -> (code: int, failure: string) {
	// One derived child anywhere makes independence unprovable.
	m.independent = true
	for i in 0 ..< set.count {
		name: [18]u8
		host, hr := open_named_dir(m.store_fd, maint_host_name(&name, set.ids[i]))
		if hr != .None {return 1, "confirmed run unavailable"}
		binding: [BINDING_BYTES]u8
		n, br := read_private_file(host, "binding", binding[:], BINDING_BYTES, m.device)
		close_fd(host)
		if br != .None || n != BINDING_BYTES {return 1, "confirmed run unavailable"}
		if binding_is_derived(binding[:]) {m.independent = false}
	}
	arts_fd, _, _, ar := walk_root(m.arts)
	if ar != .None && ar != .Missing {return 1, "artifact root unavailable"}
	defer close_fd(arts_fd)
	if arts_fd >= 0 && !st.descriptor_is_local(arts_fd) {return 1, "unsupported artifact storage"}
	skips, err := make([]Maint_Skip, sd.MAX_ROWS, m.a)
	if err != nil {return 1, "out of memory"}
	defer delete(skips, m.a)
	t := Prune_Totals{skips = skips}
	failure = maint_prune_run(m, set, arts_fd, &t)
	if failure != "" || t.failed > 0 {code = 1}

	bput(b, "{\"dryRun\":")
	bput(b, "false" if m.args.apply else "true")
	bput(b, ",\"deletedFamilies\":0,\"selectedArtifacts\":")
	bput_u64(b, t.selected)
	bput(b, ",\"removedArtifacts\":")
	bput_u64(b, t.removed)
	bput(b, ",\"pendingCleanup\":")
	bput_u64(b, u64(t.skip_n) + t.failed)
	if t.skip_n > 0 {
		bput(b, ",\"skippedArtifacts\":[")
		for i in 0 ..< t.skip_n {
			skip := &t.skips[i]
			if i > 0 {bput(b, ",")}
			bput(b, "{\"sessionId\":\"")
			bput_u64(b, skip.id)
			bput(b, "\",\"path\":")
			maint_json_string(b, string(skip.path[:skip.n]))
			bput(b, ",\"reason\":\"")
			bput(b, sm.keep_text(skip.keep))
			bput(b, "\"}")
		}
		bput(b, "]")
	}
	bput(b, "}\n")
	return
}

// args is the verb and its tail. Both verbs run through this one entry.
@(private)
session_maintenance_run :: proc(
	args: []string, platform: Platform, a: mem.Allocator, hook: Maint_Hook = nil, hook_ctx: rawptr = nil,
) -> int {
	m, err := new(Maint, a)
	if err != nil {return maint_fail(platform, "out of memory")}
	defer free(m, a)
	m.platform, m.a, m.hook, m.hook_ctx, m.store_fd = platform, a, hook, hook_ctx, -1
	if code, done := maint_parse(args, platform, &m.args); done {return code}
	// maint_configured swaps in its own arena, and m itself stays with a.
	if m.args.database {return maint_configured(m)}
	loc, lr := lc.resolve(m.args.root, m.args.name)
	if lr != .None {return maint_usage(platform, "")}
	m.loc = loc
	ok: bool
	m.store, m.arts, m.exclusive, ok = maint_profile(m, &m.revision, m.store_buf[:], m.arts_buf[:])
	if !ok {return maint_fail(platform, "profile unavailable")}
	fd, device, inode, wr := walk_root(m.store)
	if wr != .None {return maint_fail(platform, "run store unavailable")}
	defer close_fd(fd)
	m.store_fd, m.device, m.inode = fd, device, inode
	if !st.descriptor_is_local(fd) {return maint_fail(platform, "unsupported storage")}
	set: Directory_Set
	if directory_scan(fd, &set) != .None {return maint_fail(platform, "incomplete or oversized run store")}

	storage, serr := make([]u8, MAINT_OUTPUT_BYTES, a)
	if serr != nil {return maint_fail(platform, "out of memory")}
	defer delete(storage, a)
	b := Builder{buf = storage, ok = true}
	code: int
	failure: string
	if m.args.prune {
		code, failure = maint_prune(m, &set, &b)
	} else {
		code, failure = maint_reconcile(m, &set, &b)
	}
	if b.n > 0 && (!b.ok || !maint_write(platform, .Out, string(storage[:b.n]))) {
		return maint_fail(platform, "write failed")
	}
	if failure != "" {return maint_fail(platform, failure)}
	return code
}
