#+test
package main

import "core:mem"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import lg "../../launchgate"
import runhost "../../runhost"

CATALOG_LAUNCH_TEST_KEY :: "01000000000000000000000000000000/demo/1"

@(test)
execute_rejects_catalog_selector :: proc(t: ^testing.T) {
	execute: [13]string
	copy(execute[:], {"--execute-workflow", "7", "--workflow-name", "demo", "--workflow-id", "demo",
		"--store", "/p/store", "--once", "/p/source.json"})
	_, _, file_ok := execute_serve_parse(execute[:10])
	testing.expect(t, file_ok)
	launch: [9]string
	copy(launch[:], {"--launch", "7", "--store", "/p/store", "--once"})
	rows := [][]string{
		{"--read", "--source", "--catalog-snapshot", CATALOG_LAUNCH_TEST_KEY},
		{"--catalog-snapshot", CATALOG_LAUNCH_TEST_KEY},
		{"--read", "--catalog-snapshot", CATALOG_LAUNCH_TEST_KEY},
		{"--source", "--catalog-snapshot", CATALOG_LAUNCH_TEST_KEY},
	}
	for rest, i in rows {
		n := copy(execute[9:], rest)
		_, _, ok := execute_serve_parse(execute[:9+n])
		testing.expect(t, !ok)
		copy(launch[5:], rest)
		_, _, ok = launch_serve_parse(launch[:5+n])
		testing.expect(t, !ok)
		options, _, accepted := launch_options_parse(launch[:5+n])
		testing.expect_value(t, accepted, i == 0)
		if accepted { testing.expect(t, options.catalog_mode && options.read && options.source && options.req.has_snapshot) }
	}
}

@(test)
catalog_launch_requires_recognized_principal_and_both_rights :: proc(t: ^testing.T) {
	server: Launch_Server
	c := &server.catalog
	c.principal = launch_principal(&server)
	c.read, c.source, c.launch = true, true, true
	foreign_principal: u8
	testing.expect(t, launch_catalog_caller(c, &foreign_principal) == {})
	testing.expect(t, launch_catalog_caller(c, nil) == {})
	caller := launch_catalog_caller(c, c.principal)
	testing.expect_value(t, caller, catalog.Caller{principal = "local", read = true, source = true})
	selected: runhost.Catalog_Selected
	c.dispatch_principal = c.principal
	c.source = false
	testing.expect_value(t, launch_catalog_begin(c, &selected), runhost.Catalog_Status.Unauthorized)
	c.source, c.read = true, false
	testing.expect_value(t, launch_catalog_begin(c, &selected), runhost.Catalog_Status.Unauthorized)
	c.read, c.launch = true, false
	testing.expect_value(t, launch_catalog_begin(c, &selected), runhost.Catalog_Status.Unauthorized)
	testing.expect(t, !c.run.opened && c.run.owner.db == nil)
}

@(test)
catalog_launch_input_backing_is_committed :: proc(t: ^testing.T) {
	f: Selection_Fixture
	if !open_selection_fixture(t, &f) { return }
	defer _ = posix.close(posix.FD(f.fd))
	path_buf: [CATALOG_PATH_BUF]u8
	path, found := catalog_run_fd_path(f.fd, &path_buf)
	if !testing.expect(t, found) { return }
	value := [3]u8{'o', 'n', 'e'}
	req, status := runhost.parse_request("run", {"--store", path, "--run-id", "7",
		"--catalog-snapshot", CATALOG_LAUNCH_TEST_KEY, "--param", "text=one"})
	if !testing.expect(t, status == .Ok) { return }
	req.inputs.pairs[0].value = string(value[:])
	intent: runhost.Catalog_Launch_Intent
	if !testing.expect(t, runhost.catalog_launch_prepare(&intent, req)) { return }
	testing.expect(t, runhost.catalog_launch_unchanged(&intent))
	value[0] = 'd'
	testing.expect(t, !runhost.catalog_launch_unchanged(&intent))
	value[0] = 'o'
	testing.expect(t, runhost.catalog_launch_unchanged(&intent))
	intent.req.inputs.pairs[0].name = "other"
	testing.expect(t, !runhost.catalog_launch_unchanged(&intent))
}

@(private = "file")
Launch_Test_Alloc :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
launch_test_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Launch_Test_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail_at { return nil, .Out_Of_Memory }
	}
	return state.backing.procedure(state.backing.data, mode, size, align, old, old_size, loc)
}

@(test)
catalog_launch_selection_requires_expected_digest_pair :: proc(t: ^testing.T) {
	f: Selection_Fixture
	if !open_selection_fixture(t, &f) { return }
	defer _ = posix.close(posix.FD(f.fd))
	key := catalog.Snapshot{authority = f.authority, id = "demo", sequence = 1}
	caller := catalog.Caller{principal = "operator", read = true, source = true}
	state := Catalog_Run_State{root = f.root, expected = key}
	sel: runhost.Catalog_Selected
	pair := catalog.Digest_Pair{}
	testing.expect_value(t, catalog_run_begin_as(&state, &sel, caller, pair, nil, nil, context.allocator), runhost.Catalog_Status.Conflict)
	testing.expect(t, !state.opened && !state.retained)
	testing.expect_value(t, catalog_run_begin_as(&state, &sel, caller, nil, nil, nil, context.allocator), runhost.Catalog_Status.Ok)
	pair = {sel.revision, sel.instance}
	testing.expect(t, catalog_run_release(&state))
	testing.expect_value(t, state.caller, caller)

	state = {root = f.root, expected = key}
	alloc := Launch_Test_Alloc{backing = context.allocator}
	a := mem.Allocator{procedure = launch_test_alloc, data = &alloc}
	testing.expect_value(t, catalog_run_begin_as(&state, &sel, caller, pair, nil, nil, a), runhost.Catalog_Status.Ok)
	testing.expect(t, catalog_run_release(&state))
	n := alloc.calls
	testing.expect(t, n > 0)
	for attempt in 1 ..= n {
		state = {root = f.root, expected = key}
		alloc.calls, alloc.fail_at = 0, attempt
		status := catalog_run_begin_as(&state, &sel, caller, pair, nil, nil, a)
		if state.opened { _ = catalog_run_release(&state) }
		testing.expect(t, !state.opened && !state.retained && state.owner.db == nil)
		testing.expect(t, status != .Ok, "allocation failure must refuse selection")
	}
}

@(test)
catalog_launch_retained_owner_keeps_roots :: proc(t: ^testing.T) {
	f: Selection_Fixture
	if !open_selection_fixture(t, &f) { return }
	s := Catalog_Launch_Server{root_live = true}
	s.run.root = f.root
	defer if s.root_live { _ = launch_catalog_close(&s) }
	owner, err := catalog.open_retention_reader(f.root)
	if !testing.expect_value(t, err, catalog.Error.None) { return }
	s.run.owner = owner
	retain := proc(o: ^catalog.Owner) -> (catalog.Close_State, catalog.Error) {
		return .Retained, .Busy
	}
	testing.expect(t, !catalog_run_close_owner(&s.run, retain))
	info: posix.stat_t
	testing.expect(t, s.root_live && s.run.retained && s.run.owner.quarantined && posix.fstat(posix.FD(f.fd), &info) == .OK)
	// The retained owner gets a checked close, followed by one directory close.
	testing.expect(t, !launch_catalog_close(&s), "the original cleanup failure persists")
	testing.expect(t, !s.root_live && !s.run.retained && s.run.owner.db == nil)
	testing.expect(t, posix.fstat(posix.FD(f.fd), &info) != .OK)
	testing.expect(t, !launch_catalog_close(&s), "the consumed descriptors are never retried")
}

@(private = "file")
Launch_Expiry_Fixture :: struct {
	selected: runhost.Catalog_Selected,
	begins, observations, revalidations, releases: int,
}

@(test)
catalog_launch_expiry_at_final_hook :: proc(t: ^testing.T) {
	f: Selection_Fixture
	if !open_selection_fixture(t, &f) { return }
	defer _ = posix.close(posix.FD(f.fd))
	buf: [CATALOG_PATH_BUF]u8
	path, found := catalog_run_fd_path(f.fd, &buf)
	if !testing.expect(t, found) { return }
	req, e := runhost.parse_request("run", {"--store", path, "--run-id", "7", "--catalog-snapshot", CATALOG_LAUNCH_TEST_KEY})
	if !testing.expect(t, e == .Ok) { return }
	req.snapshot.authority = f.authority
	intent: runhost.Catalog_Launch_Intent
	if !testing.expect(t, runhost.catalog_launch_prepare(&intent, req)) { return }
	run := Catalog_Run_State{root = f.root, expected = {authority = f.authority, id = "demo", sequence = 1}}
	selected: runhost.Catalog_Selected
	if !testing.expect(t, catalog_run_begin(&run, &selected) == .Ok) { return }
	before := intent
	alloc := Launch_Test_Alloc{backing = context.allocator}
	a := mem.Allocator{procedure = launch_test_alloc, data = &alloc}
	admitted := runhost.catalog_launch_admit(&intent, selected, a)
	acquisitions := alloc.calls
	testing.expect(t, acquisitions > 0)
	for attempt in 1 ..= acquisitions {
		probe := before
		alloc.calls, alloc.fail_at = 0, attempt
		testing.expect(t, !runhost.catalog_launch_admit(&probe, selected, a) && !probe.admitted)
	}
	fixture := Launch_Expiry_Fixture{selected = {
		coord = req.snapshot, source = transmute([]u8)string(SELECTION_SOURCE),
		revision = selected.revision, instance = selected.instance,
	}}
	selected = {}
	released := catalog_run_release(&run)
	if !testing.expect(t, admitted && released) { return }
	host := runhost.Catalog_Host{
		ctx = &fixture,
		begin = proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
			c := (^Launch_Expiry_Fixture)(ctx)
			c.begins += 1
			out^ = c.selected
			return .Ok
		},
		revalidate = proc(ctx: rawptr) -> runhost.Catalog_Status {
			(^Launch_Expiry_Fixture)(ctx).revalidations += 1
			return .Io
		},
		release = proc(ctx: rawptr) -> bool {
			(^Launch_Expiry_Fixture)(ctx).releases += 1
			return true
		},
	}
	gate: lg.Gate
	_ = lg.lg_prepare(&gate, true)
	_ = lg.lg_publish(&gate, true)
	_ = lg.lg_begin(&gate)
	_ = lg.lg_identify(&gate, true)
	_ = lg.lg_admit(&gate, true)
	live := proc(ctx: rawptr) -> bool { return (^Launch_Expiry_Fixture)(ctx).observations == 0 }
	observe := proc(ctx: rawptr) -> lg.Catalog_Facts {
		(^Launch_Expiry_Fixture)(ctx).observations += 1
		return {true, true, true, true, true, true, true, true, true}
	}
	report := runhost.catalog_launch_execute(&intent, &host, &gate, live, &fixture, observe, &fixture, context.allocator)
	testing.expect(t, !report.ok && !report.committed && !report.started && gate.phase == .Invalidated)
	testing.expect(t, fixture.begins == 1 && fixture.observations == 1 && fixture.revalidations == 0 && fixture.releases == 1)
	st: posix.stat_t
	for leaf in ([]cstring{"h-0000000000000007", "0000000000000007"}) {
		testing.expect(t, posix.fstatat(posix.FD(f.fd), leaf, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT)
	}
}

@(test)
catalog_desktop_guard_is_checked_again_under_the_held_selection :: proc(t: ^testing.T) {
	f: Selection_Fixture
	if !open_selection_fixture(t, &f) {return}
	defer _ = posix.close(posix.FD(f.fd))
	key := catalog.Snapshot{authority = f.authority, id = "demo", sequence = 1}
	caller := catalog.Caller{principal = "local", read = true, source = true}
	run := Catalog_Run_State{root = f.root, expected = key}
	selected: runhost.Catalog_Selected
	live := true
	bound := proc(user: rawptr) -> bool {return (^bool)(user)^}
	if !testing.expect_value(t, catalog_run_begin_as(&run, &selected, caller, nil, bound, &live, context.allocator), runhost.Catalog_Status.Ok) {return}
	defer _ = catalog_run_release(&run)
	testing.expect_value(t, catalog_run_revalidate(&run), runhost.Catalog_Status.Ok)
	live = false
	testing.expect_value(t, catalog_run_revalidate(&run), runhost.Catalog_Status.Conflict)
}
