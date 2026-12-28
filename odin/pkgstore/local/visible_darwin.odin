#+build darwin
package pkgstore_local

import "core:crypto/sha2"
import "core:mem/virtual"
import "core:sys/posix"
import store "../../pkgstore"
import view "../../pkgview"

// A synced selection borrows verified SQL bytes from its Visible_Read.
Visible_Workflow :: struct {
	scope, root, package_name, version, path, lock_digest, id: string,
	generation: i64,
	active: bool,
	authority, expected_authority: [16]u8,
	revision: [32]u8,
	source: []u8,
	lock_name: string,
	lock_bytes: []u8,
	store_identity, guard_identity, lock_root_identity, database_identity: Identity,
}

same_visible_workflow :: proc(a, b: Visible_Workflow) -> bool {
	return a.scope == b.scope && a.root == b.root && a.package_name == b.package_name &&
	       a.version == b.version && a.path == b.path && a.lock_digest == b.lock_digest &&
	       a.id == b.id && a.generation == b.generation && a.active == b.active &&
	       a.authority == b.authority && a.expected_authority == b.expected_authority &&
	       a.revision == b.revision && string(a.source) == string(b.source) &&
	       a.lock_name == b.lock_name && string(a.lock_bytes) == string(b.lock_bytes) &&
	       a.store_identity == b.store_identity && a.guard_identity == b.guard_identity &&
	       a.lock_root_identity == b.lock_root_identity && a.database_identity == b.database_identity
}

// Ordered user then project. Unrequested scopes are empty.
Visible_Paths :: [2]Paths

visible_paths :: proc(env: Env, user, project: bool) -> (paths: Visible_Paths, ok: bool) {
	if user && env.home != "" {paths[0], _ = scope_paths(env, SCOPE_USER)}
	if project {paths[1], _ = scope_paths(env, SCOPE_PROJECT)}
	for p in paths {
		if p.scope != "" && (p.store_root == "" || p.lock_root == "") {return {}, false}
	}
	return paths, true
}

@(private)
VISIBLE_BYTES_LIMIT :: 128 * 1024 * 1024
@(private)
VISIBLE_CORRUPT :: "invalid synced package workflows"
@(private)
VISIBLE_CHANGED :: "package store changed during selection"
@(private)
VISIBLE_CLOSE :: "package selection did not close cleanly"

@(private)
close_read_fd :: proc(fd: i32) -> bool {
	return fd < 0 || posix.close(posix.FD(fd)) == .OK
}

@(private)
directory_bound :: proc(path: string, fd: i32) -> bool {
	again, found := open_dir(path)
	if found != .Found {return false}
	held, held_ok := identity_of(fd)
	current, current_ok := identity_of(again)
	return close_read_fd(again) && held_ok && current_ok && held == current
}

@(private)
Visible_Guard :: struct {
	guard: Guard,
	lock_root: i32,
	checked: bool,
}

Visible_Guards :: struct {
	slots: [2]Visible_Guard,
}

@(private)
release_visible_guard :: proc(g: ^Visible_Guard) -> bool {
	if !g.checked {return true}
	lock := close_read_fd(g.guard.file)
	dir := close_read_fd(g.guard.store)
	root := close_read_fd(g.lock_root)
	g^ = {}
	return lock && dir && root
}

visible_guards_release :: proc(guards: ^Visible_Guards) -> bool {
	good := true
	#reverse for &slot in guards.slots {
		closed := release_visible_guard(&slot)
		good = good && closed
	}
	return good
}

@(private)
visible_guard_bound :: proc(paths: Paths, g: Visible_Guard) -> bool {
	if !g.checked {return false}
	if g.guard.store < 0 {
		dir, found := open_dir(paths.store_root)
		return close_read_fd(dir) && found == .Absent
	}
	if !directory_bound(paths.store_root, g.guard.store) || !directory_bound(paths.lock_root, g.lock_root) {return false}
	file, found := stat_at(g.guard.store, GUARD_NAME)
	id, trusted := private_read_file(g.guard.file)
	return found == .Found && trusted && file.id == id
}

@(private)
take_visible_guard :: proc(paths: Paths, out: ^Visible_Guard, exclusive: bool) -> string {
	g, present, err := guard_open(paths, exclusive, false)
	if err != "" {return err}
	out^ = {g, -1, true}
	if present {
		root, found := open_dir(paths.lock_root)
		out.lock_root = root
		if found != .Found {return VISIBLE_CHANGED}
	}
	if !visible_guard_bound(paths, out^) {return "unsafe or missing package store guard"}
	return ""
}

// Launch holds these noncreating guards across begin, revalidate and create.
// Even initially absent roots are checked again before publication.
visible_guards_take :: proc(paths: Visible_Paths, out: ^Visible_Guards) -> string {
	for p, i in paths {
		if p.scope == "" {continue}
		if problem := take_visible_guard(p, &out.slots[i], true); problem != "" {
			if !visible_guards_release(out) {return VISIBLE_CLOSE}
			return problem
		}
	}
	if !distinct_visible_guards(out) {
		if !visible_guards_release(out) {return VISIBLE_CLOSE}
		return "package store roots overlap"
	}
	return ""
}

@(private)
distinct_visible_guards :: proc(guards: ^Visible_Guards) -> bool {
	a, b := guards.slots[0], guards.slots[1]
	if !a.checked || !b.checked || a.guard.store < 0 || b.guard.store < 0 {return true}
	left, l_ok := identity_of(a.guard.store)
	right, r_ok := identity_of(b.guard.store)
	return l_ok && r_ok && left != right
}

Visible_Read :: struct {
	arena: virtual.Arena,
	live: bool,
	rows: []Visible_Workflow,
}

visible_read_destroy :: proc(out: ^Visible_Read) {
	if out.live {virtual.arena_destroy(&out.arena)}
	out^ = {}
}

// Separate the presence probe from admission. An independent user ID does
// not depend on package receipts or journals unless the SQL claims that ID.
@(private)
visible_candidate :: proc(db: rawptr, paths: Paths, id: string) -> (bool, bool) {
	rows, ok := query(db, "SELECT 1 FROM package_workflows INDEXED BY sqlite_autoindex_package_workflows_1 WHERE store_scope=?1 AND store_root=?2 AND workflow_id=?3 LIMIT 1", {paths.scope, paths.store_root, id})
	return len(rows) != 0, ok
}

@(private)
visible_tables :: proc(db: rawptr) -> (bool, bool) {
	rows, ok := query(db, "SELECT type FROM sqlite_schema WHERE name IN ('package_sync_state','package_workflows')", typed = true)
	if !ok {return false, false}
	if len(rows) == 0 {return false, true}
	if len(rows) != 2 {return false, false}
	for row in rows {
		kind, is_text := text_cell(row, 0)
		if !is_text || kind != "table" {return false, false}
	}
	return true, true
}

@(private)
selection_authority :: proc(parts: [7]string) -> (out: [16]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("noko-package-workflow-authority-v1\x00"))
	for part in parts {
		n := u64(len(part))
		length: [8]u8
		for i in 0 ..< 8 {length[i] = u8(n >> u64(56 - i * 8))}
		sha2.update(&ctx, length[:])
		sha2.update(&ctx, transmute([]u8)part)
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	copy(out[:], digest[:16])
	return
}

@(private)
Workflow_Owner :: struct {package_name, id: string}

@(private)
verified_visible_rows :: proc(w: ^Work, read: Read_Database, paths: Paths, g: Visible_Guard, held: bool, target: string, out: ^[dynamic]Visible_Workflow) -> string {
	state, state_ok := sync_state(read.db, paths)
	found, rows_ok := query(read.db, "SELECT package_name, package_version, workflow_id, relative_path, content_digest, active, definition_json FROM package_workflows WHERE store_scope=?1 AND store_root=?2", {paths.scope, paths.store_root}, typed = true)
	if !state_ok || !rows_ok {return VISIBLE_CORRUPT}
	if g.guard.store < 0 {
		if len(found) != 0 || state.present {return VISIBLE_CORRUPT}
		return ""
	}
	if journal_pending(paths) {return "package store has an interrupted transaction"}
	if !state.present || state.generation < 1 || len(state.digest) != 64 {return UNSYNCED_HINT}
	if w.services.verified == nil {return "package verification is unavailable"}
	lock, packages, problem := verified_packages(w, paths, g.guard.file if held else -1)
	if problem != "" {return "package installation verification failed"}
	lock_digest := lock.digest
	if !lock.present {lock_digest = hex_sha256(lock_bytes(nil))}
	if !store.is_synced(state, lock_digest) {return UNSYNCED_HINT}
	desired, issue := desired_from(packages)
	if issue != "" {return issue}
	if len(desired) != len(found) {return VISIBLE_CORRUPT}
	by_owner, map_error := make(map[Workflow_Owner]int, len(desired))
	if map_error != nil {return OUT_OF_MEMORY}
	for item, i in desired {
		key := Workflow_Owner{item.row.package_name, item.row.workflow_id}
		if key in by_owner {return VISIBLE_CORRUPT}
		by_owner[key] = i
	}
	if !complete(w) {return OUT_OF_MEMORY}
	store_id, store_known := identity_of(g.guard.store)
	lock_id, lock_known := identity_of(g.lock_root)
	guard_id, guard_known := identity_of(g.guard.file)
	if !store_known || !lock_known || !guard_known {return VISIBLE_CHANGED}
	for row in found {
		values: [5]string
		for column in 0 ..< 5 {
			value, typed := text_cell(row, column)
			if !typed || (value == "" && column != 3) {return VISIBLE_CORRUPT}
			values[column] = value
		}
		active, is_int := int_cell(row, 5)
		bytes, is_blob := row[6].([]u8)
		if !is_int || (active != 0 && active != 1) || !is_blob || len(bytes) == 0 {return VISIBLE_CORRUPT}
		name, version, id, path, digest := values[0], values[1], values[2], values[3], values[4]
		key := Workflow_Owner{name, id}
		at, exists := by_owner[key]
		if !exists {return VISIBLE_CORRUPT}
		delete_key(&by_owner, key)
		want := desired[at]
		// Verification checked the authored ID in these exact bytes.
		if want.row != (store.Row{name, version, id, path, digest, true}) ||
		   string(bytes) != string(want.bytes) || hex_sha256(bytes) != digest {return VISIBLE_CORRUPT}
		if target != "" && id != target {continue}
		expected := selection_authority({paths.scope, paths.store_root, want.row.package_name, want.row.package_version, want.row.path, lock_digest, want.row.digest})
		actual := selection_authority({paths.scope, paths.store_root, name, version, path, state.digest, digest})
		if actual == {} || actual != expected {return VISIBLE_CORRUPT}
		selected := Visible_Workflow{
			scope = paths.scope, root = paths.store_root, package_name = name, version = version,
			path = path, lock_digest = state.digest, id = id, generation = state.generation, active = active == 1,
			authority = actual, expected_authority = expected, revision = view.sha256_raw(bytes), source = bytes,
			lock_name = lock.name, lock_bytes = lock.bytes, store_identity = store_id, guard_identity = guard_id,
			lock_root_identity = lock_id, database_identity = read.id,
		}
		if _, failed := append(out, selected); failed != nil {return OUT_OF_MEMORY}
	}
	current, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" || !same_lock(current, lock.name, lock.bytes) || journal_pending(paths) {return VISIBLE_CHANGED}
	return ""
}

@(private)
collect_visible :: proc(w: ^Work, read: Read_Database, paths: Visible_Paths, target: string, user_present: bool, guards: ^Visible_Guards, held: bool, out: ^[dynamic]Visible_Workflow) -> string {
	has_tables := false
	if read.db != nil {
		ok: bool
		has_tables, ok = visible_tables(read.db)
		if !ok {return VISIBLE_CORRUPT}
	}
	for p, i in paths {
		if p.scope == "" {continue}
		if target != "" && has_tables {
			candidate, checked := visible_candidate(read.db, p, target)
			if !checked {return VISIBLE_CORRUPT}
			if user_present && !candidate {continue}
		} else if user_present && target != "" {
			continue
		}
		if !held {
			if problem := take_visible_guard(p, &guards.slots[i], false); problem != "" {return problem}
		}
		if !distinct_visible_guards(guards) {return "package store roots overlap"}
		g := guards.slots[i]
		if !visible_guard_bound(p, g) {return VISIBLE_CHANGED}
		if g.guard.store < 0 {
			lock, problem := read_lockfile(p.lock_root)
			if problem != "" || len(lock.entries) != 0 {return "package store is unavailable"}
		}
		if !has_tables {
			if g.guard.store >= 0 {return UNSYNCED_HINT}
			continue
		}
		if problem := verified_visible_rows(w, read, p, g, held, target, out); problem != "" {return problem}
	}
	for p, i in paths {
		if guards.slots[i].checked && !visible_guard_bound(p, guards.slots[i]) {return VISIBLE_CHANGED}
	}
	return ""
}

// One fresh read transaction. A successful observation has closed SQLite and
// all shared guards. Launch may supply its already-held exclusive guards.
visible_read :: proc(out: ^Visible_Read, env: Env, paths: Visible_Paths, services: Services, target: string, user_present: bool, held: ^Visible_Guards = nil) -> string {
	return visible_read_impl(out, env, paths, services, target, user_present, held)
}

@(private)
visible_read_impl :: proc(out: ^Visible_Read, env: Env, paths: Visible_Paths, services: Services, target: string, user_present: bool, held: ^Visible_Guards, refuse_at := 0, close := read_database_close) -> string {
	if out.live {return VISIBLE_CORRUPT}
	if virtual.arena_init_growing(&out.arena) != nil {return OUT_OF_MEMORY}
	out.live = true
	published := false
	defer if !published {visible_read_destroy(out)}
	w := Work{env = env, services = services}
	w.strict.backing = virtual.arena_allocator(&out.arena)
	w.strict.refuse_at = refuse_at
	context.allocator = strict_allocator(&w.strict)
	context.temp_allocator = context.allocator
	r := Read_Database{dir = -1, fd = -1}
	if env.db_path != "" {
		opened, found := open_database_read(env.db_path)
		if found == .Failed {return "cannot read the package database"}
		if found == .Found {r = opened}
	}
	started := r.db == nil || execute_sql(r.db, "BEGIN")
	local: Visible_Guards
	guards := held if held != nil else &local
	items := make([dynamic]Visible_Workflow)
	problem := "cannot read the package database"
	if started {problem = collect_visible(&w, r, paths, target, user_present, guards, held != nil, &items)}
	if r.db != nil && started {
		ended := execute_sql(r.db, "ROLLBACK")
		if !ended || !read_database_bound(r, env.db_path) {problem = VISIBLE_CHANGED}
	}
	closed := close(&r)
	released := held != nil || visible_guards_release(&local)
	if !closed || !released {return VISIBLE_CLOSE}
	if !complete(&w) {return OUT_OF_MEMORY}
	if problem != "" {return problem}
	out.rows = items[:]
	published = true
	return ""
}
