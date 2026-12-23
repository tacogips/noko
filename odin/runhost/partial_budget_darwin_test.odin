#+test
#+build darwin
package runhost

// Drives the real RC5 coordinator over its real receipts with a fake clock,
// scripted local replies, a joined worker thread and killed test children.
// Part files are counted independently of what the receipts report.

import pb "../partialbudget"
import st "../runstore"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
Fake :: struct {
	wall, mono, epoch:   u64,
	cancelled:           bool,
	history, cancel:     bool,
	replies:             [2]PB_Reply,
	calls, waits, stops: int,
	joins:               int,
	call_at:             [2]u64,
	remaining:           [2]u64,
	waited:              u64,
	// Faults applied during the next wait.
	cancel_in_wait:      bool,
	wall_jump:           i64,
	mono_back:           u64,
	cleanup_fails:       bool,
	late:                PB_Reply,
	// Advance after the admission receipt is selected.
	queue_delay:         u64,
	selects:             int,
	fail_select:         int,
	dir_path:            string,
	// Delayed worker.
	delayed:             bool,
	worker:              ^thread.Thread,
	release:             sync.Sema,
	produced:            PB_Reply,
	busy:                Partial_Status,
	root:                string,
	req:                 Partial_Request,
	// Killed child.
	ready_fd:            posix.FD,
	crash:               bool,
	crash_at:            PB_Cut,
	crash_in_wait:       bool,
}

@(private = "file")
fake_new :: proc() -> Fake {
	return {wall = 100_000, mono = 500, epoch = 1, history = true, cancel = true,
		replies = {{kind = .Success, applied = pb.PARTS}, {kind = .Success, applied = pb.PARTS}}}
}

@(private = "file")
throttle :: proc(retry_ms: u64, applied: u8 = 0) -> PB_Reply {
	return {kind = .Untouched_Transient, applied = applied, retry = .Value, retry_after_ms = retry_ms}
}

// Block a killed child until the parent ends it. Bounded if the parent is gone.
@(private = "file")
hang :: proc(f: ^Fake) {
	ready := [1]u8{'r'}
	posix.write(f.ready_fd, raw_data(ready[:]), 1)
	for _ in 0 ..< 60 {
		posix.sleep(1)
	}
	posix._exit(8)
}

@(private = "file")
fake_ports :: proc(fake: ^Fake) -> PB_Ports {
	return {
		ctx = fake,
		sample = proc(ctx: rawptr) -> pb.Sample {
			f := (^Fake)(ctx)
			return {wall_ms = f.wall, mono_ms = f.mono, epoch = f.epoch, ok = true}
		},
		cancelled = proc(ctx: rawptr) -> bool {return (^Fake)(ctx).cancelled},
		continuity = proc(ctx: rawptr) -> (bool, bool) {
			f := (^Fake)(ctx)
			return f.history, f.cancel
		},
		wait = proc(ctx: rawptr, ms: u64) {
			f := (^Fake)(ctx)
			if f.crash_in_wait {
				hang(f)
			}
			f.waits += 1
			f.waited += ms
			step := f.cancel_in_wait ? u64(1000) : ms
			f.mono += step
			f.wall = u64(i64(f.wall + step) + f.wall_jump)
			f.mono -= f.mono_back
			f.cancelled = f.cancelled || f.cancel_in_wait
		},
		call = proc(ctx: rawptr, call: ^PB_Call) -> PB_Reply {
			f := (^Fake)(ctx)
			index := min(f.calls, 1)
			f.call_at[index] = f.mono
			f.remaining[index] = call.remaining_ms
			f.calls += 1
			reply := f.replies[index]
			if reply.applied >= 1 {
				write_immutable(call.dir, "part-1", call.payload[:1], call.device)
			}
			if reply.applied >= 2 {
				write_immutable(call.dir, "part-2", call.payload[1:], call.device)
			}
			if !f.delayed {
				return reply
			}
			// The worker holds the call past expiry and answers only at join.
			f.worker = thread.create_and_start_with_data(f, proc(data: rawptr) {
				w := (^Fake)(data)
				sync.sema_wait(&w.release)
				w.produced = {kind = .Success, applied = pb.PARTS}
			})
			f.mono += 60_000
			f.wall += 60_000
			return {}
		},
		stop = proc(ctx: rawptr, call: ^PB_Call) {(^Fake)(ctx).stops += 1},
		join = proc(ctx: rawptr, call: ^PB_Call, late: ^PB_Reply) -> bool {
			f := (^Fake)(ctx)
			f.joins += 1
			if f.worker != nil {
				// The slot is still owned while the worker is live.
				other := fake_new()
				f.busy = pb_execute(f.root, f.req, false, fake_ports(&other), context.allocator).status
				sync.sema_post(&f.release)
				thread.join(f.worker)
				thread.destroy(f.worker)
				f.worker = nil
				late^ = f.produced
			} else {
				late^ = f.late
			}
			return !f.cleanup_fails
		},
		cut = proc(ctx: rawptr, point: PB_Cut) {
			f := (^Fake)(ctx)
			if f.crash && point == f.crash_at {
				hang(f)
			}
			#partial switch point {
			case .Before_Select:
				f.selects += 1
				if f.selects == f.fail_select {
					path := strings.clone_to_cstring(f.dir_path, context.temp_allocator)
					posix.chmod(path, transmute(posix.mode_t)u16(0o500))
				}
			case .After_Select:
				if f.selects == 1 {
					f.mono += f.queue_delay
					f.wall += f.queue_delay
				}
			}
		},
	}
}

@(private = "file")
payload_bytes := [8]u8{'s', 'y', 'n', 't', 'h', 'e', 't', 'c'}

@(private = "file")
request :: proc(operation: u64, budget_ms: u64 = 10_000) -> Partial_Request {
	return {
		run_id = 7, step_id = 2, operation = operation, route = PARTIAL_ROUTE_LOCAL_PARTS,
		policy_revision = 3, limit = 2, budget_ms = budget_ms, parent_remaining_ms = budget_ms,
		backoff_ms = 500, payload = payload_bytes[:],
	}
}

@(private = "file")
new_root :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	return fixture_store(t, buf, "/rh-partial-XXXXXX")
}

@(private = "file")
execute_fake :: proc(root: string, req: Partial_Request, admitting: bool, f: ^Fake) -> Partial_Report {
	return pb_execute(root, req, admitting, fake_ports(f), context.allocator)
}

@(private = "file")
parts :: proc(t: ^testing.T, root: string, req: Partial_Request) -> (count: int) {
	root_fd, _, _, reason := walk_root(root)
	testing.expect_value(t, reason, st.Reason.None)
	defer close_fd(root_fd)
	nbuf: [128]u8
	dir, open_reason := open_named_dir(root_fd, pb_dir_name(&nbuf, req))
	testing.expect_value(t, open_reason, st.Reason.None)
	defer close_fd(dir)
	for name in ([2]string{"part-1", "part-2"}) {
		if exists, _ := entry_exists(dir, name); exists {
			count += 1
		}
	}
	return
}

@(private = "file")
op_path :: proc(root: string, req: Partial_Request) -> string {
	nbuf: [128]u8
	return strings.concatenate({root, "/", pb_dir_name(&nbuf, req)}, context.temp_allocator)
}

@(private = "file")
op_dir :: proc(root: string, req: Partial_Request) -> (dir: i32, device: u64) {
	root_fd, root_device, _, _ := walk_root(root)
	defer close_fd(root_fd)
	nbuf: [128]u8
	opened, _ := open_named_dir(root_fd, pb_dir_name(&nbuf, req))
	return opened, root_device
}

// Path of the record that the head selects.
@(private = "file")
head_record :: proc(t: ^testing.T, root: string, req: Partial_Request) -> cstring {
	dir, device := op_dir(root, req)
	defer close_fd(dir)
	o := PB_Owner{dir = dir, device = device}
	revision, digest, reason := pb_read_head(&o)
	testing.expect_value(t, reason, st.Reason.None)
	nbuf: [128]u8
	path := strings.concatenate(
		{op_path(root, req), "/", pb_entry_name(&nbuf, "rec-", revision, digest)},
		context.temp_allocator,
	)
	return strings.clone_to_cstring(path, context.temp_allocator)
}

// Run the coordinator in a child, stop it at the chosen point and reap it.
@(private = "file")
kill_child :: proc(t: ^testing.T, root: string, req: Partial_Request, f: ^Fake) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		testing.fail_now(t, "pipe")
	}
	pid := posix.fork()
	if pid < 0 {
		testing.fail_now(t, "fork")
	}
	if pid == 0 {
		posix.close(fds[0])
		f.ready_fd = fds[1]
		execute_fake(root, req, true, f)
		posix._exit(9)
	}
	posix.close(fds[1])
	ready: [1]u8
	got := posix.read(fds[0], raw_data(ready[:]), 1)
	posix.close(fds[0])
	posix.kill(pid, .SIGKILL)
	status: i32
	testing.expect_value(t, posix.waitpid(pid, &status, {}), pid)
	testing.expect(t, got == 1, "the child must reach its barrier")
}

@(test)
partial_budget_waits_the_longer_delay_once :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	for delays, i in ([2][2]u64{{500, 3000}, {3000, 500}}) {
		f := fake_new()
		f.replies[0] = throttle(delays[1])
		req := request(u64(i + 1))
		req.backoff_ms = delays[0]
		report := execute_fake(root, req, true, &f)
		testing.expect_value(t, report.status, Partial_Status.Accepted)
		testing.expect(t, report.spent == 2 && f.calls == 2 && f.waits == 1 && f.waited == 3000)
		testing.expect_value(t, f.call_at[1] - f.call_at[0], 3000)
		testing.expect_value(t, parts(t, root, req), 2)
		// Duplicate delivery and a later reopen add no call and no publication.
		testing.expect_value(t, execute_fake(root, req, true, &f).status, Partial_Status.Duplicate)
		again := execute_fake(root, req, false, &f)
		testing.expect(t, again.status == .Accepted && again.calls == 0 && again.spent == 2 && f.calls == 2)
	}
}

@(test)
partial_budget_equality_refuses_without_sleep :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	for budget, i in ([3]u64{2999, 3000, 3001}) {
		f := fake_new()
		f.replies[0] = throttle(3000)
		report := execute_fake(root, request(u64(i + 1), budget), true, &f)
		if budget <= 3000 {
			testing.expect(t, report.status == .Stopped && report.stop == .Delay_Does_Not_Fit)
			testing.expect(t, f.calls == 1 && f.waits == 0 && report.effect == .Not_Applied)
		} else {
			testing.expect(t, report.status == .Accepted && f.calls == 2 && f.remaining[1] == 1)
		}
	}
	single := fake_new()
	single.replies[0] = throttle(3000)
	req := request(9)
	req.limit = 1
	report := execute_fake(root, req, true, &single)
	testing.expect(t, report.stop == .Attempts_Exhausted && single.calls == 1 && single.waits == 0)
}

@(test)
partial_budget_reopen_keeps_due_point_and_charges :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	for variant in 0 ..< 3 {
		req := request(u64(variant + 1))
		child := fake_new()
		child.replies[0] = throttle(3000)
		child.crash_in_wait = true
		kill_child(t, root, req, &child)
		f := fake_new()
		f.mono += 1000
		f.wall += 1000
		f.history = variant != 1
		f.cancel = variant != 2
		report := execute_fake(root, req, false, &f)
		switch variant {
		case 0:
			testing.expect(t, report.status == .Accepted && report.spent == 2)
			testing.expect(t, f.calls == 1 && f.waited == 2000)
		case 1:
			testing.expect(t, report.stop == .Clock_Lost && f.calls == 0 && report.spent == 1)
		case 2:
			testing.expect(t, report.stop == .Cancel_Source_Lost && f.calls == 0 && report.spent == 1)
		}
	}
}

@(test)
partial_budget_clock_and_cancel_faults_launch_nothing_more :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	queued := fake_new()
	queued.queue_delay = 10_000
	first := execute_fake(root, request(1), true, &queued)
	testing.expect(t, first.stop == .Expired && queued.calls == 0 && first.spent == 0)

	cases := [4]struct {
		jump:      i64,
		back:      u64,
		cancelled: bool,
		stop:      pb.Stop,
	}{
		{20_000, 0, false, .Expired},
		{-5_000, 0, false, .Clock_Regressed},
		{0, 3_200, false, .Clock_Regressed},
		{0, 0, true, .Cancelled},
	}
	for c, i in cases {
		f := fake_new()
		f.replies[0] = throttle(3000)
		f.wall_jump = c.jump
		f.mono_back = c.back
		f.cancel_in_wait = c.cancelled
		req := request(u64(i + 2))
		report := execute_fake(root, req, true, &f)
		testing.expect_value(t, report.stop, c.stop)
		testing.expect(t, f.calls == 1 && report.spent == 1)
		f.cancelled = false
		again := execute_fake(root, req, false, &f)
		testing.expect(t, again.stop == c.stop && again.calls == 0 && f.calls == 1)
	}
	// A wait that never advances the clock ends as lost time.
	frozen := fake_new()
	frozen.replies[0] = throttle(3000)
	ports := fake_ports(&frozen)
	ports.wait = proc(ctx: rawptr, ms: u64) {}
	report := pb_execute(root, request(20), true, ports, context.allocator)
	testing.expect(t, report.stop == .Clock_Lost && frozen.calls == 1)
}

@(test)
partial_budget_partial_effects_stay_unknown :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	for kind, i in ([3]pb.Kind{.Untouched_Transient, .Disconnected, .Unreadable}) {
		f := fake_new()
		f.replies[0] = {kind = kind, applied = 1}
		req := request(u64(i + 1))
		report := execute_fake(root, req, true, &f)
		testing.expect(t, report.status == .Fenced_Unknown && report.spent == 1 && f.calls == 1)
		testing.expect_value(t, parts(t, root, req), 1)
		again := execute_fake(root, req, false, &f)
		testing.expect(t, again.status == .Fenced_Unknown && again.calls == 0)
		testing.expect_value(t, execute_fake(root, req, true, &f).status, Partial_Status.Duplicate)
		other := req
		other.policy_revision += 1
		testing.expect_value(t, execute_fake(root, other, false, &f).status, Partial_Status.Mismatch)
		other = req
		other.route += 1
		testing.expect_value(t, execute_fake(root, other, false, &f).status, Partial_Status.Invalid)
		testing.expect_value(t, f.calls, 1)
	}
}

@(test)
partial_budget_killed_child_leaves_dispatch_unknown :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	for point, i in ([2]PB_Cut{.After_Dispatch, .After_Call}) {
		req := request(u64(i + 1))
		child := fake_new()
		child.replies[0] = {kind = .Success, applied = 1}
		child.crash = true
		child.crash_at = point
		kill_child(t, root, req, &child)
		testing.expect_value(t, parts(t, root, req), i)
		f := fake_new()
		report := execute_fake(root, req, false, &f)
		testing.expect(t, report.status == .Fenced_Unknown && report.spent == 1 && f.calls == 0)
		testing.expect_value(t, parts(t, root, req), i)
	}
}

@(test)
partial_budget_delayed_child_is_joined_before_release :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	f := fake_new()
	f.delayed = true
	f.replies[0] = {}
	f.root = root
	f.req = request(1)
	report := execute_fake(root, f.req, true, &f)
	testing.expect_value(t, f.busy, Partial_Status.Busy)
	testing.expect(t, f.stops == 1 && f.joins == 1 && f.calls == 1)
	testing.expect(t, report.status == .Stopped && report.stop == .Expired && report.effect == .Applied)

	twice := fake_new()
	twice.late = {kind = .Success, applied = pb.PARTS}
	accepted := execute_fake(root, request(2), true, &twice)
	testing.expect(t, accepted.status == .Accepted && twice.joins == 1 && twice.calls == 1)

	held := fake_new()
	held.cleanup_fails = true
	fenced := execute_fake(root, request(3), true, &held)
	testing.expect(t, fenced.status == .Fenced_Unknown)
}

@(private = "file")
no_memory :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
partial_budget_store_faults_make_no_uncommitted_call :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	// The third selection is the Dispatch after Admit and Check.
	req := request(1)
	f := fake_new()
	f.fail_select = 3
	f.dir_path = op_path(root, req)
	report := execute_fake(root, req, true, &f)
	testing.expect(t, report.status == .Store_Failed && f.calls == 0 && report.spent == 0)
	path := strings.clone_to_cstring(f.dir_path, context.temp_allocator)
	posix.chmod(path, transmute(posix.mode_t)u16(0o700))

	starved := pb_execute(root, req, false, fake_ports(&f), mem.Allocator{procedure = no_memory})
	testing.expect(t, starved.status == .Store_Failed && f.calls == 0)
	recovered := execute_fake(root, req, false, &f)
	testing.expect(t, recovered.status == .Accepted && recovered.spent == 1 && f.calls == 1)

	other := request(2)
	g := fake_new()
	testing.expect_value(t, execute_fake(root, other, true, &g).status, Partial_Status.Accepted)
	head := strings.concatenate({op_path(root, req), "/head"}, context.temp_allocator)
	fd := posix.open(strings.clone_to_cstring(head, context.temp_allocator), {.WRONLY})
	bad := [1]u8{'x'}
	testing.expect(t, fd >= 0 && posix.write(fd, raw_data(bad[:]), 1) == 1)
	posix.close(fd)
	testing.expect_value(t, execute_fake(root, req, false, &f).status, Partial_Status.Corrupt)
	testing.expect_value(t, execute_fake(root, other, false, &g).status, Partial_Status.Accepted)
	testing.expect(t, f.calls == 1 && g.calls == 1)
}

// The production transport writes part-1, then meets an occupied part-2.
@(test)
partial_budget_native_partial_write_stays_unknown :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	f := fake_new()
	f.root = new_root(t, &buf)
	f.req = request(1)
	ports := fake_ports(&f)
	ports.call = pb_native_call
	ports.cut = proc(ctx: rawptr, point: PB_Cut) {
		if point != .After_Dispatch {
			return
		}
		f := (^Fake)(ctx)
		dir, device := op_dir(f.root, f.req)
		defer close_fd(dir)
		planted := [1]u8{'x'}
		write_immutable(dir, "part-2", planted[:], device)
	}
	report := pb_execute(f.root, f.req, true, ports, context.allocator)
	testing.expect(t, report.status == .Fenced_Unknown && report.spent == 1 && report.calls == 1)
	again := execute_fake(f.root, f.req, false, &f)
	testing.expect(t, again.status == .Fenced_Unknown && again.calls == 0 && f.calls == 0)
	testing.expect_value(t, parts(t, f.root, f.req), 2)
	dir, device := op_dir(f.root, f.req)
	defer close_fd(dir)
	kept: [8]u8
	n, reason := read_private_file(dir, "part-2", kept[:], 0, device)
	testing.expect(t, reason == .None && n == 1 && kept[0] == 'x')
}

// The public resume entry has no cancellation history, so nothing is resent.
@(test)
partial_budget_production_resume_fences_a_queued_retry :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	req := request(1)
	child := fake_new()
	child.replies[0] = throttle(3000)
	child.crash_in_wait = true
	kill_child(t, root, req, &child)
	report := partial_budget_resume(root, req)
	testing.expect_value(t, report.status, Partial_Status.Stopped)
	testing.expect_value(t, report.stop, pb.Stop.Cancel_Source_Lost)
	testing.expect(t, report.calls == 0 && report.spent == 1)
	testing.expect_value(t, parts(t, root, req), 0)
}

@(test)
partial_budget_substituted_evidence_is_refused :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	for operation in u64(1) ..= 3 {
		seed := fake_new()
		testing.expect_value(t, execute_fake(root, request(operation), true, &seed).status, Partial_Status.Accepted)
	}
	f := fake_new()

	changed := [8]u8{'r', 'e', 'p', 'l', 'a', 'c', 'e', 'd'}
	other := request(1)
	other.payload = changed[:]
	testing.expect_value(t, execute_fake(root, other, false, &f).status, Partial_Status.Mismatch)

	// Damage the selected record of one operation.
	fd := posix.open(head_record(t, root, request(1)), {.WRONLY})
	bad := [1]u8{'x'}
	testing.expect(t, fd >= 0 && posix.write(fd, raw_data(bad[:]), 1) == 1)
	posix.close(fd)
	testing.expect_value(t, execute_fake(root, request(1), false, &f).status, Partial_Status.Corrupt)

	// Remove the predecessor that the selected record names.
	record: [PB_RECORD_BYTES]u8
	fd = posix.open(head_record(t, root, request(2)), {})
	testing.expect(t, fd >= 0 && posix.read(fd, raw_data(record[:]), PB_RECORD_BYTES) == PB_RECORD_BYTES)
	posix.close(fd)
	c := PB_Cursor{bytes = record[:]}
	_ = pb_get(&c, 4)
	_ = pb_get(&c, 4)
	revision := pb_get(&c, 8)
	previous: st.Digest
	pb_take(&c, previous[:])
	nbuf: [128]u8
	gap := strings.concatenate(
		{op_path(root, request(2)), "/", pb_entry_name(&nbuf, "rec-", revision - 1, previous)},
		context.temp_allocator,
	)
	testing.expect(t, posix.unlink(strings.clone_to_cstring(gap, context.temp_allocator)) == .OK)
	testing.expect_value(t, execute_fake(root, request(2), false, &f).status, Partial_Status.Corrupt)

	// Missing selection is missing history, never fresh work.
	selected := strings.concatenate({op_path(root, request(3)), "/head"}, context.temp_allocator)
	testing.expect(t, posix.unlink(strings.clone_to_cstring(selected, context.temp_allocator)) == .OK)
	testing.expect_value(t, execute_fake(root, request(3), false, &f).status, Partial_Status.Missing)
	testing.expect_value(t, execute_fake(root, request(3), true, &f).status, Partial_Status.Duplicate)
	testing.expect_value(t, f.calls, 0)
}

// A stop seen after the committed Dispatch keeps its charge and makes no call.
@(test)
partial_budget_stop_before_call_keeps_the_charge :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	req := request(1)
	f := fake_new()
	ports := fake_ports(&f)
	ports.cut = proc(ctx: rawptr, point: PB_Cut) {
		if point == .After_Dispatch {
			(^Fake)(ctx).cancelled = true
		}
	}
	report := pb_execute(root, req, true, ports, context.allocator)
	testing.expect(t, report.status == .Fenced_Unknown && report.stop == .Cancelled)
	testing.expect(t, report.spent == 1 && report.calls == 0 && f.calls == 0)
	testing.expect_value(t, parts(t, root, req), 0)
	f.cancelled = false
	again := execute_fake(root, req, false, &f)
	testing.expect(t, again.status == .Fenced_Unknown && again.spent == 1 && f.calls == 0)
}

// A late reply that contradicts the first one leaves the effect unknown.
@(test)
partial_budget_conflicting_late_reply_is_unknown :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	req := request(1)
	f := fake_new()
	f.late = {kind = .Disconnected, applied = pb.PARTS}
	report := execute_fake(root, req, true, &f)
	testing.expect(t, report.status == .Fenced_Unknown && report.spent == 1 && f.calls == 1)
	again := execute_fake(root, req, false, &f)
	testing.expect(t, again.status == .Fenced_Unknown && again.calls == 0 && f.calls == 1)
}

@(test)
partial_budget_impossible_admission_creates_nothing :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := new_root(t, &buf)
	f := fake_new()
	bad := [4]Partial_Request{request(1), request(1), request(1), request(1)}
	bad[0].limit = 0
	bad[1].budget_ms = 0
	bad[2].parent_remaining_ms = 0
	bad[3].payload = nil
	for req in bad {
		testing.expect_value(t, execute_fake(root, req, true, &f).status, Partial_Status.Invalid)
	}
	testing.expect_value(t, execute_fake(root, request(1), false, &f).status, Partial_Status.Missing)
	testing.expect_value(t, f.calls, 0)
}
