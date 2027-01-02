package worker_settings_test

// Public behaviour of the worker pool with real threads. Barriers hold a worker
// at a chosen effect. Every decision under test is the production one.

import "base:intrinsics"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import lw "../../odin/localweb"
import ww "../../odin/webworkers"

OWNER :: 1
WAIT :: 10 * time.Second

// What the injected hooks observed and which effect each one fails or holds.
Probe :: struct {
	starts, works:  i32,
	start_threads:  [ww.SLOTS_MAX]int,
	work_thread:    int,
	refuse_spawn:   int, // one-based slot, 0 for none
	quit_on_work:   bool,
	hold_work:      bool,
	hold_start:     int, // one-based slot, 0 for none
	entered:        sync.Sema,
	release:        sync.Sema,
}

probe_spawn :: proc(user: rawptr, slot: int) -> bool {
	p := (^Probe)(user)
	return p.refuse_spawn != slot + 1
}

probe_start :: proc(user: rawptr, slot: int) -> bool {
	p := (^Probe)(user)
	p.start_threads[slot] = sync.current_thread_id()
	intrinsics.atomic_add(&p.starts, 1)
	if p.hold_start == slot + 1 {sync.sema_wait(&p.release)}
	return true
}

probe_work :: proc(user: rawptr, slot: int) -> bool {
	p := (^Probe)(user)
	p.work_thread = sync.current_thread_id()
	intrinsics.atomic_add(&p.works, 1)
	if p.hold_work {
		sync.sema_post(&p.entered)
		sync.sema_wait(&p.release)
	}
	return !p.quit_on_work
}

pool_with :: proc(t: ^testing.T, probe: ^Probe, ready_limit: time.Duration = 0) -> ww.Pool {
	hooks := ww.Hooks{user = probe, spawn = probe_spawn, start = probe_start, work = probe_work}
	pool, ok := ww.create({owner = OWNER, ready_limit = ready_limit, hooks = hooks})
	testing.expect(t, ok)
	return pool
}

ask :: proc(pool: ww.Pool, op: ww.Op) -> (ww.Snapshot, ww.Code) {
	return ww.call(pool, {op = op, owner = OWNER, grant = true})
}

configure :: proc(t: ^testing.T, pool: ww.Pool, count: u8) {
	_, code := ww.call(pool, {op = .Write, owner = OWNER, grant = true, enabled = true, count = count})
	testing.expect_value(t, code, ww.Code.Ok)
}

Goal :: enum {
	Stopped,
	Stopping,
	Busy,
	Completed,
}

reach :: proc(t: ^testing.T, pool: ww.Pool, goal: Goal) -> ww.Snapshot {
	began := time.tick_now()
	for time.tick_since(began) < WAIT {
		ww.poll(pool)
		view := ww.snapshot(pool)
		testing.expect(t, view.busy <= view.live && view.live <= view.owned && view.owned <= view.count && view.count <= 4)
		done := false
		switch goal {
		case .Stopped: done = view.phase == .Stopped
		case .Stopping: done = view.phase == .Stopping
		case .Busy: done = view.busy == 1
		case .Completed: done = view.completed == 1
		}
		if done {return view}
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, false, "pool never reached %v", goal)
	return ww.snapshot(pool)
}

joined_all :: proc(t: ^testing.T, pool: ww.Pool) {
	counts := ww.counts(pool)
	testing.expect_value(t, counts.joined, counts.spawned)
}

@(test)
reservation_admits_only_below_a_valid_target :: proc(t: ^testing.T) {
	for owned in 0 ..= 255 {
		for target in 0 ..= 255 {
			after, ok := ww.reserve(u8(owned), u8(target))
			want := owned < target && target >= 1 && target <= 4
			testing.expect(t, ok == want && int(after) == (owned + 1 if want else owned))
		}
	}
}

@(test)
request_bodies_are_exact :: proc(t: ^testing.T) {
	bytes :: proc(text: string) -> []u8 {return transmute([]u8)text}
	for text in ([]string{`{}`, " {\r\n\t} "}) {
		testing.expectf(t, ww.parse_empty(bytes(text)), "refused %q", text)
	}
	for text in ([]string{``, `{`, `{}x`, `{}{}`, `[]`, `null`, `{"a":1}`}) {
		testing.expectf(t, !ww.parse_empty(bytes(text)), "accepted %q", text)
	}
	good := []string {
		`{"enabled":true,"count":2}`,
		` { "count" : 2 , "enabled" : true } `,
		`{"\u0065nabled":true,"count":2}`,
	}
	for text in good {
		setting, ok := ww.parse_setting(bytes(text))
		testing.expectf(t, ok && setting == ww.Setting{true, 2}, "refused %q", text)
	}
	bad := []string {
		``,
		`{}`,
		`{"enabled":true}`,
		`{"count":2}`,
		`{"enabled":true,"count":0}`,
		`{"enabled":true,"count":5}`,
		`{"enabled":true,"count":02}`,
		`{"enabled":true,"count":2.0}`,
		`{"enabled":true,"count":2e0}`,
		`{"enabled":true,"count":-1}`,
		`{"enabled":true,"count":18446744073709551618}`,
		`{"enabled":true,"count":"2"}`,
		`{"enabled":1,"count":2}`,
		`{"enabled":true,"enabled":true}`,
		`{"enabled":true,"\u0065nabled":false}`,
		`{"enabled":true,"count":2,"extra":1}`,
		`{"enabled":true,"count":2,}`,
		`{"enabled":true,"count":2} x`,
		"{\"enabled\xff\":true,\"count\":2}",
	}
	for text in bad {
		_, ok := ww.parse_setting(bytes(text))
		testing.expectf(t, !ok, "accepted %q", text)
	}
}

@(test)
worker_authority_needs_every_check :: proc(t: ^testing.T) {
	testing.expect_value(t, lw.workers_route("GET", "/api/v1/settings/workers"), lw.Workers_Route.Read)
	testing.expect_value(t, lw.workers_route("PUT", "/api/v1/settings/workers"), lw.Workers_Route.Write)
	testing.expect_value(t, lw.workers_route("POST", "/api/v1/settings/workers/start"), lw.Workers_Route.Start)
	testing.expect_value(t, lw.workers_route("POST", "/api/v1/settings/workers/stop"), lw.Workers_Route.Stop)
	for target in ([]string{"/api/v1/settings/workers/", "/api/v1/settings/workers?a=1", "/api/v1/settings/%77orkers"}) {
		testing.expectf(t, lw.workers_route("GET", target) == .None, "routed %q", target)
	}
	testing.expect_value(t, lw.workers_route("HEAD", "/api/v1/settings/workers"), lw.Workers_Route.None)
	testing.expect_value(t, lw.workers_route("GET", "/api/v1/settings/workers/start"), lw.Workers_Route.None)

	gate := lw.Gate{port = 4321, csrf = "live-token", peer_loopback = true}
	base := [?]lw.Header {
		{"Host", "127.0.0.1:4321"},
		{"X-Noko-Profile", "team"},
		{"Origin", "http://127.0.0.1:4321"},
		{"X-Noko-CSRF", "live-token"},
		{"X-Noko-Workers-Write", "1"},
		{"Content-Type", "application/json"},
	}
	full := base
	testing.expect(t, lw.workers_authorized(gate, "team", true, .Write, full[:]))
	testing.expect(t, lw.workers_authorized(gate, "team", false, .Read, full[:4]))
	testing.expect(t, !lw.workers_authorized(gate, "team", false, .Write, full[:]))
	testing.expect(t, !lw.workers_authorized(gate, "other", true, .Read, full[:]))
	// localhost is its own authority: Host and Origin must name the same one.
	local := base
	local[0].value = "localhost:4321"
	testing.expect(t, !lw.workers_authorized(gate, "team", true, .Start, local[:]))
	local[2].value = "http://localhost:4321"
	testing.expect(t, lw.workers_authorized(gate, "team", true, .Start, local[:]))
	// Removing or corrupting any one header refuses the mutation.
	for i in 1 ..< len(base) {
		changed := base
		changed[i].name = "X-Absent"
		testing.expectf(t, !lw.workers_authorized(gate, "team", true, .Start, changed[:]), "without %s", base[i].name)
		changed = base
		changed[i].value = "wrong"
		testing.expectf(t, !lw.workers_authorized(gate, "team", true, .Start, changed[:]), "wrong %s", base[i].name)
	}
	for extra in ([]string{"Cookie", "Authorization", "X-Riela-Profile", "X-Riela-CSRF"}) {
		headers := [?]lw.Header{base[0], base[1], base[2], base[3], {extra, "x"}}
		testing.expectf(t, !lw.workers_authorized(gate, "team", true, .Read, headers[:]), "accepted %s", extra)
	}
}

@(test)
real_workers_compute_the_check_for_every_count :: proc(t: ^testing.T) {
	expected := [?]u32{1, 3, 6, 10}
	for want, i in expected {
		count := u8(i + 1)
		probe: Probe
		pool := pool_with(t, &probe)
		defer ww.destroy(&pool)
		configure(t, pool, count)
		view, code := ask(pool, .Start)
		testing.expect(t, code == .Pending && view.phase == .Starting && view.owned == count && view.completed == 0)
		view = reach(t, pool, .Completed)
		testing.expect(t, view.phase == .Running && view.live == count && view.result == want)
		testing.expect_value(t, intrinsics.atomic_load(&probe.starts), i32(count))
		testing.expect_value(t, intrinsics.atomic_load(&probe.works), 1)
		ran_on_worker := false
		for slot in 0 ..< int(count) {
			id := probe.start_threads[slot]
			testing.expect(t, id != sync.current_thread_id())
			for other in 0 ..< slot {
				testing.expect(t, probe.start_threads[other] != id)
			}
			if id == probe.work_thread {ran_on_worker = true}
		}
		testing.expect(t, ran_on_worker)

		again, repeated := ask(pool, .Start)
		testing.expect(t, repeated == .Ok && again == view)
		testing.expect_value(t, ww.counts(pool).spawned, u64(count))
		_, stopping := ask(pool, .Stop)
		testing.expect_value(t, stopping, ww.Code.Pending)
		view = reach(t, pool, .Stopped)
		testing.expect(t, view.owned == 0 && view.result == want && view.completed == 1 && view.failure == .None)
		joined_all(t, pool)
		_, inert := ask(pool, .Stop)
		testing.expect_value(t, inert, ww.Code.Ok)

		view, code = ask(pool, .Start)
		testing.expect(t, code == .Pending && view.generation == 2 && view.completed == 0 && view.result == 0)
		view = reach(t, pool, .Completed)
		testing.expect_value(t, view.result, want)
		testing.expect_value(t, intrinsics.atomic_load(&probe.works), 2)
	}
}

@(test)
stop_in_flight_drains_the_claim_before_join :: proc(t: ^testing.T) {
	probe := Probe{hold_work = true}
	pool := pool_with(t, &probe)
	defer ww.destroy(&pool)
	configure(t, pool, 3)
	ask(pool, .Start)
	reach(t, pool, .Busy)
	sync.sema_wait(&probe.entered)

	view, code := ask(pool, .Stop)
	testing.expect(t, code == .Pending && view.phase == .Stopping && view.busy == 1 && view.queued == 0)
	// The held worker cannot be joined, and polling does not wait for it.
	for _ in 0 ..< 50 {
		ww.poll(pool)
		time.sleep(time.Millisecond)
	}
	view = ww.snapshot(pool)
	testing.expect(t, view.phase == .Stopping && view.owned >= 1 && view.busy == 1)
	_, write := ww.call(pool, {op = .Write, owner = OWNER, grant = true, enabled = false, count = 1})
	testing.expect_value(t, write, ww.Code.Conflict)
	_, start := ask(pool, .Start)
	testing.expect_value(t, start, ww.Code.Conflict)

	sync.sema_post(&probe.release)
	view = reach(t, pool, .Stopped)
	testing.expect(t, view.completed == 1 && view.result == 6 && view.enabled && view.count == 3)
	joined_all(t, pool)
}

@(test)
failed_second_spawn_rolls_back_and_recovers :: proc(t: ^testing.T) {
	probe := Probe{refuse_spawn = 2}
	pool := pool_with(t, &probe)
	defer ww.destroy(&pool)
	configure(t, pool, 3)
	view, code := ask(pool, .Start)
	testing.expect(t, code == .Unavailable && view.failure == .Spawn_Failed && view.owned <= 1)
	view = reach(t, pool, .Stopped)
	testing.expect(t, view.owned == 0 && view.completed == 0)
	testing.expect_value(t, ww.counts(pool), ww.Counts{1, 1})

	probe.refuse_spawn = 0
	_, code = ask(pool, .Start)
	testing.expect_value(t, code, ww.Code.Pending)
	view = reach(t, pool, .Completed)
	testing.expect(t, view.generation == 2 && view.result == 6 && view.failure == .None)
}

@(test)
unexpected_exit_retires_the_claim :: proc(t: ^testing.T) {
	probe := Probe{quit_on_work = true}
	pool := pool_with(t, &probe)
	defer ww.destroy(&pool)
	configure(t, pool, 2)
	ask(pool, .Start)
	view := reach(t, pool, .Stopped)
	testing.expect(t, view.failure == .Unexpected_Exit && view.completed == 0 && view.busy == 0 && view.owned == 0)
	joined_all(t, pool)

	probe.quit_on_work = false
	ask(pool, .Start)
	view = reach(t, pool, .Completed)
	testing.expect(t, view.generation == 2 && view.result == 3)
}

@(test)
readiness_timeout_tolerates_late_readiness :: proc(t: ^testing.T) {
	probe := Probe{hold_start = 2}
	pool := pool_with(t, &probe, 500 * time.Millisecond)
	defer ww.destroy(&pool)
	configure(t, pool, 2)
	ask(pool, .Start)
	view := reach(t, pool, .Stopping)
	testing.expect(t, view.failure == .Ready_Timeout && view.owned >= 1 && view.completed == 0)

	probe.hold_start = 0
	sync.sema_post(&probe.release)
	view = reach(t, pool, .Stopped)
	testing.expect(t, view.failure == .Ready_Timeout && view.live == 0 && view.owned == 0)
	joined_all(t, pool)
	ask(pool, .Start)
	view = reach(t, pool, .Completed)
	testing.expect(t, view.generation == 2 && view.result == 3)
}

@(test)
destroy_joins_in_every_phase :: proc(t: ^testing.T) {
	for stage in 0 ..< 4 {
		probe: Probe
		pool := pool_with(t, &probe)
		configure(t, pool, 4)
		if stage > 0 {ask(pool, .Start)}
		if stage > 1 {reach(t, pool, .Completed)}
		if stage > 2 {ask(pool, .Stop)}
		ww.destroy(&pool)
		testing.expect(t, pool.state == nil)
		testing.expect_value(t, intrinsics.atomic_load(&probe.starts), i32(0) if stage == 0 else i32(4))
		ww.destroy(&pool)
		_, code := ask(pool, .Read)
		testing.expect_value(t, code, ww.Code.Unavailable)
	}
}

// Fails every allocation after the budget is spent.
Budget :: struct {
	left:    int,
	backing: mem.Allocator,
}

budget_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	budget := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.left == 0 {return nil, .Out_Of_Memory}
		budget.left -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
allocation_failure_leaves_no_owned_worker :: proc(t: ^testing.T) {
	_, made := ww.create({owner = OWNER}, mem.nil_allocator())
	testing.expect(t, !made)

	budget := Budget{left = 1, backing = context.allocator}
	pool, ok := ww.create({owner = OWNER}, mem.Allocator{budget_proc, &budget})
	testing.expect(t, ok)
	defer ww.destroy(&pool)
	configure(t, pool, 2)
	view, code := ask(pool, .Start)
	testing.expect(t, code == .Unavailable && view.failure == .Spawn_Failed && view.phase == .Stopped && view.owned == 0)
	testing.expect_value(t, ww.counts(pool), ww.Counts{0, 0})

	budget.left = 1000
	ask(pool, .Start)
	view = reach(t, pool, .Completed)
	testing.expect(t, view.result == 3)
}

@(test)
callers_cannot_report_progress_or_replay_old_runs :: proc(t: ^testing.T) {
	pool, ok := ww.create({owner = OWNER, ceiling = 1})
	testing.expect(t, ok)
	defer ww.destroy(&pool)
	configure(t, pool, 1)
	for op in ([]ww.Op{.Ready, .Claim, .Complete, .Exit, .Joined, .Shutdown}) {
		_, code := ask(pool, op)
		testing.expect_value(t, code, ww.Code.Invalid)
	}
	_, foreign_code := ww.call(pool, {op = .Start, owner = OWNER + 1, grant = true})
	testing.expect_value(t, foreign_code, ww.Code.Forbidden)
	ask(pool, .Start)
	reach(t, pool, .Completed)
	ask(pool, .Stop)
	reach(t, pool, .Stopped)
	view, code := ask(pool, .Start)
	testing.expect(t, code == .Unavailable && view.generation == 1 && view.phase == .Stopped)

	// A completion from an earlier generation changes nothing.
	state := ww.initial(OWNER)
	state, _, _ = ww.transition(state, {op = .Write, owner = OWNER, grant = true, enabled = true, count = 1})
	state, _, _ = ww.transition(state, {op = .Start, owner = OWNER, grant = true})
	state, _, _ = ww.transition(state, {op = .Spawned, owner = OWNER, generation = 1})
	state, _, _ = ww.transition(state, {op = .Ready, owner = OWNER, generation = 1})
	state, _, _ = ww.transition(state, {op = .Claim, owner = OWNER, generation = 1})
	after, stale, _ := ww.transition(state, {op = .Complete, owner = OWNER, generation = 0, result = 1})
	testing.expect(t, stale == .Stale && after == state)
	after, stale, _ = ww.transition(state, {op = .Complete, owner = OWNER, generation = 1, result = 1})
	testing.expect(t, stale == .Ok && after.completed && after.result == 1)
}
