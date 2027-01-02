#+test
#+build darwin
package pkgstore_local

// Durability of the managed directory entries, journal outcomes, commit order
// and restoration. Every expected path, message and order is written by hand.
// transaction_fault_cases reaches these through durability_cases.

import "base:runtime"
import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import reg "../../pkgregistry"

@(private)
Event :: struct {
	step:  Step,
	index: int,
}

// Records every probed step in order and applies the faults of Fault.
@(private)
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

@(private)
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
	recovery_reply_cases(t)
	uncertain_checkout_cases(t)
	pinned_download_refusal_cases(t)
	pinned_storage_cases(t)
	published_download_cases(t)
	unidentified_directory_cases(t)
	unidentified_replay_cases(t)
	replacement_cycle_cases(t)
	update_dependency_cases(t)
}

@(private)
count_of :: proc(events: []Event, e: Event) -> (n: int) {
	for have in events {
		if have == e {n += 1}
	}
	return
}

// One update that ends badly, run through the real reply copies.
@(private = "file")
Recovery_Case :: struct {
	name:      string,
	fault:     Fault,
	diagnosis: string,
	// What the caller learns when the diagnosis cannot be copied.
	lost:      string,
	committed, recovery: bool,
	// Events of the lockfile: the transfer and the sync after its rename.
	transfers, syncs: int,
}

// A lost diagnosis never hides that the store needs recovery, and a clean
// rollback never claims it does.
@(private = "file")
recovery_reply_cases :: proc(t: ^testing.T) {
	cases := []Recovery_Case {
		{
			name = "refused lock transfer", fault = refuse_steps(.File_Transfer, LOCK_TRANSFER),
			diagnosis = "package: writing the lockfile failed\n", lost = LOST_REPLY, transfers = 1,
		},
		{
			name = "unconfirmed lock", fault = refuse_steps(.Lock_Sync, LOCK_TRANSFER),
			diagnosis = "package: lockfile publication is uncertain; recovery required\n", lost = LOST_RECOVERY,
			recovery = true, transfers = 1, syncs = 1,
		},
		{
			name = "failed restoration", fault = Fault{refuse = {.File_Transfer, .Restore}, index = {LOCK_TRANSFER, 0}, refusals = 2},
			diagnosis = "package: package store rollback is uncertain; recovery required\n", lost = LOST_RECOVERY,
			recovery = true, transfers = 1,
		},
		{
			name = "failed cleanup", fault = refuse_steps(.Remove_Backup, 0),
			diagnosis = "package: cleaning transaction backup failed; recovery required\n", lost = LOST_RECOVERY,
			committed = true, recovery = true, transfers = 1, syncs = 1,
		},
	}
	for c in cases {
		// 0 keeps the diagnosis, 1 refuses its copy. A refusal has no report.
		for refuse_at in ([]int{0, 1}) {
			f, old, next := upgradable(t)
			defer fixture_destroy(f)
			context.allocator = vmem.arena_allocator(&f.arena)
			context.temp_allocator = context.allocator
			tracking: mem.Tracking_Allocator
			mem.tracking_allocator_init(&tracking, runtime.heap_allocator(), runtime.heap_allocator())
			tracking.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
			defer mem.tracking_allocator_destroy(&tracking)
			// lifetime: state, tracking and trace outlive the command and its release.
			state := Reply_Refusal{backing = mem.tracking_allocator(&tracking), refuse_at = refuse_at}
			allocator := mem.Allocator{reply_refuse, &state}
			trace := Trace{fault = c.fault}
			done := run_command(UPGRADE, nil, f.env, SERVICES, allocator, trace_of(&trace))
			events := trace.events[:trace.count]
			for i in 0 ..< c.fault.refusals {
				testing.expectf(t, trace.fault.hits[i] == 1, "%s: fault %d hit %d times", c.name, i, trace.fault.hits[i])
			}
			testing.expectf(t, refuse_at == 0 || state.calls >= refuse_at, "%s: copy refusal not reached", c.name)
			testing.expectf(t, done.code == 1 && done.out == "", "%s: %d %q", c.name, done.code, done.out)
			testing.expect_value(t, done.err, c.diagnosis if refuse_at == 0 else c.lost)
			testing.expect_value(t, done.lost, refuse_at != 0)
			testing.expectf(t, done.committed == c.committed && done.recovery == c.recovery, "%s: committed %v recovery %v", c.name, done.committed, done.recovery)
			testing.expect_value(t, count_of(events, {.File_Transfer, LOCK_TRANSFER}), c.transfers)
			testing.expect_value(t, count_of(events, {.Lock_Sync, LOCK_TRANSFER}), c.syncs)
			outcome_destroy(&done, allocator)
			testing.expect_value(t, len(tracking.allocation_map), 0)
			testing.expect_value(t, len(tracking.bad_free_array), 0)

			lock, problem := read_lockfile(f.env.cwd)
			entry, found := find_entry(lock, "lib")
			published := c.syncs == 1
			testing.expectf(t, problem == "" && found && entry.digest == (next if published else old.digest), "%s: lockfile", c.name)
			testing.expectf(t, pending(f) == c.recovery, "%s: journal", c.name)
			// The database is reconciled only after a complete commit.
			testing.expectf(t, rows(f) == old.database, "%s: database", c.name)
			switch c.name {
			case "refused lock transfer":
				testing.expect(t, identity_at(store_file(f, "lib")) == old.tree)
				testing.expect(t, !exists(store_file(f, ".old-lib")))
			case "unconfirmed lock", "failed cleanup":
				testing.expect_value(t, text_of(store_file(f, ".old-lib/" + MANIFEST_NAME)), old.manifest)
				testing.expect_value(t, text_of(store_file(f, ".pkg-admissions/.old-lib.json")), old.receipt)
			case "failed restoration":
				testing.expect(t, identity_at(store_file(f, ".old-lib")) == old.tree)
			}
		}
	}

	// A diagnosis that could not even be made still says recovery.
	made := owned(1, "", "", context.allocator, recovery = true)
	testing.expect(t, made.code == 1 && made.lost && made.recovery)
	testing.expect_value(t, made.err, LOST_RECOVERY)
	outcome_destroy(&made)
}

// A checkout whose previous destination cannot be confirmed back needs
// recovery; one that is confirmed back does not.
@(private = "file")
uncertain_checkout_cases :: proc(t: ^testing.T) {
	for stranded in ([]bool{false, true}) {
		f := installed(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		testing.expect(t, make_directory(f.env.cwd, "copy"))
		trace := Trace{fault = refuse_steps(.Inspect_Checkout, 0)}
		if stranded {trace.fault.refuse[1], trace.fault.refusals = .Reverse_Checkout, 2}
		done := run_command({verb = .Checkout, target = "lib", destination = "copy", overwrite = true}, nil, f.env, SERVICES, context.allocator, trace_of(&trace))
		testing.expect_value(t, trace.fault.hits[0], 1)
		testing.expectf(t, done.code == 1 && !done.committed && done.recovery == stranded, "stranded %v: %d %q", stranded, done.code, done.err)
		testing.expect_value(t, strings.contains(done.err, "recovery required"), stranded)
		outcome_destroy(&done)
	}
}

@(private = "file")
PINNED_REVISION :: "0123456789012345678901234567890123456789"

@(private = "file")
PINNED_LOCK :: `{"generatedBy":"noko","lockfileVersion":1,"packages":{"tool":{"dependencies":[],"integrity":{"algorithm":"sha256","digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"tool","plugins":[],"source":{"gitRevision":"` + PINNED_REVISION + `","kind":"GitHub","reference":"https://github.com/o/r.git"},"version":"1.0.0"}}}`

@(private = "file")
Pinned_Download :: struct {
	reply:  string, // what the service returns
	calls:  int,
	pinned: bool, // the locked commit was asked for
}

@(private = "file")
pinned_download :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string {
	s := (^Pinned_Download)(ctx)
	s.calls += 1
	s.pinned = revision == PINNED_REVISION
	return s.reply
}

// A refused pinned download caches no snapshot path and reaches no archive open,
// extraction or commit step. The control claims success without writing a file:
// it is cached and the open is attempted, so the observations can see both.
@(private = "file")
pinned_download_refusal_cases :: proc(t: ^testing.T) {
	for reply in ([]string{GITHUB_FAILED, ""}) {
		f := fixture(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		put(t, f.env.cwd, LOCKFILE_NAME, PINNED_LOCK)
		before, database := snapshot(f), rows(f)
		download := Pinned_Download{reply = reply}
		trace: Trace
		services := SERVICES
		services.ctx, services.github = &download, pinned_download
		w := Work{env = f.env, services = services, probe = trace_of(&trace)}
		code, out, err := execute(&w, {verb = .Ci})
		events := trace.events[:trace.count]
		testing.expect_value(t, download.calls, 1)
		testing.expect(t, download.pinned)
		testing.expectf(t, code == 1 && out == "", "%q: %d %q", reply, code, out)
		refused := reply != ""
		testing.expect_value(t, err, "package: the GitHub download failed\n" if refused else "package: invalid GitHub archive\n")
		testing.expect_value(t, len(w.fetched), 0 if refused else 1)
		testing.expect_value(t, count_of(events, {.Archive_Open, 0}), 0 if refused else 1)
		for step in ([]Step{.Archive_Extract, .Prepare, .Journal_Write}) {
			testing.expect_value(t, count_of(events, {step, 0}), 0)
		}
		testing.expect(t, snapshot(f) == before && rows(f) == database && !pending(f))
	}
}

// A download that failed after its file was visible, where another object then
// took the file's name. starve refuses the next allocation of the command.
@(private = "file")
Published_Download :: struct {
	t:       ^testing.T,
	w:       ^Work,
	problem: string,
	starve:  bool,
	calls:   int,
	path:    [posix.PATH_MAX]u8,
	length:  int,
}

@(private = "file")
published_download :: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> Download {
	s := (^Published_Download)(ctx)
	s.calls += 1
	s.length = copy(s.path[:], path)
	parent, leaf := parent_of(path)
	put(s.t, parent, leaf, "published")
	put(s.t, parent, leaf, "rival")
	if s.starve {s.w.strict.refuse_at = s.w.strict.calls + 1}
	return {s.problem, true}
}

// One call, nothing opened, cached or committed, the stage kept past the end of
// the command and reported, with or without memory for the report.
@(private = "file")
published_download_cases :: proc(t: ^testing.T) {
	for problem in ([]string{GITHUB_FAILED, ""}) {
		for starve in ([]bool{false, true}) {
			f := fixture(t)
			defer fixture_destroy(f)
			context.allocator = vmem.arena_allocator(&f.arena)
			context.temp_allocator = context.allocator
			put(t, f.env.cwd, LOCKFILE_NAME, PINNED_LOCK)
			before, database := snapshot(f), rows(f)
			trace: Trace
			services := SERVICES
			services.github_download = published_download
			w := Work{env = f.env, services = services, probe = trace_of(&trace)}
			download := Published_Download{t = t, w = &w, problem = problem, starve = starve}
			w.services.ctx = &download
			code, out, err := execute(&w, {verb = .Ci})
			events := trace.events[:trace.count]
			file := string(download.path[:download.length])
			stage, _ := parent_of(file)
			testing.expect_value(t, download.calls, 1)
			testing.expectf(t, code == 1 && out == "", "%q %v: %d %q", problem, starve, code, out)
			testing.expect(t, w.recovery && !w.committed)
			expected := LOST_RECOVERY
			if !starve {
				expected = fmt.aprintf("package: the GitHub download failed; an unverified directory was left at %s\n", stage)
			}
			testing.expect_value(t, err, expected)
			testing.expect_value(t, len(w.fetched), 0)
			for step in ([]Step{.Archive_Open, .Archive_Extract, .Prepare, .Journal_Write}) {
				testing.expect_value(t, count_of(events, {step, 0}), 0)
			}
			testing.expect(t, snapshot(f) == before && rows(f) == database && !pending(f))
			// execute has already destroyed the work.
			kept, found := read_path(file)
			testing.expect(t, found == .Found && string(kept) == "rival")
			b: Path_Buffer
			testing.expect(t, posix.unlink(cstr(file, &b)) == .OK)
			testing.expect(t, posix.rmdir(cstr(stage, &b)) == .OK)
		}
	}
}

// Fails the first read of a new directory, after it may have been replaced.
@(private = "file")
Unidentified :: struct {
	t:                  ^testing.T,
	w:                  ^Work,
	site:               int, // the .Created index: 0 a staging folder, 1 a copied tree
	substitute, starve: bool,
	hits:               int,
}

@(private = "file")
unidentified_at :: proc(ctx: rawptr, step: Step, index: int) -> bool {
	s := (^Unidentified)(ctx)
	if step != .Created || index != s.site {return true}
	s.hits += 1
	if s.substitute {
		made := string(s.w.residual.path[:s.w.residual.length])
		from, to: Path_Buffer
		moved := fmt.aprintf("%s.moved", made)
		testing.expect(s.t, posix.rename(cstr(made, &from), cstr(moved, &to)) == 0)
		put(s.t, made, "sentinel", "rival")
	}
	if s.starve {s.w.strict.refuse_at = s.w.strict.calls + 1}
	return false
}

// The directory at path holds only what is expected: nothing was copied into a
// directory that was not identified, and a rival in its place is unchanged.
@(private = "file")
left_alone :: proc(t: ^testing.T, path: string, substituted: bool) {
	dir, found := open_dir(path)
	if !testing.expectf(t, found == .Found, "%s is gone", path) {return}
	defer close_fd(dir)
	names, listed := list_dir(dir)
	testing.expect(t, listed)
	if !substituted {
		testing.expect_value(t, len(names), 0)
		return
	}
	testing.expect(t, len(names) == 1 && names[0] == "sentinel")
	data, read := read_at(dir, "sentinel")
	testing.expect(t, read == .Found && string(data) == "rival")
}

// Explicit recovery of what a failed command left.
@(private = "file")
recover_left :: proc(t: ^testing.T, path: string, substituted: bool) {
	b: Path_Buffer
	if substituted {
		testing.expect(t, posix.unlink(cstr(join(path, "sentinel"), &b)) == .OK)
		testing.expect(t, posix.rmdir(cstr(fmt.aprintf("%s.moved", path), &b)) == .OK)
	}
	testing.expect(t, posix.rmdir(cstr(path, &b)) == .OK)
}

// The first read after mkdtemp or mkdirat fails for a staging folder, an install
// and a checkout.
@(private = "file")
unidentified_directory_cases :: proc(t: ^testing.T) {
	for substitute in ([]bool{false, true}) {
		f := fixture(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		w: Work
		probe := Unidentified{t = t, w = &w, site = 0, substitute = substitute}
		w.probe = {&probe, unidentified_at}
		path, made := new_stage(&w)
		testing.expect(t, !made && path == "" && probe.hits == 1)
		testing.expect(t, len(w.stages) == 0 && w.residual.left && w.recovery)
		left := strings.clone(string(w.residual.path[:w.residual.length]))
		// Nothing further is made while one directory is unaccounted for.
		_, again := new_stage(&w)
		testing.expect(t, !again && probe.hits == 1)
		work_destroy(&w)
		left_alone(t, left, substitute)
		recover_left(t, left, substitute)
	}

	for checkout in ([]bool{false, true}) {
		for substitute in ([]bool{false, true}) {
			for starve in ([]bool{false, true}) {
				f := fixture(t)
				defer fixture_destroy(f)
				context.allocator = vmem.arena_allocator(&f.arena)
				context.temp_allocator = context.allocator
				before, database := snapshot(f), rows(f)
				destination := join(f.root, "out")
				o := Options{verb = .Checkout, target = "seed", destination = destination} if checkout else installation(f)
				w := Work{env = f.env, services = SERVICES}
				probe := Unidentified{t = t, w = &w, site = 1, substitute = substitute, starve = starve}
				w.probe = {&probe, unidentified_at}
				code, out, err := execute(&w, o)
				testing.expect_value(t, probe.hits, 1)
				testing.expectf(t, code == 1 && out == "", "%v %v %v: %d %q", checkout, substitute, starve, code, out)
				testing.expect(t, w.residual.left && w.recovery && !w.committed)
				left := strings.clone(string(w.residual.path[:w.residual.length]))
				parent, _ := parent_of(left)
				testing.expect_value(t, parent, f.root if checkout else join(f.env.cwd, STORE_DIRECTORY))
				expected := LOST_RECOVERY
				if !starve {
					reason := "copying the package failed" if checkout else "staging the package failed"
					expected = fmt.aprintf("package: %s; an unverified directory was left at %s\n", reason, left)
				}
				testing.expect_value(t, err, expected)
				testing.expect(t, rows(f) == database && !pending(f) && !exists(destination))
				left_alone(t, left, substitute)
				// Recovery by hand leaves the project as it was, and the same command succeeds.
				recover_left(t, left, substitute)
				testing.expect_value(t, snapshot(f), before)
				done := drive(f, o)
				testing.expectf(t, done.code == 0, "%v: %s", checkout, done.err)
			}
		}
	}
}

// The replay of an installed package copies it into a child of a private stage.
// A child that could not be identified keeps that stage and all that is in it.
@(private = "file")
unidentified_replay_cases :: proc(t: ^testing.T) {
	Case :: struct {
		substitute, starve: bool,
	}
	for c in ([]Case{{false, false}, {true, false}, {true, true}}) {
		f := fixture(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		seed := new_entry("seed", "1.0.0", f.seed_digest, "", KIND_INSTALLED, join(f.root, "seed"), {})
		put(t, f.env.cwd, LOCKFILE_NAME, string(lock_bytes([]Entry{seed})))
		before, database, lock := snapshot(f), rows(f), text_of(lock_path(f))
		w := Work{env = f.env, services = SERVICES}
		probe := Unidentified{t = t, w = &w, site = 1, substitute = c.substitute, starve = c.starve}
		w.probe = {&probe, unidentified_at}
		code, out, err := execute(&w, {verb = .Ci})
		testing.expect_value(t, probe.hits, 1)
		testing.expectf(t, code == 1 && out == "", "%v: %d %q", c, code, out)
		testing.expect(t, w.residual.left && w.recovery && !w.committed)
		left := strings.clone(string(w.residual.path[:w.residual.length]))
		// The copy of the replay, not a staged change of the store.
		stage, leaf := parent_of(left)
		testing.expect_value(t, leaf, "tree")
		if !testing.expect(t, len(w.stages) == 1) {continue}
		testing.expect(t, w.stages[0].path == stage && w.stages[0].retained)
		expected := LOST_RECOVERY
		if !c.starve {expected = fmt.aprintf("package: installed package is unavailable; an unverified directory was left at %s\n", left)}
		testing.expect_value(t, err, expected)
		testing.expect(t, snapshot(f) == before && rows(f) == database && !pending(f))
		testing.expect_value(t, text_of(lock_path(f)), lock)
		// execute has already destroyed the work.
		left_alone(t, left, c.substitute)
		if c.substitute {testing.expect(t, exists(fmt.aprintf("%s.moved", left)))}
		recover_left(t, left, c.substitute)
		b: Path_Buffer
		testing.expect(t, posix.rmdir(cstr(stage, &b)) == .OK)
		done := drive(f, {verb = .Ci})
		testing.expectf(t, done.code == 0, "%v: %s", c, done.err)
	}
}

// The sizes a command asked for, in order, behind the strict allocator.
@(private = "file")
Sizes :: struct {
	backing: mem.Allocator,
	sizes:   [32]int,
	count:   int,
}

@(private = "file")
record_size :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Sizes)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && s.count < len(s.sizes) {
			s.sizes[s.count] = size
			s.count += 1
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

// A pinned download on a miss asks for five blocks: the room of the stage list,
// the staging pattern and its buffer, the source.zip path and the cache slots.
// Losing any of them calls no service and caches nothing.
@(private = "file")
pinned_storage_cases :: proc(t: ^testing.T) {
	source, parsed := reg.parse_github("https://github.com/o/r")
	if !testing.expect(t, parsed) {return}
	// 0 refuses nothing; 4 is the path, 5 the cache reservation.
	for refuse_at in 0 ..= 5 {
		f := fixture(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		download: Pinned_Download
		services := SERVICES
		services.ctx, services.github = &download, pinned_download
		sizes := Sizes{backing = context.allocator}
		w := Work{env = f.env, services = services}
		w.strict = {backing = {record_size, &sizes}, refuse_at = refuse_at}
		path, err: string
		{
			context.allocator = strict_allocator(&w.strict)
			context.temp_allocator = context.allocator
			path, err = github_archive(&w, source, PINNED_REVISION)
		}
		if refuse_at == 0 {
			testing.expect_value(t, err, "")
			testing.expect_value(t, w.strict.calls, 5)
			testing.expect_value(t, sizes.sizes[3], len(path))
			testing.expect_value(t, sizes.sizes[4], 4 * size_of(Fetched))
			again, again_err: string
			{
				context.allocator = strict_allocator(&w.strict)
				context.temp_allocator = context.allocator
				again, again_err = github_archive(&w, source, PINNED_REVISION)
			}
			testing.expect(t, path != "" && again == path && again_err == "")
			testing.expect_value(t, download.calls, 1)
			testing.expect_value(t, len(w.fetched), 1)
		} else {
			testing.expectf(t, w.strict.failed && w.strict.calls == refuse_at, "%d: not reached", refuse_at)
			testing.expectf(t, path == "" && err != "", "%d: %q %q", refuse_at, path, err)
			testing.expectf(t, download.calls == 0 && len(w.fetched) == 0, "%d: %d calls", refuse_at, download.calls)
		}
		stage := w.stages[0].path if len(w.stages) > 0 else ""
		work_destroy(&w)
		testing.expect(t, stage == "" || !exists(stage))
	}

	// A refusal of the service after the reservation adds no entry.
	{
		f := fixture(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		download := Pinned_Download{reply = GITHUB_FAILED}
		services := SERVICES
		services.ctx, services.github = &download, pinned_download
		w := Work{env = f.env, services = services}
		defer work_destroy(&w)
		path, err := github_archive(&w, source, PINNED_REVISION)
		testing.expect(t, path == "" && err == GITHUB_FAILED && download.calls == 1 && len(w.fetched) == 0)
	}

	// The whole command: wherever one allocation is lost, a snapshot is opened
	// only when it was asked for and cached, and nothing changes. No run writes,
	// so one set of roots serves them all. The fixture arena keeps the baseline;
	// each ordinal's command, snapshot and rows live in scratch and go with it.
	f := fixture(t)
	defer fixture_destroy(f)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	put(t, f.env.cwd, LOCKFILE_NAME, PINNED_LOCK)
	before, database := snapshot(f), rows(f)
	baseline := f.arena.total_used

	// lifetime: scratch is owned here; nothing an ordinal allocates in it is read
	// after the reset that starts the next one.
	scratch: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&scratch) == nil) {return}
	defer vmem.arena_destroy(&scratch)
	hits, peak, last := 0, uint(0), 0
	reached := false
	for refuse_at in 1 ..= 2000 {
		peak = max(peak, scratch.total_used)
		vmem.arena_free_all(&scratch)
		testing.expect_value(t, scratch.total_used, 0)
		context.allocator = vmem.arena_allocator(&scratch)
		context.temp_allocator = context.allocator
		last = refuse_at

		download: Pinned_Download
		trace: Trace
		services := SERVICES
		services.ctx, services.github = &download, pinned_download
		w := Work{env = f.env, services = services, probe = trace_of(&trace)}
		w.strict.refuse_at = refuse_at
		code, out, err := execute(&w, {verb = .Ci})
		events := trace.events[:trace.count]
		testing.expectf(t, code == 1 && out == "", "%d: %d %q", refuse_at, code, out)
		if count_of(events, {.Archive_Open, 0}) != 0 {
			testing.expectf(t, download.calls == 1 && len(w.fetched) == 1, "%d: opened without a cached path", refuse_at)
		}
		for step in ([]Step{.Archive_Extract, .Prepare, .Journal_Write}) {
			testing.expect_value(t, count_of(events, {step, 0}), 0)
		}
		testing.expect(t, snapshot(f) == before && rows(f) == database && !pending(f))
		if w.strict.calls < refuse_at {
			// Past the last allocation: the plain refusal of an archive that the
			// fake service never wrote.
			testing.expect(t, !w.strict.failed && download.pinned)
			testing.expect_value(t, download.calls, 1)
			testing.expect_value(t, len(w.fetched), 1)
			testing.expect_value(t, count_of(events, {.Archive_Open, 0}), 1)
			testing.expect_value(t, err, "package: invalid GitHub archive\n")
			reached = true
			break
		}
		if w.strict.failed {hits += 1}
	}
	peak = max(peak, scratch.total_used)
	testing.expect(t, reached)
	testing.expect_value(t, hits, last - 1)
	testing.expectf(t, peak > 0 && peak <= SCRATCH_BOUND, "one iteration kept %d bytes", peak)
	testing.expect_value(t, f.arena.total_used, baseline)
}

// The work of the cycle rule is one lookup per dependency mention, none for a
// leaf, and every lost allocation refuses.
@(private = "file")
replacement_cycle_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	// "a" and "b", and a chain of 1000 packages neither of them reaches.
	CHAIN :: 1000
	entries := make([]Entry, CHAIN + 2)
	links := make([][1]string, CHAIN)
	entries[0], entries[1] = {name = "a"}, {name = "b"}
	for i in 0 ..< CHAIN {
		entries[i + 2] = {name = fmt.aprintf("z%d", i)}
		if i > 0 {
			links[i - 1] = {entries[i + 2].name}
			entries[i + 1].dependencies = links[i - 1][:]
		}
	}
	lock := Lockfile{present = true, entries = entries}
	w: Work
	lookups := 0
	testing.expect_value(t, replacement_cycle(&w, lock, "a", {}, &lookups), "")
	testing.expect_value(t, lookups, 0)
	// One mention by the replacement and one by each link of the chain.
	testing.expect_value(t, replacement_cycle(&w, lock, "a", {"b"}, &lookups), "")
	testing.expect_value(t, lookups, 1 + CHAIN - 1)

	// A cycle through an installed package, and holes below a direct dependency.
	back := [1]string{"a"}
	entries[1].dependencies = back[:]
	testing.expect_value(t, replacement_cycle(&w, lock, "a", {"b"}), "package dependency cycle")
	hole := [1]string{"gone"}
	entries[1].dependencies = hole[:]
	testing.expect_value(t, replacement_cycle(&w, lock, "a", {"b"}), "")

	small := Lockfile{present = true, entries = entries[:2]}
	refused := 0
	for k in 1 ..< 256 {
		scratch: vmem.Arena
		if !testing.expect(t, vmem.arena_init_growing(&scratch) == nil) {return}
		defer vmem.arena_destroy(&scratch)
		starved: Work
		starved.strict = {backing = vmem.arena_allocator(&scratch), refuse_at = k}
		context.allocator = strict_allocator(&starved.strict)
		context.temp_allocator = context.allocator
		problem := replacement_cycle(&starved, small, "a", {"b"})
		if starved.strict.calls < k {
			testing.expect_value(t, problem, "")
			break
		}
		refused += 1
		testing.expectf(t, problem == OUT_OF_MEMORY, "allocation %d: %q", k, problem)
	}
	testing.expect(t, refused > 0)
}

// Preview and live refuse a replacement that closes a cycle or lacks a direct
// dependency; an acyclic one installs.
@(private = "file")
update_dependency_cases :: proc(t: ^testing.T) {
	Row :: struct {
		dependencies, err: string,
		damage:            bool, // the installed tree of seed changed
	}
	rows := []Row {
		{dependencies = `"app"`, err = "package: package dependency cycle\n"},
		{dependencies = `"gone"`, err = "package: missing dependency\n"},
		{dependencies = `"seed"`, err = "package: missing dependency\n", damage = true},
		{dependencies = `"seed"`},
	}
	for row in rows {
		for dry_run in ([]bool{true, false}) {
			f := installed(t)
			defer fixture_destroy(f)
			context.allocator = vmem.arena_allocator(&f.arena)
			context.temp_allocator = context.allocator
			next := package_at(t, join(f.root, "registry"), "lib", "lib", "2.0.0", row.dependencies)
			if row.damage {put(t, f.env.cwd, STORE_DIRECTORY + "/seed/" + MANIFEST_NAME, `{"name":"seed","version":"9.0.0"}`)}
			before := snapshot(f)
			d := drive(f, {verb = .Update, target = "lib", dry_run = dry_run})
			testing.expectf(t, d.err == row.err && (d.code == 0) == (row.err == ""), "%v dry_run %v: %d %q", row, dry_run, d.code, d.err)
			lock, problem := read_lockfile(f.env.cwd)
			entry, found := find_entry(lock, "lib")
			testing.expect(t, problem == "" && found)
			published := row.err == "" && !dry_run
			testing.expect_value(t, entry.digest, next if published else f.lib_digest)
			if !published {testing.expect(t, snapshot(f) == before)}
		}
	}
}
