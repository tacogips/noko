#+test
package quotaquery_consumer

import "core:mem"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import q "../../agentquota"
import query ".."

@(test)
expiry_admission_and_single_consumption :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	exe := fixture(t, root, "muse", "muse", "allowance", `printf '%s' '{"allowance":{"window":{"usedPercent":0}}}'`)
	b := binding("blue", .Muse, .Allowance, root, exe, 23, 4)
	b.expiry_ms = 21
	clock := Clock{mono = 1, utc = 100}
	owner: query.Owner
	assert(query.init(&owner, 4, {&clock, sample}) == .Ok)
	defer query.stop(&owner)

	p, begin := query.select_poll(&owner, b.selector, &b, 20)
	testing.expect_value(t, begin, q.Code.Ok)
	sync.atomic_store(&clock.mono, 21)
	testing.expect_value(t, query.acquire(&owner, p), q.Outcome{code = .Expired_Grant})
	testing.expect(t, !os.exists(marker(root, "muse")))
	_, expired := query.select_poll(&owner, b.selector, &b, 20)
	testing.expect_value(t, expired, q.Code.Expired_Grant)

	b.expiry_ms, b.epoch = 40_000, 5
	p = select(t, &owner, &b)
	out := query.acquire(&owner, p)
	r := query.prepare(&owner, p, out)
	testing.expect_value(t, r.code, q.Code.Ok)
	testing.expect(t, query.cancel(&owner, p))
	testing.expect_value(t, query.publish(&owner, p, out, fence(p)).code, q.Code.Cancelled)

	p = select(t, &owner, &b)
	out = query.acquire(&owner, p)
	stale_fence := fence(p)
	stale_fence.authority_epoch -= 1
	testing.expect_value(t, query.publish(&owner, p, out, stale_fence).code, q.Code.Superseded)
	testing.expect_value(t, query.publish(&owner, p, out, fence(p)).code, q.Code.Already_Claimed)

	p = select(t, &owner, &b)
	out = query.acquire(&owner, p)
	changed := out
	changed.snapshot.windows[0].used_percent.value = 1
	testing.expect_value(t, query.prepare(&owner, p, changed), query.Result{code = .Mismatched_Response})
	testing.expect_value(t, query.publish(&owner, p, out, fence(p)).code, q.Code.Ok)

	p = select(t, &owner, &b)
	out = query.acquire(&owner, p)
	sync.atomic_store(&clock.mono, 20)
	testing.expect_value(t, query.publish(&owner, p, out, fence(p)).code, q.Code.Clock_Error)
}

@(test)
wrong_binding_and_old_completions_cannot_change_successor :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	a_exe := fixture(t, root, "gemini", "gemini", "status",
		`printf '%s' '{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}'`)
	b_exe := fixture(t, root, "antigravity", "antigravity", "status",
		`printf '%s' '{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}'`)
	bad_exe := fixture(t, root, "denied", "gemini", "status", `exit 11`)
	a := binding("blue", .Gemini, .Status, root, a_exe, 1, 3)
	b := binding("green", .Antigravity, .Status, root, b_exe, 2, 4)
	clock := Clock{origin = time.tick_now(), mono = 1, utc = 1000}
	owner: query.Owner
	assert(query.init(&owner, 5, {&clock, sample}) == .Ok)
	defer query.stop(&owner)

	old_a := select(t, &owner, &a)
	acquired_a := query.acquire(&owner, old_a)
	_, denied := query.select_poll(&owner, b.selector, &a, 3000)
	testing.expect_value(t, denied, q.Code.Denied)
	testing.expect_value(t, query.prepare(&owner, old_a, acquired_a).code, q.Code.Ok)
	active_b := select(t, &owner, &b)
	acquired_b := query.acquire(&owner, active_b)
	testing.expect_value(t, query.publish(&owner, active_b, acquired_b, fence(active_b)).code, q.Code.Ok)
	testing.expect_value(t, query.publish(&owner, old_a, acquired_a, fence(old_a)).code, q.Code.Superseded)

	new_a := select(t, &owner, &a)
	testing.expect(t, new_a.ticket.key.generation > old_a.ticket.key.generation)
	testing.expect(t, !query.cancel(&owner, old_a))
	acquired_new := query.acquire(&owner, new_a)
	testing.expect_value(t, query.publish(&owner, new_a, acquired_new, fence(new_a)).code, q.Code.Ok)

	a.executable, a.epoch = bad_exe, 8
	old_error := select(t, &owner, &a)
	acquired_error := query.acquire(&owner, old_error)
	testing.expect_value(t, acquired_error.code, q.Code.Unauthorized)
	a.executable, a.epoch = a_exe, 9
	final := select(t, &owner, &a)
	acquired_final := query.acquire(&owner, final)
	testing.expect_value(t, query.publish(&owner, final, acquired_final, fence(final)).code, q.Code.Ok)
	testing.expect_value(t, query.publish(&owner, old_error, acquired_error, fence(old_error)).code, q.Code.Superseded)

	other: query.Owner
	assert(query.init(&other, 6, {&clock, sample}) == .Ok)
	defer query.stop(&other)
	testing.expect_value(t, query.acquire(&other, final).code, q.Code.Superseded)
}

Allocation_Probe :: struct {
	backing: mem.Allocator,
	fail_at, allocations, frees: int,
}

fail_one :: proc(ctx: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	probe := (^Allocation_Probe)(ctx)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		at := sync.atomic_add(&probe.allocations, 1) + 1
		if at == probe.fail_at { return nil, .Out_Of_Memory }
	case .Free:
		sync.atomic_add(&probe.frees, 1)
	}
	return probe.backing.procedure(probe.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
supervisor_allocation_failures_do_not_dispatch :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	exe := fixture(t, root, "muse", "muse", "allowance", `printf '%s' '{"allowance":{"window":{"usedPercent":0}}}'`)
	b := binding("blue", .Muse, .Allowance, root, exe, 23, 4)
	clock := Clock{origin = time.tick_now(), mono = 1, utc = 1000}
	owner: query.Owner
	assert(query.init(&owner, 7, {&clock, sample}) == .Ok)
	defer query.stop(&owner)
	for at in 1..=3 {
		probe := Allocation_Probe{backing = context.allocator, fail_at = at}
		allocator := mem.Allocator{fail_one, &probe}
		p := select(t, &owner, &b)
		out := query.supervise(&owner, p, {check = live}, allocator)
		testing.expect_value(t, out, q.Outcome{code = .Out_Of_Memory})
		testing.expect_value(t, sync.atomic_load(&probe.allocations), at)
		testing.expect_value(t, sync.atomic_load(&probe.frees), at - 1)
		testing.expect(t, !os.exists(marker(root, "muse")))
	}
	p := select(t, &owner, &b)
	out := query.supervise(&owner, p, {check = live}, context.allocator)
	testing.expect_value(t, query.publish(&owner, p, out, fence(p)).code, q.Code.Ok)
}

Hold :: struct {
	owner: ^query.Owner,
	poll: query.Poll,
	marker: string,
	launched, release: sync.Sema,
	notified: bool,
	outcome: q.Outcome,
}

hold_after_launch :: proc(ctx: rawptr, _: query.Poll) -> q.Code {
	h := (^Hold)(ctx)
	if !h.notified && os.exists(h.marker) {
		h.notified = true
		sync.sema_post(&h.launched)
		if !sync.sema_wait_with_timeout(&h.release, 3 * time.Second) { return .Temporary }
	}
	return .Ok
}

held_supervisor :: proc(h: ^Hold) {
	h.outcome = query.supervise(h.owner, h.poll, {ctx = h, check = hold_after_launch}, context.allocator)
}

@(test)
overlapping_children_keep_their_own_retirement_and_cancel :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	a_exe := fixture(t, root, "a", "muse", "allowance", "exec /bin/sleep 15")
	b_exe := fixture(t, root, "b", "muse", "allowance", "exec /bin/sleep 15")
	c_exe := fixture(t, root, "c", "muse", "allowance", `printf '%s' '{"allowance":{"window":{"usedPercent":0}}}'`)
	a := binding("blue", .Muse, .Allowance, root, a_exe, 1, 1)
	b := binding("green", .Muse, .Allowance, root, b_exe, 2, 2)
	c := binding("red", .Muse, .Allowance, root, c_exe, 3, 3)
	clock := Clock{origin = time.tick_now(), mono = 1, utc = 1000}
	owner: query.Owner
	assert(query.init(&owner, 8, {&clock, sample}) == .Ok)
	defer query.stop(&owner)

	hold_a := Hold{owner = &owner, poll = select(t, &owner, &a), marker = marker(root, "a")}
	// lifetime: both hold structures, owner and clock stay live through their respective joins.
	handle_a := thread.create_and_start_with_poly_data(&hold_a, held_supervisor)
	if handle_a == nil {
		testing.expect(t, false, "could not start the first fixture supervisor")
		return
	}
	defer if handle_a != nil {
		query.stop(&owner)
		sync.sema_post(&hold_a.release)
		thread.destroy(handle_a)
	}
	if !testing.expect(t, sync.sema_wait_with_timeout(&hold_a.launched, 2 * time.Second)) { return }
	testing.expect_value(t, query.acquire(&owner, hold_a.poll).code, q.Code.Already_Claimed)

	hold_b := Hold{owner = &owner, poll = select(t, &owner, &b), marker = marker(root, "b")}
	// lifetime: hold_b, owner and clock stay live through the join below.
	handle_b := thread.create_and_start_with_poly_data(&hold_b, held_supervisor)
	if handle_b == nil {
		testing.expect(t, false, "could not start the second fixture supervisor")
		return
	}
	defer if handle_b != nil {
		query.stop(&owner)
		sync.sema_post(&hold_b.release)
		thread.destroy(handle_b)
	}
	if !testing.expect(t, sync.sema_wait_with_timeout(&hold_b.launched, 2 * time.Second)) { return }

	p := select(t, &owner, &c)
	testing.expect_value(t, query.acquire(&owner, p).code, q.Code.Busy)
	testing.expect(t, !os.exists(marker(root, "c")))
	sync.sema_post(&hold_b.release)
	thread.destroy(handle_b)
	handle_b = nil
	sync.sema_post(&hold_a.release)
	thread.destroy(handle_a)
	handle_a = nil
	testing.expect_value(t, hold_a.outcome, q.Outcome{code = .Superseded})
	testing.expect_value(t, hold_b.outcome, q.Outcome{code = .Superseded})
	expect_reaped(t, root, "a")
	expect_reaped(t, root, "b")

	held := Hold{owner = &owner, poll = select(t, &owner, &a), marker = marker(root, "a")}
	assert(os.remove(held.marker) == nil)
	// lifetime: held, owner and clock stay live through the join below.
	handle := thread.create_and_start_with_poly_data(&held, held_supervisor)
	if handle == nil {
		testing.expect(t, false, "could not start the cancellation supervisor")
		return
	}
	launched := sync.sema_wait_with_timeout(&held.launched, 2 * time.Second)
	testing.expect(t, launched)
	testing.expect(t, query.cancel(&owner, held.poll))
	sync.sema_post(&held.release)
	thread.destroy(handle)
	testing.expect_value(t, held.outcome, q.Outcome{code = .Cancelled})
	if launched { expect_reaped(t, root, "a") }

	p = select(t, &owner, &c)
	out := query.supervise(&owner, p, {check = live}, context.allocator)
	testing.expect_value(t, query.publish(&owner, p, out, fence(p)).code, q.Code.Ok)
	query.stop(&owner)
	query.drain(&owner)
	_, closed := query.select_poll(&owner, c.selector, &c, 3000)
	testing.expect_value(t, closed, q.Code.Cancelled)
}

@(test)
owner_and_reader_counters_exhaust_without_wrapping :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	exe := fixture(t, root, "muse", "muse", "allowance", `printf '%s' '{"allowance":{"window":{"usedPercent":0}}}'`)
	b := binding("blue", .Muse, .Allowance, root, exe, 1, 2)
	clock := Clock{mono = 1, utc = 1000}
	for i in 0..<3 {
		owner: query.Owner
		assert(query.init(&owner, u64(20+i), {&clock, sample}) == .Ok)
		// Seed the otherwise unreachable boundaries before exposing the owner.
		switch i {
		case 0: owner.grant_id = max(u64) - 1
		case 1: owner.generation = max(u64) - 1
		case 2: owner.reader.serial = max(u64) - 1
		}
		first := select(t, &owner, &b)
		replacement := b
		replacement.epoch += 1
		rejected, code := query.select_poll(&owner, replacement.selector, &replacement, 1000)
		testing.expect_value(t, code, q.Code.Exhausted)
		testing.expect_value(t, rejected, query.Poll{})
		testing.expect(t, query.cancel(&owner, first))
		query.stop(&owner)
	}
	testing.expect(t, !os.exists(marker(root, "muse")))
}
