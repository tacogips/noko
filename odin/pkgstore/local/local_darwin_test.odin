#+test
#+build darwin
package pkgstore_local

// Encodings and path rules that pkgcli and the acceptance script rely on. The
// expected texts are written here by hand.

import "base:runtime"
import vmem "core:mem/virtual"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:sys/posix"
import view "../../pkgview"

@(private = "file")
selection_refuse_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	(^bool)(data)^ = true
	return nil, .Out_Of_Memory
}

@(private = "file")
Undo_Test_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
	hit: bool,
}

@(private = "file")
undo_test_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Undo_Test_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		at := s.calls
		s.calls += 1
		if at == s.fail_at {s.hit = true; return nil, .Out_Of_Memory}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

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
	database_configuration_cases(t)
	// A competing destination must not replace the saved tree during rollback.
	w_temp := Work{}
	defer work_destroy(&w_temp)
	temp_path, temp_ok := new_stage(&w_temp)
	testing.expect(t, temp_ok)
	if temp_ok {
		dir, found := open_dir(temp_path)
		testing.expect(t, found == .Found)
		if found == .Found {
			b: Path_Buffer
			testing.expect(t, posix.mkdirat(posix.FD(dir), cstr(ADMISSIONS_NAME, &b), private_mode(0o700)) == .OK)
			admissions, bound := admissions_open(dir)
			testing.expect(t, bound && admissions.fd >= 0)
			defer close_fd(admissions.fd)
			testing.expect(t, posix.mkdirat(posix.FD(dir), cstr("key", &b), private_mode(0o700)) == .OK)
			testing.expect(t, posix.mkdirat(posix.FD(dir), cstr(".old-key", &b), private_mode(0o700)) == .OK)
			old_key, _ := stat_at(dir, ".old-key")
			changes := []Change{{key = "key", backup = ".old-key", tree_moved = true, tree_id = old_key.id}}
			testing.expect(t, !roll_back(&w_temp, dir, admissions, changes))
			_, key_state := stat_at(dir, "key")
			_, backup_state := stat_at(dir, ".old-key")
			testing.expect(t, key_state == .Found && backup_state == .Found)
			testing.expect(t, posix.mkdirat(posix.FD(dir), cstr(".old-control", &b), private_mode(0o700)) == .OK)
			old, _ := stat_at(dir, ".old-control")
			control := []Change{{key = "control", backup = ".old-control", tree_moved = true, tree_id = old.id}}
			testing.expect(t, roll_back(&w_temp, dir, admissions, control))
			restored_meta, restored := stat_at(dir, "control")
			_, old_control := stat_at(dir, ".old-control")
			testing.expect(t, restored == .Found && old_control == .Absent && restored_meta.id == old.id)
			// A published tree that was replaced is neither removed nor restored over.
			testing.expect(t, posix.mkdirat(posix.FD(dir), cstr("published", &b), private_mode(0o700)) == .OK)
			foreign_meta, _ := stat_at(dir, "published")
			replaced := []Change{{key = "published", trash = ".trash", tree_published = true, stage_id = old.id}}
			testing.expect(t, !roll_back(&w_temp, dir, admissions, replaced))
			kept, state := stat_at(dir, "published")
			testing.expect(t, state == .Found && kept.id == foreign_meta.id && absent_at(dir, ".trash"))
			// A late empty directory and a late receipt must survive publication.
			testing.expect(t, posix.mkdirat(posix.FD(dir), cstr("stage", &b), private_mode(0o700)) == .OK)
			testing.expect(t, posix.mkdirat(posix.FD(dir), cstr("late", &b), private_mode(0o700)) == .OK)
			before, _ := stat_at(dir, "late")
			testing.expect(t, !rename_exclusive_at(dir, "stage", dir, "late"))
			after, _ := stat_at(dir, "late")
			testing.expect(t, before.id == after.id)
			testing.expect(t, write_atomic(dir, "late.json", transmute([]u8)string("foreign"), 0o600))
			publication, _ := write_atomic_publication(dir, "late.json", transmute([]u8)string("ours"), 0o600, true)
			testing.expect(t, publication == .Unpublished)
			contents, receipt_state := read_at(dir, "late.json")
			testing.expect(t, receipt_state == .Found && string(contents) == "foreign")
			close_fd(dir)
		}
	}
	// A visible rename must never take the pre-publication rollback path.
	testing.expect(t, publication_needs_rollback(.Unpublished))
	testing.expect(t, !publication_needs_rollback(.Visible))
	testing.expect(t, !publication_needs_rollback(.Durable))
	// The slots must exist before any transaction effect is possible.
	{
		state := Undo_Test_Allocator{backing = context.allocator, fail_at = 0}
		failed_cleanly: bool
		{
			context.allocator = mem.Allocator{undo_test_allocator, &state}
			changes, ok := transaction_storage(2, true)
			failed_cleanly = !ok && changes == nil
		}
		testing.expect(t, state.hit && failed_cleanly)
	}
	changes, storage_ok := transaction_storage(2, true)
	testing.expect(t, storage_ok && len(changes) == 3)
	transaction_fault_cases(t)
	lock := Lockfile{entries = []Entry{{name = "app", dependencies = {"lib"}}, {name = "lib"}}}
	all, all_problem := ci_selection(lock, "", false)
	testing.expect(t, all_problem == .None && len(all) == 2 && all[0].name == "app" && all[1].name == "lib")
	one, one_problem := ci_selection(lock, "app", false)
	testing.expect(t, one_problem == .None && len(one) == 1 && one[0].name == "app")
	ordered, order_problem := ci_selection(lock, "app", true)
	testing.expect(t, order_problem == .None && len(ordered) == 2 && ordered[0].name == "lib" && ordered[1].name == "app")
	_, absent := ci_selection(lock, "missing", true)
	testing.expect(t, absent == .Absent)
	_, hole := ci_selection(Lockfile{entries = []Entry{{name = "app", dependencies = {"lib"}}}}, "app", true)
	testing.expect(t, hole == .Hole)
	hit: bool
	allocation: Selection_Problem
	{
		context.allocator = mem.Allocator{selection_refuse_allocator, &hit}
		_, allocation = ci_selection(lock, "app", true)
	}
	testing.expect(t, hit && allocation == .Memory)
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
	checkout_fault_cases(t)
	observed_offer_cases(t)
	lost_reply_cases(t)
	lost_success_cases(t)
}

@(private = "file")
LIB_MANIFEST :: `{"name":"lib","version":"3.1.4","workflowDirectory":".","dependencies":[]}`

@(private = "file")
APP_MANIFEST :: `{"name":"app","version":"1.0.0","workflowDirectory":".","dependencies":["lib"]}`

@(private = "file")
stored_text :: proc(f: ^Fixture, name: string) -> string {
	data, found := read_path(store_file(f, name))
	return string(data) if found == .Found else "missing"
}

// Name, version, workflow and definition digest of every synced row.
@(private = "file")
synced_rows :: proc(f: ^Fixture) -> string {
	db, opened := open_database(f.env.db_path)
	if !opened {return "closed"}
	defer close_database(db)
	found, ok := query(db, "SELECT package_name, package_version, workflow_id, content_digest FROM package_workflows ORDER BY 1, 3")
	if !ok {return "unreadable"}
	b := strings.builder_make()
	for row in found {
		for column in 0 ..< 4 {
			value, _ := text_cell(row, column)
			strings.write_string(&b, value)
			strings.write_byte(&b, '|')
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// One install publishes once, whatever part of its success reply is lost.
@(private = "file")
lost_success_cases :: proc(t: ^testing.T) {
	cases := []Lost_Case {
		{refuse_at = 0},
		{refuse_at = 0, unsynced = true, err = "package: store committed; database not synced: cannot open the package database\n"},
		{refuse_at = 1, err = LOST_COMMITTED},
		{refuse_at = 1, unsynced = true, err = LOST_UNSYNCED},
		{refuse_at = 2, unsynced = true, err = LOST_UNSYNCED},
	}
	for guarded in ([]bool{false, true}) {
		for c in cases {
			f, seen := offer_fixture(t)
			defer fixture_destroy(f)
			context.allocator = vmem.arena_allocator(&f.arena)
			context.temp_allocator = context.allocator
			lib := strings.concatenate({"sha256:", hex_sha256(transmute([]u8)string(LIB_MANIFEST))})
			app := strings.concatenate({"sha256:", hex_sha256(transmute([]u8)string(APP_MANIFEST))})
			// Dependencies are published first.
			report := strings.concatenate({"installed lib 3.1.4 ", lib, "\ninstalled app 1.0.0 ", app, "\n"})
			seed := synced_rows(f)
			database, seeded := rows(f), generation(f)
			testing.expect(t, seeded >= 1 && strings.has_prefix(seed, "seed|1.0.0|seed|"))
			env := f.env
			// A folder cannot be opened as the database, so only the sync fails.
			if c.unsynced {env.db_path = f.root}

			tracking: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracking, runtime.heap_allocator(), runtime.heap_allocator())
			tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
			defer mem.tracking_allocator_destroy(&tracking)
			// lifetime: state, tracking, trace and seen outlive the command and its release.
			state := Reply_Refusal{backing = mem.tracking_allocator(&tracking), refuse_at = c.refuse_at}
			allocator := mem.Allocator{reply_refuse, &state}
			trace: Trace
			options := Options{verb = .Install, target = "app"}
			observed: ^Observed_Offer
			if guarded {
				observed = &seen
			} else {
				options.local_path = join(f.root, "registry")
			}
			done := run_command(options, observed, env, SERVICES, allocator, trace_of(&trace))
			events := trace.events[:trace.count]
			testing.expectf(t, c.refuse_at == 0 || state.calls >= c.refuse_at, "%v: refusal not reached", c)
			testing.expectf(t, done.code == 0 && done.committed && done.unsynced == c.unsynced && !done.recovery, "%v: %d %q", c, done.code, done.err)
			testing.expect_value(t, done.lost, c.refuse_at != 0)
			testing.expect_value(t, done.out, "" if c.refuse_at == 1 else report)
			testing.expect_value(t, done.err, c.err)
			testing.expect_value(t, count_of(events, {.File_Transfer, LOCK_TRANSFER}), 1)
			testing.expect_value(t, count_of(events, {.Lock_Sync, LOCK_TRANSFER}), 1)
			outcome_destroy(&done, allocator)
			testing.expect_value(t, len(tracking.allocation_map), 0)
			testing.expect_value(t, len(tracking.bad_free_array), 0)

			lock, problem := read_lockfile(f.env.cwd)
			testing.expect_value(t, problem, "")
			testing.expect_value(t, len(lock.entries), 3)
			for want in ([][2]string{{"app", app}, {"lib", lib}}) {
				entry, found := find_entry(lock, want[0])
				testing.expectf(t, found && entry.digest == want[1], "%s: lock entry", want[0])
				receipt := stored_text(f, strings.concatenate({".pkg-admissions/", view.installed_key(want[0]), ".json"}))
				testing.expectf(t, strings.contains(receipt, want[1]), "%s: receipt", want[0])
			}
			testing.expect_value(t, stored_text(f, strings.concatenate({view.installed_key("app"), "/", MANIFEST_NAME})), APP_MANIFEST)
			testing.expect_value(t, stored_text(f, strings.concatenate({view.installed_key("lib"), "/", MANIFEST_NAME})), LIB_MANIFEST)
			testing.expect(t, !pending(f))

			if c.unsynced {
				testing.expect(t, rows(f) == database && generation(f) == seeded)
			} else {
				testing.expect_value(t, generation(f), seeded + 1)
				expected := strings.concatenate({
					"app|1.0.0|app|", hex_sha256(transmute([]u8)string(`{"id":"app"}`)), "|\n",
					"lib|3.1.4|lib|", hex_sha256(transmute([]u8)string(`{"id":"lib"}`)), "|\n",
					seed,
				})
				testing.expect_value(t, synced_rows(f), expected)
			}
		}
	}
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
	sync_fault_cases(t)
}

// A registry `r` whose ID names the configured root and, behind it, the sibling folder
// of the project. Both hold app and lib; app's dependency has its own version.
@(private = "file")
offer_fixture :: proc(t: ^testing.T) -> (f: ^Fixture, seen: Observed_Offer) {
	f = fixture(t)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	registry := join(f.root, "registry")
	sibling := strings.concatenate({f.env.cwd, "-packages"})
	testing.expect(t, make_directory(f.root, "project-packages"))
	for root in ([]string{registry, sibling}) {
		package_at(t, root, "app", "app", "1.0.0", `"lib"`)
		package_at(t, root, "lib", "lib", "3.1.4", "")
		put(t, root, "registry-index.json", `{"packages":[{"name":"app","directory":"app","version":"1.0.0"},{"name":"lib","directory":"lib"}]}`)
	}
	config := strings.concatenate({`{"registries":[{"id":"r","url":"https://github.com/o/r","localPath":"`, registry, `"}]}`})
	put(t, f.env.cwd, ".noko/workflow-packages/registries.json", config)
	return f, {registry = "r", root = registry, directory = "app", kind = "workflow", name = "app", version = "1.0.0"}
}

// The caller's allocator of one command, refusing one of the reply copies.
@(private)
Reply_Refusal :: struct {
	backing:          mem.Allocator,
	calls, refuse_at: int,
}

@(private)
reply_refuse :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Reply_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.calls += 1
		if s.calls == s.refuse_at {return nil, .Out_Of_Memory}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

// A reply that cannot be copied after a commit still says what became of the
// change, and releasing it frees only what was copied.
@(private = "file")
Lost_Case :: struct {
	refuse_at: int, // 1 the report copy, 2 the warning copy, 0 neither
	unsynced:  bool,
	guarded:   bool,
	err:       string,
}

@(private = "file")
lost_reply_cases :: proc(t: ^testing.T) {
	cases := []Lost_Case {
		{refuse_at = 0},
		{refuse_at = 1, err = LOST_COMMITTED},
		{refuse_at = 1, unsynced = true, err = LOST_UNSYNCED},
		{refuse_at = 2, unsynced = true, err = LOST_UNSYNCED},
		{refuse_at = 1, guarded = true, err = LOST_COMMITTED},
	}
	for c in cases {
		f, seen := offer_fixture(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		database := rows(f)
		env := f.env
		// A folder cannot be opened as the database, so only the sync fails.
		if c.unsynced {env.db_path = f.root}

		tracking: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracking, runtime.heap_allocator(), runtime.heap_allocator())
		tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
		defer mem.tracking_allocator_destroy(&tracking)
		// lifetime: state and tracking outlive the command and its release.
		state := Reply_Refusal{backing = mem.tracking_allocator(&tracking), refuse_at = c.refuse_at}
		allocator := mem.Allocator{reply_refuse, &state}
		done: Outcome
		if c.guarded {
			done = install_observed({verb = .Install, target = "app"}, seen, env, SERVICES, allocator)
		} else {
			done = run({verb = .Install, target = "app", local_path = join(f.root, "registry")}, env, SERVICES, allocator)
		}
		testing.expectf(t, c.refuse_at == 0 || state.calls >= c.refuse_at, "%v: refusal not reached", c)
		testing.expectf(t, done.code == 0 && done.committed && done.unsynced == c.unsynced && !done.recovery, "%v: %d %q", c, done.code, done.err)
		testing.expect_value(t, done.lost, c.refuse_at != 0)
		if c.refuse_at == 0 {
			testing.expect_value(t, done.err, "")
		} else {
			testing.expect_value(t, done.err, c.err)
		}
		// Only the refused report copy leaves the report out.
		testing.expectf(t, (done.out == "") == (c.refuse_at == 1), "%v: %q", c, done.out)
		outcome_destroy(&done, allocator)
		testing.expect_value(t, len(tracking.allocation_map), 0)
		testing.expect_value(t, len(tracking.bad_free_array), 0)

		// One commit: the lockfile names each package once, with its tree.
		lock, problem := read_lockfile(f.env.cwd)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, len(lock.entries), 3)
		testing.expect(t, exists(store_file(f, view.installed_key("app"))) && !pending(f))
		testing.expect(t, (rows(f) == database) == c.unsynced)
	}

	// Nothing was committed: the lost diagnosis is a failure.
	f := fixture(t)
	defer fixture_destroy(f)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	before, database := snapshot(f), rows(f)
	state := Reply_Refusal{backing = context.allocator, refuse_at = 1}
	allocator := mem.Allocator{reply_refuse, &state}
	refused := run({verb = .Remove, target = "missing"}, f.env, SERVICES, allocator)
	testing.expect(t, state.calls >= 1)
	testing.expect(t, refused.code == 1 && !refused.committed && refused.lost)
	testing.expect_value(t, refused.err, LOST_REPLY)
	outcome_destroy(&refused, allocator)
	testing.expect(t, snapshot(f) == before && rows(f) == database)
}

// Every difference from what was seen refuses before the lockfile, the receipts, the
// store or the database change.
@(private = "file")
observed_offer_cases :: proc(t: ^testing.T) {
	f, seen := offer_fixture(t)
	defer fixture_destroy(f)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	registry := join(f.root, "registry")
	before, database := snapshot(f), rows(f)

	other_root, other_registry, other_directory, other_kind, other_version := seen, seen, seen, seen, seen
	other_root.root = strings.concatenate({f.env.cwd, "-packages"})
	other_registry.registry = "other"
	other_directory.directory = "lib"
	other_kind.kind = "combined"
	other_version.version = "1.0.1"
	unsupplied := seen
	unsupplied.version = ""
	for &changed in ([]Observed_Offer{other_root, other_registry, other_directory, other_kind, other_version, unsupplied}) {
		done := drive(f, {verb = .Install, target = "app"}, observed = &changed)
		testing.expectf(t, done.code == 1 && done.err == "package: " + OFFER_CHANGED + "\n", "%v: %q", changed, done.err)
		testing.expectf(t, snapshot(f) == before && rows(f) == database, "%v changed state", changed)
	}
	absent := seen
	absent.name = "missing"
	done := drive(f, {verb = .Install, target = "missing"}, observed = &absent)
	testing.expect_value(t, done.err, "package: package not found in offline registry: missing\n")

	// The public operation names the observed package and only installs.
	for o in ([]Options{{verb = .Install, target = "lib"}, {verb = .Install, target = "app", locked = true}, {verb = .Update, target = "app"}}) {
		refused := install_observed(o, seen, f.env, {})
		testing.expect_value(t, refused.err, "package: a guarded install names the observed package\n")
		testing.expect_value(t, refused.code, 1)
		outcome_destroy(&refused)
	}

	// The tree behind an unchanged index row became version 2.
	manifest := `{"name":"app","version":"2.0.0","workflowDirectory":".","dependencies":["lib"]}`
	put(t, registry, "app/" + MANIFEST_NAME, manifest)
	stale := seen
	done = drive(f, {verb = .Install, target = "app"}, observed = &stale)
	testing.expect_value(t, done.err, "package: " + OFFER_CHANGED + "\n")
	testing.expect(t, snapshot(f) == before && rows(f) == database)
	package_at(t, registry, "app", "app", "1.0.0", `"lib"`)

	kind_swap_case(t, f, seen, before, database)

	// The stable selection installs with its differently versioned dependency.
	done = drive(f, {verb = .Install, target = "app"}, observed = &stale)
	testing.expectf(t, done.code == 0 && done.err == "", "guarded install: %s", done.err)
	lock, problem := read_lockfile(f.env.cwd)
	testing.expect_value(t, problem, "")
	app, has_app := find_entry(lock, "app")
	lib, has_lib := find_entry(lock, "lib")
	testing.expect(t, has_app && app.version == "1.0.0" && app.registry == "r")
	testing.expect(t, has_lib && lib.version == "3.1.4")
}

@(private = "file")
PLUGIN_MANIFEST :: `{"name":"app","version":"1.0.0","kind":"plugin","workflowDirectory":".","dependencies":["lib"]}`

// The offered package of a registry, swapped to a plugin right after its admission.
@(private = "file")
Kind_Swap :: struct {
	t:                          ^testing.T,
	registry, app:              string,
	snapshots, stage_creations: int,
}

@(private = "file")
kind_swap_restore :: proc(s: ^Kind_Swap) {
	package_at(s.t, s.registry, "app", "app", "1.0.0", `"lib"`)
}

// Captures the workflow and its digest, then a plugin is at that path.
@(private = "file")
kind_swap_snapshot :: proc(ctx: rawptr, path: string) -> (Package_Snapshot, string) {
	s := (^Kind_Swap)(ctx)
	validated, problem := fake_validate(nil, path)
	if problem != "" {return {}, problem}
	info, unread := read_tree(path)
	if unread != "" {return {}, unread}
	if path == s.app {
		s.snapshots += 1
		put(s.t, s.registry, "app/" + MANIFEST_NAME, PLUGIN_MANIFEST)
	}
	return {validated = validated, dependencies = info.dependencies, workflows = info.workflows}, ""
}

// Code that reads the manifest again is let through to here. The workflow comes
// back before the copy, so the staged digest matches what was admitted.
@(private = "file")
kind_swap_probe :: proc(ctx: rawptr, step: Step, index: int) -> bool {
	s := (^Kind_Swap)(ctx)
	if step == .Stage_Create {
		s.stage_creations += 1
		kind_swap_restore(s)
	}
	return true
}

// A plugin shown and listed as a plugin is never installed by this workflow store,
// whatever a later read of its path would say.
@(private = "file")
kind_swap_case :: proc(t: ^testing.T, f: ^Fixture, seen: Observed_Offer, before, database: string) {
	swap := Kind_Swap{t = t, registry = join(f.root, "registry")}
	swap.app = join(swap.registry, "app")
	put(t, swap.registry, "registry-index.json", `{"packages":[{"name":"app","directory":"app","version":"1.0.0","kind":"plugin"},{"name":"lib","directory":"lib"}]}`)
	defer put(t, swap.registry, "registry-index.json", `{"packages":[{"name":"app","directory":"app","version":"1.0.0"},{"name":"lib","directory":"lib"}]}`)
	defer kind_swap_restore(&swap)
	services := SERVICES
	services.ctx, services.snapshot = &swap, kind_swap_snapshot
	plugin := seen
	plugin.kind = "plugin"
	done := drive(f, {verb = .Install, target = "app"}, probe = {&swap, kind_swap_probe}, observed = &plugin, services = services)
	testing.expectf(t, done.code == 1 && done.err == "package: " + OFFER_CHANGED + "\n", "plugin offer: %d %q", done.code, done.err)
	testing.expect_value(t, swap.snapshots, 1)
	testing.expect_value(t, swap.stage_creations, 0)
	testing.expect(t, snapshot(f) == before && rows(f) == database && !pending(f))
}
