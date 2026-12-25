#+test
#+build darwin
package pkgstore_local

// Durability of the managed directory entries, journal outcomes, commit order
// and restoration. Every expected path, message and order is written by hand.
// transaction_fault_cases reaches these through durability_cases.

import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Event :: struct {
	step:  Step,
	index: int,
}

// Records every probed step in order and applies the faults of Fault.
@(private = "file")
Trace :: struct {
	fault:  Fault,
	events: [256]Event,
	count:  int,
}

@(private = "file")
trace_at :: proc(ctx: rawptr, step: Step, index: int) -> bool {
	s := (^Trace)(ctx)
	if s.count < len(s.events) {
		s.events[s.count] = {step, index}
		s.count += 1
	}
	return fault_at(&s.fault, step, index)
}

@(private = "file")
trace_of :: proc(s: ^Trace) -> Probe {
	return {s, trace_at}
}

@(private = "file")
seen :: proc(events: []Event, e: Event) -> bool {
	for have in events {
		if have == e {return true}
	}
	return false
}

// Whether want occurs in events in this order.
@(private = "file")
in_order :: proc(events: []Event, want: []Event) -> bool {
	next := 0
	for have in events {
		if next < len(want) && have == want[next] {next += 1}
	}
	return next == len(want)
}

@(private = "file")
text_of :: proc(path: string) -> string {
	data, _ := read_path(path)
	return string(data)
}

@(private = "file")
identity_at :: proc(path: string) -> Identity {
	m, found := path_kind(path)
	return m.id if found == .Found else Identity{}
}

@(private = "file")
lock_path :: proc(f: ^Fixture) -> string {
	return join(f.env.cwd, LOCKFILE_NAME)
}

// An installed fixture whose registry now offers lib 2.0.0, and what lib was.
@(private = "file")
Old :: struct {
	digest, lock, manifest, receipt, database: string,
	tree, receipt_id:                          Identity,
}

@(private = "file")
upgradable :: proc(t: ^testing.T) -> (f: ^Fixture, old: Old, next: string) {
	f = installed(t)
	next = package_at(t, join(f.root, "registry"), "lib", "lib", "2.0.0", "")
	old = Old {
		digest   = f.lib_digest,
		lock     = text_of(lock_path(f)),
		manifest = text_of(store_file(f, "lib/" + MANIFEST_NAME)),
		receipt  = text_of(store_file(f, ".pkg-admissions/lib.json")),
		database = rows(f),
		tree     = identity_at(store_file(f, "lib")),
		receipt_id = identity_at(store_file(f, ".pkg-admissions/lib.json")),
	}
	return
}

@(private = "file")
UPGRADE :: Options{verb = .Update, target = "lib"}

// The entry a local registry install records for one fixture package.
@(private = "file")
registry_entry :: proc(f: ^Fixture, name, version, digest: string, dependencies: []string) -> Entry {
	return new_entry(name, version, digest, "", KIND_REGISTRY, join(join(f.root, "registry"), name), dependencies)
}

@(private = "file")
receipt_text :: proc(paths: Paths, e: Entry) -> string {
	return string(receipt_bytes(paths, e, []Workflow{{id = e.name}}))
}

@(private = "file")
Start :: enum u8 {
	Install,
	Ci_Populated, // ci after an install in the same roots
	Ci_Lock_Only, // ci in roots that hold nothing but the lockfile
}

// The managed entries are confirmed in both parents before anything is staged,
// also when they already exist from a failed earlier attempt.
@(private = "file")
path_confirmation_cases :: proc(t: ^testing.T) {
	for user in ([]bool{false, true}) {
		for start in Start {
			for target in ([]string{".noko", "packages"}) {
				f := fixture(t)
				defer fixture_destroy(f)
				testing.expect(t, make_directory(f.root, "fresh") && make_directory(f.root, "fresh-home"))
				f.env.cwd, f.env.home = join(f.root, "fresh"), join(f.root, "fresh-home")
				base := f.env.home if user else f.env.cwd
				scope: string = SCOPE_USER if user else SCOPE_PROJECT
				paths, problem := scope_paths(f.env, scope)
				testing.expect_value(t, problem, "")
				lock_file := join(paths.lock_root, LOCKFILE_NAME)
				app := registry_entry(f, "app", "1.0.0", f.app_digest, {"lib"})
				lib := registry_entry(f, "lib", "1.0.0", f.lib_digest, {})
				expected_lock := string(lock_bytes([]Entry{app, lib}))
				o := installation(f)
				o.scope = scope
				switch start {
				case .Install:
				case .Ci_Populated:
					first := drive(f, o)
					testing.expectf(t, first.code == 0, "seed for ci: %s", first.err)
					o = {verb = .Ci, scope = scope}
				case .Ci_Lock_Only:
					put(t, paths.lock_root, LOCKFILE_NAME, expected_lock)
					o = {verb = .Ci, scope = scope}
				}
				// The parent whose sync is refused must exist to have an identity.
				if target == "packages" {testing.expect(t, make_directory(base, ".noko"))}
				parent := base if target == ".noko" else join(base, ".noko")
				inode := int(identity_at(parent).inode)
				testing.expect(t, inode != 0)
				before, home_before := snapshot(f), tree_of(f.env.home)
				lock, database := text_of(lock_file), rows(f)
				absent := []string {
					join(paths.store_root, JOURNAL_NAME),
					join(paths.store_root, "app"),
					join(paths.store_root, "lib"),
					join(paths.store_root, ".pkg-admissions/app.json"),
					join(paths.store_root, ".pkg-admissions/lib.json"),
				}
				for attempt in 0 ..< 2 {
					fault := refuse_steps(.Confirm_Parent, inode)
					d := drive(f, o, 0, probe_of(&fault))
					testing.expectf(t, fault.hits[0] == 1 && d.code == 1 && strings.contains(d.err, "unsafe"), "user=%v %v %s attempt %d: %s", user, start, target, attempt, d.err)
					testing.expect(t, fault.journals == 0 && fault.stages == 0)
					testing.expect(t, snapshot(f) == before && tree_of(f.env.home) == home_before)
					testing.expect_value(t, text_of(lock_file), lock)
					testing.expect_value(t, rows(f), database)
					testing.expect(t, !exists(absent[0]))
					// Snapshots omit empty folders, so absence is asked directly.
					if start != .Ci_Populated {
						for path in absent {testing.expectf(t, !exists(path), "%s exists", path)}
					}
				}
				control: Trace
				d := drive(f, o, 0, trace_of(&control))
				testing.expectf(t, d.code == 0 && d.err == "", "retry: %s", d.err)
				events := control.events[:control.count]
				testing.expect(t, seen(events, {.Confirm_Parent, int(identity_at(base).inode)}))
				testing.expect(t, seen(events, {.Confirm_Parent, int(identity_at(join(base, ".noko")).inode)}))
				testing.expect_value(t, text_of(lock_file), expected_lock)
				store_root := paths.store_root
				testing.expect_value(t, text_of(join(store_root, "app/" + MANIFEST_NAME)), `{"name":"app","version":"1.0.0","workflowDirectory":".","dependencies":["lib"]}`)
				testing.expect_value(t, text_of(join(store_root, "lib/" + MANIFEST_NAME)), `{"name":"lib","version":"1.0.0","workflowDirectory":".","dependencies":[]}`)
				testing.expect_value(t, text_of(join(store_root, "app/" + DEFINITION_NAME)), `{"id":"app"}`)
				testing.expect_value(t, text_of(join(store_root, "lib/" + DEFINITION_NAME)), `{"id":"lib"}`)
				testing.expect_value(t, text_of(join(store_root, ".pkg-admissions/app.json")), receipt_text(paths, app))
				testing.expect_value(t, text_of(join(store_root, ".pkg-admissions/lib.json")), receipt_text(paths, lib))
			}
		}
	}
}

@(private = "file")
journal_publication_cases :: proc(t: ^testing.T) {
	for visible in ([]bool{false, true}) {
		f, old, _ := upgradable(t)
		defer fixture_destroy(f)
		before := snapshot(f)
		step: Step = .Directory_Sync if visible else .File_Transfer
		fault := refuse_steps(step, JOURNAL_TRANSFER)
		d := drive(f, UPGRADE, 0, probe_of(&fault))
		testing.expect_value(t, fault.hits[0], 1)
		testing.expect_value(t, text_of(lock_path(f)), old.lock)
		testing.expect_value(t, text_of(store_file(f, "lib/" + MANIFEST_NAME)), old.manifest)
		testing.expect(t, !exists(store_file(f, ".old-lib")) && rows(f) == old.database)
		if visible {
			testing.expect_value(t, d.err, "package: transaction journal publication is uncertain; recovery required\n")
			testing.expect(t, pending(f))
			refused_while_pending(t, f)
		} else {
			testing.expect_value(t, d.err, "package: writing the transaction journal failed\n")
			testing.expect(t, snapshot(f) == before && !pending(f))
		}
	}
}

// After a refused lockfile rename: a journal that cannot be removed stays and
// is never followed by a sync; one whose removal is unconfirmed is rewritten.
@(private = "file")
journal_cleanup_cases :: proc(t: ^testing.T) {
	for removal in ([]Step{.Journal_Unlink, .Journal_Sync}) {
		f, old, _ := upgradable(t)
		defer fixture_destroy(f)
		s := Trace{fault = Fault{refuse = {.File_Transfer, removal}, index = {LOCK_TRANSFER, 0}, refusals = 2}}
		d := drive(f, UPGRADE, 0, trace_of(&s))
		testing.expect(t, s.fault.hits[0] == 1 && s.fault.hits[1] == 1)
		testing.expect_value(t, text_of(lock_path(f)), old.lock)
		testing.expect(t, identity_at(store_file(f, "lib")) == old.tree)
		journal := text_of(store_file(f, JOURNAL_NAME))
		if removal == .Journal_Unlink {
			testing.expect_value(t, d.err, "package: clearing the transaction journal failed; recovery required\n")
			testing.expect(t, !seen(s.events[:s.count], {.Journal_Sync, 0}))
			testing.expect(t, strings.contains(journal, `"state":"applying"`))
		} else {
			testing.expect_value(t, d.err, "package: journal removal is uncertain; recovery required\n")
			testing.expect_value(t, journal, `{"state":"uncertain"}`)
		}
		refused_while_pending(t, f)
	}
}

// Trees reach their names before the store and admissions syncs, those precede
// the lockfile, and the journal is removed before the final store sync.
@(private = "file")
commit_order_cases :: proc(t: ^testing.T) {
	f, _, _ := upgradable(t)
	defer fixture_destroy(f)
	s: Trace
	d := drive(f, UPGRADE, 0, trace_of(&s))
	testing.expectf(t, d.code == 0 && d.err == "", "update: %s", d.err)
	want := []Event {
		{.Tree_Published, 0},
		{.Store_Sync, 0},
		{.Store_Sync, 1},
		{.File_Transfer, LOCK_TRANSFER},
		{.Lock_Sync, LOCK_TRANSFER},
		{.Journal_Unlink, 0},
		{.Journal_Sync, 0},
	}
	events := s.events[:s.count]
	testing.expect(t, in_order(events, want))
	// The check itself rejects a run that skipped a barrier.
	skipped: [256]Event
	kept := 0
	for e in events {
		if e != {.Store_Sync, 1} {
			skipped[kept] = e
			kept += 1
		}
	}
	testing.expect(t, !in_order(skipped[:kept], want))
}

@(private = "file")
rename_refused_case :: proc(t: ^testing.T) {
	f, old, _ := upgradable(t)
	defer fixture_destroy(f)
	fault := refuse_steps(.File_Transfer, LOCK_TRANSFER)
	d := drive(f, UPGRADE, 0, probe_of(&fault))
	testing.expect_value(t, fault.hits[0], 1)
	testing.expect_value(t, d.err, "package: writing the lockfile failed\n")
	testing.expect_value(t, text_of(lock_path(f)), old.lock)
	testing.expect_value(t, text_of(store_file(f, "lib/" + MANIFEST_NAME)), old.manifest)
	testing.expect_value(t, text_of(store_file(f, ".pkg-admissions/lib.json")), old.receipt)
	testing.expect(t, identity_at(store_file(f, "lib")) == old.tree)
	testing.expect(t, identity_at(store_file(f, ".pkg-admissions/lib.json")) == old.receipt_id)
	testing.expect(t, !exists(store_file(f, ".old-lib")) && !exists(store_file(f, ".pkg-admissions/.old-lib.json")))
	testing.expect(t, !pending(f) && rows(f) == old.database)
}

// The whole generation an unconfirmed lockfile publication leaves.
@(private = "file")
Generation :: struct {
	lock, manifest, workflow, receipt: string,
}

@(private = "file")
visible_sync_case :: proc(t: ^testing.T) {
	f, old, next := upgradable(t)
	defer fixture_destroy(f)
	// Built from the registry inputs before anything can fail.
	paths, problem := scope_paths(f.env, SCOPE_PROJECT)
	testing.expect_value(t, problem, "")
	app := registry_entry(f, "app", "1.0.0", f.app_digest, {"lib"})
	lib := registry_entry(f, "lib", "2.0.0", next, {})
	seed := new_entry("seed", "1.0.0", f.seed_digest, "", KIND_SOURCE, join(f.root, "seed"), {})
	want := Generation {
		lock     = string(lock_bytes([]Entry{app, lib, seed})),
		manifest = `{"name":"lib","version":"2.0.0","workflowDirectory":".","dependencies":[]}`,
		workflow = `{"id":"lib"}`,
		receipt  = receipt_text(paths, lib),
	}
	fault := refuse_steps(.Lock_Sync, LOCK_TRANSFER)
	d := drive(f, UPGRADE, 0, probe_of(&fault))
	testing.expect_value(t, fault.hits[0], 1)
	testing.expect_value(t, d.err, "package: lockfile publication is uncertain; recovery required\n")
	check :: proc(t: ^testing.T, f: ^Fixture, old: Old, next: string, want: Generation) {
		lock, problem := read_lockfile(f.env.cwd)
		entry, found := find_entry(lock, "lib")
		testing.expect(t, problem == "" && found && entry.digest == next && entry.version == "2.0.0")
		testing.expect_value(t, text_of(lock_path(f)), want.lock)
		testing.expect_value(t, text_of(store_file(f, "lib/" + MANIFEST_NAME)), want.manifest)
		testing.expect_value(t, text_of(store_file(f, "lib/" + DEFINITION_NAME)), want.workflow)
		testing.expect_value(t, text_of(store_file(f, ".pkg-admissions/lib.json")), want.receipt)
		testing.expect_value(t, text_of(store_file(f, ".old-lib/" + MANIFEST_NAME)), old.manifest)
		testing.expect_value(t, text_of(store_file(f, ".pkg-admissions/.old-lib.json")), old.receipt)
		testing.expect(t, pending(f) && rows(f) == old.database)
	}
	check(t, f, old, next, want)
	refused_while_pending(t, f)
	check(t, f, old, next, want)
}

// Each restore fails alone after the refused lockfile rename.
@(private = "file")
failed_restore_cases :: proc(t: ^testing.T) {
	for step in ([]Step{.Restore, .Restore_Receipt}) {
		f, old, _ := upgradable(t)
		defer fixture_destroy(f)
		fault := Fault{refuse = {.File_Transfer, step}, index = {LOCK_TRANSFER, 0}, refusals = 2}
		d := drive(f, UPGRADE, 0, probe_of(&fault))
		testing.expect(t, fault.hits[0] == 1 && fault.hits[1] == 1 && fault.unlinks == 0)
		testing.expect_value(t, d.err, "package: package store rollback is uncertain; recovery required\n")
		testing.expect_value(t, text_of(lock_path(f)), old.lock)
		testing.expect(t, rows(f) == old.database && pending(f))
		if step == .Restore {
			testing.expect(t, identity_at(store_file(f, ".old-lib")) == old.tree)
			testing.expect_value(t, text_of(store_file(f, ".old-lib/" + MANIFEST_NAME)), old.manifest)
		} else {
			// The tree leg is independent and still restored.
			testing.expect(t, identity_at(store_file(f, "lib")) == old.tree)
			testing.expect_value(t, text_of(store_file(f, "lib/" + MANIFEST_NAME)), old.manifest)
			testing.expect_value(t, text_of(store_file(f, ".pkg-admissions/.old-lib.json")), old.receipt)
		}
		refused_while_pending(t, f)
	}
}

// Substitution after a successful set-aside is found before promotion.
@(private = "file")
foreign_backup_cases :: proc(t: ^testing.T) {
	{
		f, old, _ := upgradable(t)
		defer fixture_destroy(f)
		fault := refuse_steps(.Publish_Receipt, 0)
		fault.race, fault.race_at, fault.fixture = .Publish_Receipt, 0, f
		fault.action = proc(f: ^Fixture) {
			dir, _ := open_dir(join(f.env.cwd, STORE_DIRECTORY))
			// The original stays alive, so the replacement cannot reuse its inode.
			_ = rename_at(dir, ".old-lib", dir, "saved-lib")
			close_fd(dir)
			fd := open_output(join(f.env.cwd, STORE_DIRECTORY), ".old-lib/sentinel", false)
			close_fd(fd)
		}
		d := drive(f, UPGRADE, 0, probe_of(&fault))
		testing.expect(t, fault.actions == 1 && fault.hits[0] == 1 && fault.unlinks == 0)
		testing.expect_value(t, d.err, "package: package store rollback is uncertain; recovery required\n")
		testing.expect(t, !exists(store_file(f, "lib/sentinel")) && exists(store_file(f, ".old-lib/sentinel")))
		testing.expect(t, identity_at(store_file(f, "saved-lib")) == old.tree)
		testing.expect_value(t, text_of(lock_path(f)), old.lock)
		testing.expect(t, pending(f))
	}
	{
		f, old, _ := upgradable(t)
		defer fixture_destroy(f)
		fault := refuse_steps(.Publish_Receipt, 0)
		fault.race, fault.race_at, fault.fixture = .Publish_Receipt, 0, f
		fault.action = proc(f: ^Fixture) {
			// The same file with other bytes: only its digest can tell.
			b: Path_Buffer
			path := join(join(f.env.cwd, STORE_DIRECTORY), ".pkg-admissions/.old-lib.json")
			fd := i32(posix.open(cstr(path, &b), {.WRONLY, .TRUNC, .NOFOLLOW}))
			_ = write_all(fd, transmute([]u8)string("edited"))
			close_fd(fd)
		}
		d := drive(f, UPGRADE, 0, probe_of(&fault))
		testing.expect(t, fault.actions == 1 && fault.hits[0] == 1 && fault.unlinks == 0)
		testing.expect_value(t, d.err, "package: package store rollback is uncertain; recovery required\n")
		testing.expect(t, !exists(store_file(f, ".pkg-admissions/lib.json")))
		testing.expect_value(t, text_of(store_file(f, ".pkg-admissions/.old-lib.json")), "edited")
		testing.expect(t, identity_at(store_file(f, "lib")) == old.tree && pending(f))
	}
}

durability_cases :: proc(t: ^testing.T) {
	path_confirmation_cases(t)
	journal_publication_cases(t)
	journal_cleanup_cases(t)
	commit_order_cases(t)
	rename_refused_case(t)
	visible_sync_case(t)
	failed_restore_cases(t)
	foreign_backup_cases(t)
}
