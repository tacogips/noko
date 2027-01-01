#+test
#+build darwin
package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import catalog "../../catalog"
import pkgcli "../../pkgcli"
import workflowcli "../../workflowcli"

@(test)
workflow_cli_claims_only_the_direct_verbs :: proc(t: ^testing.T) {
	for args in ([][]string{{"list"}, {"show", "demo"}, {"update", "demo", "-"}, {"delete", "demo"}}) {
		testing.expect(t, workflowcli.claims(args))
		testing.expect(t, !lifecycle_selected(args))
	}
	for args in ([][]string{{}, {"restore", "demo"}, {"catalog", "list"}, {"definition", "show"}, {"run"}, {"activate"}, {"versions"}}) {
		testing.expect(t, !workflowcli.claims(args))
	}
}

@(test)
workflow_cli_grants_only_the_needed_rights :: proc(t: ^testing.T) {
	listed := workflow_cli_caller({verb = .List})
	testing.expect(t, listed.read && !listed.source && !listed.author && !listed.delete)
	searched := workflow_cli_caller({verb = .List, has_description = true})
	testing.expect(t, searched.read && searched.source && !searched.author && !searched.delete)
	shown := workflow_cli_caller({verb = .Show})
	testing.expect(t, shown.read && shown.source && !shown.author && !shown.delete)
	updated := workflow_cli_caller({verb = .Update})
	testing.expect(t, updated.read && updated.source && updated.author && !updated.delete)
	deleted := workflow_cli_caller({verb = .Delete})
	testing.expect(t, deleted.read && !deleted.source && !deleted.author && deleted.delete)
}

@(test)
workflow_cli_input_is_bounded :: proc(t: ^testing.T) {
	for size in ([]int{0, 4, 5}) {
		fds: [2]posix.FD
		if posix.pipe(&fds) != .OK {
			testing.expect(t, false)
			return
		}
		text := "abcde"
		if size > 0 {
			testing.expect(t, int(posix.write(fds[1], raw_data(text), uint(size))) == size)
		}
		_ = posix.close(fds[1])
		data, ok := workflow_cli_read_bounded(fds[0], 4, context.temp_allocator)
		_ = posix.close(fds[0])
		testing.expect_value(t, ok, size <= 4)
		if ok {
			testing.expect_value(t, string(data), text[:size])
		}
	}
	for path in ([]string{"", "../absent", "absent-workflow-input", "/dev/null"}) {
		_, ok := workflow_cli_load(path, context.temp_allocator)
		testing.expect(t, !ok)
	}
}

@(test)
workflow_cli_maps_errors_to_distinct_refusals :: proc(t: ^testing.T) {
	testing.expect_value(t, workflow_cli_storage_refusal(.Missing), workflowcli.Refusal.Missing)
	testing.expect_value(t, workflow_cli_storage_refusal(.Reserved), workflowcli.Refusal.Ownership)
	testing.expect_value(t, workflow_cli_storage_refusal(.Conflict), workflowcli.Refusal.Stale_Revision)
	testing.expect_value(t, workflow_cli_storage_refusal(catalog.Error.Corrupt), workflowcli.Refusal.None)
	ownership := workflow_cli_refusal_message(.Ownership, "demo", "", context.temp_allocator)
	testing.expect_value(t, ownership, "ownership conflict: workflow 'demo' is not user-owned")
	mismatch := workflow_cli_refusal_message(.Id_Mismatch, "demo", "other", context.temp_allocator)
	testing.expect_value(t, mismatch, "replacement workflow id 'other' does not match target 'demo'")
	testing.expect(t, strings.contains(workflow_cli_refusal_message(.Missing, "demo", "", context.temp_allocator), "'demo'"))
	workflow_mutation_replies(t)
}

@(private = "file")
MUTATION_SOURCE_PREFIX :: `{"format":"noko-local-v1","id":"Demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`
@(private = "file")
MUTATION_SOURCE_SUFFIX :: `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
MUTATION_BEFORE :: MUTATION_SOURCE_PREFIX + "first" + MUTATION_SOURCE_SUFFIX
@(private = "file")
MUTATION_AFTER :: MUTATION_SOURCE_PREFIX + "second" + MUTATION_SOURCE_SUFFIX
@(private = "file")
MUTATION_BEFORE_DIGEST :: "bc962e2739fdbd7f202757a511b95665fdd21dc72fb456914e821352978fecf2"
@(private = "file")
MUTATION_AFTER_DIGEST :: "ca34b0a9ba8537c46bbc8c03eb57f94b611b751d444164791b2c7909e77a3c9d"
@(private = "file")
MUTATION_UPDATE_COMMITTED :: "workflow update committed but reply unavailable. Check noko workflow show before retrying.\n"
@(private = "file")
MUTATION_DELETE_COMMITTED :: "workflow delete committed but reply unavailable. Check noko workflow list before retrying.\n"

@(private = "file")
Mutation_Fixture :: struct {
	dir, config, store, home, project, package_db: string,
}

@(private = "file")
mutation_fixture :: proc(t: ^testing.T) -> (Mutation_Fixture, bool) {
	temporary := posix.getenv("TMPDIR")
	if !testing.expect(t, temporary != nil) {return {}, false}
	base, resolved := package_real_path(string(temporary))
	if !testing.expect(t, resolved) {return {}, false}
	defer delete(base)
	pattern, err := strings.clone_to_cstring(fmt.tprintf("%s/workflow-mutation.XXXXXX", base), context.temp_allocator)
	if !testing.expect(t, err == nil && posix.mkdtemp(([^]u8)(pattern)) != nil) {return {}, false}
	dir := string(pattern)
	f := Mutation_Fixture{
		dir = dir, config = fmt.tprintf("%s/config", dir), store = fmt.tprintf("%s/store", dir),
		home = fmt.tprintf("%s/home", dir), project = fmt.tprintf("%s/project", dir),
		package_db = fmt.tprintf("%s/packages.sqlite", dir),
	}
	for area in ([]string{f.config, f.store, f.home, f.project}) {
		if !testing.expect(t, os.make_directory(area, os.perm_number(0o700)) == nil) {return f, false}
	}
	for file in ([]struct{name, source: string}{
		{"replacement.json", MUTATION_AFTER},
		{"other.json", `{"id":"other","nodes":[]}`},
		{"example.json", `{"id":"example","nodes":[]}`},
	}) {
		path := fmt.tprintf("%s/%s", f.project, file.name)
		if !testing.expect(t, os.write_entire_file(path, file.source, os.perm_number(0o600)) == nil) {return f, false}
	}
	return f, true
}

// Use fresh, verified directory descriptors for both the fixture and the
// command's explicit FD configuration. The parent keeps no open SQLite owner
// across the fork.
@(private = "file")
mutation_root :: proc(t: ^testing.T, f: Mutation_Fixture) -> (catalog.Verified_Root, bool) {
	config := posix.open(fmt.ctprintf("%s", f.config), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, config >= 3) {
		if config >= 0 {_ = posix.close(config)}
		return {}, false
	}
	store := posix.open(fmt.ctprintf("%s", f.store), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	cs, ds: posix.stat_t
	if !testing.expect(t, store >= 3 && posix.fstat(config, &cs) == .OK && posix.fstat(store, &ds) == .OK) {
		_ = posix.close(config)
		if store >= 0 {_ = posix.close(store)}
		return {}, false
	}
	return {
		config_fd = i32(config), config_device = u64(cs.st_dev), config_inode = u64(cs.st_ino),
		store_fd = i32(store), device = u64(ds.st_dev), inode = u64(ds.st_ino),
	}, true
}

@(private = "file")
mutation_seed :: proc(t: ^testing.T, f: Mutation_Fixture, inactive, claimed: bool) -> bool {
	root, found := mutation_root(t, f)
	if !found {return false}
	defer testing.expect(t, catalog_close_root_checked(root))
	owner, opened := catalog.open(root, .Init, context.allocator)
	if !testing.expect_value(t, opened, catalog.Error.None) {return false}
	items := [1]catalog.Change_Item{{id = "Demo", bytes = transmute([]u8)string(MUTATION_BEFORE)}}
	receipt, applied := catalog.apply(&owner, {principal = "local", author = true}, catalog.Request_ID{0 = 1},
		{intent = .Import, items = items[:], reason = "fixture seed"}, context.allocator)
	catalog.release_receipt(&receipt)
	ok := testing.expect_value(t, applied, catalog.Error.None)
	if ok && inactive {
		result, change := catalog.set_activation(&owner, {principal = "local", deactivate = true}, {id = "Demo"}, context.allocator)
		ok = testing.expect(t, change == .None && result.changed && !result.active && result.key.sequence == 1)
	}
	if ok && claimed {
		ok = testing.expect_value(t, inboxproof_sql_exec(owner.db, "UPDATE heads SET claim=1 WHERE id='Demo'", nil, nil, nil), i32(0))
	}
	closed, close_err := catalog.close_checked(&owner)
	if closed == .Retained {_ = catalog.close(&owner)}
	return testing.expect(t, closed == .Closed && close_err == .None) && ok
}

@(private = "file")
Mutation_Reply_Probe :: struct {
	backing: mem.Allocator,
	fail_at, seen: int,
	refused: bool,
}

@(private = "file")
mutation_reply_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	probe := (^Mutation_Reply_Probe)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		probe.seen += 1
		if probe.seen == probe.fail_at {
			probe.refused = true
			return nil, .Out_Of_Memory
		}
	}
	return probe.backing.procedure(probe.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
Mutation_Child_Mode :: enum {Workflow, Package_Init, Package_Install}

@(private = "file")
mutation_child :: proc(f: Mutation_Fixture, root: catalog.Verified_Root, args: []string, mode: Mutation_Child_Mode, fail_at: int, report: posix.FD) -> int {
	// All changes are confined to the child. Use a private arena for test and
	// package setup allocations, and a different arena for injected replies.
	context = runtime.default_context()
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return 120}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	os.clear_env()
	for pair in ([]struct{key, value: string}{
		{"HOME", f.home}, {"TMPDIR", f.dir}, {"TMP", f.dir}, {"TEMP", f.dir},
		{"NOKO_CATALOG_CONFIG_FD", fmt.tprintf("%d", root.config_fd)},
		{"NOKO_CATALOG_STORE_FD", fmt.tprintf("%d", root.store_fd)},
		{"NOKO_DB_PATH", f.package_db},
	}) {
		if os.set_env(pair.key, pair.value) != nil {return 121}
	}
	if posix.chdir(fmt.ctprintf("%s", f.project)) != .OK {return 122}
	reply: virtual.Arena
	if virtual.arena_init_growing(&reply) != nil {return 123}
	defer virtual.arena_destroy(&reply)
	probe := Mutation_Reply_Probe{backing = virtual.arena_allocator(&reply), fail_at = fail_at}
	code: int
	switch mode {
	case .Workflow:
		code = workflow_cli_main_with_reply(args, mem.Allocator{mutation_reply_allocator, &probe})
	case .Package_Init:
		result := pkgcli.run(args, f.project, f.home)
		code = result.code
		pkgcli.outcome_destroy(&result)
	case .Package_Install:
		code = package_store_process(args, {})
	}
	if probe.seen > 255 {return 124}
	bytes := [2]u8{u8(probe.seen), u8(int(probe.refused))}
	for {
		// Two bytes are within PIPE_BUF. A successful write is atomic.
		n := posix.write(report, raw_data(bytes[:]), c.size_t(len(bytes)))
		if n == len(bytes) {return code}
		if n >= 0 || posix.errno() != .EINTR {return 125}
	}
}

// Stop and reap even when the command blocks on excess pipe output. Capture
// uses nonblocking descriptors so unrelated inherited writers cannot hang it.
@(private = "file")
mutation_wait :: proc(pid: posix.pid_t) -> (c.int, bool) {
	status: c.int
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		got := posix.waitpid(pid, &status, {.NOHANG})
		if got == pid {return status, true}
		if got < 0 && posix.errno() == .ECHILD {return status, false}
		time.sleep(5 * time.Millisecond)
	}
	for {
		killed := posix.kill(pid, .SIGKILL)
		got := posix.waitpid(pid, &status, {} if killed == .OK else {.NOHANG})
		if got == pid || (got < 0 && posix.errno() == .ECHILD) {return status, false}
		if killed != .OK {time.sleep(5 * time.Millisecond)}
	}
}

@(private = "file")
mutation_drain :: proc(fd: posix.FD, buffer: []u8) -> (string, bool) {
	if fd < 0 {return "", true}
	used := 0
	start := time.tick_now()
	for used < len(buffer) && time.tick_since(start) < time.Second {
		remaining := len(buffer) - used
		n := posix.read(fd, raw_data(buffer[used:]), uint(remaining))
		if n == 0 {return string(buffer[:used]), true}
		if n < 0 {
			err := posix.errno()
			// The child and the parent's write end are already gone.
			if err == .EAGAIN {return string(buffer[:used]), true}
			if err == .EINTR {continue}
			return "", false
		}
		used += int(n)
	}
	return "", false
}

@(private = "file")
Mutation_Capture :: struct {
	out, err: [2049]u8,
	out_size, err_size, code, seen: int,
	refused: bool,
}

@(private = "file")
mutation_run :: proc(t: ^testing.T, f: Mutation_Fixture, args: []string, fail_at: int, closed_stdout := false, mode := Mutation_Child_Mode.Workflow) -> (capture: Mutation_Capture, ok: bool) {
	root, rooted := mutation_root(t, f)
	if !rooted {return}
	defer testing.expect(t, catalog_close_root_checked(root))
	pipes := [3][2]posix.FD{{-1, -1}, {-1, -1}, {-1, -1}}
	defer for pair in pipes {
		for fd in pair {if fd >= 0 {testing.expect(t, posix.close(fd) == .OK)}}
	}
	for &pair in pipes {
		if !testing.expect(t, posix.pipe(&pair) == .OK && pair[0] >= 3 && pair[1] >= 3) {return}
		if !testing.expect(t, posix.fcntl(pair[0], .SETFL, c.int(posix.O_NONBLOCK)) == 0) {return}
	}
	pid := posix.fork()
	if !testing.expect(t, pid >= 0) {return}
	if pid == 0 {
		for pair in pipes {
			if pair[0] >= 0 && posix.close(pair[0]) != .OK {posix._exit(126)}
		}
		input := posix.open("/dev/null", {.CLOEXEC})
		if input < 3 || posix.dup2(input, 0) < 0 ||
		   posix.dup2(pipes[0][1], 1) < 0 || posix.dup2(pipes[1][1], 2) < 0 {posix._exit(126)}
		if closed_stdout {
			// No other process can inherit this read end. Stdout has a
			// writable descriptor but its first nonempty write gets EPIPE.
			broken: [2]posix.FD
			if posix.pipe(&broken) != .OK || posix.close(broken[0]) != .OK ||
			   posix.dup2(broken[1], 1) < 0 || posix.close(broken[1]) != .OK {posix._exit(126)}
		}
		for fd in ([3]posix.FD{input, pipes[0][1], pipes[1][1]}) {
			if posix.close(fd) != .OK {posix._exit(126)}
		}
		posix._exit(c.int(mutation_child(f, root, args, mode, fail_at, pipes[2][1])))
	}
	writers_closed := true
	for &pair in pipes {
		if posix.close(pair[1]) != .OK {writers_closed = false}
		pair[1] = -1
	}
	status, ended := mutation_wait(pid)
	if !testing.expectf(t, writers_closed && ended && posix.WIFEXITED(status), "%v ordinal %d child status %d", args, fail_at, status) {return}
	out, out_ok := mutation_drain(pipes[0][0], capture.out[:])
	err, err_ok := mutation_drain(pipes[1][0], capture.err[:])
	report: [3]u8
	counts, report_ok := mutation_drain(pipes[2][0], report[:])
	if !testing.expectf(t, out_ok && err_ok && report_ok && len(counts) == 2 && report[1] <= 1,
		"%v ordinal %d capture or child setup failed (exit %d, stdout %q, stderr %q)", args, fail_at, posix.WEXITSTATUS(status), out, err) {return}
	capture.out_size, capture.err_size = len(out), len(err)
	capture.code = int(posix.WEXITSTATUS(status))
	capture.seen, capture.refused = int(report[0]), report[1] == 1
	log.infof("workflow mutation child %v %v ordinal=%d closed_stdout=%v exit=%d allocations=%d refused=%v stdout_bytes=%d stderr_bytes=%d",
		mode, args, fail_at, closed_stdout, capture.code, capture.seen, capture.refused, capture.out_size, capture.err_size)
	return capture, true
}

@(private = "file")
Mutation_State :: enum {Seeded, Updated, Deleted}

@(private = "file")
mutation_expect_rows :: proc(t: ^testing.T, db: rawptr, query: cstring, count: i64, loc := #caller_location) {
	testing.expectf(t, inboxproof_sql_count_is(db, query, count), "durable query %s expected %d", query, count, loc = loc)
}

@(private = "file")
mutation_expect_source :: proc(t: ^testing.T, owner: ^catalog.Owner, sequence: i64, source, digest: string) {
	bytes, stored, err := catalog.definition_content(owner, {principal = "local", read = true, source = true}, "Demo", sequence, context.allocator)
	defer delete(bytes)
	buffer: [64]u8
	testing.expect(t, err == .None && string(bytes) == source && hex_digest(buffer[:], stored) == digest)
}

// Read the durable state with a freshly opened owner after every command.
// SQL checks the tombstone and receipt links, which list/show intentionally hide.
@(private = "file")
mutation_expect_durable :: proc(t: ^testing.T, f: Mutation_Fixture, state: Mutation_State, inactive, claimed: bool) {
	root, found := mutation_root(t, f)
	if !found {return}
	defer testing.expect(t, catalog_close_root_checked(root))
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if !testing.expect_value(t, opened, catalog.Error.None) {return}
	defer {
		closed, close_err := catalog.close_checked(&owner)
		if closed == .Retained {_ = catalog.close(&owner)}
		testing.expect(t, closed == .Closed && close_err == .None)
	}
	sequence: i64 = 1 if state == .Seeded else 2
	live := int(state != .Deleted)
	mutation_expect_rows(t, owner.db, "SELECT count(*) FROM heads", 1)
	mutation_expect_rows(t, owner.db, fmt.ctprintf(`SELECT count(*) FROM heads WHERE id='Demo' AND seq=%d AND ordinal=1 AND live=%d AND ownership=1 AND claim=%d`, sequence, live, int(claimed)), 1)
	if inactive {
		mutation_expect_rows(t, owner.db, "SELECT count(*) FROM heads WHERE id='Demo' AND active=0", 1)
	}
	mutation_expect_rows(t, owner.db, "SELECT high_water FROM meta WHERE singleton=1", sequence)
	mutation_expect_rows(t, owner.db, "SELECT count(*) FROM history", sequence)
	mutation_expect_rows(t, owner.db, "SELECT count(*) FROM receipts", sequence)
	mutation_expect_rows(t, owner.db, "SELECT count(*) FROM receipt_items", sequence)
	mutation_expect_rows(t, owner.db, "SELECT count(*) FROM content", 2 if state == .Updated else 1)
	mutation_expect_rows(t, owner.db, "SELECT count(*) FROM history WHERE id='Demo' AND seq=1 AND parent IS NULL AND kind=1 AND commit_id=1", 1)
	mutation_expect_rows(t, owner.db, `SELECT count(*) FROM receipts AS r JOIN receipt_items AS i USING(commit_id)
		WHERE r.commit_id=1 AND r.principal='local' AND r.reason='fixture seed' AND r.request=X'01000000000000000000000000000000' AND i.id='Demo' AND i.seq=1`, 1)
	mutation_expect_source(t, &owner, 1, MUTATION_BEFORE, MUTATION_BEFORE_DIGEST)
	if state != .Seeded {
		reason := "CLI workflow update" if state == .Updated else "CLI workflow delete"
		kind := int(catalog.Intent.Update if state == .Updated else catalog.Intent.Delete) + 1
		mutation_expect_rows(t, owner.db, fmt.ctprintf("SELECT count(*) FROM history WHERE id='Demo' AND seq=2 AND parent=1 AND kind=%d AND commit_id=2", kind), 1)
		mutation_expect_rows(t, owner.db, fmt.ctprintf(`SELECT count(*) FROM receipts AS r JOIN receipt_items AS i USING(commit_id)
			WHERE r.commit_id=2 AND r.principal='local' AND r.reason='%s' AND i.id='Demo' AND i.seq=2`, reason), 1)
	}
	if state == .Updated {
		mutation_expect_source(t, &owner, 2, MUTATION_AFTER, MUTATION_AFTER_DIGEST)
		mutation_expect_rows(t, owner.db, "SELECT count(*) FROM definition_events WHERE id='Demo' AND seq=2 AND prior_seq=1 AND version_seq=2 AND prior_revision=1 AND commit_id=2", 1)
		mutation_expect_rows(t, owner.db, "SELECT count(*) FROM definition_events", 1)
	} else {
		mutation_expect_rows(t, owner.db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='definition_events'", 0)
	}
}

@(private = "file")
mutation_db_image :: proc(t: ^testing.T, path: string, optional: bool) -> (string, bool) {
	info, stat_err := os.lstat(path, context.temp_allocator)
	if optional && stat_err == .Not_Exist {return "", true}
	defer if stat_err == nil {os.file_info_delete(info, context.temp_allocator)}
	if !testing.expectf(t, stat_err == nil && info.size > 0 && info.size <= 1024 * 1024, "private database %q size or stat error", path) {
		return "", false
	}
	bytes, read_err := os.read_entire_file(path, context.temp_allocator)
	if !testing.expect(t, read_err == nil && i64(len(bytes)) == info.size) {return "", false}
	return string(bytes), true
}

@(private = "file")
mutation_refused :: proc(t: ^testing.T, f: Mutation_Fixture, args: []string, diagnostic: string, code: int, state: Mutation_State, inactive, claimed: bool) {
	path := fmt.tprintf("%s/catalog.sqlite", f.store)
	before, have_before := mutation_db_image(t, path, false)
	package_before, have_package_before := mutation_db_image(t, f.package_db, true)
	got, ok := mutation_run(t, f, args, 1)
	if ok {
		testing.expectf(t, got.code == code && got.seen == 0 && !got.refused &&
			got.out_size == 0 && string(got.err[:got.err_size]) == diagnostic,
			"%v denial: exit %d allocations %d stdout %q stderr %q", args, got.code, got.seen, string(got.out[:got.out_size]), string(got.err[:got.err_size]))
	}
	after, have_after := mutation_db_image(t, path, false)
	package_after, have_package_after := mutation_db_image(t, f.package_db, true)
	testing.expectf(t, have_before && have_after && before == after, "%v changed catalog database bytes", args)
	testing.expectf(t, have_package_before && have_package_after && package_before == package_after, "%v changed package database bytes", args)
	mutation_expect_durable(t, f, state, inactive, claimed)
}

@(private = "file")
mutation_after_commit :: proc(t: ^testing.T, f: Mutation_Fixture, state: Mutation_State, inactive: bool) {
	if state == .Updated {
		mutation_refused(t, f, {"update", "Demo", "replacement.json", "--expected-revision", "1"},
			"definition revision conflict\n", 1, state, inactive, false)
		return
	}
	listed, ok := mutation_run(t, f, {"list"}, 1)
	if ok {
		testing.expect(t, listed.code == 0 && listed.out_size == 0 && listed.err_size == 0 && listed.seen == 0 && !listed.refused)
	}
	mutation_expect_durable(t, f, state, inactive, false)
	MISSING :: "unknown workflow 'Demo'\n"
	mutation_refused(t, f, {"show", "Demo"}, MISSING, 1, state, inactive, false)
	mutation_refused(t, f, {"delete", "Demo"}, MISSING, 1, state, inactive, false)
	mutation_refused(t, f, {"update", "Demo", "replacement.json"}, MISSING, 1, state, inactive, false)
}

@(private = "file")
mutation_sweep_attempt :: proc(t: ^testing.T, state: Mutation_State, json: bool, fail_at: int, closed_stdout := false) -> (clean, valid: bool) {
	f, setup := mutation_fixture(t)
	defer if f.dir != "" {testing.expect(t, os.remove_all(f.dir) == nil)}
	inactive := state == .Updated
	if !setup || !mutation_seed(t, f, inactive, false) {return false, false}
	mutation_expect_durable(t, f, .Seeded, inactive, false)
	args: []string
	want := "Demo\n"
	diagnostic: string
	output := "json" if json else "text"
	if state == .Updated {
		args = {"update", "Demo", "replacement.json", "--expected-revision", "1", "--output", output}
		diagnostic = MUTATION_UPDATE_COMMITTED
		if json {want = `{"active":false,"digest":"` + MUTATION_AFTER_DIGEST + `","id":"Demo","revision":2,"workflow_id":"Demo"}` + "\n"}
	} else {
		args = {"delete", "Demo", "--output", output}
		diagnostic = MUTATION_DELETE_COMMITTED
		if json {want = `{"deleted":true,"id":"Demo","workflow_id":"Demo"}` + "\n"}
	}
	got, ok := mutation_run(t, f, args, fail_at, closed_stdout)
	if !ok {return false, false}
	stdout, stderr := string(got.out[:got.out_size]), string(got.err[:got.err_size])
	if closed_stdout {
		valid = testing.expectf(t, got.code == 1 && stdout == "" && stderr == "" && got.seen > 0 && !got.refused,
			"%v closed stdout: exit %d allocations %d stdout %q stderr %q", args, got.code, got.seen, stdout, stderr)
	} else if got.refused {
		valid = testing.expectf(t, got.seen >= fail_at && got.code == 1 && stdout == "" && stderr == diagnostic,
			"%v refusal %d: exit %d allocations %d stdout %q stderr %q", args, fail_at, got.code, got.seen, stdout, stderr)
	} else {
		clean = true
		valid = testing.expectf(t, got.seen >= 2 && got.seen == fail_at - 1 && got.code == 0 && stdout == want && stderr == "",
			"%v clean ordinal %d: exit %d allocations %d stdout %q stderr %q", args, fail_at, got.code, got.seen, stdout, stderr)
	}
	mutation_expect_durable(t, f, state, inactive, false)
	mutation_after_commit(t, f, state, inactive)
	return clean, valid
}

@(private = "file")
mutation_prepublication_denials :: proc(t: ^testing.T) {
	f, setup := mutation_fixture(t)
	defer if f.dir != "" {testing.expect(t, os.remove_all(f.dir) == nil)}
	if !setup || !mutation_seed(t, f, false, false) {return}
	mutation_expect_durable(t, f, .Seeded, false, false)
	mutation_refused(t, f, {"update", "Demo", "replacement.json", "--expected-revision", "2"},
		"definition revision conflict\n", 1, .Seeded, false, false)
	mutation_refused(t, f, {"update", "Demo", "other.json"},
		"replacement workflow id 'other' does not match target 'Demo'\n", 1, .Seeded, false, false)
	mutation_refused(t, f, {"update", "other", "other.json"}, "unknown workflow 'other'\n", 1, .Seeded, false, false)
	mutation_refused(t, f, {"delete", "other"}, "unknown workflow 'other'\n", 1, .Seeded, false, false)
	mutation_refused(t, f, {"update", "Demo", "replacement.json", "--expected-revision", "0"},
		"--expected-revision must be >= 1\n", 2, .Seeded, false, false)

	// Local package init/install produces real verified workflow rows. Install
	// the same workflow ID from distinct packages in the project and user scopes.
	for scope in ([]string{"project", "user"}) {
		source := fmt.tprintf("%s/%s-package", f.dir, scope)
		initialized, init_ok := mutation_run(t, f, {"init", source}, 1, mode = .Package_Init)
		if !init_ok || !testing.expect_value(t, initialized.code, 0) {return}
		installed, install_ok := mutation_run(t, f, {"install", source, "--scope", scope}, 1, mode = .Package_Install)
		if !install_ok || !testing.expectf(t, installed.code == 0 && installed.err_size == 0,
			"%s local install exit %d stderr %q", scope, installed.code, string(installed.err[:installed.err_size])) {return}
		diagnostic := "ownership conflict: workflow 'example' is not user-owned\n" if scope == "project" else "ambiguous visible workflow ID\n"
		mutation_refused(t, f, {"update", "example", "example.json"}, diagnostic, 1, .Seeded, false, false)
		mutation_refused(t, f, {"delete", "example"}, diagnostic, 1, .Seeded, false, false)
	}

	claimed, claim_setup := mutation_fixture(t)
	defer if claimed.dir != "" {testing.expect(t, os.remove_all(claimed.dir) == nil)}
	if !claim_setup || !mutation_seed(t, claimed, false, true) {return}
	mutation_expect_durable(t, claimed, .Seeded, false, true)
	OWNERSHIP :: "ownership conflict: workflow 'Demo' is not user-owned\n"
	mutation_refused(t, claimed, {"update", "Demo", "replacement.json"}, OWNERSHIP, 1, .Seeded, false, true)
	mutation_refused(t, claimed, {"delete", "Demo"}, OWNERSHIP, 1, .Seeded, false, true)
}

@(private = "file")
workflow_mutation_replies :: proc(t: ^testing.T) {
	for state in ([]Mutation_State{.Updated, .Deleted}) {
		for json in ([]bool{false, true}) {
			reached_clean := false
			for fail_at in 1 ..= 64 {
				clean, valid := mutation_sweep_attempt(t, state, json, fail_at)
				if !valid {break}
				if clean {
					reached_clean = true
					break
				}
			}
			testing.expectf(t, reached_clean, "%v json=%v allocation sweep did not reach a clean run", state, json)
		}
		mutation_sweep_attempt(t, state, true, 0, closed_stdout = true)
	}
	mutation_prepublication_denials(t)
}
