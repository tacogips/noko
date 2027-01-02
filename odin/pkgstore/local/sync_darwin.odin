#+build darwin
// Reconcile one verified store into Hako SQLite in a single transaction.
package pkgstore_local

import store "../../pkgstore"
import view "../../pkgview"

@(private)
Sync_Report :: struct {
	present:  bool,
	packages: int,
	delta:    store.Delta,
}

@(private)
Desired :: struct {
	row:   store.Row,
	bytes: []u8,
}

@(private)
desired_from :: proc(packages: []Verified_Package) -> ([]Desired, string) {
	out := make([dynamic]Desired)
	for p in packages {
		for w, i in p.workflows {
			if !view.valid_workflow_id(w.id) {return nil, "unsupported workflow definition"}
			if i > 0 && p.workflows[i - 1].id == w.id {return nil, "duplicate workflow id"}
			digest := hex_sha256(w.bytes)
			if digest == "" {return nil, OUT_OF_MEMORY}
			if count, failed := append(&out, Desired{{p.name, p.version, w.id, w.path, digest, true}, w.bytes}); failed != nil || count != 1 {
				return nil, OUT_OF_MEMORY
			}
		}
	}
	return out[:], ""
}

// For a host without evidence: read the installed trees.
@(private)
installed_packages :: proc(paths: Paths, lock: Lockfile) -> ([]Verified_Package, string) {
	packages, failed := make([]Verified_Package, len(lock.entries))
	if failed != nil {return nil, OUT_OF_MEMORY}
	for e, i in lock.entries {
		info, problem := read_tree(join(paths.store_root, view.installed_key(e.name)))
		if problem != "" {return nil, problem}
		packages[i] = {e.name, e.version, info.workflows}
	}
	return packages, ""
}

@(private)
same_lock :: proc(lock: Lockfile, name: string, bytes: []u8) -> bool {
	return lock.name == name && string(lock.bytes) == string(bytes)
}

// Verify the scope and return the lockfile with the packages it was verified to
// hold, all of them or a refusal.
@(private)
verified_packages :: proc(w: ^Work, paths: Paths, held_guard: i32 = -1) -> (lock: Lockfile, packages: []Verified_Package, err: string) {
	if held_guard < 0 && w.services.verified == nil {
		if refused := w.services.verify_scope(w.services.ctx, paths.scope); refused != "" {return lock, nil, refused}
		problem: string
		lock, problem = read_lockfile(paths.lock_root)
		if problem != "" {return lock, nil, problem}
		packages, err = installed_packages(paths, lock)
		return
	}
	evidence: Scope_Evidence
	refused: string
	if held_guard >= 0 {
		if w.services.verified_held == nil {return lock, nil, "guarded package verification is unavailable"}
		evidence, refused = w.services.verified_held(w.services.ctx, paths.scope, held_guard)
	} else {
		evidence, refused = w.services.verified(w.services.ctx, paths.scope)
	}
	if refused != "" {return lock, nil, refused}
	if !complete(w) {return lock, nil, OUT_OF_MEMORY}
	problem: string
	lock, problem = read_lockfile(paths.lock_root)
	if problem != "" {return lock, nil, problem}
	if !same_lock(lock, evidence.lock_name, evidence.lock_bytes) {return lock, nil, "package lockfile changed during verification"}
	incomplete := "incomplete package verification"
	if len(evidence.packages) != len(lock.entries) {return lock, nil, incomplete}
	for e, i in lock.entries {
		p := evidence.packages[i]
		if p.name != e.name || p.version != e.version || len(p.workflows) == 0 {return lock, nil, incomplete}
	}
	return lock, evidence.packages, ""
}

// A stored blob that no longer matches its digest is reported as changed.
@(private)
stored_rows :: proc(db: rawptr, paths: Paths) -> ([]store.Row, bool) {
	found, ok := query(db, "SELECT package_name, package_version, workflow_id, relative_path, content_digest, active, definition_json FROM package_workflows WHERE store_scope=?1 AND store_root=?2", {paths.scope, paths.store_root})
	if !ok {return nil, false}
	out, failed := make([]store.Row, len(found))
	if failed != nil {return nil, false}
	for row, i in found {
		values: [5]string
		for column in 0 ..< 5 {
			value, is_text := text_cell(row, column)
			if !is_text {return nil, false}
			values[column] = value
		}
		active, is_number := int_cell(row, 5)
		definition, is_blob := text_cell(row, 6)
		if !is_number || !is_blob {return nil, false}
		digest := values[4]
		if hex_sha256(transmute([]u8)definition) != digest {digest = ""}
		out[i] = {values[0], values[1], values[2], values[3], digest, active == 1}
	}
	return out, true
}

@(private)
write_rows :: proc(db: rawptr, paths: Paths, existing: []store.Row, desired: []Desired) -> bool {
	for have in existing {
		kept := false
		for want in desired {
			if want.row.package_name == have.package_name && want.row.workflow_id == have.workflow_id {kept = true}
		}
		if !kept && !execute_sql(db, "DELETE FROM package_workflows WHERE store_scope=?1 AND store_root=?2 AND package_name=?3 AND workflow_id=?4", {paths.scope, paths.store_root, have.package_name, have.workflow_id}) {
			return false
		}
	}
	for want in desired {
		same := false
		for have in existing {
			if have == want.row {same = true}
		}
		if same {continue}
		r := want.row
		if !execute_sql(db, "INSERT OR REPLACE INTO package_workflows VALUES(?1,?2,?3,?4,?5,?6,?7,?8,1)", {paths.scope, paths.store_root, r.package_name, r.package_version, r.workflow_id, r.path, want.bytes, r.digest}) {
			return false
		}
	}
	return true
}

// Verify the whole scope, then update the database or leave it untouched.
@(private)
sync_scope :: proc(w: ^Work, paths: Paths) -> (report: Sync_Report, err: string) {
	guard, present, problem := guard_take(paths, false)
	if problem != "" {return report, problem}
	if !present {return report, ""}
	defer guard_release(&guard)
	report.present = true
	if journal_pending(paths) {return report, "package store has an interrupted transaction"}
	lock, packages, unverified := verified_packages(w, paths)
	if unverified != "" {return report, unverified}
	desired, desired_problem := desired_from(packages)
	if desired_problem != "" {return report, desired_problem}
	report.packages = len(lock.entries)
	digest := lock.digest
	if !lock.present {digest = hex_sha256(lock_bytes(nil))}
	// The wanted set prunes rows, so it must be whole before anything is written.
	wanted, wanted_err := make([]store.Row, len(desired))
	if wanted_err != nil || !complete(w) || digest == "" {return report, OUT_OF_MEMORY}
	for d, i in desired {wanted[i] = d.row}

	db, opened := open_database(w.env.db_path)
	if !opened {return report, "cannot open the package database"}
	defer close_database(db)
	if !execute_sql(db, "BEGIN IMMEDIATE") {return report, "package database is busy"}
	committed := false
	defer if !committed {_ = execute_sql(db, "ROLLBACK")}
	failed := "package database sync failed"
	for statement in SCHEMA {
		if !execute_sql(db, statement) {return report, failed}
	}
	state, read_state := sync_state(db, paths)
	existing, read_rows := stored_rows(db, paths)
	if !read_state || !read_rows {return report, "corrupt package database"}
	report.delta = store.reconcile(existing, wanted)
	matching := store.rows_match(report.delta)
	outcome, _ := store.decide({verb = .Sync, lock_valid = true, pin_matches = true, synced = store.is_synced(state, digest), rows_match = matching})
	next, write, reason := store.plan_sync(state, digest, matching)
	if reason != .None {return report, "package sync generation is exhausted"}
	if outcome == .Unchanged && !write {return report, ""}
	if outcome != .Committed || !write {return report, failed}
	// The rows are recorded under the lockfile they were verified with, and no
	// transaction of the store may have started since.
	current, current_problem := read_lockfile(paths.lock_root)
	if current_problem != "" {return report, current_problem}
	if !same_lock(current, lock.name, lock.bytes) || journal_pending(paths) {return report, "package store changed during sync"}
	if !complete(w) {return report, OUT_OF_MEMORY}
	if !write_rows(db, paths, existing, desired) {return report, failed}
	if !execute_sql(db, "INSERT OR REPLACE INTO package_sync_state VALUES(?1,?2,?3,?4)", {paths.scope, paths.store_root, next.digest, next.generation}) {
		return report, failed
	}
	if !complete(w) {return report, OUT_OF_MEMORY}
	if !execute_sql(db, "COMMIT") {return report, failed}
	committed, w.committed = true, true
	return report, ""
}
