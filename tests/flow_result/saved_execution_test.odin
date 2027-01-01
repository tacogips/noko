package flow_result_tests

import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import auth "../../odin/connectors/auth"
import google "../../odin/connectors/google"
import docs "../../odin/connectors/googledocs"
import spec "../../odin/connectors/googledocs/spec"
import secret "../../odin/connectors/secret"
import transport "../../odin/connectors/transport"

@(private)
Allocations :: struct {
	backing: mem.Allocator,
	attempts, fail_from, blocks, frees: int,
	unwiped_free: bool,
	check_wipe: bool,
}

@(private)
observe_allocations :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                            old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	audit := (^Allocations)(data)
	growing := mode == .Alloc || mode == .Alloc_Non_Zeroed ||
	           ((mode == .Resize || mode == .Resize_Non_Zeroed) && size > old_size)
	if growing {
		audit.attempts += 1
		if audit.fail_from > 0 && audit.attempts >= audit.fail_from {return nil, .Out_Of_Memory}
	}
	if mode == .Free && old_memory != nil && audit.check_wipe {
		for b in mem.byte_slice(old_memory, old_size) {
			if b != 0 {audit.unwiped_free = true}
		}
	}
	result, err := audit.backing.procedure(audit.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		if growing && old_memory == nil && len(result) > 0 {audit.blocks += 1}
		if old_memory != nil && (mode == .Free || ((mode == .Resize || mode == .Resize_Non_Zeroed) && size == 0)) {
			audit.blocks -= 1
			audit.frees += 1
		}
	}
	return result, err
}

@(test)
saved_prepare_create_releases_partial_owners :: proc(t: ^testing.T) {
	operands := [1]spec.Operand{{option = .Title, value = "Offline document"}}
	selection := spec.Selection{version = spec.VERSION, operation = .Document_Create, account = "writer", operands = operands[:]}
	baseline := Allocations{backing = context.allocator}
	plan, status := docs.prepare_saved(selection, {}, {observe_allocations, &baseline})
	ready := plan.ready
	docs.prepared_destroy(&plan)
	if !testing.expect(t, status == .Ok && ready && baseline.attempts > 0) {return}
	testing.expect_value(t, baseline.blocks, 0)

	for attempt in 1..=baseline.attempts {
		failure := Allocations{backing = context.allocator, fail_from = attempt}
		failed, why := docs.prepare_saved(selection, {}, {observe_allocations, &failure})
		testing.expectf(t, why == .Memory && !failed.ready && failed.url == "" &&
			len(failed.body) == 0 && len(failed.upload) == 0 && failed.allocator.procedure == nil,
			"acquisition %d left a published owner or returned %v", attempt, why)
		// The failing operation must release partial storage before it returns.
		testing.expect_value(t, failure.blocks, 0)
		docs.prepared_destroy(&failed)
	}
}

@(private)
Guard_Event :: enum u8 {Active, Live, Acquire, Lease_Live, Claim, Claimed_Live, Finish, Sink_Live, Sink_Commit}

@(private)
Guard_Probe :: struct {
	lease_allocations: Allocations,
	events: [32]Guard_Event,
	count: int,
	overflow: bool,
	correct_request, correct_lease: bool,
	lease_checks, reject_lease_at: int,
}

@(private)
FIXTURE_LOGIN :: auth.Login{0 = 1}
@(private)
FIXTURE_PREFIX :: "caller prefix\n"
@(private)
FIXTURE_TOKEN :: "synthetic-lease"

@(private)
prepare_export_fixture :: proc() -> (docs.Prepared, docs.Status) {
	path := "/offline/result.txt"
	operands := [3]spec.Operand{
		{option = .File_Id, value = "file1"},
		{option = .Mime_Type, value = "text/plain"},
		{option = .Output, value = path},
	}
	return docs.prepare_saved({
		version = spec.VERSION, operation = .Files_Export, account = "reader", operands = operands[:],
	}, {sink = {path = path, parent = {inode = 1}}}, context.allocator)
}

@(private)
record_event :: proc(probe: ^Guard_Probe, event: Guard_Event) {
	if probe.count >= len(probe.events) {
		probe.overflow = true
		return
	}
	probe.events[probe.count] = event
	probe.count += 1
}

@(private)
fixture_guard :: proc(probe: ^Guard_Probe) -> docs.Guard {
	return {
		ctx = probe,
		login = FIXTURE_LOGIN,
		deadline = time.tick_add(time.tick_now(), time.Minute),
		active = proc(ctx: rawptr) -> bool {
			record_event((^Guard_Probe)(ctx), .Active)
			return true
		},
		live = proc(ctx: rawptr) -> bool {
			record_event((^Guard_Probe)(ctx), .Live)
			return true
		},
		acquire = proc(ctx: rawptr, account: string, need: google.Need, rejected: u64) -> (auth.Lease, google.Status) {
			p := (^Guard_Probe)(ctx)
			record_event(p, .Acquire)
			p.correct_request = account == "reader" && need.service == .Drive && need.access == .Reader && rejected == 0
			token, ok := secret.make_secret(FIXTURE_TOKEN, {observe_allocations, &p.lease_allocations})
			if !ok {return {}, .Memory}
			return {access = token, generation = 1, login = FIXTURE_LOGIN}, .Ok
		},
		lease_live = proc(ctx: rawptr, lease: ^auth.Lease) -> bool {
			p := (^Guard_Probe)(ctx)
			record_event(p, .Lease_Live)
			p.correct_lease = lease.login == FIXTURE_LOGIN && lease.generation == 1 && secret.expose(lease.access) == FIXTURE_TOKEN
			p.lease_checks += 1
			return p.correct_lease && p.lease_checks != p.reject_lease_at
		},
		claim = proc(ctx: rawptr, _: ^docs.Prepared) -> bool {
			record_event((^Guard_Probe)(ctx), .Claim)
			return false
		},
		claimed_live = proc(ctx: rawptr) -> bool {
			record_event((^Guard_Probe)(ctx), .Claimed_Live)
			return false
		},
		finish = proc(ctx: rawptr, _: docs.Outcome, _: []u8) -> bool {
			record_event((^Guard_Probe)(ctx), .Finish)
			return false
		},
	}
}

@(private)
INITIAL_GUARD_EVENTS :: [?]Guard_Event{
	.Active, .Live, .Active, // initial admission
	.Active, .Live, .Active, .Acquire, // lease acquisition
	.Active, .Live, .Active, .Lease_Live, .Active, // lease acceptance
	.Active, .Live, .Active, .Lease_Live, .Active, // readiness before transport
}

@(private)
Failure_Point :: enum {Unopened_Transport, Lease, Pager, Growth, Before_Transport}

@(test)
saved_paged_read_preserves_prefix_on_offline_inner_failures :: proc(t: ^testing.T) {
	operands := [2]spec.Operand{{option = .Page_All, flag = true}, {option = .Page_Token, value = "start-page"}}
	selection := spec.Selection{version = spec.VERSION, operation = .Files_List, account = "reader", operands = operands[:]}
	plan, status := docs.prepare_saved(selection, {}, context.allocator)
	if !testing.expect_value(t, status, docs.Status.Ok) {return}
	defer docs.prepared_destroy(&plan)

	// An unopened client deterministically refuses before any dial or send.
	client: transport.Client
	clock := google.Env{now = proc(_: rawptr) -> i64 {return 1}}
	env := docs.Env{client = &client, google = &clock}
	initial_guard_events := INITIAL_GUARD_EVENTS
	for failure in Failure_Point {
		probe := Guard_Probe{lease_allocations = {backing = context.allocator, check_wipe = true}}
		pager := Allocations{backing = context.allocator}
		output := Allocations{backing = context.allocator}
		out: strings.Builder
		err: mem.Allocator_Error
		out.buf, err = make([dynamic]u8, len(FIXTURE_PREFIX), len(FIXTURE_PREFIX), {observe_allocations, &output})
		if !testing.expect(t, err == nil) {return}
		defer strings.builder_destroy(&out)
		copy(out.buf[:], FIXTURE_PREFIX)
		initial_capacity := cap(out.buf)
		initial_attempts := output.attempts

		if failure == .Lease {probe.lease_allocations.fail_from = 1}
		if failure == .Pager {pager.fail_from = 1}
		if failure == .Growth {output.fail_from = initial_attempts + 1}
		if failure == .Before_Transport {probe.reject_lease_at = 2}
		guard := fixture_guard(&probe)
		outcome: docs.Outcome
		{
			context.allocator = {observe_allocations, &pager}
			outcome = docs.execute_saved(&env, &plan, &guard, &out)
		}

		expected_events := len(INITIAL_GUARD_EVENTS)
		want := docs.Outcome{status = .Transport_Failure, code = .Invalid_Request}
		if failure == .Lease {
			expected_events = 7
			want = {status = .Sign_In, sign_in = .Memory}
		} else if failure == .Pager || failure == .Growth {
			expected_events = 12
			want = {status = .Memory}
		} else if failure == .Before_Transport {
			expected_events = 16
			want = {status = .Cancelled}
		}
		testing.expectf(t, outcome == want, "%v: got %v, want %v", failure, outcome, want)
		if testing.expectf(t, !probe.overflow && probe.count == expected_events,
			"%v callback trace: %v", failure, probe.events[:probe.count]) {
			for i in 0..<expected_events {
				testing.expect_value(t, probe.events[i], initial_guard_events[i])
			}
		}
		testing.expect(t, probe.correct_request)
		testing.expect_value(t, probe.correct_lease, failure != .Lease)
		testing.expect_value(t, probe.lease_allocations.attempts, 1)
		testing.expect_value(t, probe.lease_allocations.blocks, 0)
		testing.expect_value(t, probe.lease_allocations.frees, 0 if failure == .Lease else 1)
		testing.expect(t, !probe.lease_allocations.unwiped_free)
		testing.expect_value(t, pager.attempts > 0, failure != .Lease)
		testing.expect_value(t, pager.blocks, 0)
		testing.expect_value(t, output.attempts > initial_attempts, failure != .Lease && failure != .Pager)
		testing.expect_value(t, string(out.buf[:]), FIXTURE_PREFIX)
		testing.expect_value(t, cap(out.buf) > initial_capacity,
			failure == .Unopened_Transport || failure == .Before_Transport)
	}
}

@(test)
saved_mutation_and_sink_deny_before_lease_acquisition :: proc(t: ^testing.T) {
	title := [1]spec.Operand{{option = .Title, value = "Offline document"}}
	create, create_status := docs.prepare_saved({
		version = spec.VERSION, operation = .Document_Create, account = "writer", operands = title[:],
	}, {}, context.allocator)
	if !testing.expect_value(t, create_status, docs.Status.Ok) {return}
	defer docs.prepared_destroy(&create)

	export_plan, export_status := prepare_export_fixture()
	if !testing.expect_value(t, export_status, docs.Status.Ok) {return}
	defer docs.prepared_destroy(&export_plan)

	client: transport.Client
	clock := google.Env{now = proc(_: rawptr) -> i64 {return 1}}
	env := docs.Env{client = &client, google = &clock}
	probe := Guard_Probe{lease_allocations = {backing = context.allocator}}
	storage: [len(FIXTURE_PREFIX)]u8
	out := strings.builder_from_bytes(storage[:])
	if !testing.expect_value(t, strings.write_string(&out, FIXTURE_PREFIX), len(FIXTURE_PREFIX)) {return}

	guard := fixture_guard(&probe)
	guard.finish = nil
	refused := docs.execute_saved(&env, &create, &guard, &out)
	testing.expect_value(t, refused.status, docs.Status.Admission_Denied)
	testing.expect_value(t, probe.count, 0)
	testing.expect_value(t, string(out.buf[:]), FIXTURE_PREFIX)

	guard.sink_live = proc(ctx: rawptr, _: docs.Sink) -> bool {
		record_event((^Guard_Probe)(ctx), .Sink_Live)
		return false
	}
	guard.sink_commit = proc(ctx: rawptr, _: docs.Sink, _: []u8) -> transport.Save_Result {
		record_event((^Guard_Probe)(ctx), .Sink_Commit)
		return .Failed
	}
	refused = docs.execute_saved(&env, &export_plan, &guard, &out)
	testing.expect_value(t, refused.status, docs.Status.Admission_Denied)
	testing.expect_value(t, probe.count, 4)
	testing.expect_value(t, probe.events[0], Guard_Event.Active)
	testing.expect_value(t, probe.events[1], Guard_Event.Live)
	testing.expect_value(t, probe.events[2], Guard_Event.Active)
	testing.expect_value(t, probe.events[3], Guard_Event.Sink_Live)
	testing.expect(t, !probe.overflow)
	testing.expect_value(t, probe.lease_allocations.attempts, 0)
	testing.expect_value(t, string(out.buf[:]), FIXTURE_PREFIX)
}

@(test)
saved_media_reserves_receipt_before_send :: proc(t: ^testing.T) {
	plan, status := prepare_export_fixture()
	if !testing.expect_value(t, status, docs.Status.Ok) {return}
	defer docs.prepared_destroy(&plan)

	client: transport.Client
	clock := google.Env{now = proc(_: rawptr) -> i64 {return 1}}
	env := docs.Env{client = &client, google = &clock}
	probe := Guard_Probe{lease_allocations = {backing = context.allocator, check_wipe = true}}
	guard := fixture_guard(&probe)
	guard.sink_live = proc(ctx: rawptr, sink: docs.Sink) -> bool {
		record_event((^Guard_Probe)(ctx), .Sink_Live)
		return sink.parent.inode == 1
	}
	guard.sink_commit = proc(ctx: rawptr, _: docs.Sink, _: []u8) -> transport.Save_Result {
		record_event((^Guard_Probe)(ctx), .Sink_Commit)
		return .Failed
	}
	output := Allocations{backing = context.allocator}
	out: strings.Builder
	err: mem.Allocator_Error
	out.buf, err = make([dynamic]u8, len(FIXTURE_PREFIX), len(FIXTURE_PREFIX), {observe_allocations, &output})
	if !testing.expect(t, err == nil) {return}
	defer strings.builder_destroy(&out)
	copy(out.buf[:], FIXTURE_PREFIX)
	output.fail_from = output.attempts + 1

	outcome := docs.execute_saved(&env, &plan, &guard, &out)
	testing.expect_value(t, outcome.status, docs.Status.Memory)
	testing.expect_value(t, outcome.effect, docs.Effect_State.None)
	want := [?]Guard_Event{
		.Active, .Live, .Active, .Sink_Live, .Active, .Live, .Active, .Acquire,
		.Active, .Live, .Active, .Lease_Live, .Active,
	}
	if testing.expect(t, !probe.overflow && probe.count == len(want)) {
		for event, i in want {testing.expect_value(t, probe.events[i], event)}
	}
	testing.expect(t, output.attempts >= output.fail_from)
	testing.expect(t, probe.correct_request && probe.correct_lease)
	testing.expect_value(t, probe.lease_allocations.blocks, 0)
	testing.expect_value(t, probe.lease_allocations.frees, 1)
	testing.expect(t, !probe.lease_allocations.unwiped_free)
	testing.expect_value(t, string(out.buf[:]), FIXTURE_PREFIX)
}
