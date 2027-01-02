#+test
#+build darwin
package runhost

// Phase 6 private observations: a cancellation that appears between the pending
// sync and the selecting rename, and allocation failures of the session paths.
// Nothing here starts a process.

import "base:runtime"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
PS_PLAN :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
PS_LIMIT :: 200

// All paths and the configured model belong to this private fixture. The
// configured model is borrowed from the test runner's temporary allocator.
@(private)
ps_grant :: proc(t: ^testing.T, root: string) -> (grant: fr.Grant, ok: bool) {
	path := strings.concatenate({root, "/test-model.conf"}, context.temp_allocator)
	model := root[len(root)-6:]
	testing.expect(t, os.write_entire_file_from_string(path, model, {.Read_User, .Write_User}) == nil) or_return
	configured, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil && len(configured) != 0) or_return
	home := strings.concatenate({root, "/home"}, context.temp_allocator)
	if !os.exists(home) {
		testing.expect(t, os.make_directory(home, {.Read_User, .Write_User, .Execute_User}) == nil) or_return
	}
	return {
		executable = strings.concatenate({root, "/no-provider"}, context.temp_allocator),
		working_dir = root, home = home, model = string(configured),
	}, true
}

// A new run in a private directory below .raven. root borrows path.
@(private)
ps_root :: proc(t: ^testing.T, path: []u8) -> (root: string, ok: bool) {
	tmpl := [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'p', 's', 't', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	testing.expect(t, posix.mkdtemp(&tmpl[0]) != nil) or_return
	cwd: [1024]u8
	testing.expect(t, posix.getcwd(&cwd[0], len(cwd)) != nil) or_return
	prefix, suffix := string(cstring(&cwd[0])), string(cstring(&tmpl[0]))
	testing.expect(t, len(prefix) + 1 + len(suffix) <= len(path)) or_return
	n := copy(path, prefix)
	path[n] = '/'
	n += 1
	n += copy(path[n:], suffix)
	return string(path[:n]), true
}

@(private = "file")
ps_create :: proc(t: ^testing.T, path: []u8) -> (h: ^Prompt_Host, root: string, ok: bool) {
	root, ok = ps_root(t, path)
	if !ok {return nil, "", false}
	grant, granted := ps_grant(t, root)
	if !granted {return nil, "", false}
	cfg := Prompt_Config{
		stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 4,
		deadline_ms = 600000, prompt_limit = PS_LIMIT,
	}
	// The CLI cancel session compares the sealed boot and samples the real clock.
	clock, clocked := now_of({})
	boot, booted := boot_of({})
	testing.expect(t, clocked && booted) or_return
	source := string(PS_PLAN)
	host, reason := prompt_host_create(root, transmute([]u8)source, 7, boot, clock, grant, cfg, context.allocator)
	testing.expect_value(t, reason, st.Reason.None) or_return
	return host, root, true
}

@(private = "file")
ps_step :: proc(h: ^Prompt_Host, event: rs.Event, facts: st.Prompt_Observed = {}) -> Prompt_Result {
	// The last committed time, so a later real sample never precedes it.
	return prompt_host_step(h, {event = event}, h.head.last_ms, false, facts)
}

@(private)
ps_committed :: proc(t: ^testing.T, out: Prompt_Result, loc := #caller_location) -> bool {
	return testing.expect_value(t, out.reason, st.Reason.None, loc = loc) &&
	       testing.expect_value(t, out.status, rs.Status.Prepared, loc = loc) &&
	       testing.expect_value(t, out.deny, Prompt_Deny.None, loc = loc)
}

// Seed, then park the sole agent attempt on a local overflow. Nothing launches.
@(private)
ps_park :: proc(t: ^testing.T, h: ^Prompt_Host) -> bool {
	seed := ps_step(h, {op = .Reserve})
	ps_committed(t, seed) or_return
	key := seed.record.issued[0]
	ps_committed(t, ps_step(h, {op = .Dispatch, key = key})) or_return
	ps_committed(t, ps_step(h, {op = .Complete, key = key, outcome = .Success})) or_return
	agent := ps_step(h, {op = .Reserve})
	ps_committed(t, agent) or_return
	parent := agent.record.issued[0]
	text: [2 * PS_LIMIT]u8
	for &c in text {c = 'x'}
	facts, _, measured := prompt_measure(.None, string(text[:]), nil)
	testing.expect(t, measured) or_return
	ps_committed(t, ps_step(h, {op = .Dispatch, key = parent}, facts)) or_return
	return ps_committed(t, ps_step(h, {op = .Prompt_Reject, key = parent}))
}

// Place the real cancellation marker at the last check, after the pending sync.
@(private = "file")
ps_mark :: proc(h: ^Prompt_Host) {
	if h.check_count != h.stamp.revision + 1 {return}
	fd := posix.openat(posix.FD(h.host_fd), "cancel", {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd >= 0 {posix.close(fd)}
}

@(private = "file")
Ps_Work :: enum {
	Reserve,
	Dispatch,
	Retry,
}

@(private = "file")
ps_new_work :: proc(t: ^testing.T, work: Ps_Work, mark: bool) {
	path: [1100]u8
	h, root, ok := ps_create(t, path[:])
	if !ok {return}
	defer if h != nil {prompt_host_close(h)}

	seed: rs.Key
	switch work {
	case .Reserve:
	case .Dispatch:
		reserved := ps_step(h, {op = .Reserve})
		if !ps_committed(t, reserved) {return}
		seed = reserved.record.issued[0]
	case .Retry:
		if !ps_park(t, h) {return}
	}
	before := prompt_host_view(h)
	h.check_count = 0
	if mark {h.before_check = ps_mark}

	out: Prompt_Result
	switch work {
	case .Reserve:
		out = ps_step(h, {op = .Reserve})
	case .Dispatch:
		out = ps_step(h, {op = .Dispatch, key = seed})
	case .Retry:
		grant, granted := ps_grant(t, root)
		if !granted {return}
		request := Prompt_Repair{
			id = 1, head = before.revision, text = "ok", consent = true, boot = h.policy.boot,
			now_ms = h.head.last_ms, grant = grant,
		}
		class, repaired := prompt_host_repair(h, request)
		testing.expect(t, class == .Fresh)
		out = repaired
	}
	if !ps_committed(t, out) {return}
	// One call per copied chunk and one immediately before the rename.
	testing.expect_value(t, h.check_count, before.revision + 1)
	view := prompt_host_view(h)
	testing.expect_value(t, view.revision, before.revision + 1)
	if mark {
		testing.expect(t, marker_present(h.host_fd, h.device), "the marker was not placed")
		testing.expect_value(t, out.record.event.op, rs.Operation.Stop)
		testing.expect_value(t, view.terminal, rs.Cause.Cancelled)
		testing.expect_value(t, view.charged, u64(0))
		testing.expect_value(t, view.launches, before.launches)
	} else {
		want: rs.Operation
		switch work {
		case .Reserve: want = .Reserve
		case .Dispatch: want = .Dispatch
		case .Retry: want = .Prompt_Retry
		}
		testing.expect_value(t, out.record.event.op, want)
		testing.expect_value(t, view.terminal, rs.Cause.None)
	}

	prompt_host_close(h)
	grant, granted := ps_grant(t, root)
	if !granted {return}
	again, reason := prompt_host_open(root, 7, context.allocator, &grant)
	h = again
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	reopened := prompt_host_view(h)
	testing.expect_value(t, reopened.digest, view.digest)
	testing.expect_value(t, reopened.charged, view.charged)
}

@(test)
prompt_stress_late_marker_beats_reserve_dispatch_and_retry :: proc(t: ^testing.T) {
	for work in Ps_Work {ps_new_work(t, work, true)}
}

// The same route without a marker commits the new work, so the check above is
// on the production path.
@(test)
prompt_stress_late_check_without_marker_commits :: proc(t: ^testing.T) {
	for work in Ps_Work {ps_new_work(t, work, false)}
}

@(private)
Ps_Failing :: struct {
	backing: mem.Allocator,
	left: int,
	failed: bool,
}

@(private)
ps_failing :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc: runtime.Source_Code_Location = #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := cast(^Ps_Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {
			f.failed = true
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// Every allocation of the status and cancel sessions fails once. The test
// runner makes a leak or a bad free fatal.
@(private = "file")
ps_sweep :: proc(t: ^testing.T, op: Operation, verb: string) {
	succeeded, injected := false, false
	for n in 0 ..< 512 {
		path: [1100]u8
		h, root, ok := ps_create(t, path[:])
		if !ok {return}
		reserved := ps_committed(t, ps_step(h, {op = .Reserve}))
		prompt_host_close(h)
		if !reserved {return}

		f := Ps_Failing{backing = context.allocator, left = n}
		out := new(Report)
		execute({op = op, verb = verb, root = root, run_id = 7}, {}, {ps_failing, &f}, out)
		viewed := out.kind == .View_Report
		free(out)
		injected = injected || f.failed
		testing.expectf(t, viewed || f.failed, "%s failed without an injection at %d", verb, n)

		grant, granted := ps_grant(t, root)
		if !granted {return}
		again, reason := prompt_host_open(root, 7, context.allocator, &grant)
		if !testing.expectf(t, reason == .None, "%s left an unreadable run at %d", verb, n) {return}
		terminal := prompt_host_view(again).terminal
		prompt_host_close(again)
		testing.expect(t, terminal == .None || (op == .Cancel && terminal == .Cancelled))
		if !f.failed {
			succeeded = true
			break
		}
	}
	testing.expect(t, injected, "no allocation was ever injected")
	testing.expect(t, succeeded, "the uninjected session never completed")
}

@(test)
prompt_stress_session_allocation_failures :: proc(t: ^testing.T) {
	ps_sweep(t, .Status, "status")
	ps_sweep(t, .Cancel, "cancel")
}
