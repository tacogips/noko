#+test
#+build darwin
package pkgstore_local

// Deterministic allocation and effect faults over real private stores. Package
// admission is a fake service; the filesystem and SQLite effects are real. The
// selected tests of this package call these cases.

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import view "../../pkgview"
import archives "../../pkgarchive/testarchive"

@(private)
LIMIT :: 100_000

// The most one iteration of a sweep may keep: its snapshots, rows and streams.
@(private)
SCRATCH_BOUND :: 4 * 1024 * 1024

// lifetime: arena holds every fixture string; setup owns the folder. Both end
// with fixture_destroy.
@(private)
Fixture :: struct {
	arena:              vmem.Arena,
	setup:              Work,
	root:               string,
	env:                Env,
	app_digest:         string,
	lib_digest:         string,
	seed_digest:        string,
}

@(private)
fake_validate :: proc(ctx: rawptr, path: string) -> (Validated, string) {
	manifest, problem := read_manifest(path)
	if problem != "" {return {}, problem}
	data, found := read_path(join(path, MANIFEST_NAME))
	if found != .Found {return {}, "missing manifest"}
	digest := strings.concatenate({"sha256:", hex_sha256(data)})
	return {strings.clone(text_member(manifest, "name")), strings.clone(text_member(manifest, "version")), digest}, ""
}

@(private = "file")
fake_verify :: proc(ctx: rawptr, scope: string) -> string {return ""}

@(private)
SERVICES :: Services{validate = fake_validate, verify_scope = fake_verify}

// Writes or replaces one file below root, creating its folders.
@(private)
put :: proc(t: ^testing.T, root, name, text: string) {
	parent, leaf := parent_of(join(root, name))
	dir, found := open_dir(parent, true)
	testing.expectf(t, found == .Found, "cannot open %s", parent)
	if found != .Found {return}
	testing.expectf(t, write_atomic(dir, leaf, transmute([]u8)text, 0o644), "cannot write %s/%s", root, name)
	close_fd(dir)
}

// Writes a package and returns the digest the fake service gives it.
@(private)
package_at :: proc(t: ^testing.T, root, directory, name, version, dependencies: string) -> string {
	manifest := fmt.aprintf(`{{"name":"%s","version":"%s","workflowDirectory":".","dependencies":[%s]}}`, name, version, dependencies)
	put(t, root, join(directory, MANIFEST_NAME), manifest)
	put(t, root, join(directory, DEFINITION_NAME), fmt.aprintf(`{{"id":"%s"}}`, name))
	return strings.concatenate({"sha256:", hex_sha256(transmute([]u8)manifest)})
}

// One unrelated installed package "seed" and a registry holding app and lib.
@(private)
fixture :: proc(t: ^testing.T) -> (f: ^Fixture) {
	f = new(Fixture, runtime.heap_allocator())
	testing.expect(t, vmem.arena_init_growing(&f.arena) == nil)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	stage, made := new_stage(&f.setup)
	testing.expect(t, made)
	f.root = stage
	testing.expect(t, make_directory(stage, "project") && make_directory(stage, "home"))
	f.env = Env{cwd = join(stage, "project"), home = join(stage, "home"), db_path = join(stage, "home/noko.db")}
	registry := join(stage, "registry")
	f.app_digest = package_at(t, registry, "app", "app", "1.0.0", `"lib"`)
	f.lib_digest = package_at(t, registry, "lib", "lib", "1.0.0", "")
	put(t, registry, "registry-index.json", `{"packages":[{"name":"app","directory":"app"},{"name":"lib","directory":"lib"}]}`)
	f.seed_digest = package_at(t, stage, "seed", "seed", "1.0.0", "")
	seeded := drive(f, {verb = .Install, target = join(stage, "seed")})
	testing.expectf(t, seeded.code == 0, "seed: %s", seeded.err)
	return f
}

@(private)
fixture_destroy :: proc(f: ^Fixture) {
	// A deferred call runs with the context of its defer statement, which can still
	// be the runner's. What the removal lists belongs to the fixture.
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	work_destroy(&f.setup)
	vmem.arena_destroy(&f.arena)
	free(f, runtime.heap_allocator())
}

@(private)
Driven :: struct {
	code:     int,
	out, err: string,
	hit:      bool,
}

@(private)
drive :: proc(f: ^Fixture, o: Options, refuse_at := 0, probe: Probe = {}, receipt_limit := 0, observed: ^Observed_Offer = nil, services := SERVICES) -> (d: Driven) {
	outer := context.allocator
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return {code = 99}}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	w := Work{env = f.env, services = services, probe = probe, receipt_limit = receipt_limit, observed = observed}
	w.strict.refuse_at = refuse_at
	code, out, err := execute(&w, o)
	hit := refuse_at > 0 && w.strict.calls >= refuse_at
	return {code, strings.clone(out, outer), strings.clone(err, outer), hit}
}

@(private)
installation :: proc(f: ^Fixture) -> Options {
	return {verb = .Install, target = "app", local_path = join(f.root, "registry")}
}

@(private)
installed :: proc(t: ^testing.T) -> ^Fixture {
	f := fixture(t)
	done := drive(f, installation(f))
	testing.expectf(t, done.code == 0 && done.err == "", "install: %s", done.err)
	return f
}

// Every file with its bytes. The guard file and empty folders are not state.
@(private)
walk :: proc(b: ^strings.Builder, fd: i32, prefix: string) {
	names, ok := list_dir(fd)
	if !ok {return}
	for name in names {
		if name == GUARD_NAME {continue}
		m, _ := stat_at(fd, name)
		path := join(prefix, name)
		if is_dir(m) {
			child := open_dir_at(fd, name)
			walk(b, child, path)
			close_fd(child)
		} else {
			data, _ := read_at(fd, name)
			fmt.sbprintf(b, "%s %o %s\n", path, m.mode, string(data))
		}
	}
}

@(private)
tree_of :: proc(path: string) -> string {
	b := strings.builder_make()
	fd, found := open_dir(path)
	if found != .Found {return "missing"}
	walk(&b, fd, ".")
	close_fd(fd)
	return strings.to_string(b)
}

@(private)
snapshot :: proc(f: ^Fixture) -> string {
	return tree_of(f.env.cwd)
}

@(private)
store_file :: proc(f: ^Fixture, name: string) -> string {
	return join(join(f.env.cwd, STORE_DIRECTORY), name)
}

@(private)
exists :: proc(path: string) -> bool {
	_, found := path_kind(path)
	return found == .Found
}

@(private)
pending :: proc(f: ^Fixture) -> bool {
	return exists(store_file(f, JOURNAL_NAME))
}

@(private)
rows :: proc(f: ^Fixture) -> string {
	db, opened := open_database(f.env.db_path)
	if !opened {return "closed"}
	defer close_database(db)
	b := strings.builder_make()
	state, _ := query(db, "SELECT * FROM package_sync_state ORDER BY 1, 2")
	workflows, _ := query(db, "SELECT package_name, workflow_id, content_digest FROM package_workflows ORDER BY 1, 2")
	fmt.sbprint(&b, state, workflows)
	return strings.to_string(b)
}

// Refuse every allocation in turn. A failure keeps the prior files and rows or
// leaves recovery pending; a success reports the complete plan.
@(private = "file")
exhaust :: proc(t: ^testing.T, make_fixture: proc(t: ^testing.T) -> ^Fixture, o: proc(f: ^Fixture) -> Options, verify: proc(t: ^testing.T, f: ^Fixture, d: Driven)) {
	scratch: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&scratch) == nil)
	defer vmem.arena_destroy(&scratch)
	f := make_fixture(t)
	reached := false
	peak: uint
	for k in 1 ..< LIMIT {
		peak = max(peak, scratch.total_used)
		vmem.arena_free_all(&scratch)
		context.allocator = vmem.arena_allocator(&scratch)
		context.temp_allocator = context.allocator
		before, database := snapshot(f), rows(f)
		d := drive(f, o(f), k)
		changed := snapshot(f) != before
		if d.code != 0 {
			testing.expectf(t, d.err != "", "allocation %d: silent failure", k)
			testing.expectf(t, !changed || pending(f), "allocation %d changed the store: %s", k, d.err)
			testing.expectf(t, rows(f) == database, "allocation %d changed rows", k)
		} else {
			verify(t, f, d)
		}
		if !d.hit {
			testing.expectf(t, d.code == 0, "no fault: %s", d.err)
			reached = true
			break
		}
		if d.code == 0 || changed {
			fixture_destroy(f)
			f = make_fixture(t)
		}
	}
	peak = max(peak, scratch.total_used)
	testing.expect(t, reached)
	testing.expectf(t, peak <= SCRATCH_BOUND, "one iteration kept %d bytes", peak)
	fixture_destroy(f)
}

// The unrelated entry and receipt survive every successful change.
@(private = "file")
seed_intact :: proc(t: ^testing.T, f: ^Fixture) {
	lock, problem := read_lockfile(f.env.cwd)
	testing.expect_value(t, problem, "")
	entry, found := find_entry(lock, "seed")
	// The unrelated raw entry, written out by hand.
	expected := fmt.aprintf(`{{"dependencies":[],"integrity":{{"algorithm":"sha256","digest":"%s","format":"noko-pkg-sha256-v1"}},"kind":"workflow","name":"seed","plugins":[],"source":{{"kind":"Source","reference":"%s"}},"version":"1.0.0"}}`, f.seed_digest, join(f.root, "seed"))
	testing.expect(t, found)
	if found {testing.expect_value(t, canonical(entry.raw), expected)}
	testing.expect(t, exists(store_file(f, ".pkg-admissions/seed.json")))
}

@(private = "file")
verify_install :: proc(t: ^testing.T, f: ^Fixture, d: Driven) {
	testing.expect_value(t, d.out, fmt.aprintf("installed lib 1.0.0 %s\ninstalled app 1.0.0 %s\n", f.lib_digest, f.app_digest))
	lock, _ := read_lockfile(f.env.cwd)
	app, has_app := find_entry(lock, "app")
	lib, has_lib := find_entry(lock, "lib")
	testing.expect(t, has_app && has_lib && len(lock.entries) == 3)
	testing.expect(t, app.digest == f.app_digest && lib.digest == f.lib_digest && len(app.dependencies) == 1)
	for name in ([]string{"app/workflow.json", "lib/workflow.json", ".pkg-admissions/app.json", ".pkg-admissions/lib.json"}) {
		testing.expectf(t, exists(store_file(f, name)), "missing %s", name)
	}
	receipt, _ := read_path(store_file(f, ".pkg-admissions/app.json"))
	testing.expect(t, strings.contains(string(receipt), fmt.aprintf(`"packageDigest":"%s"`, f.app_digest)))
	testing.expect(t, strings.contains(string(receipt), `"workflows":[{"id":"app","relativePath":""}]`))
	seed_intact(t, f)
}

@(private = "file")
verify_replay :: proc(t: ^testing.T, f: ^Fixture, d: Driven) {
	testing.expect(t, strings.count(d.out, "replayed ") == 3)
	seed_intact(t, f)
}

@(private = "file")
verify_remove :: proc(t: ^testing.T, f: ^Fixture, d: Driven) {
	testing.expect_value(t, d.out, fmt.aprintf("removed app 1.0.0 %s\n", f.app_digest))
	testing.expect(t, !exists(store_file(f, "app")) && !exists(store_file(f, ".pkg-admissions/app.json")))
	testing.expect(t, exists(store_file(f, "lib/workflow.json")))
	seed_intact(t, f)
}

// A probe that refuses up to two steps and runs one hostile action.
@(private)
Fault :: struct {
	refuse:  [2]Step,
	index:   [2]int,
	refusals: int,
	hits:    [2]int,
	journals: int,
	unlinks:  int,
	stages:   int,
	race:    Step,
	race_at: int,
	action:  proc(f: ^Fixture),
	actions: int,
	fixture: ^Fixture,
}

@(private)
fault_at :: proc(ctx: rawptr, step: Step, index: int) -> bool {
	s := (^Fault)(ctx)
	if step == .Journal_Write {s.journals += 1}
	if step == .Journal_Unlink {s.unlinks += 1}
	if step == .Stage_Create {s.stages += 1}
	if s.action != nil && step == s.race && index == s.race_at {
		s.actions += 1
		s.action(s.fixture)
	}
	for i in 0 ..< s.refusals {
		if step == s.refuse[i] && index == s.index[i] {
			s.hits[i] += 1
			return false
		}
	}
	return true
}

@(private)
refuse_steps :: proc(first: Step, first_index: int) -> Fault {
	return Fault{refuse = {first, {}}, index = {first_index, 0}, refusals = 1}
}

@(private)
probe_of :: proc(s: ^Fault) -> Probe {
	return {s, fault_at}
}

@(private)
refused_while_pending :: proc(t: ^testing.T, f: ^Fixture) {
	testing.expect(t, pending(f))
	before := snapshot(f)
	for o in ([]Options{{verb = .Ci}, {verb = .Remove, target = "app"}, {verb = .Checkout, target = "seed"}}) {
		d := drive(f, o)
		testing.expect_value(t, d.err, "package: package store has an interrupted transaction\n")
	}
	testing.expect(t, snapshot(f) == before)
}

@(private)
pid_name :: proc(format: string) -> string {
	return fmt.aprintf(format, posix.getpid())
}

@(private = "file")
rollback_cases :: proc(t: ^testing.T) {
	replay := Options{verb = .Ci}
	// The second receipt or tree fails alone: exact restoration, no journal.
	for step in ([]Step{.Publish_Receipt, .Publish_Stage}) {
		f := installed(t)
		before, database := snapshot(f), rows(f)
		second, _ := path_kind(store_file(f, ".pkg-admissions/lib.json"))
		fault := refuse_steps(step, 1)
		d := drive(f, replay, 0, probe_of(&fault))
		testing.expect(t, fault.hits[0] == 1 && d.code == 1)
		testing.expect(t, snapshot(f) == before && rows(f) == database && !pending(f))
		if step == .Publish_Stage {
			after, _ := path_kind(store_file(f, ".pkg-admissions/lib.json"))
			testing.expect(t, after.id == second.id)
		}
		fixture_destroy(f)
	}
	// Preparation fails before the journal at the first, second and removal slot.
	for at in 0 ..< 3 {
		f := installed(t)
		before := snapshot(f)
		fault := refuse_steps(.Prepare, at if at < 2 else 0)
		o := replay if at < 2 else Options{verb = .Remove, target = "app"}
		d := drive(f, o, 0, probe_of(&fault))
		testing.expect(t, fault.hits[0] == 1 && d.code == 1 && fault.journals == 0)
		testing.expect(t, snapshot(f) == before && !pending(f))
		fixture_destroy(f)
	}
	// A failed reversal keeps the journal and refuses further use.
	for step in ([]Step{.Restore, .Rollback_Sync, .Journal_Unlink, .Journal_Sync}) {
		f := installed(t)
		index := 0
		if step == .Restore {index = 1}
		fault := Fault{refuse = {.Publish_Receipt, step}, index = {1, index}, refusals = 2}
		d := drive(f, replay, 0, probe_of(&fault))
		testing.expectf(t, fault.hits[0] == 1 && fault.hits[1] == 1, "%v not reached", step)
		testing.expect(t, d.code == 1 && strings.contains(d.err, "recovery required"))
		refused_while_pending(t, f)
		fixture_destroy(f)
	}
	// A replaced publication is neither deleted nor overwritten.
	{
		f := installed(t)
		fault := refuse_steps(.Publish_Receipt, 1)
		fault.race, fault.race_at, fault.fixture = .Publish_Receipt, 1, f
		fault.action = proc(f: ^Fixture) {
			dir, _ := open_dir(join(f.env.cwd, STORE_DIRECTORY))
			_ = rename_at(dir, "app", dir, "elsewhere")
			make_directory(join(f.env.cwd, STORE_DIRECTORY), "app/nested")
			fd := open_output(join(f.env.cwd, STORE_DIRECTORY), "app/nested/sentinel", false)
			close_fd(fd)
			close_fd(dir)
		}
		d := drive(f, replay, 0, probe_of(&fault))
		testing.expect(t, d.code == 1 && strings.contains(d.err, "recovery required"))
		testing.expect(t, exists(store_file(f, "app/nested/sentinel")))
		testing.expect(t, exists(store_file(f, ".old-app/workflow.json")) && pending(f))
		fixture_destroy(f)
	}
}

@(private = "file")
cleanup_cases :: proc(t: ^testing.T) {
	// A backup replaced before success cleanup is not removed.
	{
		f := installed(t)
		fault := Fault{race = .Remove_Backup, race_at = 0, fixture = f}
		fault.action = proc(f: ^Fixture) {
			dir, _ := open_dir(join(f.env.cwd, STORE_DIRECTORY))
			_ = rename_at(dir, ".old-app", dir, "saved")
			close_fd(dir)
			fd := open_output(join(f.env.cwd, STORE_DIRECTORY), ".old-app/nested/sentinel", false)
			close_fd(fd)
		}
		d := drive(f, {verb = .Ci}, 0, probe_of(&fault))
		testing.expect(t, d.code == 1 && strings.contains(d.err, "recovery required"))
		testing.expect(t, exists(store_file(f, ".old-app/nested/sentinel")) && pending(f))
		fixture_destroy(f)
	}
	// An occupied backup name refuses before any move.
	{
		f := installed(t)
		defer fixture_destroy(f)
		put(t, join(f.env.cwd, STORE_DIRECTORY), ".old-lib/sentinel", "foreign")
		before := snapshot(f)
		d := drive(f, {verb = .Ci})
		testing.expect_value(t, d.err, "package: package destination is already occupied\n")
		testing.expect(t, snapshot(f) == before)
		// A stale temporary is neither removed nor reused.
		temporary := pid_name(".marker.tmp-%d-0")
		put(t, f.env.cwd, temporary, "foreign")
		dir, _ := open_dir(f.env.cwd)
		testing.expect(t, write_atomic(dir, "marker", transmute([]u8)string("ours"), 0o600))
		kept, _ := read_at(dir, temporary)
		testing.expect_value(t, string(kept), "foreign")
		close_fd(dir)
		// The checkout stage name is never a destination.
		staged := drive(f, {verb = .Checkout, target = "lib", destination = pid_name(".noko-checkout-%d")})
		testing.expect_value(t, staged.err, "package: unsafe checkout destination\n")
	}
}

@(private = "file")
publication_cases :: proc(t: ^testing.T) {
	for name in ([]string{"install", "update", "remove"}) {
		for step in ([]Step{.Lock_Rename, .Lock_Sync}) {
			f := fixture(t) if name == "install" else installed(t)
			o: Options
			switch name {
			case "install": o = installation(f)
			case "update":
				package_at(t, join(f.root, "registry"), "lib", "lib", "2.0.0", "")
				o = {verb = .Update, target = "lib"}
			case: o = {verb = .Remove, target = "app"}
			}
			before, database := snapshot(f), rows(f)
			lock_before, _ := read_path(join(f.env.cwd, LOCKFILE_NAME))
			fault := refuse_steps(step, LOCK_TRANSFER if step == .Lock_Sync else 0)
			d := drive(f, o, 0, probe_of(&fault))
			lock_after, _ := read_path(join(f.env.cwd, LOCKFILE_NAME))
			testing.expect(t, fault.hits[0] == 1 && d.code == 1 && rows(f) == database)
			if step == .Lock_Rename {
				testing.expect(t, snapshot(f) == before && !pending(f))
			} else {
				testing.expect(t, string(lock_after) != string(lock_before))
				switch name {
				case "install": testing.expect(t, exists(store_file(f, "app")) && exists(store_file(f, "lib")))
				case "update": testing.expect(t, exists(store_file(f, ".old-lib")) && exists(store_file(f, ".pkg-admissions/.old-lib.json")))
				case: testing.expect(t, !exists(store_file(f, "app")) && exists(store_file(f, ".old-app")) && exists(store_file(f, ".pkg-admissions/.old-app.json")))
				}
				refused_while_pending(t, f)
			}
			fixture_destroy(f)
		}
	}
}

@(private = "file")
collision_cases :: proc(t: ^testing.T) {
	// An occupied root or dependency is refused before any move.
	for key in ([]string{"app", "lib"}) {
		f := fixture(t)
		put(t, join(f.env.cwd, STORE_DIRECTORY), join(key, "nested/sentinel"), "foreign")
		before := snapshot(f)
		o := installation(f)
		o.overwrite = true
		d := drive(f, o)
		testing.expect_value(t, d.err, "package: package destination is already occupied\n")
		testing.expect(t, snapshot(f) == before)
		fixture_destroy(f)
	}
	// An empty directory or a receipt that arrives late survives.
	{
		f := fixture(t)
		fault := Fault{race = .Publish_Stage, race_at = 1, fixture = f}
		fault.action = proc(f: ^Fixture) {make_directory(join(f.env.cwd, STORE_DIRECTORY), "app")}
		d := drive(f, installation(f), 0, probe_of(&fault))
		testing.expect_value(t, d.err, "package: publishing the package failed\n")
		testing.expect(t, exists(store_file(f, "app")) && !exists(store_file(f, "app/workflow.json")))
		testing.expect(t, !exists(store_file(f, "lib")) && !pending(f))
		fixture_destroy(f)
	}
	{
		f := fixture(t)
		fault := Fault{race = .Publish_Receipt, race_at = 0, fixture = f}
		fault.action = proc(f: ^Fixture) {
			fd := open_output(join(f.env.cwd, STORE_DIRECTORY), ".pkg-admissions/lib.json", false)
			_ = write_all(fd, transmute([]u8)string("foreign"))
			close_fd(fd)
		}
		d := drive(f, installation(f), 0, probe_of(&fault))
		data, _ := read_path(store_file(f, ".pkg-admissions/lib.json"))
		testing.expect(t, d.code == 1 && string(data) == "foreign" && !exists(store_file(f, "lib")))
		fixture_destroy(f)
	}
}

@(private = "file")
stage_cases :: proc(t: ^testing.T) {
	// A foreign tree at the stage name before its creation survives.
	{
		f := fixture(t)
		fault := Fault{race = .Stage_Create, race_at = 0, fixture = f}
		fault.action = proc(f: ^Fixture) {
			fd := open_output(join(f.env.cwd, STORE_DIRECTORY), pid_name(".stage-%d-0/nested/sentinel"), false)
			close_fd(fd)
		}
		d := drive(f, installation(f), 0, probe_of(&fault))
		testing.expect_value(t, d.err, "package: staging the package failed\n")
		testing.expect(t, exists(store_file(f, pid_name(".stage-%d-0/nested/sentinel"))))
		fixture_destroy(f)
	}
	// A stage replaced before cleanup survives.
	{
		f := fixture(t)
		fault := refuse_steps(.Publish_Stage, 0)
		fault.race, fault.race_at, fault.fixture = .Publish_Stage, 0, f
		fault.action = proc(f: ^Fixture) {
			dir, _ := open_dir(join(f.env.cwd, STORE_DIRECTORY))
			_ = rename_at(dir, pid_name(".stage-%d-0"), dir, "moved-stage")
			close_fd(dir)
			fd := open_output(join(f.env.cwd, STORE_DIRECTORY), pid_name(".stage-%d-0/nested/sentinel"), false)
			close_fd(fd)
		}
		d := drive(f, installation(f), 0, probe_of(&fault))
		testing.expect(t, d.code == 1 && exists(store_file(f, pid_name(".stage-%d-0/nested/sentinel"))))
		testing.expect(t, !exists(store_file(f, pid_name(".stage-%d-1"))))
		fixture_destroy(f)
	}
	// A failed copy removes only its own partial stage.
	{
		f := fixture(t)
		source, _ := open_dir(join(f.root, "registry/lib"))
		b, target: Path_Buffer
		testing.expect(t, posix.symlinkat(cstr("workflow.json", &target), posix.FD(source), cstr("zz-link", &b)) == .OK)
		close_fd(source)
		d := drive(f, installation(f))
		testing.expect_value(t, d.err, "package: staging the package failed\n")
		testing.expect(t, !exists(store_file(f, pid_name(".stage-%d-0"))) && !pending(f))
		fixture_destroy(f)
	}
}

transaction_fault_cases :: proc(t: ^testing.T) {
	exhaust(t, fixture, installation, verify_install)
	exhaust(t, installed, proc(f: ^Fixture) -> Options {return {verb = .Ci}}, verify_replay)
	exhaust(t, installed, proc(f: ^Fixture) -> Options {return {verb = .Remove, target = "app"}}, verify_remove)
	// A locked name with its dependencies and a locked source alone.
	exhaust(t, installed, proc(f: ^Fixture) -> Options {return {verb = .Install, locked = true, target = "app"}}, proc(t: ^testing.T, f: ^Fixture, d: Driven) {
		testing.expect_value(t, d.out, fmt.aprintf("replayed lib 1.0.0 %s\nreplayed app 1.0.0 %s\n", f.lib_digest, f.app_digest))
		seed_intact(t, f)
	})
	exhaust(t, installed, proc(f: ^Fixture) -> Options {return {verb = .Ci, source = join(f.root, "registry/app")}}, proc(t: ^testing.T, f: ^Fixture, d: Driven) {
		testing.expect_value(t, d.out, fmt.aprintf("replayed app 1.0.0 %s\n", f.app_digest))
		seed_intact(t, f)
	})
	rollback_cases(t)
	move_cases(t)
	substituted_backup_cases(t)
	admissions_cases(t)
	transfer_cases(t)
	receipt_limit_cases(t)
	cleanup_cases(t)
	publication_cases(t)
	collision_cases(t)
	stage_cases(t)
	durability_cases(t)
}

@(private)
overwrite_checkout :: proc(f: ^Fixture) -> Options {
	return {verb = .Checkout, target = "lib", destination = "sub/dir/copy", overwrite = true}
}

@(private)
checkout_ready :: proc(t: ^testing.T) -> ^Fixture {
	f := installed(t)
	put(t, f.env.cwd, "sub/dir/copy/old.txt", "intended")
	put(t, f.env.cwd, "sub/copy/old.txt", "shortened")
	return f
}

checkout_fault_cases :: proc(t: ^testing.T) {
	exhaust(t, checkout_ready, overwrite_checkout, proc(t: ^testing.T, f: ^Fixture, d: Driven) {
		testing.expect(t, exists(join(f.env.cwd, "sub/dir/copy/workflow.json")))
		testing.expect(t, !exists(join(f.env.cwd, "sub/dir/copy/old.txt")))
		testing.expect(t, exists(join(f.env.cwd, "sub/copy/old.txt")))
	})
	f := checkout_ready(t)
	defer fixture_destroy(f)
	before := snapshot(f)
	// The store under another letter case, its parent and both lockfile names.
	for destination in ([]string{".NOKO/packages/lib", ".Noko/packages", "NOKO-LOCK.JSON", "Riela-Lock.json"}) {
		d := drive(f, {verb = .Checkout, target = "lib", destination = destination, overwrite = true})
		testing.expectf(t, d.code == 1, "accepted %s", destination)
		testing.expect(t, snapshot(f) == before)
	}
	// A link to the store is not a parent.
	{
		dir, _ := open_dir(f.env.cwd)
		b, target: Path_Buffer
		testing.expect(t, posix.symlinkat(cstr(".noko/packages", &target), posix.FD(dir), cstr("alias", &b)) == .OK)
		d := drive(f, {verb = .Checkout, target = "lib", destination = "alias/lib", overwrite = true})
		testing.expect(t, d.code == 1)
		testing.expect(t, posix.unlinkat(posix.FD(dir), cstr("alias", &b), {}) == .OK)
		close_fd(dir)
	}
	// A taken stage name is foreign.
	put(t, f.env.cwd, pid_name("sub/dir/.noko-checkout-%d/sentinel"), "foreign")
	taken := snapshot(f)
	d := drive(f, overwrite_checkout(f))
	testing.expect_value(t, d.err, "package: checkout staging already exists\n")
	testing.expect(t, snapshot(f) == taken)
	dir, _ := open_dir(join(f.env.cwd, "sub/dir"))
	testing.expect(t, remove_tree_checked(dir, pid_name(".noko-checkout-%d")))
	close_fd(dir)
	// A refused publication keeps the destination and removes the owned stage.
	fault := refuse_steps(.Checkout_Publish, 0)
	refused := drive(f, overwrite_checkout(f), 0, probe_of(&fault))
	testing.expect(t, fault.hits[0] == 1 && refused.code == 1 && snapshot(f) == before)
	testing.expect(t, !exists(join(f.env.cwd, pid_name("sub/dir/.noko-checkout-%d"))))
	// Only the legacy lockfile exists: the winning name stays free.
	root, _ := open_dir(f.env.cwd)
	defer close_fd(root)
	testing.expect(t, rename_at(root, LOCKFILE_NAME, root, LEGACY_LOCKFILE_NAME))
	masked := drive(f, {verb = .Checkout, target = "lib", destination = LOCKFILE_NAME})
	testing.expect(t, masked.code == 1 && !exists(join(f.env.cwd, LOCKFILE_NAME)))
	checkout_move_cases(t)
	checkout_reservation_cases(t)
}

@(private = "file")
execute_on :: proc(t: ^testing.T, f: ^Fixture, sql: string) {
	db, opened := open_database(f.env.db_path)
	testing.expect(t, opened)
	testing.expect(t, execute_sql(db, sql))
	close_database(db)
}

// A package "multi" with the workflows alpha and beta.
@(private = "file")
with_multi :: proc(t: ^testing.T) -> (^Fixture, string) {
	f := fixture(t)
	source := join(f.root, "multi")
	put(t, source, MANIFEST_NAME, `{"name":"multi","version":"1.0.0","workflowDirectory":".","workflows":["alpha","beta"]}`)
	put(t, source, "alpha/workflow.json", `{"id":"alpha"}`)
	put(t, source, "beta/workflow.json", `{"id":"beta"}`)
	d := drive(f, {verb = .Install, target = source})
	testing.expectf(t, d.code == 0 && d.err == "", "multi: %s", d.err)
	return f, source
}

// Refuse every allocation of one definition lookup: never a chosen workflow.
@(private = "file")
selection_cases :: proc(t: ^testing.T) {
	f, source := with_multi(t)
	defer fixture_destroy(f)
	for temporary in ([]bool{false, true}) {
		reached := false
		for k in 1 ..< LIMIT {
			outer := context.allocator
			arena: vmem.Arena
			testing.expect(t, vmem.arena_init_growing(&arena) == nil)
			w := Work{env = f.env, services = SERVICES}
			w.strict = {backing = vmem.arena_allocator(&arena), refuse_at = k}
			chosen, ambiguous, hit: bool
			{
				context.allocator = strict_allocator(&w.strict)
				context.temp_allocator = context.allocator
				bytes: []u8
				problem: string
				if temporary {
					bytes, problem = ephemeral_definition(&w, source)
				} else {
					paths, _ := scope_paths(f.env, SCOPE_PROJECT)
					bytes, _, problem = installed_definition(&w, paths, "multi")
				}
				chosen = bytes != nil
				ambiguous = strings.contains(problem, "multiple workflows")
				hit = w.strict.calls >= k
				work_destroy(&w)
			}
			context.allocator = outer
			vmem.arena_destroy(&arena)
			testing.expectf(t, !chosen, "allocation %d chose a workflow", k)
			if !hit {
				testing.expect(t, ambiguous)
				reached = true
				break
			}
		}
		testing.expect(t, reached)
	}
}

sync_fault_cases :: proc(t: ^testing.T) {
	f := installed(t)
	execute_on(t, f, "UPDATE package_sync_state SET generation=7")
	seeded := rows(f)
	sync := Options{verb = .Sync, scope = SCOPE_PROJECT}
	// An identical sync writes nothing, with or without a fault.
	scratch: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&scratch) == nil)
	defer vmem.arena_destroy(&scratch)
	peak: uint
	reached := false
	for k in 1 ..< LIMIT {
		peak = max(peak, scratch.total_used)
		vmem.arena_free_all(&scratch)
		context.allocator = vmem.arena_allocator(&scratch)
		context.temp_allocator = context.allocator
		d := drive(f, sync, k)
		testing.expectf(t, rows(f) == seeded, "allocation %d changed rows", k)
		if !d.hit {
			testing.expect(t, d.code == 0)
			reached = true
			break
		}
	}
	testing.expect(t, reached)
	// A required write either completes at generation 8 or keeps generation 7.
	stale := "UPDATE package_sync_state SET generation=7, lock_digest='0000000000000000000000000000000000000000000000000000000000000000'"
	seeded_workflows := workflows(f)
	execute_on(t, f, stale)
	before := rows(f)
	reached = false
	for k in 1 ..< LIMIT {
		peak = max(peak, scratch.total_used)
		vmem.arena_free_all(&scratch)
		context.allocator = vmem.arena_allocator(&scratch)
		context.temp_allocator = context.allocator
		d := drive(f, sync, k)
		if rows(f) != before {
			testing.expect(t, generation(f) == 8 && workflows(f) == seeded_workflows)
			execute_on(t, f, stale)
		}
		if !d.hit {
			testing.expect(t, d.code == 0)
			reached = true
			break
		}
	}
	peak = max(peak, scratch.total_used)
	testing.expect(t, reached)
	testing.expectf(t, peak <= SCRATCH_BOUND, "one iteration kept %d bytes", peak)
	// A real deletion prunes exactly one workflow.
	removed := drive(f, {verb = .Remove, target = "app"})
	left := workflows(f)
	testing.expect(t, removed.code == 0 && !strings.contains(left, "app") && strings.contains(left, "lib") && strings.contains(left, "seed"))
	fixture_destroy(f)
	selection_cases(t)
	input_cases(t)
	admission_snapshot_cases(t)
	scope_evidence_cases(t)
	visible_fault_cases(t)
}

@(private = "file")
Interfering :: enum u8 {
	Trees_Edited, // every installed definition is replaced after verification
	Lock_Edited,
	Row_Dropped,
}

@(private = "file")
Verifier :: struct {
	paths: Paths,
	what:  Interfering,
}

// Verification with the definition bytes it read, then another writer.
@(private = "file")
verify_then_interfere :: proc(ctx: rawptr, scope: string) -> (Scope_Evidence, string) {
	v := (^Verifier)(ctx)
	lock, problem := read_lockfile(v.paths.lock_root)
	if problem != "" {return {}, problem}
	packages, unread := installed_packages(v.paths, lock)
	if unread != "" {return {}, unread}
	edited := true
	switch v.what {
	case .Trees_Edited:
		for p in packages {
			dir, found := open_dir(join(v.paths.store_root, view.installed_key(p.name)))
			if found != .Found {return {}, "fixture edit failed"}
			later := strings.concatenate({`{"id":"`, p.name, `","nodes":["later"]}`})
			edited &&= write_atomic(dir, DEFINITION_NAME, transmute([]u8)later, 0o644)
			close_fd(dir)
		}
	case .Lock_Edited:
		dir, found := open_dir(v.paths.lock_root)
		if found != .Found {return {}, "fixture edit failed"}
		edited = write_atomic(dir, lock.name, transmute([]u8)strings.concatenate({string(lock.bytes), "\n"}), 0o644)
		close_fd(dir)
	case .Row_Dropped:
		packages = packages[:len(packages) - 1]
	}
	if !edited {return {}, "fixture edit failed"}
	return {lock.name, lock.bytes, packages}, ""
}

@(private = "file")
sync_with :: proc(f: ^Fixture, verifier: ^Verifier) -> (code: int, err: string) {
	outer := context.allocator
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return 99, ""}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	services := SERVICES
	services.ctx = verifier
	services.verified = verify_then_interfere
	w := Work{env = f.env, services = services}
	status, _, problem := execute(&w, {verb = .Sync, scope = SCOPE_PROJECT})
	return status, strings.clone(problem, outer)
}

// Sync records what verification read, whole and under the same lockfile.
@(private = "file")
scope_evidence_cases :: proc(t: ^testing.T) {
	for what in Interfering {
		f := installed(t)
		defer fixture_destroy(f)
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
		paths, _ := scope_paths(f.env, SCOPE_PROJECT)
		recorded := workflows(f)
		// A stale state row makes this sync write.
		execute_on(t, f, "UPDATE package_sync_state SET generation=7, lock_digest='0000000000000000000000000000000000000000000000000000000000000000'")
		execute_on(t, f, "DELETE FROM package_workflows WHERE package_name='lib'")
		before := rows(f)
		verifier := Verifier{paths, what}
		code, err := sync_with(f, &verifier)
		switch what {
		case .Trees_Edited:
			testing.expectf(t, code == 0, "sync: %s", err)
			testing.expect_value(t, generation(f), i64(8))
			testing.expect_value(t, workflows(f), recorded)
			db, opened := open_database(f.env.db_path)
			testing.expect(t, opened)
			stored, ok := query(db, "SELECT definition_json FROM package_workflows WHERE package_name='lib'")
			testing.expect(t, ok && len(stored) == 1)
			if ok && len(stored) == 1 {
				definition, _ := text_cell(stored[0], 0)
				testing.expect_value(t, definition, `{"id":"lib"}`)
			}
			close_database(db)
			// The installed run is the verified one.
			w := Work{env = f.env, services = SERVICES}
			w.strict.backing = context.allocator
			chosen, _, refused := installed_definition(&w, paths, "lib")
			testing.expect_value(t, refused, "")
			testing.expect_value(t, string(chosen), `{"id":"lib"}`)
			work_destroy(&w)
		case .Lock_Edited:
			testing.expect(t, code != 0 && strings.contains(err, "package lockfile changed during verification"), err)
			testing.expect_value(t, rows(f), before)
		case .Row_Dropped:
			testing.expect(t, code != 0 && strings.contains(err, "incomplete package verification"), err)
			testing.expect_value(t, rows(f), before)
		}
	}
}

// The package service hands out what it validated, and another writer replaces
// every definition right after, under the same ids, names and versions.
@(private = "file")
snapshot_then_edit :: proc(ctx: rawptr, path: string) -> (Package_Snapshot, string) {
	validated, problem := fake_validate(ctx, path)
	if problem != "" {return {}, problem}
	info, unread := read_tree(path)
	if unread != "" {return {}, unread}
	for workflow in info.workflows {
		directory := path if workflow.path == "" else join(path, workflow.path)
		dir, found := open_dir(directory)
		if found != .Found {return {}, "fixture edit failed"}
		later := strings.concatenate({`{"id":"`, workflow.id, `","nodes":["later"]}`})
		written := write_atomic(dir, DEFINITION_NAME, transmute([]u8)later, 0o644)
		close_fd(dir)
		if !written {return {}, "fixture edit failed"}
	}
	return {validated = validated, dependencies = info.dependencies, workflows = info.workflows}, ""
}

@(private = "file")
empty_snapshot :: proc(ctx: rawptr, path: string) -> (Package_Snapshot, string) {
	return {validated = {"solo", "1.0.0", "sha256:0"}}, ""
}

@(private = "file")
admission_snapshot_cases :: proc(t: ^testing.T) {
	f := fixture(t)
	defer fixture_destroy(f)
	source := join(f.root, "solo")
	_ = package_at(t, f.root, "solo", "solo", "1.0.0", "")
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	outer := context.allocator
	defer {
		context.allocator = outer
		vmem.arena_destroy(&arena)
	}
	services := SERVICES
	services.snapshot = snapshot_then_edit
	w := Work{env = f.env, services = services}
	w.strict = {backing = vmem.arena_allocator(&arena)}
	context.allocator = strict_allocator(&w.strict)
	context.temp_allocator = context.allocator
	defer work_destroy(&w)

	// Temporary and directory runs use the admitted bytes, not the later ones.
	bytes, problem := ephemeral_definition(&w, source)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, string(bytes), `{"id":"solo"}`)
	later, result := read_path(join(source, DEFINITION_NAME))
	testing.expect(t, result == .Found && string(later) == `{"id":"solo","nodes":["later"]}`)

	// A snapshot without its definitions admits nothing.
	w.services.snapshot = empty_snapshot
	nothing, refused := ephemeral_definition(&w, source)
	testing.expect(t, nothing == nil)
	testing.expect_value(t, refused, UNREADABLE_VALIDATION)

	// A refused snapshot ends both verbs: a directory with a valid manifest is
	// neither validated nor read a second way, and nothing is started or stored.
	paths, scope_problem := scope_paths(w.env, SCOPE_PROJECT)
	testing.expect_value(t, scope_problem, "")
	calls: Snapshot_Calls
	w.services = {ctx = &calls, snapshot = refusing_snapshot, validate = counted_validate}
	seeded, _ := read_path(w.env.db_path)
	for verb, i in ([]type_of(Options{}.verb){.Run, .Temp_Run}) {
		code, failed := execute_run(&w, {verb = verb, target = source}, paths)
		testing.expect_value(t, code, 1)
		testing.expect_value(t, failed, SNAPSHOT_REFUSAL)
		testing.expect_value(t, calls.snapshots, i + 1)
		testing.expect_value(t, calls.validations, 0)
		database, _ := read_path(w.env.db_path)
		testing.expect(t, string(database) == string(seeded), "the database changed")
		// A started run creates its store before anything else.
		_, run_store := path_kind(join(w.env.cwd, RUN_STORE_DIRECTORY))
		testing.expect_value(t, run_store, type_of(run_store).Absent)
	}
}

@(private = "file")
SNAPSHOT_REFUSAL :: "out of memory"

@(private = "file")
Snapshot_Calls :: struct {
	snapshots, validations: int,
}

@(private = "file")
refusing_snapshot :: proc(ctx: rawptr, path: string) -> (Package_Snapshot, string) {
	(^Snapshot_Calls)(ctx).snapshots += 1
	return {}, SNAPSHOT_REFUSAL
}

@(private = "file")
counted_validate :: proc(ctx: rawptr, path: string) -> (Validated, string) {
	(^Snapshot_Calls)(ctx).validations += 1
	return fake_validate(ctx, path)
}

@(private)
generation :: proc(f: ^Fixture) -> i64 {
	db, opened := open_database(f.env.db_path)
	if !opened {return -1}
	defer close_database(db)
	found, ok := query(db, "SELECT generation FROM package_sync_state")
	if !ok || len(found) != 1 {return -1}
	value, is_number := int_cell(found[0], 0)
	return value if is_number else -1
}

// Every synced workflow row as text.
@(private = "file")
workflows :: proc(f: ^Fixture) -> string {
	db, opened := open_database(f.env.db_path)
	if !opened {return "closed"}
	defer close_database(db)
	b := strings.builder_make()
	found, _ := query(db, "SELECT package_name, workflow_id, content_digest FROM package_workflows ORDER BY 1, 2")
	fmt.sbprint(&b, found)
	return strings.to_string(b)
}

database_configuration_cases :: proc(t: ^testing.T) {
	for setting in SETTINGS {
		observer := Open_Observer{refuse = setting}
		db, opened := open_database_observed(MEMORY_DATABASE, &observer)
		testing.expect(t, !opened && db == nil)
		testing.expect(t, observer.refused == 1 && observer.closed == 1)
	}
	w: Work
	defer work_destroy(&w)
	stage, made := new_stage(&w)
	testing.expect(t, made)
	for path in ([]string{MEMORY_DATABASE, join(stage, "private.db")}) {
		observer: Open_Observer
		db, opened := open_database_observed(path, &observer)
		testing.expect(t, opened && db != nil && observer.closed == 0)
		if !opened {continue}
		rows_of, queried := query(db, "SELECT 7")
		testing.expect(t, queried && len(rows_of) == 1)
		if queried && len(rows_of) == 1 {
			value, valid := int_cell(rows_of[0], 0)
			testing.expect(t, valid && value == 7)
		}
		close_database(db, &observer)
		testing.expect_value(t, observer.closed, 1)
	}
}

@(private = "file")
Archive_Observations :: struct {
	staged, copied, validated: int,
}

@(private = "file")
archive_probe :: proc(ctx: rawptr, step: Step, index: int) -> bool {
	calls := (^Archive_Observations)(ctx)
	if step == .Created {
		if index == 0 {calls.staged += 1}
		if index == 1 {calls.copied += 1}
	}
	return true
}

@(private = "file")
archive_validate :: proc(ctx: rawptr, path: string) -> (Validated, string) {
	(^Archive_Observations)(ctx).validated += 1
	return fake_validate(nil, path)
}

@(private = "file")
archive_tree :: proc(fd: i32, out: ^strings.Builder) -> bool {
	names, listed := list_dir(fd)
	if !listed {return false}
	for name in names {
		meta, found := stat_at(fd, name)
		if found != .Found {return false}
		fmt.sbprintf(out, "%q %v\n", name, meta)
		if is_dir(meta) {
			child := open_dir_at(fd, name)
			if child < 0 {return false}
			observed := archive_tree(child, out)
			closed := posix.close(posix.FD(child)) == .OK
			if !observed || !closed {return false}
		} else {
			data, read := read_at(fd, name)
			if read != .Found {return false}
			fmt.sbprintf(out, "%q\n", string(data))
		}
	}
	fmt.sbprintln(out, "end directory")
	return true
}

@(private = "file")
archive_snapshot :: proc(path: string) -> (string, bool) {
	fd, opened := open_dir(path)
	if opened != .Found {return "", false}
	out := strings.builder_make()
	observed := archive_tree(fd, &out)
	closed := posix.close(posix.FD(fd)) == .OK
	return strings.to_string(out), observed && closed
}

@(private)
archive_stages :: proc() -> (string, bool) {
	path := string(posix.getenv("TMPDIR"))
	if path == "" {return "", false}
	buf: [posix.PATH_MAX]u8
	arg: Path_Buffer
	resolved := posix.realpath(cstr(path, &arg), raw_data(buf[:]))
	if resolved == nil {return "", false}
	fd, opened := open_dir(string(cstring(resolved)))
	if opened != .Found {return "", false}
	names, listed := list_dir(fd)
	closed := posix.close(posix.FD(fd)) == .OK
	out := strings.builder_make()
	for name in names {fmt.sbprintln(&out, name)}
	return strings.to_string(out), listed && closed
}

// The local package tests run serially. Capture the runhost report written to
// stdout during dispatch. The anonymous fixture file is closed before return.
@(private = "file")
drive_archive :: proc(f: ^Fixture, options: Options, probe: Probe, services: Services) -> (Driven, string) {
	template := join(f.root, ".archive-report.XXXXXXXX")
	buffer: Path_Buffer
	name := cstr(template, &buffer)
	assert(name != nil)
	fd := posix.mkstemp(name)
	assert(fd >= 0)
	assert(posix.unlink(name) == .OK)
	stdout := posix.FD(1)
	saved := posix.dup(stdout)
	assert(saved >= 0 && posix.dup2(fd, stdout) == stdout)
	result := drive(f, options, probe = probe, services = services)
	assert(posix.dup2(saved, stdout) == stdout && posix.close(saved) == .OK)
	size := posix.lseek(fd, 0, .END)
	assert(size >= 0 && size <= 65536 && posix.lseek(fd, 0, .SET) == 0)
	data, err := make([]byte, int(size))
	assert(err == nil && len(data) == int(size))
	for read := 0; read < len(data); {
		n := posix.read(fd, raw_data(data[read:]), uint(len(data)) - uint(read))
		if n < 0 && posix.errno() == .EINTR {continue}
		assert(n > 0)
		read += int(n)
	}
	assert(posix.close(fd) == .OK)
	return result, string(data)
}

// Where the package is runnable, a clean sibling distinguishes preflight
// refusal from failures in extraction, validation, or launching the workflow.
@(private = "file")
archive_dispatch_case :: proc(t: ^testing.T, conflict: archives.Conflict, base: []archives.Item, verb: type_of(Options{}.verb)) {
	f := fixture(t)
	defer fixture_destroy(f)
	extra := conflict.items
	bad, bad_ok := archives.build(base, extra[:])
	good, good_ok := archives.build(base, nil)
	if !testing.expect(t, bad_ok && good_ok) {return}
	put(t, f.root, "bad" + ARCHIVE_SUFFIX, string(bad))
	put(t, f.root, "good" + ARCHIVE_SUFFIX, string(good))
	put(t, f.env.cwd, "sibling/kept", "unrelated sibling")
	empty := join(f.env.cwd, "sibling/empty")
	empty_fd, created := open_dir(empty, true)
	if !testing.expect(t, created == .Found) {return}
	close_fd(empty_fd)
	run_store := join(f.root, "literal-runs")
	before, observed := archive_snapshot(f.root)
	stages, listed := archive_stages()
	project, project_ok := archive_snapshot(f.env.cwd)
	home, home_ok := archive_snapshot(f.env.home)
	if !testing.expect(t, observed && listed && project_ok && home_ok) {return}
	before_rows := rows(f)
	calls: Archive_Observations
	services := SERVICES
	services.ctx, services.validate = &calls, archive_validate
	probe := Probe{&calls, archive_probe}
	result, refused_report := drive_archive(f,
		{verb = verb, target = join(f.root, "bad" + ARCHIVE_SUFFIX), run_store = run_store}, probe, services)
	testing.expectf(t, result.code == 1 && result.out == "" && refused_report == "" &&
		result.err == fmt.tprintf("package: %s\n", conflict.want), "%s %v: %d %s", conflict.name, verb, result.code, result.err)
	testing.expectf(t, calls == {}, "%s %v reached extraction or validation: %v", conflict.name, verb, calls)
	after, observed_after := archive_snapshot(f.root)
	stage_after, listed_after := archive_stages()
	testing.expectf(t, observed_after && after == before && listed_after && stage_after == stages,
		"%s %v changed destination or left staging residue", conflict.name, verb)
	testing.expect(t, rows(f) == before_rows)

	calls = {}
	clean, report := drive_archive(f,
		{verb = verb, target = join(f.root, "good" + ARCHIVE_SUFFIX), run_store = run_store}, probe, services)
	testing.expectf(t, clean.code == 0 && clean.err == "" && calls.staged == 1 &&
		calls.copied == (1 if verb == .Install else 0) && calls.validated == (2 if verb == .Install else 1),
		"%s %v clean sibling: %d %s %v", conflict.name, verb, clean.code, clean.err, calls)
	clean_stages, clean_listed := archive_stages()
	testing.expect(t, clean_listed && clean_stages == stages)
	if verb == .Install {
		testing.expect(t, report == "" && exists(store_file(f, "wrapped")) && !exists(run_store))
	} else {
		testing.expect(t, exists(run_store) && !exists(store_file(f, "wrapped")))
		testing.expect(t, rows(f) == before_rows)
		after_project, project_listed := archive_snapshot(f.env.cwd)
		after_home, home_listed := archive_snapshot(f.env.home)
		testing.expect(t, project_listed && home_listed && after_project == project && after_home == home)
		parsed, valid := parse_document(transmute([]u8)report)
		terminal := object_member(parsed, "terminal")
		sink := object_member(terminal, "sink")
		literal := "archive preflight control"
		testing.expect(t, valid && text_member(terminal, "cause") == "succeeded" &&
			text_member(sink, "size") == fmt.tprintf("%d", len(literal)) &&
			text_member(sink, "hash") == hex_sha256(transmute([]u8)string(literal)), "wrong literal terminal report")
		fd, opened := open_dir(run_store)
		if !testing.expect(t, opened == .Found) {return}
		names, complete := list_dir(fd)
		close_fd(fd)
		if !testing.expect(t, complete) {return}
		runs := 0
		for name in names {
			if len(name) != 16 {continue}
			testing.expect(t, exists(join(join(run_store, name), "journal")), "missing run journal")
			runs += 1
		}
		testing.expect_value(t, runs, 1)
	}
}

// Install and temporary run refuse what validate refuses, before staging, and
// leave the store as it was. Without the preflight the folder cases install.
@(test)
archives_with_merging_paths_change_nothing :: proc(t: ^testing.T) {
	registry_fault_cases(t)
	f := fixture(t)
	defer fixture_destroy(f)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	base := []archives.Item {
		{name = "pkg", directory = true},
		{name = "pkg/" + MANIFEST_NAME, text = `{"name":"wrapped","version":"1.0.0","workflowDirectory":"."}`},
		{name = "pkg/" + DEFINITION_NAME, text = `{"id":"wrapped"}`},
	}
	runnable := []archives.Item {
		base[0], base[1],
		{name = base[2].name, text = `{"format":"noko-local-v1","id":"wrapped","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"archive preflight control"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`},
	}

	before := rows(f)
	path := join(f.root, "wrapped" + ARCHIVE_SUFFIX)
	for conflict in archives.CONFLICTS {
		extra := conflict.items
		bytes, built := archives.build(base, extra[:])
		if !testing.expect(t, built) {return}
		put(t, f.root, "wrapped" + ARCHIVE_SUFFIX, string(bytes))
		installed := drive(f, {verb = .Install, target = path})
		testing.expectf(t, installed.code != 0 && strings.contains(installed.err, conflict.want), "%s: %d %s", conflict.name, installed.code, installed.err)
		// The temporary run admits its target through the same call.
		w := Work{env = f.env, services = SERVICES}
		_, refused := admit_path(&w, path)
		testing.expectf(t, refused == conflict.want, "%s: %s", conflict.name, refused)
		testing.expect_value(t, len(w.stages), 0)
		work_destroy(&w)
		testing.expect(t, !exists(store_file(f, "wrapped")))
		testing.expect_value(t, rows(f), before)
		for verb in ([]type_of(Options{}.verb){.Temp_Run, .Run, .Install}) {
			archive_dispatch_case(t, conflict, runnable, verb)
		}
		context.allocator = vmem.arena_allocator(&f.arena)
		context.temp_allocator = context.allocator
	}

	bytes, built := archives.build(base, nil)
	if !testing.expect(t, built) {return}
	put(t, f.root, "wrapped" + ARCHIVE_SUFFIX, string(bytes))
	installed := drive(f, {verb = .Install, target = path})
	testing.expectf(t, installed.code == 0, "%s", installed.err)
	testing.expect(t, exists(store_file(f, "wrapped")))
}

@(private = "file")
visible_fixture_evidence :: proc(ctx: rawptr, scope: string) -> (Scope_Evidence, string) {
	f := (^Fixture)(ctx)
	paths, problem := scope_paths(f.env, scope)
	if problem != "" {return {}, problem}
	lock, unread := read_lockfile(paths.lock_root)
	if unread != "" {return {}, unread}
	packages, failed := installed_packages(paths, lock)
	if failed != "" {return {}, failed}
	return {lock.name, lock.bytes, packages}, ""
}

@(private = "file")
refuse_visible_close :: proc(r: ^Read_Database) -> bool {
	_ = read_database_close(r)
	return false
}

@(private = "file")
visible_fault_cases :: proc(t: ^testing.T) {
	f := fixture(t)
	defer fixture_destroy(f)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	paths, paths_ok := visible_paths(f.env, false, true)
	testing.expect(t, paths_ok)
	services := Services{ctx = f, verified = visible_fixture_evidence}
	before := rows(f)
	observed: Visible_Read
	reached := false
	for at in 1 ..< LIMIT {
		problem := visible_read_impl(&observed, f.env, paths, services, "seed", false, nil, at)
		if problem == "" {
			defer visible_read_destroy(&observed)
			testing.expect_value(t, len(observed.rows), 1)
			if len(observed.rows) == 1 {
				testing.expect_value(t, observed.rows[0].id, "seed")
				testing.expect_value(t, string(observed.rows[0].source), `{"id":"seed"}`)
			}
			reached = true
			break
		}
		testing.expect(t, !observed.live && len(observed.rows) == 0)
	}
	testing.expect(t, reached)
	refused: Visible_Read
	problem := visible_read_impl(&refused, f.env, paths, services, "seed", false, nil, close = refuse_visible_close)
	testing.expect_value(t, problem, VISIBLE_CLOSE)
	testing.expect(t, !refused.live && len(refused.rows) == 0)
	guards: Visible_Guards
	testing.expect_value(t, visible_guards_take(paths, &guards), "")
	testing.expect(t, visible_guards_release(&guards))
	testing.expect_value(t, rows(f), before)
}
