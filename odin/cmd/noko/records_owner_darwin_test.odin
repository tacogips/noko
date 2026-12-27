#+test
#+build darwin
package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import client "../../records/client"
import service "../../records/client/service"
import owner "../../records/owner"

// These tests run real files in a private 0700 directory under the isolated
// TMPDIR of the test run, with real socket pairs and a real forked owner
// process. The forked child runs records_owner_main without exec, because the
// test executable is not the noko executable. The descriptor setup, the close of
// every unrelated descriptor and the handshake are the production code.
// Fixtures are synthetic. No user store, credential or network is touched.

// Set by tests to run the child in a forked copy without exec.
ro_inline: proc(args: []string) -> int
ro_test_wait_for_stop: bool

// Force the parent to close the peers and signal stop before the pump proceeds.
ro_test_await_stop :: proc(stop: ^service.Stop) -> bool {
	d := ro_deadline(3000)
	for intrinsics.atomic_load(&stop.flag) == 0 {
		if ro_left(d) <= 0 {
			return false
		}
		time.sleep(time.Millisecond)
	}
	return true
}

RO_ALL :: client.Permissions{.Get, .List, .Query, .Set, .Delete, .Page}

ro_test_shared := [1]string{"p1"}

ro_test_bindings :: proc() -> [2]client.Binding {
	return {
		{workflow = "wf-a", shared = ro_test_shared[:], allowed = RO_ALL},
		{workflow = "wf-ro", allowed = {.Get, .List, .Query}},
	}
}

ro_test_entry :: proc(args: []string) -> int {
	context.allocator = runtime.heap_allocator()
	return records_owner_main(args)
}

ro_test_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 {
		testing.fail_now(t, "TMPDIR is not set")
	}
	buf: [512]u8
	copy(buf[:len(buf) - 1], fmt.tprintf("%s/records-owner-cmd.XXXXXX", string(base)))
	if posix.mkdtemp(raw_data(buf[:])) == nil {
		testing.fail_now(t, "cannot create the private test directory")
	}
	resolved: [1100]u8
	if ro_realpath(cstring(raw_data(buf[:])), raw_data(resolved[:])) == nil {
		testing.fail_now(t, "cannot resolve the private test directory")
	}
	return strings.clone(string(cstring(raw_data(resolved[:]))), context.temp_allocator)
}

ro_test_drop :: proc(root: string) {
	for name in ([]string{owner.DB_NAME, owner.LOCK_NAME, owner.JOURNAL_NAME, owner.WAL_NAME, owner.SHM_NAME}) {
		posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", root, name), context.temp_allocator))
	}
	posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

ro_test_config :: proc(root: string, b: []client.Binding) -> Records_Owner_Config {
	return Records_Owner_Config{root = root, principal = "principal-1", bindings = b, create = true, wait_ms = 50, startup_ms = 5000, shutdown_ms = 5000}
}

@(test)
records_owner_config_round_trips_exactly :: proc(t: ^testing.T) {
	b := ro_test_bindings()
	body, ok := ro_encode_config("principal-1", "/private/store", b[:], true, 250, 0xfeedbeef, 0x0102030405060708)
	defer delete(body)
	testing.expect(t, ok)
	cfg, dok := ro_decode_config(body)
	defer ro_destroy_config(&cfg)
	testing.expect(t, dok)
	testing.expect_value(t, cfg.principal, "principal-1")
	testing.expect_value(t, cfg.root, "/private/store")
	testing.expect_value(t, cfg.wait_ms, 250)
	testing.expect_value(t, cfg.device, u32(0xfeedbeef))
	testing.expect_value(t, cfg.inode, u64(0x0102030405060708))
	testing.expect(t, cfg.create)
	testing.expect_value(t, len(cfg.bindings), 2)
	testing.expect_value(t, cfg.bindings[0].workflow, "wf-a")
	testing.expect_value(t, len(cfg.bindings[0].shared), 1)
	testing.expect_value(t, cfg.bindings[0].shared[0], "p1")
	testing.expect_value(t, cfg.bindings[0].allowed, RO_ALL)
	testing.expect_value(t, cfg.bindings[1].allowed, client.Permissions{.Get, .List, .Query})
}

@(test)
records_owner_config_decoder_refuses_every_bad_shape :: proc(t: ^testing.T) {
	b := ro_test_bindings()
	body, _ := ro_encode_config("p", "/private/store", b[:], false, 0, 1, 2)
	defer delete(body)
	// Every truncation fails and the full body passes.
	for cut in 0 ..< len(body) {
		cfg, ok := ro_decode_config(body[:cut])
		testing.expect(t, !ok)
		ro_destroy_config(&cfg)
	}
	grown := make([]u8, len(body) + 1)
	defer delete(grown)
	copy(grown, body)
	cfg, ok := ro_decode_config(grown)
	testing.expect(t, !ok)
	ro_destroy_config(&cfg)
	// Version and flags.
	patch_at := [?]int{0, 0, 1, 2}
	patch_to := [?]u8{2, 0, 2, 0xff}
	for at, i in patch_at {
		copy(grown, body)
		grown[at] = patch_to[i]
		cfg, ok = ro_decode_config(grown[:len(body)])
		testing.expect(t, !ok)
		ro_destroy_config(&cfg)
	}
	one := [1]client.Binding{{workflow = "wf", allowed = RO_ALL}}
	many: [65]client.Binding
	for &x in many {
		x = one[0]
	}
	long: [65]string
	for &s in long {
		s = "s"
	}
	bad := [?]struct {
		name:      string,
		principal: string,
		root:      string,
		bindings:  []client.Binding,
	} {
		{"empty principal", "", "/private/store", one[:]},
		{"bad utf8 principal", "\xff", "/private/store", one[:]},
		{"relative root", "p", "private/store", one[:]},
		{"dotdot root", "p", "/private/../store", one[:]},
		{"trailing slash root", "p", "/private/store/", one[:]},
		{"no channel", "p", "/private/store", {}},
		{"too many channels", "p", "/private/store", many[:]},
		{"empty workflow", "p", "/private/store", []client.Binding{{workflow = ""}}},
		{"bad utf8 workflow", "p", "/private/store", []client.Binding{{workflow = "\xc3\x28"}}},
		{"too many shared", "p", "/private/store", []client.Binding{{workflow = "wf", shared = long[:]}}},
		{"empty shared", "p", "/private/store", []client.Binding{{workflow = "wf", shared = []string{""}}}},
	}
	for each in bad {
		enc, eok := ro_encode_config(each.principal, each.root, each.bindings, false, 0, 1, 2)
		testing.expect(t, eok, each.name)
		cfg, ok = ro_decode_config(enc)
		testing.expect(t, !ok, each.name)
		ro_destroy_config(&cfg)
		delete(enc)
	}
	// A permission bit outside the six defined ones.
	bits := [1]client.Binding{{workflow = "wf"}}
	enc, _ := ro_encode_config("p", "/private/store", bits[:], false, 0, 1, 2)
	defer delete(enc)
	for i in 0 ..< len(enc) {
		if i + 1 < len(enc) && enc[i] == 'w' && enc[i + 1] == 'f' {
			enc[i + 2] = 0x40
			break
		}
	}
	cfg, ok = ro_decode_config(enc)
	testing.expect(t, !ok)
	ro_destroy_config(&cfg)
	// A wait beyond the bound.
	huge, _ := ro_encode_config("p", "/private/store", one[:], false, RO_MAX_MS + 1, 1, 2)
	defer delete(huge)
	cfg, ok = ro_decode_config(huge)
	testing.expect(t, !ok)
	ro_destroy_config(&cfg)
}

ro_test_fail_at := 0
ro_test_allocs := 0

// Passes every request to the heap and fails the allocation numbered fail_at.
ro_test_flaky :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		ro_test_allocs += 1
		if ro_test_allocs == ro_test_fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return runtime.heap_allocator_proc(data, mode, size, alignment, old, old_size, loc)
}

@(test)
records_owner_config_decoder_fails_cleanly_on_every_allocation_failure :: proc(t: ^testing.T) {
	b := ro_test_bindings()
	body, _ := ro_encode_config("p", "/private/store", b[:], false, 0, 1, 2)
	defer delete(body)
	flaky := mem.Allocator {
		procedure = ro_test_flaky,
	}
	// Two allocations decode this body, the table and one shared list.
	for fail in 1 ..= 2 {
		ro_test_fail_at, ro_test_allocs = fail, 0
		cfg, ok := ro_decode_config(body, flaky)
		testing.expect(t, !ok)
		testing.expect_value(t, len(cfg.bindings), 0)
	}
	ro_test_fail_at, ro_test_allocs = 0, 0
	cfg, ok := ro_decode_config(body, flaky)
	testing.expect(t, ok)
	ro_destroy_config(&cfg, flaky)
}

ro_test_open_fds: [8]bool

ro_test_probe :: proc(fd: int) -> bool {
	return fd < len(ro_test_open_fds) && ro_test_open_fds[fd]
}

@(test)
records_owner_descriptor_layout_is_exact :: proc(t: ^testing.T) {
	ro_test_open_fds = {}
	ro_test_open_fds[3], ro_test_open_fds[4], ro_test_open_fds[5], ro_test_open_fds[6] = true, true, true, true
	testing.expect(t, ro_layout_ok(2, 8, ro_test_probe))
	// A stray above the data range.
	ro_test_open_fds[7] = true
	testing.expect(t, !ro_layout_ok(2, 8, ro_test_probe))
	ro_test_open_fds[7] = false
	// A missing data descriptor, directory or control descriptor.
	for gone in 3 ..< 7 {
		ro_test_open_fds[gone] = false
		testing.expect(t, !ro_layout_ok(2, 8, ro_test_probe))
		ro_test_open_fds[gone] = true
	}
	// A channel count that does not match what is open.
	testing.expect(t, !ro_layout_ok(1, 8, ro_test_probe))
	testing.expect(t, !ro_layout_ok(3, 8, ro_test_probe))
	testing.expect(t, !ro_layout_ok(0, 8, ro_test_probe))
	testing.expect(t, !ro_layout_ok(owner.MAX_CHANNELS + 1, 1 << 20, ro_test_probe))
	testing.expect(t, !ro_layout_ok(2, 6, ro_test_probe))
}

@(test)
records_owner_directory_identity_is_checked :: proc(t: ^testing.T) {
	root := ro_test_root(t)
	defer ro_test_drop(root)
	rc := strings.clone_to_cstring(root, context.temp_allocator)
	fd := posix.open(rc, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	testing.expect(t, fd >= 0)
	defer posix.close(fd)
	st: posix.stat_t
	testing.expect_value(t, posix.fstat(fd, &st), posix.result.OK)
	device, inode := u32(st.st_dev), u64(st.st_ino)
	testing.expect(t, ro_verify_directory(fd, root, device, inode))
	// A wrong identity, a non plain root and a name that leads elsewhere.
	testing.expect(t, !ro_verify_directory(fd, root, device, inode + 1))
	testing.expect(t, !ro_verify_directory(fd, root, device + 1, inode))
	testing.expect(t, !ro_verify_directory(fd, fmt.tprintf("%s/.", root), device, inode))
	testing.expect(t, !ro_verify_directory(fd, fmt.tprintf("%s/", root), device, inode))
	testing.expect(t, !ro_verify_directory(fd, "relative", device, inode))
	// An alias leads to the same directory but is not the canonical root.
	alias := fmt.tprintf("%s.alias", root)
	ac := strings.clone_to_cstring(alias, context.temp_allocator)
	testing.expect_value(t, posix.symlink(rc, ac), posix.result.OK)
	testing.expect(t, !ro_verify_directory(fd, alias, device, inode))
	posix.unlink(ac)
	// Replacement. The name now leads to a different directory.
	moved := strings.clone_to_cstring(fmt.tprintf("%s.moved", root), context.temp_allocator)
	testing.expect_value(t, posix.rename(rc, moved), 0)
	testing.expect_value(t, posix.mkdir(rc, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)
	testing.expect(t, !ro_verify_directory(fd, root, device, inode))
	posix.rmdir(rc)
	posix.rename(moved, rc)
	testing.expect(t, ro_verify_directory(fd, root, device, inode))
	// Loose permissions are refused.
	testing.expect_value(t, posix.fchmod(fd, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}), posix.result.OK)
	testing.expect(t, !ro_verify_directory(fd, root, device, inode))
}

@(test)
records_owner_executable_must_be_plain_and_unwritable_by_others :: proc(t: ^testing.T) {
	testing.expect(t, ro_exe_ok("/bin/sh"))
	testing.expect(t, !ro_exe_ok(""))
	testing.expect(t, !ro_exe_ok("sh"))
	testing.expect(t, !ro_exe_ok("/bin/../bin/sh"))
	testing.expect(t, !ro_exe_ok("/nonexistent/noko"))
	testing.expect(t, !ro_exe_ok("/usr/bin"))
	path: [1100]u8
	testing.expect(t, len(records_owner_self_path(&path)) > 0)
}

@(test)
records_owner_arguments_are_exact :: proc(t: ^testing.T) {
	bad := [?][]string{{"x"}, {"--diag", "--diag"}, {"--diag", "x"}, {"-diag"}, {""}}
	for args in bad {
		testing.expect_value(t, records_owner_main(args), int(Records_Owner_Exit.Usage))
	}
}

ro_test_call :: proc(c: ^client.Client, req: client.Request) -> (client.Result, client.Status) {
	return client.call(c, req)
}

@(test)
records_owner_process_serves_bound_clients_and_persists :: proc(t: ^testing.T) {
	ro_inline = ro_test_entry
	defer ro_inline = nil
	root := ro_test_root(t)
	defer ro_test_drop(root)
	b := ro_test_bindings()
	h: Records_Owner
	testing.expect_value(t, records_owner_start(&h, ro_test_config(root, b[:])), Records_Owner_Error.None)
	testing.expect(t, records_owner_poll(&h))
	a, ast := records_owner_open_client(&h, 0, 5000)
	testing.expect_value(t, ast, client.Status.None)
	ro, rst := records_owner_open_client(&h, 1, 5000)
	testing.expect_value(t, rst, client.Status.None)
	// A channel is handed out once.
	_, again := records_owner_open_client(&h, 0)
	testing.expect_value(t, again, client.Status.Invalid)
	res, st := ro_test_call(a, client.Request{op = .Set, key = "k", value = "1", expected = 0})
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, res.revision, u64(1))
	testing.expect(t, res.applied)
	client.destroy_result(&res)
	// The reader sees the other workflow scope as a miss and may not write.
	res, st = ro_test_call(ro, client.Request{op = .Get, key = "k"})
	testing.expect_value(t, st, client.Status.None)
	testing.expect(t, !res.exists)
	client.destroy_result(&res)
	_, st = ro_test_call(ro, client.Request{op = .Set, key = "k", value = "2", expected = 0})
	testing.expect_value(t, st, client.Status.Denied)
	// A scope that was not granted never leaves the client.
	_, st = ro_test_call(a, client.Request{op = .Get, key = "k", scope = "other"})
	testing.expect_value(t, st, client.Status.Denied)
	client.close(a)
	client.close(ro)
	stopped := records_owner_stop(&h)
	testing.expect_value(t, stopped.code, 0)
	testing.expect(t, stopped.reaped && !stopped.killed && !stopped.signaled)
	testing.expect(t, !records_owner_poll(&h))
	// A second stop is the same answer. The child was reaped exactly once.
	testing.expect_value(t, records_owner_stop(&h), stopped)
	status: i32
	testing.expect(t, ro_waitpid(i32(h.pid), &status, 0) < 0)

	// Reopen. The acknowledged change survived and the fence advances.
	h2: Records_Owner
	cfg := ro_test_config(root, b[:])
	cfg.create = false
	testing.expect_value(t, records_owner_start(&h2, cfg), Records_Owner_Error.None)
	a2, a2st := records_owner_open_client(&h2, 0, 5000)
	testing.expect_value(t, a2st, client.Status.None)
	res, st = ro_test_call(a2, client.Request{op = .Get, key = "k"})
	testing.expect_value(t, st, client.Status.None)
	testing.expect(t, res.live)
	testing.expect_value(t, res.entry.value, "1")
	testing.expect_value(t, res.revision, u64(1))
	client.destroy_result(&res)
	res, st = ro_test_call(a2, client.Request{op = .Set, key = "k", value = "3", expected = 0})
	testing.expect_value(t, st, client.Status.Conflict)
	testing.expect_value(t, res.revision, u64(1))
	client.destroy_result(&res)
	client.close(a2)
	testing.expect_value(t, records_owner_stop(&h2).code, 0)
	ro_test_immediate_stop(t)
}

@(private = "file")
ro_test_immediate_stop :: proc(t: ^testing.T) {
	root := ro_test_root(t)
	defer ro_test_drop(root)
	base := ro_test_bindings()
	bindings := [3]client.Binding{base[0], base[1], {workflow = "wf-extra", allowed = RO_ALL}}
	cfg := ro_test_config(root, bindings[:])
	h: Records_Owner
	previous := ro_test_wait_for_stop
	ro_test_wait_for_stop = true
	defer ro_test_wait_for_stop = previous
	start := records_owner_start(&h, cfg)
	ro_test_wait_for_stop = previous
	testing.expect_value(t, start, Records_Owner_Error.None)
	if start != .None {
		return
	}
	clients: [len(bindings)]^client.Client
	for &c, i in clients {
		opened, st := records_owner_open_client(&h, i, 5000)
		testing.expect_value(t, st, client.Status.None)
		c = opened
	}
	for c in clients {
		client.close(c)
	}
	stopped := records_owner_stop(&h)
	testing.expect_value(t, stopped.code, 0)
	testing.expect(t, stopped.reaped && !stopped.killed && !stopped.signaled)
	testing.expect_value(t, records_owner_stop(&h), stopped)

	cfg.create = false
	reopened: Records_Owner
	start = records_owner_start(&reopened, cfg)
	testing.expect_value(t, start, Records_Owner_Error.None)
	if start == .None {
		stopped = records_owner_stop(&reopened)
		testing.expect_value(t, stopped.code, 0)
		testing.expect(t, stopped.reaped && !stopped.killed && !stopped.signaled)
	}
}

@(test)
records_owner_second_owner_and_wrong_principal_fail_before_serving :: proc(t: ^testing.T) {
	ro_inline = ro_test_entry
	defer ro_inline = nil
	root := ro_test_root(t)
	defer ro_test_drop(root)
	b := ro_test_bindings()
	first: Records_Owner
	testing.expect_value(t, records_owner_start(&first, ro_test_config(root, b[:])), Records_Owner_Error.None)
	// A second owner fails on the lock, is reaped, and holds nothing.
	second: Records_Owner
	testing.expect_value(t, records_owner_start(&second, ro_test_config(root, b[:])), Records_Owner_Error.Child_Failed)
	testing.expect_value(t, second.owner_error, owner.Error.In_Use)
	testing.expect_value(t, second.child_code, int(Records_Owner_Exit.Open))
	testing.expect(t, !second.live && second.result.reaped && !second.result.killed)
	testing.expect(t, second.dir < 0 && !second.control.open)
	for fd in second.clients {
		testing.expect(t, fd < 0)
	}
	// The first owner still serves.
	c, cst := records_owner_open_client(&first, 0, 5000)
	testing.expect_value(t, cst, client.Status.None)
	res, st := ro_test_call(c, client.Request{op = .Head, key = "k"})
	testing.expect_value(t, st, client.Status.None)
	client.destroy_result(&res)
	client.close(c)
	testing.expect_value(t, records_owner_stop(&first).code, 0)
	// The store belongs to its principal.
	cfg := ro_test_config(root, b[:])
	cfg.principal = "principal-2"
	cfg.create = false
	other: Records_Owner
	testing.expect_value(t, records_owner_start(&other, cfg), Records_Owner_Error.Child_Failed)
	testing.expect_value(t, other.owner_error, owner.Error.Denied)
	testing.expect(t, !other.live && other.result.reaped)
	// No store and no create flag is refused with nothing written.
	empty := ro_test_root(t)
	defer ro_test_drop(empty)
	cfg = ro_test_config(empty, b[:])
	cfg.create = false
	missing: Records_Owner
	testing.expect_value(t, records_owner_start(&missing, cfg), Records_Owner_Error.Child_Failed)
	testing.expect_value(t, missing.owner_error, owner.Error.Not_Found)
}

@(test)
records_owner_parent_refuses_bad_configuration_before_any_child :: proc(t: ^testing.T) {
	ro_inline = ro_test_entry
	defer ro_inline = nil
	root := ro_test_root(t)
	defer ro_test_drop(root)
	b := ro_test_bindings()
	cfg := ro_test_config(root, b[:])
	mutate := [?]struct {
		name:   string,
		change: proc(c: ^Records_Owner_Config),
		want:   Records_Owner_Error,
	} {
		{"no channels", proc(c: ^Records_Owner_Config) {c.bindings = nil}, .Invalid},
		{"empty principal", proc(c: ^Records_Owner_Config) {c.principal = ""}, .Invalid},
		{"relative root", proc(c: ^Records_Owner_Config) {c.root = "store"}, .Invalid},
		{"negative startup", proc(c: ^Records_Owner_Config) {c.startup_ms = -1}, .Invalid},
		{"huge shutdown", proc(c: ^Records_Owner_Config) {c.shutdown_ms = RO_MAX_MS + 1}, .Invalid},
		{"missing directory", proc(c: ^Records_Owner_Config) {c.root = "/nonexistent-records-owner-root"}, .Identity},
	}
	for m in mutate {
		c := cfg
		m.change(&c)
		h: Records_Owner
		testing.expect(t, records_owner_start(&h, c) == m.want, m.name)
		testing.expect(t, !h.live && h.dir < 0 && !h.control.open, m.name)
	}
	// A symlink alias to the directory is not the canonical root.
	alias := fmt.tprintf("%s.alias", root)
	ac := strings.clone_to_cstring(alias, context.temp_allocator)
	testing.expect_value(t, posix.symlink(strings.clone_to_cstring(root, context.temp_allocator), ac), posix.result.OK)
	defer posix.unlink(ac)
	c := cfg
	c.root = alias
	h: Records_Owner
	testing.expect_value(t, records_owner_start(&h, c), Records_Owner_Error.Identity)
	// Nothing was created in the store by any refused start.
	lock: posix.stat_t
	testing.expect(t, posix.stat(strings.clone_to_cstring(fmt.tprintf("%s/%s", root, owner.LOCK_NAME), context.temp_allocator), &lock) != .OK)
}

@(test)
records_owner_child_stops_when_the_parent_goes_away :: proc(t: ^testing.T) {
	ro_inline = ro_test_entry
	defer ro_inline = nil
	root := ro_test_root(t)
	defer ro_test_drop(root)
	b := ro_test_bindings()
	h: Records_Owner
	testing.expect_value(t, records_owner_start(&h, ro_test_config(root, b[:])), Records_Owner_Error.None)
	// Closing the control socket is what a dead parent looks like to the child.
	client.link_close(&h.control)
	gone := false
	d := ro_deadline(3000)
	for ro_left(d) > 0 {
		if !records_owner_poll(&h) {
			gone = true
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, gone)
	stopped := records_owner_stop(&h)
	testing.expect_value(t, stopped.code, 0)
	testing.expect(t, stopped.reaped && !stopped.killed)
}

@(test)
records_owner_stop_kills_and_reaps_a_child_that_ignores_the_bound :: proc(t: ^testing.T) {
	// A fake child that never answers the handshake. The start times out, the
	// child is killed and reaped, and no descriptor stays open.
	ro_inline = proc(_: []string) -> int {
		for {
			time.sleep(20 * time.Millisecond)
		}
	}
	defer ro_inline = nil
	root := ro_test_root(t)
	defer ro_test_drop(root)
	b := ro_test_bindings()
	cfg := ro_test_config(root, b[:])
	cfg.startup_ms = 100
	h: Records_Owner
	testing.expect_value(t, records_owner_start(&h, cfg), Records_Owner_Error.Timeout)
	testing.expect(t, !h.live && h.result.reaped && h.result.killed && h.result.signaled)
	testing.expect(t, h.dir < 0 && !h.control.open)
	status: i32
	testing.expect(t, ro_waitpid(i32(h.pid), &status, 0) < 0)
}
