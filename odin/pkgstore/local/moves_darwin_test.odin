#+test
#+build darwin
package pkgstore_local

// Faults around checked moves, the admissions directory, file transfers,
// receipt bounds, checkout names and run inputs. The selected tests reach
// these through the case procedures of faults_darwin_test.odin.

import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"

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
in_store :: proc(f: ^Fixture) -> string {
	return join(f.env.cwd, STORE_DIRECTORY)
}

@(private = "file")
create_file :: proc(root, name, text: string) {
	fd := open_output(root, name, false)
	_ = write_all(fd, transmute([]u8)text)
	close_fd(fd)
}

@(private = "file")
rename_in :: proc(path, from, to: string) {
	dir, _ := open_dir(path)
	_ = rename_at(dir, from, dir, to)
	close_fd(dir)
}

// A failed inspection after the real rename of an installed tree or receipt,
// alone, with a refused reversal and with a contender at the old name.
move_cases :: proc(t: ^testing.T) {
	for receipt in ([]bool{false, true}) {
		for failure in 0 ..< 3 {
			f := installed(t)
			defer fixture_destroy(f)
			name := ".pkg-admissions/app.json" if receipt else "app"
			backup := ".pkg-admissions/.old-app.json" if receipt else ".old-app"
			document := name if receipt else "app/workflow.json"
			saved := backup if receipt else ".old-app/workflow.json"
			original := identity_at(store_file(f, name))
			content := text_of(store_file(f, document))
			mode, _ := path_kind(store_file(f, document))
			lock := text_of(join(f.env.cwd, LOCKFILE_NAME))
			before, database := snapshot(f), rows(f)

			inspect: Step = .Inspect_Receipt if receipt else .Inspect_Tree
			reverse: Step = .Reverse_Receipt if receipt else .Reverse_Tree
			fault := refuse_steps(inspect, 0)
			switch failure {
			case 1: fault.refuse[1], fault.refusals = reverse, 2
			case 2:
				fault.race, fault.fixture = reverse, f
				if receipt {
					fault.action = proc(f: ^Fixture) {create_file(in_store(f), ".pkg-admissions/app.json", "contender")}
				} else {
					fault.action = proc(f: ^Fixture) {create_file(in_store(f), "app/sentinel", "contender")}
				}
			}
			d := drive(f, {verb = .Remove, target = "app"}, 0, probe_of(&fault))
			testing.expect(t, fault.hits[0] == 1 && d.code == 1)
			testing.expect(t, text_of(join(f.env.cwd, LOCKFILE_NAME)) == lock && rows(f) == database)
			if failure == 0 {
				expected := "package: removing the admission receipt failed\n" if receipt else "package: removing the installed package failed\n"
				testing.expect_value(t, d.err, expected)
				testing.expect(t, snapshot(f) == before && identity_at(store_file(f, name)) == original)
				testing.expect(t, !exists(store_file(f, backup)) && !pending(f))
				continue
			}
			if failure == 1 {testing.expect_value(t, fault.hits[1], 1)}
			testing.expectf(t, strings.contains(d.err, "recovery required"), "%s", d.err)
			testing.expect_value(t, fault.unlinks, 0)
			testing.expect(t, identity_at(store_file(f, backup)) == original)
			testing.expect_value(t, text_of(store_file(f, saved)), content)
			kept, _ := path_kind(store_file(f, saved))
			testing.expect_value(t, kept.mode, mode.mode)
			// The tree left its name before the receipt did.
			if receipt {testing.expect(t, exists(store_file(f, ".old-app")))}
			if failure == 2 {
				contender := ".pkg-admissions/app.json" if receipt else "app/sentinel"
				testing.expect_value(t, text_of(store_file(f, contender)), "contender")
			}
			refused_while_pending(t, f)
		}
	}
}

// The backup is replaced by another object right after the real move. Both
// probes succeed: the inspection itself finds the wrong identity, and the
// contender must not be moved to the public name.
substituted_backup_cases :: proc(t: ^testing.T) {
	for receipt in ([]bool{false, true}) {
		f := installed(t)
		defer fixture_destroy(f)
		name := ".pkg-admissions/app.json" if receipt else "app"
		backup := ".pkg-admissions/.old-app.json" if receipt else ".old-app"
		saved := ".pkg-admissions/.saved-app.json" if receipt else ".saved-app"
		document := saved if receipt else ".saved-app/workflow.json"
		contender := backup if receipt else ".old-app/sentinel"
		original := identity_at(store_file(f, name))
		content := text_of(store_file(f, name if receipt else "app/workflow.json"))
		lock := text_of(join(f.env.cwd, LOCKFILE_NAME))
		database := rows(f)
		fault := Fault{race = .Inspect_Receipt if receipt else .Inspect_Tree, fixture = f}
		if receipt {
			fault.action = proc(f: ^Fixture) {
				rename_in(join(in_store(f), ADMISSIONS_NAME), ".old-app.json", ".saved-app.json")
				create_file(in_store(f), ".pkg-admissions/.old-app.json", "contender")
			}
		} else {
			fault.action = proc(f: ^Fixture) {
				rename_in(in_store(f), ".old-app", ".saved-app")
				create_file(in_store(f), ".old-app/sentinel", "contender")
			}
		}
		d := drive(f, {verb = .Remove, target = "app"}, 0, probe_of(&fault))
		testing.expect_value(t, fault.actions, 1)
		testing.expect(t, d.code == 1)
		testing.expectf(t, strings.contains(d.err, "recovery required"), "%s", d.err)
		testing.expect(t, identity_at(store_file(f, saved)) == original)
		testing.expect_value(t, text_of(store_file(f, document)), content)
		testing.expect_value(t, text_of(store_file(f, contender)), "contender")
		testing.expect(t, identity_at(store_file(f, backup)) != original)
		testing.expect(t, !exists(store_file(f, name)))
		testing.expect(t, text_of(join(f.env.cwd, LOCKFILE_NAME)) == lock && rows(f) == database)
		testing.expect_value(t, fault.unlinks, 0)
		// The tree left its name before the receipt did.
		if receipt {testing.expect(t, exists(store_file(f, ".old-app/workflow.json")))}
		refused_while_pending(t, f)
	}
}

// The same failures around the previous checkout destination.
checkout_move_cases :: proc(t: ^testing.T) {
	for failure in 0 ..< 3 {
		f := checkout_ready(t)
		defer fixture_destroy(f)
		destination := join(f.env.cwd, "sub/dir/copy")
		backup := join(f.env.cwd, pid_name("sub/dir/.noko-checkout-old-%d"))
		original := identity_at(destination)
		stored := tree_of(in_store(f))
		fault := refuse_steps(.Inspect_Checkout, 0)
		switch failure {
		case 1: fault.refuse[1], fault.refusals = .Reverse_Checkout, 2
		case 2:
			fault.race, fault.fixture = .Reverse_Checkout, f
			fault.action = proc(f: ^Fixture) {create_file(f.env.cwd, "sub/dir/copy/sentinel", "contender")}
		}
		d := drive(f, overwrite_checkout(f), 0, probe_of(&fault))
		testing.expect(t, fault.hits[0] == 1 && d.code == 1)
		testing.expect(t, tree_of(in_store(f)) == stored && !pending(f))
		testing.expect(t, !exists(join(f.env.cwd, pid_name("sub/dir/.noko-checkout-%d"))))
		if failure == 0 {
			testing.expect_value(t, d.err, "package: replacing the destination failed\n")
			testing.expect(t, identity_at(destination) == original && !exists(backup))
			testing.expect_value(t, text_of(join(destination, "old.txt")), "intended")
			continue
		}
		testing.expectf(t, strings.contains(d.err, "recovery required") && strings.contains(d.err, backup), "%s", d.err)
		testing.expect(t, identity_at(backup) == original)
		testing.expect_value(t, text_of(join(backup, "old.txt")), "intended")
		if failure == 2 {testing.expect_value(t, text_of(join(destination, "sentinel")), "contender")}
	}
	restore_report_case(t)
}

// The restoration renames the old tree back, and neither its inspection nor its
// reversal works. The backup no longer holds it, so no message may say it does.
@(private = "file")
restore_report_case :: proc(t: ^testing.T) {
	f := checkout_ready(t)
	defer fixture_destroy(f)
	destination := join(f.env.cwd, "sub/dir/copy")
	backup := join(f.env.cwd, pid_name("sub/dir/.noko-checkout-old-%d"))
	original := identity_at(destination)
	stored := tree_of(in_store(f))
	lock := text_of(join(f.env.cwd, LOCKFILE_NAME))
	database := rows(f)
	fault := Fault{refuse = {.Inspect_Checkout, .Reverse_Checkout}, index = {RESTORE_LEG, RESTORE_LEG}, refusals = 2, race = .Checkout_Publish, fixture = f}
	fault.action = proc(f: ^Fixture) {
		parent := join(f.env.cwd, "sub/dir")
		rename_in(parent, pid_name(".noko-checkout-%d"), "moved-stage")
		create_file(parent, pid_name(".noko-checkout-%d/nested/sentinel"), "foreign")
	}
	d := drive(f, overwrite_checkout(f), 0, probe_of(&fault))
	testing.expect(t, fault.actions == 1 && fault.hits[0] == 1 && fault.hits[1] == 1 && d.code == 1)
	testing.expect(t, identity_at(destination) == original && !exists(backup))
	testing.expect_value(t, text_of(join(destination, "old.txt")), "intended")
	expected := fmt.aprintf("package: publishing the checkout failed; recovery required: check %s and %s for the previous destination\n", destination, backup)
	testing.expect_value(t, d.err, expected)
	testing.expect_value(t, text_of(join(f.env.cwd, pid_name("sub/dir/.noko-checkout-%d/nested/sentinel"))), "foreign")
	testing.expect(t, tree_of(in_store(f)) == stored && !pending(f))
	testing.expect(t, text_of(join(f.env.cwd, LOCKFILE_NAME)) == lock && rows(f) == database)
}

// Copies the admissions directory aside and puts the copy at the live name.
@(private = "file")
swap_admissions :: proc(f: ^Fixture) {
	store_fd, _ := open_dir(in_store(f))
	defer close_fd(store_fd)
	_ = rename_at(store_fd, ADMISSIONS_NAME, store_fd, "moved-admissions")
	b: Path_Buffer
	_ = posix.mkdirat(posix.FD(store_fd), cstr(ADMISSIONS_NAME, &b), private_mode(0o700))
	source := open_dir_at(store_fd, "moved-admissions")
	target := open_dir_at(store_fd, ADMISSIONS_NAME)
	defer close_fd(source)
	defer close_fd(target)
	names, _ := list_dir(source)
	for name in names {
		data, _ := read_at(source, name)
		m, _ := stat_at(source, name)
		_ = write_atomic(target, name, data, u16(m.mode & 0o777))
	}
}

admissions_cases :: proc(t: ^testing.T) {
	// Replaced after preflight, before any effect: refused before the journal.
	for ci in ([]bool{false, true}) {
		f := installed(t) if ci else fixture(t)
		defer fixture_destroy(f)
		o := Options{verb = .Ci} if ci else installation(f)
		live := join(in_store(f), ADMISSIONS_NAME)
		original := identity_at(live)
		receipts := tree_of(live)
		trees := tree_of(in_store(f))
		lock := text_of(join(f.env.cwd, LOCKFILE_NAME))
		database := rows(f)
		fault := Fault{race = .Stage_Create, fixture = f, action = swap_admissions}
		d := drive(f, o, 0, probe_of(&fault))
		testing.expect_value(t, d.err, "package: admission receipt directory changed\n")
		testing.expect(t, d.code == 1 && fault.journals == 0 && !pending(f))
		moved := join(in_store(f), "moved-admissions")
		testing.expect(t, identity_at(moved) == original && identity_at(live) != original)
		testing.expect_value(t, tree_of(live), receipts)
		testing.expect_value(t, tree_of(moved), receipts)
		testing.expect(t, text_of(join(f.env.cwd, LOCKFILE_NAME)) == lock && rows(f) == database)
		// Only the two directories differ: no tree, stage or backup was added.
		rename_in(in_store(f), ADMISSIONS_NAME, "copy-admissions")
		rename_in(in_store(f), "moved-admissions", ADMISSIONS_NAME)
		dir, _ := open_dir(in_store(f))
		testing.expect(t, remove_tree_checked(dir, "copy-admissions"))
		close_fd(dir)
		testing.expect_value(t, tree_of(in_store(f)), trees)
	}
	// Absent at preflight and created by someone else: refused. Then the control.
	{
		f := fixture(t)
		defer fixture_destroy(f)
		testing.expect(t, make_directory(f.root, "fresh"))
		f.env.cwd = join(f.root, "fresh")
		fault := Fault{race = .Stage_Create, fixture = f}
		fault.action = proc(f: ^Fixture) {_ = make_directory(in_store(f), ADMISSIONS_NAME)}
		d := drive(f, installation(f), 0, probe_of(&fault))
		testing.expect_value(t, d.err, "package: untrusted admission receipt\n")
		testing.expect(t, d.code == 1 && fault.journals == 0 && !pending(f))
		testing.expect(t, !exists(store_file(f, "app")) && !exists(store_file(f, "lib")))
		testing.expect(t, !exists(join(f.env.cwd, LOCKFILE_NAME)))
		testing.expect_value(t, tree_of(join(in_store(f), ADMISSIONS_NAME)), "")
		// A real first install: no store and no admissions directory yet.
		testing.expect(t, make_directory(f.root, "first"))
		f.env.cwd = join(f.root, "first")
		control := drive(f, installation(f))
		testing.expectf(t, control.code == 0 && control.err == "", "first install: %s", control.err)
		testing.expect(t, exists(store_file(f, ".pkg-admissions/app.json")) && !pending(f))
	}
	// Replaced after effects: recovery stays pending in the lock generation reached.
	Case :: struct {
		ci:    bool,
		step:  Step,
		index: int,
	}
	for c in ([]Case{{false, .Publish_Receipt, 1}, {false, .Lock_Rename, 0}, {false, .Lock_Sync, LOCK_TRANSFER}, {true, .Publish_Receipt, 1}, {true, .Remove_Backup, 0}}) {
		f := installed(t) if c.ci else fixture(t)
		defer fixture_destroy(f)
		o := Options{verb = .Ci} if c.ci else installation(f)
		lock := text_of(join(f.env.cwd, LOCKFILE_NAME))
		database := rows(f)
		fault := Fault{race = c.step, race_at = c.index, fixture = f, action = swap_admissions}
		d := drive(f, o, 0, probe_of(&fault))
		testing.expectf(t, d.code == 1 && strings.contains(d.err, "recovery required"), "%v: %s", c.step, d.err)
		testing.expectf(t, pending(f) && fault.unlinks == 0, "%v", c.step)
		testing.expect(t, rows(f) == database)
		advanced := !c.ci && c.step == .Lock_Sync
		testing.expectf(t, (text_of(join(f.env.cwd, LOCKFILE_NAME)) != lock) == advanced, "%v: lock generation", c.step)
		if c.ci {
			testing.expect(t, exists(store_file(f, ".old-app")) && exists(store_file(f, "moved-admissions/.old-app.json")))
		}
		if !c.ci && c.step == .Publish_Receipt {
			testing.expect(t, !exists(store_file(f, "moved-admissions/app.json")) && !exists(store_file(f, ".pkg-admissions/app.json")))
		}
		refused_while_pending(t, f)
	}
	transfer_time_swap_cases(t)
}

// Replaced between a written temporary and its rename: nothing is transferred,
// into the detached directory or into the lockfile.
@(private = "file")
transfer_time_swap_cases :: proc(t: ^testing.T) {
	for index in ([]int{0, LOCK_TRANSFER}) {
		f := fixture(t)
		defer fixture_destroy(f)
		live := join(in_store(f), ADMISSIONS_NAME)
		original := identity_at(live)
		lock := text_of(join(f.env.cwd, LOCKFILE_NAME))
		database := rows(f)
		fault := Fault{race = .File_Transfer, race_at = index, fixture = f, action = swap_admissions}
		d := drive(f, installation(f), 0, probe_of(&fault))
		testing.expect_value(t, fault.actions, 1)
		testing.expectf(t, d.code == 1, "%d: admitted", index)
		testing.expect_value(t, d.err, "package: admission receipt directory changed; recovery required\n")
		testing.expect(t, identity_at(join(in_store(f), "moved-admissions")) == original && identity_at(live) != original)
		testing.expect(t, text_of(join(f.env.cwd, LOCKFILE_NAME)) == lock && rows(f) == database)
		testing.expect(t, pending(f) && fault.unlinks == 0)
		if index == 0 {
			testing.expect(t, !exists(store_file(f, "moved-admissions/lib.json")) && !exists(store_file(f, ".pkg-admissions/lib.json")))
		}
		refused_while_pending(t, f)
	}
}

// Replaces the file name below root with a foreign one.
@(private = "file")
replace_file :: proc(root, directory, name: string) {
	rename_in(join(root, directory), name, "moved-temporary")
	create_file(join(root, directory), name, "foreign")
}

transfer_cases :: proc(t: ^testing.T) {
	// A stage replaced just before its transfer is not accepted, without any
	// forced refusal, and the previous tree returns.
	for ci in ([]bool{false, true}) {
		f := installed(t) if ci else fixture(t)
		defer fixture_destroy(f)
		o := Options{verb = .Ci} if ci else installation(f)
		previous := identity_at(store_file(f, "app"))
		fault := Fault{race = .Publish_Stage, fixture = f}
		fault.action = proc(f: ^Fixture) {
			rename_in(in_store(f), pid_name(".stage-%d-0"), "moved-stage")
			create_file(in_store(f), pid_name(".stage-%d-0/nested/sentinel"), "foreign")
		}
		d := drive(f, o, 0, probe_of(&fault))
		testing.expect_value(t, d.err, "package: publishing the package failed\n")
		testing.expect(t, d.code == 1 && !pending(f))
		testing.expect_value(t, text_of(store_file(f, pid_name(".stage-%d-0/nested/sentinel"))), "foreign")
		if ci {
			testing.expect(t, identity_at(store_file(f, "app")) == previous && exists(store_file(f, "app/workflow.json")))
			testing.expect(t, !exists(store_file(f, ".old-app")))
		} else {
			testing.expect(t, !exists(store_file(f, "lib")) && !exists(store_file(f, "app")))
		}
	}
	// The same for a checkout stage.
	{
		f := checkout_ready(t)
		defer fixture_destroy(f)
		destination := join(f.env.cwd, "sub/dir/copy")
		original := identity_at(destination)
		fault := Fault{race = .Checkout_Publish, fixture = f}
		fault.action = proc(f: ^Fixture) {
			parent := join(f.env.cwd, "sub/dir")
			rename_in(parent, pid_name(".noko-checkout-%d"), "moved-stage")
			create_file(parent, pid_name(".noko-checkout-%d/nested/sentinel"), "foreign")
		}
		d := drive(f, overwrite_checkout(f), 0, probe_of(&fault))
		testing.expect_value(t, d.err, "package: publishing the checkout failed\n")
		testing.expect(t, identity_at(destination) == original)
		testing.expect_value(t, text_of(join(destination, "old.txt")), "intended")
		testing.expect_value(t, text_of(join(f.env.cwd, pid_name("sub/dir/.noko-checkout-%d/nested/sentinel"))), "foreign")
		testing.expect(t, !exists(join(f.env.cwd, pid_name("sub/dir/.noko-checkout-old-%d"))))
	}
	// A temporary file replaced before its transfer, and before failure cleanup.
	for refused in ([]bool{false, true}) {
		for lockfile in ([]bool{false, true}) {
			f := fixture(t)
			defer fixture_destroy(f)
			lock := text_of(join(f.env.cwd, LOCKFILE_NAME))
			index := LOCK_TRANSFER if lockfile else 0
			fault := Fault{race = .File_Transfer, race_at = index, fixture = f}
			if refused {fault.refuse[0], fault.index[0], fault.refusals = .File_Transfer, index, 1}
			if lockfile {
				fault.action = proc(f: ^Fixture) {replace_file(f.env.cwd, "", pid_name(".noko-lock.json.tmp-%d-0"))}
			} else {
				fault.action = proc(f: ^Fixture) {replace_file(in_store(f), ADMISSIONS_NAME, pid_name(".lib.json.tmp-%d-0"))}
			}
			d := drive(f, installation(f), 0, probe_of(&fault))
			expected := "package: writing the lockfile failed\n" if lockfile else "package: writing the admission receipt failed\n"
			testing.expect_value(t, d.err, expected)
			planted := join(f.env.cwd, pid_name(".noko-lock.json.tmp-%d-0")) if lockfile else store_file(f, pid_name(".pkg-admissions/.lib.json.tmp-%d-0"))
			testing.expect_value(t, text_of(planted), "foreign")
			testing.expect(t, text_of(join(f.env.cwd, LOCKFILE_NAME)) == lock && !pending(f))
			testing.expect(t, !exists(store_file(f, "lib")) && !exists(store_file(f, ".pkg-admissions/lib.json")))
		}
	}
}

receipt_limit_cases :: proc(t: ^testing.T) {
	unset: Work
	testing.expect_value(t, receipt_limit(&unset), DOCUMENT_LIMIT)
	f := installed(t)
	defer fixture_destroy(f)
	// A replay writes the same receipts again, so their sizes are known.
	largest := 0
	for name in ([]string{"app", "lib", "seed"}) {
		data, _ := read_path(store_file(f, strings.concatenate({".pkg-admissions/", name, ".json"})))
		testing.expect(t, len(data) > 0)
		largest = max(largest, len(data))
	}
	replay := Options{verb = .Ci}
	at_limit := drive(f, replay, 0, {}, largest)
	testing.expectf(t, at_limit.code == 0, "at the limit: %s", at_limit.err)
	before, database := snapshot(f), rows(f)
	fault: Fault
	over := drive(f, replay, 0, probe_of(&fault), largest - 1)
	testing.expect_value(t, over.err, "package: writing the admission receipt failed\n")
	testing.expect(t, over.code == 1 && fault.stages == 0 && fault.journals == 0)
	testing.expect(t, snapshot(f) == before && rows(f) == database)
}

// A user installation must not create or mask the project lockfile names.
checkout_reservation_cases :: proc(t: ^testing.T) {
	f := installed(t)
	defer fixture_destroy(f)
	rename_in(f.env.cwd, LOCKFILE_NAME, LEGACY_LOCKFILE_NAME)
	user := drive(f, {verb = .Install, scope = SCOPE_USER, target = "app", local_path = join(f.root, "registry")})
	testing.expectf(t, user.code == 0 && user.err == "", "user install: %s", user.err)
	legacy := text_of(join(f.env.cwd, LEGACY_LOCKFILE_NAME))
	before := snapshot(f)
	for destination in ([]string{LOCKFILE_NAME, "NOKO-LOCK.JSON", "Noko-Lock.json", LEGACY_LOCKFILE_NAME, "RIELA-LOCK.JSON"}) {
		d := drive(f, {verb = .Checkout, scope = SCOPE_USER, target = "lib", destination = destination, overwrite = true})
		testing.expectf(t, d.err == "package: unsafe checkout destination\n", "%s: %s", destination, d.err)
		testing.expect(t, snapshot(f) == before)
	}
	testing.expect_value(t, text_of(join(f.env.cwd, LEGACY_LOCKFILE_NAME)), legacy)
	ordinary := drive(f, {verb = .Checkout, scope = SCOPE_USER, target = "lib", destination = "lib-copy"})
	testing.expectf(t, ordinary.code == 0, "ordinary checkout: %s", ordinary.err)
	testing.expect(t, exists(join(f.env.cwd, "lib-copy/workflow.json")))
}

@(private = "file")
PARAMETERIZED :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","requires":[],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`

// Refuse one allocation at a time, with every later one allowed.
input_cases :: proc(t: ^testing.T) {
	f := fixture(t)
	defer fixture_destroy(f)
	put(t, f.env.cwd, "two.json", `{"b":"x=y=z","a":""}`)
	put(t, f.env.cwd, "one.json", `{"p":"a=b é"}`)
	paths, _ := scope_paths(f.env, SCOPE_PROJECT)
	run_store := join(f.env.cwd, RUN_STORE_DIRECTORY)
	scratch: vmem.Arena
	testing.expect(t, vmem.arena_init_growing(&scratch) == nil)
	defer vmem.arena_destroy(&scratch)

	reached := false
	for k in 1 ..< LIMIT {
		vmem.arena_free_all(&scratch)
		w := Work{env = f.env}
		w.strict = {backing = vmem.arena_allocator(&scratch), refuse_at = k}
		context.allocator = strict_allocator(&w.strict)
		context.temp_allocator = context.allocator
		params, problem := read_inputs(&w, "two.json")
		if w.strict.calls >= k {
			testing.expectf(t, problem != "" && params == nil, "allocation %d returned inputs", k)
			continue
		}
		testing.expect_value(t, problem, "")
		testing.expect_value(t, len(params), 2)
		if len(params) == 2 {
			testing.expect(t, params[0] == Param{"a", "", "a="})
			testing.expect(t, params[1] == Param{"b", "x=y=z", "b=x=y=z"})
		}
		reached = true
		break
	}
	testing.expect(t, reached)

	o := Options{verb = .Run, input = "one.json"}
	source := transmute([]u8)string(PARAMETERIZED)
	reached = false
	for k in 1 ..< LIMIT {
		vmem.arena_free_all(&scratch)
		w := Work{env = f.env}
		w.strict = {backing = vmem.arena_allocator(&scratch), refuse_at = k}
		context.allocator = strict_allocator(&w.strict)
		context.temp_allocator = context.allocator
		prepared: Prepared
		_, problem := prepare_run(&w, o, paths, source, "", &prepared)
		testing.expectf(t, !exists(run_store), "allocation %d created the run store", k)
		if w.strict.calls >= k {
			testing.expectf(t, problem != "", "allocation %d was admitted", k)
			continue
		}
		testing.expect_value(t, problem, "")
		reached = true
		break
	}
	testing.expect(t, reached)
	// The whole command stops at the refusal, before the store and the host.
	vmem.arena_free_all(&scratch)
	w := Work{env = f.env}
	w.strict = {backing = vmem.arena_allocator(&scratch), refuse_at = 1}
	context.allocator = strict_allocator(&w.strict)
	context.temp_allocator = context.allocator
	code, problem := start(&w, o, paths, source, "")
	testing.expect(t, code == 1 && problem != "" && !exists(run_store))
}
