#+test
#+build darwin
package pkgstore_local

// Encodings and path rules that pkgcli and the acceptance script rely on. The
// expected texts are written here by hand.

import vmem "core:mem/virtual"
import "core:testing"
import "core:strings"

@(private = "file")
DIGEST :: "sha256:0000000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
LOCK :: `{"lockfileVersion":1,"generatedBy":"noko","packages":{"b":{"name":"b","version":"1","kind":"workflow","registry":null,"source":{"kind":"Source","reference":"/s/b"},"integrity":{"format":"noko-pkg-sha256-v1","digest":"` + DIGEST + `"},"dependencies":["z","a"]}}}`

@(test)
canonical_json_sorts_keys_and_escapes_controls :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	o, ok := parse_document(transmute([]u8)string(`{"b":[true,null,2],"a":"q\"\n\u0001é"}`))
	testing.expect(t, ok)
	testing.expect_value(t, canonical(o), `{"a":"q\"\n\u0001é","b":[true,null,2]}`)
	for bad in ([]string{`{"a":1`, `{"a":1,"a":2}`, `[1]`, ``}) {
		_, accepted := parse_document(transmute([]u8)bad)
		testing.expect(t, !accepted)
	}
}

@(test)
lock_entries_keep_fields_and_normalize_the_fingerprint :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	root, ok := parse_document(transmute([]u8)string(LOCK))
	testing.expect(t, ok)
	packages := object_member(root, "packages")
	entry, good := lock_entry("b", packages["b"])
	testing.expect(t, good)
	testing.expect(t, len(entry.dependencies) == 2 && entry.dependencies[0] == "a")
	// Nulls are dropped, lists sorted and the algorithm and plugins defaulted.
	expected := `{"dependencies":["a","z"],"integrity":{"algorithm":"sha256","digest":"` + DIGEST + `","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"b","plugins":[],"source":{"kind":"Source","reference":"/s/b"},"version":"1"}`
	testing.expect_value(t, canonical(entry_fingerprint(entry)), canonical(digest_values(expected)))
	_, renamed := lock_entry("c", packages["b"])
	testing.expect(t, !renamed)
	lock_commit_visible_sync_failure(t)
	lock_commit_failed_restore(t)
	lock_commit_store_barriers(t)
	lock_commit_rename_control(t)
	lock_commit_receipt_restore_failure(t)
	rollback_rejects_replaced_backup(t)
	journal_publication_failures(t)
	store_path_confirmation(t)
	store_path_confirmation_failures(t)
	rollback_journal_cleanup_outcomes(t)
}

@(private = "file")
rollback_journal_cleanup_outcomes :: proc(t: ^testing.T) {
	for unlink_failure in ([]bool{true, false}) {
		w := Work{}
		root, made := new_stage(&w)
		testing.expect(t, made)
		if !made {return}
		paths := Paths{scope = SCOPE_PROJECT, store_root = join(root, "store"), lock_root = join(root, "lock")}
		seam := Atomic_Test_Seam{fail_lock_rename = true, fail_undo_journal_unlink = unlink_failure, fail_undo_journal_sync = !unlink_failure}
		problem := commit(&w, paths, Plan{}, &seam)
		testing.expect(t, seam.saw_lock_rename && seam.saw_undo_journal_unlink)
		if unlink_failure {
			testing.expect_value(t, problem, "package store recovery required")
			testing.expect(t, !seam.saw_undo_journal_sync && journal_pending(paths))
		} else {
			testing.expect_value(t, problem, "package store recovery confirmation is uncertain")
			testing.expect(t, seam.saw_undo_journal_sync && !journal_pending(paths))
		}
		work_destroy(&w)
	}
}

@(private = "file")
store_path_confirmation_failures :: proc(t: ^testing.T) {
	for scope in ([]string{SCOPE_PROJECT, SCOPE_USER}) {
		for target in ([]string{".noko", "packages"}) {
			for ci in ([]bool{false, true}) {
				// A user CI lock lives inside .noko, so it must already exist.
				w := Work{services = Services{validate = test_validate_staged}}
				root, made := new_stage(&w)
				testing.expect(t, made)
				if !made {return}
				paths, problem := scope_paths(Env{cwd = root, home = root}, scope)
				testing.expect_value(t, problem, "")
				if target == "packages" || (ci && scope == SCOPE_USER) {
					d, found := open_dir(join(root, ".noko"), true)
					testing.expect(t, found == .Found)
					close_fd(d)
				}
				source := join(root, "source")
				d, found := open_dir(source, true)
				testing.expect(t, found == .Found)
				if found != .Found {work_destroy(&w); return}
				testing.expect(t, write_atomic(d, "payload", transmute([]u8)string(DIGEST), 0o600) == .Confirmed)
				close_fd(d)
				doc, _ := parse_document(transmute([]u8)string(LOCK))
				entry, valid := lock_entry("b", object_member(doc, "packages")["b"])
				testing.expect(t, valid)
				before := Lockfile{}
				if ci {
					lockdir, state := open_dir(paths.lock_root, true)
					testing.expect(t, state == .Found)
					if state != .Found {work_destroy(&w); return}
					testing.expect(t, write_atomic(lockdir, LOCKFILE_NAME, lock_bytes([]Entry{entry}), 0o644) == .Confirmed)
					close_fd(lockdir)
					before, problem = read_lockfile(paths.lock_root)
					testing.expect_value(t, problem, "")
				}
				parent := root if target == ".noko" else join(root, ".noko")
				parent_fd, state := open_dir(parent)
				testing.expect(t, state == .Found)
				if state != .Found {work_destroy(&w); return}
				identity, identity_state := stat_at(parent_fd, ".")
				close_fd(parent_fd)
				testing.expect(t, identity_state == .Found)
				plan := Plan{before = before, preserve_lock = ci, upserts = []Upsert{{candidate = Candidate{digest = DIGEST, tree = source}, entry = entry}}}
				for attempt in 0..<2 {
					seam := Atomic_Test_Seam{fail_path_name = target, fail_path_device = identity.device, fail_path_inode = identity.inode}
					problem = commit(&w, paths, plan, &seam)
					testing.expectf(t, seam.saw_path_failure && problem != "", "scope=%s target=%s ci=%v attempt=%d", scope, target, ci, attempt)
					after, read_problem := read_lockfile(paths.lock_root)
					testing.expect(t, read_problem == "" && after.present == before.present && string(after.bytes) == string(before.bytes))
					_, tree := read_path(join(join(paths.store_root, "b"), "payload"))
					_, receipt := read_path(join(join(paths.store_root, ADMISSIONS_NAME), "b.json"))
					testing.expect(t, tree == .Absent && receipt == .Absent && !journal_pending(paths))
				}
				seam := Atomic_Test_Seam{}
				testing.expect_value(t, commit(&w, paths, plan, &seam), "")
				testing.expect(t, strings.contains(strings.join(seam.events[:], ","), strings.concatenate({"path:", target})))
				after, read_problem := read_lockfile(paths.lock_root)
				testing.expect(t, read_problem == "" && (!ci || string(after.bytes) == string(before.bytes)))
				payload, tree := read_path(join(join(paths.store_root, "b"), "payload"))
				receipt, receipt_state := read_path(join(join(paths.store_root, ADMISSIONS_NAME), "b.json"))
				testing.expect(t, tree == .Found && string(payload) == DIGEST)
				testing.expect(t, receipt_state == .Found && string(receipt) == string(receipt_bytes(paths, entry, nil)))
				work_destroy(&w)
			}
		}
	}
}

@(private = "file")
store_path_confirmation :: proc(t: ^testing.T) {
	w := Work{services = Services{validate = test_validate_staged}}
	root, made := new_stage(&w)
	testing.expect(t, made)
	if !made {return}
	defer work_destroy(&w)
	paths, problem := scope_paths(Env{cwd = root}, SCOPE_PROJECT)
	testing.expect_value(t, problem, "")
	dir, found := open_dir(join(root, ".noko"), true)
	testing.expect(t, found == .Found)
	if found != .Found {return}
	close_fd(dir)
	source := join(root, "source")
	dir, found = open_dir(source, true)
	testing.expect(t, found == .Found)
	if found != .Found {return}
	testing.expect(t, write_atomic(dir, "payload", transmute([]u8)string(DIGEST), 0o600) == .Confirmed)
	close_fd(dir)
	doc, _ := parse_document(transmute([]u8)string(LOCK))
	entry, valid := lock_entry("b", object_member(doc, "packages")["b"])
	testing.expect(t, valid)
	seam := Atomic_Test_Seam{}
	problem = commit(&w, paths, Plan{upserts = []Upsert{{candidate = Candidate{digest = DIGEST, tree = source}, entry = entry}}}, &seam)
	testing.expect_value(t, problem, "")
	testing.expectf(t, strings.contains(strings.join(seam.events[:], ","), "path:packages"), "missing parent confirmation: %v", seam.events)
}

@(private = "file")
journal_publication_failures :: proc(t: ^testing.T) {
	for sync_failure in ([]bool{false, true}) {
		w := Work{}
		root, made := new_stage(&w)
		testing.expect(t, made)
		if !made {return}
		paths := Paths{scope = SCOPE_PROJECT, store_root = join(root, "store"), lock_root = join(root, "lock")}
		seam := Atomic_Test_Seam{fail_journal_rename = !sync_failure, fail_journal_sync = sync_failure}
		problem := commit(&w, paths, Plan{}, &seam)
		testing.expect(t, seam.saw_journal_rename)
		if sync_failure {
			testing.expect(t, seam.saw_journal_sync)
			testing.expect_value(t, problem, "transaction journal publication is uncertain; recovery required")
			testing.expect(t, journal_pending(paths))
			testing.expect_value(t, commit(&w, paths, Plan{}), "package store has an interrupted transaction")
		} else {
			testing.expect_value(t, problem, "writing the transaction journal failed")
			testing.expect(t, !journal_pending(paths))
		}
		lock, lock_problem := read_lockfile(paths.lock_root)
		testing.expect(t, lock_problem == "" && !lock.present)
		work_destroy(&w)
	}
}

@(test)
checkout_destinations_never_reach_the_store :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	env := Env{cwd = "/w/p", home = "/w/h"}
	project, _ := scope_paths(env, SCOPE_PROJECT)
	testing.expect(t, destination_allowed(env, project, "/w/p/copy"))
	testing.expect(t, destination_allowed(env, project, "/w/other"))
	for refused in ([]string{"/w/p", "/w", "/", "/w/p/.noko", "/w/p/.noko/packages/x", "/w/h/.noko/x"}) {
		testing.expectf(t, !destination_allowed(env, project, refused), "accepted %s", refused)
	}
	testing.expect_value(t, lexical("/w/p", "a/./b/../c"), "/w/p/a/c")
	testing.expect(t, within("/a", "/a/b") && !within("/a", "/ab"))
}

@(test)
github_entries_record_branch_and_revision :: proc(t: ^testing.T) {
	arena: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&arena) == nil)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	revision :: "0123456789012345678901234567890123456789"
	reference :: "https://github.com/owner/repo.git/tree/main/pkg/sub"
	entry := new_entry("tool", "1.0.0", DIGEST, "", KIND_GITHUB, reference, {}, revision, "main")
	expected := `{"branch":"main","dependencies":[],"integrity":{"algorithm":"sha256","digest":"` + DIGEST + `","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"tool","plugins":[],"source":{"gitRevision":"` + revision + `","kind":"GitHub","reference":"` + reference + `"},"version":"1.0.0"}`
	testing.expect_value(t, canonical(entry.raw), expected)

	read, good := lock_entry("tool", entry.raw)
	testing.expect(t, good)
	testing.expect_value(t, read.revision, revision)
	testing.expect_value(t, read.branch, "main")

	plain := new_entry("tool", "1.0.0", DIGEST, "", KIND_SOURCE, "/s", {})
	_, has_branch := plain.raw["branch"]
	_, has_revision := object_member(plain.raw, "source")["gitRevision"]
	testing.expect(t, !has_branch && !has_revision)

	w := Work{env = Env{cwd = "/w"}}
	testing.expect(t, names_source(&w, read, "https://github.com/owner/repo/tree/main/pkg/sub"))
	testing.expect(t, names_source(&w, read, reference))
	testing.expect(t, !names_source(&w, read, "https://github.com/owner/repo/tree/dev/pkg/sub"))
	testing.expect(t, !names_source(&w, read, "/s"))
}

// The validator reads the staged bytes, so a candidate cannot pass by using
// the source path or a precomputed expected value.
@(private = "file")
test_validate_staged :: proc(ctx: rawptr, path: string) -> (Validated, string) {
	data, found := read_path(join(path, "payload"))
	if found != .Found {return {}, "missing payload"}
	return Validated{digest = string(data)}, ""
}

@(private = "file")
lock_commit_visible_sync_failure :: proc(t: ^testing.T) {
	w := Work{services = Services{validate = test_validate_staged}}
	root, made := new_stage(&w)
	testing.expect(t, made)
	if !made {return}
	defer work_destroy(&w)
	paths := Paths{scope = SCOPE_PROJECT, store_root = join(root, "store"), lock_root = join(root, "lock")}
	a := join(root, "a")
	b := join(root, "b")
	for path, i in ([]string{a, b}) {
		digest := DIGEST if i == 0 else "sha256:1111111111111111111111111111111111111111111111111111111111111111"
		dir, found := open_dir(path, true)
		testing.expect(t, found == .Found)
		if found != .Found {return}
		testing.expect(t, write_atomic(dir, "payload", transmute([]u8)digest, 0o600) == .Confirmed)
		close_fd(dir)
	}
	make_entry :: proc(digest: string) -> Entry {
		text, _ := strings.replace_all(LOCK, DIGEST, digest)
		root, _ := parse_document(transmute([]u8)text)
		entry, _ := lock_entry("b", object_member(root, "packages")["b"])
		return entry
	}
	entry_a := make_entry(DIGEST)
	entry_b := make_entry("sha256:1111111111111111111111111111111111111111111111111111111111111111")
	first := Upsert{candidate = Candidate{digest = entry_a.digest, tree = a}, entry = entry_a}
	testing.expect_value(t, commit(&w, paths, Plan{upserts = []Upsert{first}}), "")
	before, problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, problem, "")
	expected_b := lock_bytes([]Entry{entry_b})
	second := Upsert{candidate = Candidate{digest = entry_b.digest, tree = b}, entry = entry_b}
	seam := Atomic_Test_Seam{fail_lock_sync = true}
	problem = commit(&w, paths, Plan{before = before, upserts = []Upsert{second}}, &seam)
	testing.expect(t, seam.saw_lock_sync)
	testing.expect_value(t, problem, "lockfile publication is uncertain; recovery required")
	after, read_problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, read_problem, "")
	testing.expect(t, len(after.entries) == 1 && after.entries[0].digest == entry_b.digest)
	testing.expect_value(t, string(after.bytes), string(expected_b))
	payload, found := read_path(join(join(paths.store_root, "b"), "payload"))
	testing.expect(t, found == .Found && string(payload) == entry_b.digest)
	testing.expect(t, journal_pending(paths))
	receipt, receipt_found := read_path(join(join(paths.store_root, ADMISSIONS_NAME), "b.json"))
	testing.expect(t, receipt_found == .Found && string(receipt) == string(receipt_bytes(paths, entry_b, nil)))
	backup, backup_found := read_path(join(join(paths.store_root, ".old-b"), "payload"))
	testing.expect(t, backup_found == .Found && string(backup) == entry_a.digest)
	testing.expect_value(t, commit(&w, paths, Plan{before = after}), "package store has an interrupted transaction")
	// Reopen all selected objects after the refused writer as well.
	again, again_problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, again_problem, "")
	testing.expect_value(t, string(again.bytes), string(expected_b))
	again_payload, again_found := read_path(join(join(paths.store_root, "b"), "payload"))
	testing.expect(t, again_found == .Found && string(again_payload) == entry_b.digest)
	again_receipt, again_receipt_found := read_path(join(join(paths.store_root, ADMISSIONS_NAME), "b.json"))
	testing.expect(t, again_receipt_found == .Found && string(again_receipt) == string(receipt))
	again_backup, again_backup_found := read_path(join(join(paths.store_root, ".old-b"), "payload"))
	testing.expect(t, again_backup_found == .Found && string(again_backup) == entry_a.digest)
	testing.expect(t, journal_pending(paths))
}

@(private = "file")
lock_commit_failed_restore :: proc(t: ^testing.T) {
	w := Work{services = Services{validate = test_validate_staged}}
	root, made := new_stage(&w)
	testing.expect(t, made)
	if !made {return}
	defer work_destroy(&w)
	paths := Paths{scope = SCOPE_PROJECT, store_root = join(root, "store"), lock_root = join(root, "lock")}
	a := join(root, "a")
	b := join(root, "b")
	for path, i in ([]string{a, b}) {
		digest := DIGEST if i == 0 else "sha256:1111111111111111111111111111111111111111111111111111111111111111"
		dir, found := open_dir(path, true)
		testing.expect(t, found == .Found)
		if found != .Found {return}
		testing.expect(t, write_atomic(dir, "payload", transmute([]u8)digest, 0o600) == .Confirmed)
		close_fd(dir)
	}
	make_entry :: proc(digest: string) -> Entry {
		text, _ := strings.replace_all(LOCK, DIGEST, digest)
		root, _ := parse_document(transmute([]u8)text)
		entry, _ := lock_entry("b", object_member(root, "packages")["b"])
		return entry
	}
	entry_a := make_entry(DIGEST)
	entry_b := make_entry("sha256:1111111111111111111111111111111111111111111111111111111111111111")
	first := Upsert{candidate = Candidate{digest = entry_a.digest, tree = a}, entry = entry_a}
	testing.expect_value(t, commit(&w, paths, Plan{upserts = []Upsert{first}}), "")
	before, problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, problem, "")
	second := Upsert{candidate = Candidate{digest = entry_b.digest, tree = b}, entry = entry_b}
	seam := Atomic_Test_Seam{fail_lock_rename = true, fail_backup_restore = true}
	problem = commit(&w, paths, Plan{before = before, upserts = []Upsert{second}}, &seam)
	testing.expect(t, seam.saw_lock_rename && seam.saw_backup_restore)
	testing.expect(t, strings.contains(problem, "recovery"))
	after, read_problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, read_problem, "")
	testing.expect(t, len(after.entries) == 1 && after.entries[0].digest == entry_a.digest)
	testing.expect(t, journal_pending(paths))
	backup, backup_found := read_path(join(join(paths.store_root, ".old-b"), "payload"))
	testing.expect(t, backup_found == .Found && string(backup) == entry_a.digest)
	testing.expect_value(t, commit(&w, paths, Plan{before = after}), "package store has an interrupted transaction")
}

@(private = "file")
lock_commit_store_barriers :: proc(t: ^testing.T) {
	w := Work{services = Services{validate = test_validate_staged}}
	root, made := new_stage(&w)
	testing.expect(t, made)
	if !made {return}
	defer work_destroy(&w)
	paths := Paths{scope = SCOPE_PROJECT, store_root = join(root, "store"), lock_root = join(root, "lock")}
	a := join(root, "a")
	b := join(root, "b")
	for path, i in ([]string{a, b}) {
		digest := DIGEST if i == 0 else "sha256:1111111111111111111111111111111111111111111111111111111111111111"
		dir, found := open_dir(path, true)
		testing.expect(t, found == .Found)
		if found != .Found {return}
		testing.expect(t, write_atomic(dir, "payload", transmute([]u8)digest, 0o600) == .Confirmed)
		close_fd(dir)
	}
	make_entry :: proc(digest: string) -> Entry {
		text, _ := strings.replace_all(LOCK, DIGEST, digest)
		root, _ := parse_document(transmute([]u8)text)
		entry, _ := lock_entry("b", object_member(root, "packages")["b"])
		return entry
	}
	entry_a := make_entry(DIGEST)
	entry_b := make_entry("sha256:1111111111111111111111111111111111111111111111111111111111111111")
	first := Upsert{candidate = Candidate{digest = entry_a.digest, tree = a}, entry = entry_a}
	testing.expect_value(t, commit(&w, paths, Plan{upserts = []Upsert{first}}), "")
	before, problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, problem, "")
	second := Upsert{candidate = Candidate{digest = entry_b.digest, tree = b}, entry = entry_b}
	seam := Atomic_Test_Seam{}
	problem = commit(&w, paths, Plan{before = before, upserts = []Upsert{second}}, &seam)
	testing.expect_value(t, problem, "")
	joined := strings.join(seam.events[:], ",")
	testing.expectf(t, strings.contains(joined, "store:tree,store:sync,lock:sync"), "events: %s", joined)
	testing.expectf(t, strings.contains(joined, "store:unlink,store:sync"), "events: %s", joined)
}

@(private = "file")
lock_commit_rename_control :: proc(t: ^testing.T) {
	w := Work{services = Services{validate = test_validate_staged}}
	root, made := new_stage(&w)
	testing.expect(t, made)
	if !made {return}
	defer work_destroy(&w)
	paths := Paths{scope = SCOPE_PROJECT, store_root = join(root, "store"), lock_root = join(root, "lock")}
	a := join(root, "a")
	b := join(root, "b")
	for path, i in ([]string{a, b}) {
		digest := DIGEST if i == 0 else "sha256:1111111111111111111111111111111111111111111111111111111111111111"
		dir, found := open_dir(path, true)
		testing.expect(t, found == .Found)
		if found != .Found {return}
		testing.expect(t, write_atomic(dir, "payload", transmute([]u8)digest, 0o600) == .Confirmed)
		close_fd(dir)
	}
	make_entry :: proc(digest: string) -> Entry {
		text, _ := strings.replace_all(LOCK, DIGEST, digest)
		root, _ := parse_document(transmute([]u8)text)
		entry, _ := lock_entry("b", object_member(root, "packages")["b"])
		return entry
	}
	entry_a := make_entry(DIGEST)
	entry_b := make_entry("sha256:1111111111111111111111111111111111111111111111111111111111111111")
	first := Upsert{candidate = Candidate{digest = entry_a.digest, tree = a}, entry = entry_a}
	testing.expect_value(t, commit(&w, paths, Plan{upserts = []Upsert{first}}), "")
	before, problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, problem, "")
	store, store_state := open_dir(paths.store_root)
	testing.expect(t, store_state == .Found)
	if store_state != .Found {return}
	original_tree, tree_state := stat_at(store, "b")
	close_fd(store)
	testing.expect(t, tree_state == .Found)
	original_receipt, original_receipt_state := read_path(join(join(paths.store_root, ADMISSIONS_NAME), "b.json"))
	testing.expect(t, original_receipt_state == .Found)
	second := Upsert{candidate = Candidate{digest = entry_b.digest, tree = b}, entry = entry_b}
	seam := Atomic_Test_Seam{fail_lock_rename = true}
	problem = commit(&w, paths, Plan{before = before, upserts = []Upsert{second}}, &seam)
	testing.expect(t, seam.saw_lock_rename && seam.saw_backup_restore)
	testing.expect(t, problem == "writing the lockfile failed")
	after, read_problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, read_problem, "")
	testing.expect(t, len(after.entries) == 1 && after.entries[0].digest == entry_a.digest)
	testing.expect_value(t, string(after.bytes), string(before.bytes))
	store, store_state = open_dir(paths.store_root)
	testing.expect(t, store_state == .Found)
	if store_state != .Found {return}
	restored_tree, restored_state := stat_at(store, "b")
	_, backup_state := stat_at(store, ".old-b")
	close_fd(store)
	testing.expect(t, restored_state == .Found && restored_tree.device == original_tree.device && restored_tree.inode == original_tree.inode && backup_state == .Absent)
	testing.expect(t, !journal_pending(paths))
	payload, found := read_path(join(join(paths.store_root, "b"), "payload"))
	testing.expect(t, found == .Found && string(payload) == entry_a.digest)
	receipt, receipt_found := read_path(join(join(paths.store_root, ADMISSIONS_NAME), "b.json"))
	testing.expect(t, receipt_found == .Found && string(receipt) == string(receipt_bytes(paths, entry_a, nil)))
	testing.expect_value(t, string(receipt), string(original_receipt))
}

@(private = "file")
lock_commit_receipt_restore_failure :: proc(t: ^testing.T) {
	w := Work{services = Services{validate = test_validate_staged}}
	root, made := new_stage(&w)
	testing.expect(t, made)
	if !made {return}
	defer work_destroy(&w)
	paths := Paths{scope = SCOPE_PROJECT, store_root = join(root, "store"), lock_root = join(root, "lock")}
	a := join(root, "a")
	b := join(root, "b")
	for path, i in ([]string{a, b}) {
		digest := DIGEST if i == 0 else "sha256:1111111111111111111111111111111111111111111111111111111111111111"
		dir, found := open_dir(path, true)
		testing.expect(t, found == .Found)
		if found != .Found {return}
		testing.expect(t, write_atomic(dir, "payload", transmute([]u8)digest, 0o600) == .Confirmed)
		close_fd(dir)
	}
	make_entry :: proc(digest: string) -> Entry {
		text, _ := strings.replace_all(LOCK, DIGEST, digest)
		root, _ := parse_document(transmute([]u8)text)
		entry, _ := lock_entry("b", object_member(root, "packages")["b"])
		return entry
	}
	entry_a := make_entry(DIGEST)
	entry_b := make_entry("sha256:1111111111111111111111111111111111111111111111111111111111111111")
	first := Upsert{candidate = Candidate{digest = entry_a.digest, tree = a}, entry = entry_a}
	testing.expect_value(t, commit(&w, paths, Plan{upserts = []Upsert{first}}), "")
	before, problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, problem, "")
	second := Upsert{candidate = Candidate{digest = entry_b.digest, tree = b}, entry = entry_b}
	seam := Atomic_Test_Seam{fail_lock_rename = true, fail_receipt_restore = true}
	problem = commit(&w, paths, Plan{before = before, upserts = []Upsert{second}}, &seam)
	testing.expect(t, seam.saw_lock_rename && seam.saw_backup_restore && seam.saw_receipt_restore)
	testing.expect(t, strings.contains(problem, "recovery"))
	after, read_problem := read_lockfile(paths.lock_root)
	testing.expect_value(t, read_problem, "")
	testing.expect(t, len(after.entries) == 1 && after.entries[0].digest == entry_a.digest)
	testing.expect(t, journal_pending(paths))
	payload, found := read_path(join(join(paths.store_root, "b"), "payload"))
	testing.expect(t, found == .Found && string(payload) == entry_a.digest)
	testing.expect_value(t, commit(&w, paths, Plan{before = after}), "package store has an interrupted transaction")
}

// A substituted directory is not the original tree, even if it exists.
@(private = "file")
rollback_rejects_replaced_backup :: proc(t: ^testing.T) {
	w := Work{}
	root, made := new_stage(&w)
	testing.expect(t, made)
	if !made {return}
	defer work_destroy(&w)
	store, found := open_dir(join(root, "store"), true)
	testing.expect(t, found == .Found)
	if found != .Found {return}
	defer close_fd(store)
	admissions, admissions_found := open_dir(join(root, "admissions"), true)
	testing.expect(t, admissions_found == .Found)
	if admissions_found != .Found {return}
	defer close_fd(admissions)
	tree, tree_found := open_dir(join(join(root, "store"), "b"), true)
	testing.expect(t, tree_found == .Found)
	if tree_found != .Found {return}
	close_fd(tree)
	undo := make([dynamic]Undo)
	testing.expect(t, set_aside(store, admissions, "b", &undo))
	if len(undo) != 1 {return}
	// Keep the original alive so the replacement cannot reuse its inode.
	testing.expect(t, rename_at(store, backup_name("b"), store, "displaced"))
	replacement, replacement_found := open_dir(join(join(root, "store"), backup_name("b")), true)
	testing.expect(t, replacement_found == .Found)
	if replacement_found != .Found {return}
	close_fd(replacement)
	testing.expect(t, !roll_back(store, admissions, undo[:]))
}
