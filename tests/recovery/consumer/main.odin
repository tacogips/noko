package main

// Independent consumer for odin/recovery. It lives outside the package, uses
// only the public API, a real flowrun scheduler for reservations and a real
// review gate, and a synthetic offline child that appends one line per start
// and join to a private record file. Nothing here touches a provider, the
// network, credentials or a real user path. The record file models what the
// host observed; it makes no claim about disk safety.
//
// usage: consumer <private-run-dir>

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import fr "../../../odin/flowrun"
import rs "../../../odin/runstate"
import rec "../../../odin/recovery"

FIXTURE :: `{"format":"noko-local-v1","id":"consumer","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"agent","kind":"agent"},{"id":"copy","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"agent"},{"id":"end","nodeId":"copy"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"work",
"joinStepId":"end","fanoutDecl":{"items":["same","same","same","same","same","same","same","same"],"concurrency":2}}}]}`

failures := 0

check :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.eprintln("FAIL:", what)
	}
}

identity :: proc() -> rs.Identity {
	return rs.Identity{run_id = 11, definition = {0 = 3}, policy = {0 = 4}}
}

Host :: struct {
	plan: ^fr.Plan,
	sched: fr.Sched,
	attempt_of: [64]u64,
	phase_of: [64]rs.Active_Phase,
	attempt, head, now, rid, ref, seq: u64,
	e, s: ^rec.Engine,
	session: rec.Session,
	teardown: rec.Teardown,
	dir: string,
	gate: fr.Review_Gate,
	prior: fr.Sched,
	use_gate: bool,
}

// The synthetic child. One line per observed start and per join.
child_record :: proc(h: ^Host, line: string) {
	path := fmt.tprintf("%s/child.log", h.dir)
	old, _ := os.read_entire_file(path, context.temp_allocator)
	text := fmt.tprintf("%s%s\n", string(old), line)
	_ = os.write_entire_file(path, transmute([]byte)text)
}

child_count :: proc(h: ^Host, prefix: string) -> int {
	data, err := os.read_entire_file(fmt.tprintf("%s/child.log", h.dir), context.temp_allocator)
	if err != nil {return 0}
	n := 0
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, prefix) {n += 1}
	}
	return n
}

host_new :: proc(dir: string, a: mem.Allocator, deadline_ms: u64 = 600_000) -> ^Host {
	h := new(Host)
	h.dir = dir
	plan, code := fr.plan_compile(transmute([]u8)string(FIXTURE), a)
	check(code == .None, "plan compiles")
	h.plan = plan
	sched, ok := fr.sched_init(plan, 11, 60)
	check(ok, "scheduler admitted")
	h.sched = sched
	t0, issued := fr.sched_issue(&h.sched)
	check(issued, "start ticket")
	route := fr.plan_route(plan, 0, transmute([]u8)string("go"))
	check(fr.sched_settle_success(&h.sched, t0, route), "start settled")
	h.head, h.now, h.rid, h.ref = 20, 5_000, 500, 9_000
	h.session = rec.Session{.Live_Conversational, 4}
	h.e, h.s = new(rec.Engine), new(rec.Engine)
	p, st := rec.resolve_policy({})
	check(st == .Ok, "policy")
	hd := rs.Header{identity = identity(), limit = 60, start_ms = 5_000, deadline_ms = deadline_ms}
	first := host_reserve(h)
	check(rec.init(h.e, hd, p, first, h.head, h.now) == .Ok, "engine init")
	return h
}

host_free :: proc(h: ^Host) {
	fr.plan_release(&h.plan)
	free(h.e)
	free(h.s)
	free(h)
}

// A fresh reservation from the real scheduler. The scheduler issues a batch of
// at most two items and starts the next batch only when the whole batch is
// settled, so a full batch is retired together, as the host does once every
// attempt in it has been fenced or has finished.
host_reserve :: proc(h: ^Host) -> rs.Key {
	if h.sched.live_n == fr.MAX_CONCURRENCY {
		for h.sched.live_n > 0 {
			old := h.sched.live[0]
			if !fr.sched_settle_success(&h.sched, old, fr.Route{}) {
				check(false, "retire old item")
				break
			}
		}
	}
	t, ok := fr.sched_issue(&h.sched)
	check(ok, "fresh reservation")
	h.attempt += 1
	h.attempt_of[t.serial], h.phase_of[t.serial] = h.attempt, .Reserved
	h.seq = 0
	return rs.Key{identity = identity(), ticket = t, attempt = h.attempt}
}

active_list :: proc(h: ^Host, out: []rs.Active) -> []rs.Active {
	for k in 0 ..< int(h.sched.live_n) {
		t := h.sched.live[k]
		out[k] = rs.Active{key = rs.Key{identity = identity(), ticket = t, attempt = h.attempt_of[t.serial]}, phase = h.phase_of[t.serial]}
	}
	return out[:h.sched.live_n]
}

step :: proc(h: ^Host, req: rec.Request, cancel := false) -> rec.Result {
	buf: [fr.MAX_CONCURRENCY]rs.Active
	v := rec.View{
		identity = identity(), head_revision = h.head, route = 3, sched = &h.sched,
		active = active_list(h, buf[:]), session = h.session, teardown = h.teardown,
	}
	if h.use_gate {v.prior = rec.Prior{&h.gate, &h.prior}}
	res := rec.prepare(h.e, h.s, h.e.revision, &v, rs.Sample{now_ms = h.now, cancel = cancel}, req)
	if res.committed {
		// A durable commit is the only thing that may adopt the candidate.
		h.e^ = h.s^
		h.head += 1
		// Effects run only after the commit and exactly once.
		if res.effect.kind == .Launch {h.phase_of[res.effect.key.ticket.serial] = .Dispatched}
	}
	return res
}

next_id :: proc(h: ^Host) -> u64 {
	h.rid += 1
	return h.rid
}

launch :: proc(h: ^Host, key: rs.Key, input, bytes: u64, op := rec.Op.Claim) -> rec.Result {
	id := next_id(h)
	h.ref += 2
	req := rec.Request{id = id, op = op, key = key, input_rev = input, final_bytes = bytes}
	if op == .Retry {req.parent = h.e.attempts[h.e.attempt_n - 1].key}
	req.auth = rec.Auth{request = id, key = key, input_rev = input, route = 3, revision = h.head, grant_ref = h.ref, charge_ref = h.ref + 1, units = 5, limit = 60}
	res := step(h, req)
	return res
}

observe_start :: proc(h: ^Host, key: rs.Key) -> rec.Result {
	h.seq += 1
	res := step(h, rec.Request{id = next_id(h), op = .Start, key = key, seq = h.seq})
	if res.status == .Applied {child_record(h, fmt.tprintf("start %d", key.attempt))}
	return res
}

finish :: proc(h: ^Host, key: rs.Key, o: rec.Outcome) -> rec.Result {
	h.seq += 1
	res := step(h, rec.Request{id = next_id(h), op = .Complete, key = key, seq = h.seq, outcome = o})
	if res.status == .Applied || res.status == .Late {child_record(h, fmt.tprintf("join %d", key.attempt))}
	return res
}

reopen :: proc(h: ^Host) -> rec.Restore_Status {
	buf := make([]u8, rec.IMAGE_MAX)
	defer delete(buf)
	n, commitment, ok := rec.export(h.e, buf)
	check(ok, "export")
	path := fmt.tprintf("%s/image.bin", h.dir)
	check(os.write_entire_file(path, buf[:n]) == nil, "write image")
	data, err := os.read_entire_file(path, context.allocator)
	check(err == nil, "read image")
	defer delete(data)
	fresh, tmp := new(rec.Engine), new(rec.Engine)
	defer free(fresh)
	defer free(tmp)
	want := rec.Restore_Expect{identity = identity(), head_revision = h.e.head, commitment = commitment}
	st := rec.restore(fresh, tmp, data, want)
	if st == .Ok {h.e^ = fresh^}
	return st
}

scenario_local_then_smaller :: proc(dir: string, a: mem.Allocator) {
	h := host_new(dir, a)
	defer host_free(h)
	limit := h.e.policy.final_limit
	key := h.e.first
	res := launch(h, key, 1, limit + 1)
	check(res.status == .Applied && res.reason == .Local_Overflow && res.effect.kind == .None, "local overflow records no effect")
	check(rec.inspect(h.e).totals.launches == 0, "local overflow launches nothing")
	check(child_count(h, "start") == 0, "child never started on local overflow")
	check(reopen(h) == .Ok, "reopen after local overflow")
	check(rec.inspect(h.e).next == .Explicit, "no automatic retry after reopen")
	// Smaller input with fresh authorization proceeds; both outcomes stay visible.
	fresh := host_reserve(h)
	empty := launch(h, fresh, 2, 0, .Retry)
	check(empty.status == .Invalid && empty.reason == .Empty_Assembly, "empty assembly is rejected")
	res = launch(h, fresh, 2, limit, .Retry)
	check(res.status == .Applied && res.effect.kind == .Launch, "smaller retry launches")
	check(observe_start(h, fresh).status == .Applied, "retry start")
	// Stable duplicates add nothing, also across a reopen.
	dup := h.e.receipts[1].intent
	check(reopen(h) == .Ok, "reopen after retry")
	check(step(h, dup).status == .Duplicate, "duplicate retry returns the receipt")
	check(launch(h, fresh, 2, limit, .Retry).status == .Denied, "new id cannot start a third attempt")
	check(rec.inspect(h.e).totals.launches == 1 && child_count(h, "start") == 1, "exactly one launch")
	check(h.e.attempts[0].result == .Local_Overflow, "old outcome is preserved")
}

scenario_provider_then_smaller :: proc(dir: string, a: mem.Allocator) {
	h := host_new(dir, a)
	defer host_free(h)
	key := h.e.first
	check(launch(h, key, 1, 100).effect.kind == .Launch, "first launch")
	check(observe_start(h, key).status == .Applied, "first start")
	res := finish(h, key, .Refused)
	check(res.status == .Applied && res.reason == .Provider_Overflow, "provider refusal recorded")
	fresh := host_reserve(h)
	check(launch(h, fresh, 1, 50, .Retry).status == .Denied, "unchanged input is not retried")
	check(launch(h, fresh, 2, 100, .Retry).status == .Denied, "same size is not retried")
	check(launch(h, fresh, 2, 50, .Retry).effect.kind == .Launch, "smaller input retries")
	check(observe_start(h, fresh).status == .Applied, "retry start")
	check(rec.inspect(h.e).totals.launches == 2 && child_count(h, "start") == 2, "provider then smaller totals two")
	// Reverse and repeated terminal accounting: pending is not zero.
	sum := rec.inspect(h.e)
	check(sum.totals.pending_n == 2 && sum.totals.zero_n == 0, "pending differs from reported zero")
	u := step(h, rec.Request{id = next_id(h), op = .Usage, key = fresh, cost = rec.Cost{true, 0}})
	check(u.status == .Applied, "usage before terminal")
	check(finish(h, fresh, .Failed).status == .Applied, "terminal after usage")
	same := rec.Request{id = next_id(h), op = .Usage, key = fresh, cost = rec.Cost{true, 0}}
	check(step(h, same).status == .Idle, "usage twice adds nothing")
	check(step(h, rec.Request{id = next_id(h), op = .Usage, key = fresh, cost = rec.Cost{true, 3}}).status == .Conflict, "conflicting usage refused")
	check(step(h, rec.Request{id = next_id(h), op = .Usage, key = key, cost = rec.Cost{false, 0}}).status == .Applied, "unreported cost recorded")
	sum = rec.inspect(h.e)
	check(sum.totals.zero_n == 1 && sum.totals.unreported_n == 1 && sum.totals.pending_n == 0, "zero versus unreported")
}

scenario_stall_and_fence :: proc(dir: string, a: mem.Allocator) {
	h := host_new(dir, a)
	defer host_free(h)
	key := h.e.first
	check(launch(h, key, 1, 100).effect.kind == .Launch, "launch")
	check(observe_start(h, key).status == .Applied, "start")
	// Heartbeats do not move the stall clock.
	for _ in 0 ..< 5 {
		h.now += 40_000
		h.seq += 1
		check(step(h, rec.Request{id = next_id(h), op = .Heartbeat, key = key, seq = h.seq}).status == .Applied, "heartbeat")
	}
	h.rid += 1
	id := next_id(h)
	h.ref += 2
	tick := rec.Request{id = id, op = .Tick}
	tick.auth = rec.Auth{request = id, key = key, input_rev = 1, route = 3, revision = h.head, grant_ref = h.ref, charge_ref = h.ref + 1, units = 5, limit = 60}
	res := step(h, tick)
	check(res.effect.kind == .Send_Nudge, "stalled attempt with a live session is nudged")
	// A delivery with unknown outcome blocks all further effects.
	un := step(h, rec.Request{id = next_id(h), op = .Nudge_Result, key = key, ordinal = 1, nudge = .Unknown})
	check(un.status == .Latched && un.effect.kind == .Stop_Attempt, "unknown delivery latches a stop")
	check(finish(h, key, .Success).status == .Late, "result after fencing is late")
	check(rec.inspect(h.e).cause == .Uncertain, "late success cannot rescue the invocation")
	h.teardown = rec.Teardown{key = key, exited = true, joined = true, retired = true, effects = .None_Outstanding}
	check(step(h, rec.Request{id = next_id(h), op = .Stop_Confirmed, key = key}).status == .Applied, "drained")
	fresh := host_reserve(h)
	check(launch(h, fresh, 2, 10).status == .Frozen, "uncertain never replaces")
	check(child_count(h, "start") == 1 && child_count(h, "join") == 1, "one start and one join")
}

scenario_exhausted_and_stale :: proc(dir: string, a: mem.Allocator) {
	h := host_new(dir, a)
	defer host_free(h)
	// Spend the whole shared allowance through explicit retries.
	key := h.e.first
	check(launch(h, key, 1, 100).effect.kind == .Launch, "launch")
	check(observe_start(h, key).status == .Applied, "start")
	check(finish(h, key, .Failed).status == .Applied, "joined failure")
	for i in 0 ..< int(h.e.policy.max_replacements) {
		fresh := host_reserve(h)
		check(launch(h, fresh, u64(i + 2), 90, .Retry).effect.kind == .Launch, "retry within allowance")
		check(observe_start(h, fresh).status == .Applied, "retry start")
		check(finish(h, fresh, .Failed).status == .Applied, "retry fails")
	}
	fresh := host_reserve(h)
	res := launch(h, fresh, 9, 80, .Retry)
	check(res.status == .Denied && res.reason == .Allowance && res.cause == .Exhausted, "allowance exhausted")
	check(reopen(h) == .Ok, "reopen exhausted")
	check(launch(h, fresh, 10, 70, .Retry).status == .Frozen, "exhausted stays exhausted after reopen")
	check(rec.inspect(h.e).allowance_left == 0, "no credit left")

	// Stale and forged images are distinguished from malformed ones.
	buf := make([]u8, rec.IMAGE_MAX)
	defer delete(buf)
	n, commitment, ok := rec.export(h.e, buf)
	check(ok, "export")
	dst, tmp := new(rec.Engine), new(rec.Engine)
	defer free(dst)
	defer free(tmp)
	want := rec.Restore_Expect{identity = identity(), head_revision = h.e.head, commitment = commitment}
	newer := want
	newer.head_revision += 1
	check(rec.restore(dst, tmp, buf[:n], newer) == .Stale, "stale head")
	forged := want
	forged.commitment[3] ~= 0x40
	check(rec.restore(dst, tmp, buf[:n], forged) == .Forged, "forged commitment")
	check(rec.restore(dst, tmp, buf[:n / 2], want) == .Malformed, "truncated image")
	check(dst.revision == 0, "refusals import nothing")
	check(rec.restore(dst, tmp, buf[:n], want) == .Ok && dst.revision == h.e.revision, "genuine image restores")
}

scenario_clock_and_crash :: proc(dir: string, a: mem.Allocator) {
	// Clock crossing the deadline before the launch commits: no launch effect.
	h := host_new(dir, a, 60_000)
	key := h.e.first
	h.now += 60_000
	res := launch(h, key, 1, 100)
	check(res.status == .Latched && res.cause == .Timeout && res.effect.kind == .None, "deadline before launch")
	check(rec.inspect(h.e).totals.launches == 0, "no launch past the deadline")
	host_free(h)

	// Crash between the claim commit and the start: never resend.
	h = host_new(dir, a)
	defer host_free(h)
	key = h.e.first
	req := rec.Request{id = next_id(h), op = .Claim, key = key, input_rev = 1, final_bytes = 100}
	h.ref += 2
	req.auth = rec.Auth{request = req.id, key = key, input_rev = 1, route = 3, revision = h.head, grant_ref = h.ref, charge_ref = h.ref + 1, units = 5, limit = 60}
	check(step(h, req).effect.kind == .Launch, "claim commits the single launch")
	check(reopen(h) == .Ok, "restart after claim")
	again := step(h, req)
	check(again.status == .Duplicate && again.effect.kind == .None, "restart never resends the claim")
	other := launch(h, key, 1, 100)
	check(other.effect.kind == .None, "no second launch for the same reservation")
	// Uncertain stop: failed teardown ends recovery.
	h.now += 1
	un := step(h, rec.Request{id = next_id(h), op = .Tick}, cancel = true)
	check(un.status == .Latched && un.cause == .Cancelled && un.effect.kind == .Stop_Attempt, "cancellation fences the claimed attempt")
	h.teardown = rec.Teardown{key = key, exited = true, joined = true, retired = true, effects = .Unknown}
	bad := step(h, rec.Request{id = next_id(h), op = .Stop_Confirmed, key = key})
	check(bad.status == .Denied && bad.reason == .Teardown, "uncertain effects are not drained")
	check(rec.inspect(h.e).cause == .Cancelled, "cancellation keeps precedence")
}

scenario_review_gate :: proc(dir: string, a: mem.Allocator) {
	h := host_new(dir, a)
	defer host_free(h)
	key := h.e.first
	check(launch(h, key, 1, 100).effect.kind == .Launch, "launch")
	check(observe_start(h, key).status == .Applied, "start")
	check(finish(h, key, .Failed).status == .Applied, "joined failure")
	// Real flowrun gate and scheduler: only an eligible terminal stop retries.
	prior, ok := fr.sched_init(h.plan, 11, 60)
	check(ok, "prior scheduler")
	h.prior = prior
	fr.sched_stop(&h.prior, .Failed)
	h.gate = fr.Review_Gate{bound = true}
	h.use_gate = true
	fresh := host_reserve(h)
	check(launch(h, fresh, 2, 90, .Retry).reason == .Gate, "ineligible stop is not retried")
	h.gate.retry_eligible = true
	check(launch(h, fresh, 2, 90, .Retry).effect.kind == .Launch, "eligible stop retries")
	g := fr.Review_Gate{bound = true, steps = {0, 1, 2, 3}, pending = .Repair, revision = 2}
	ng, restarted := rec.restart_gate(&g)
	check(restarted && ng.revision == 2 && ng.pending == .Repair && !ng.verified, "restart preserves revision and repair only")
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: consumer <private-run-dir>")
		os.exit(2)
	}
	dir := os.args[1]
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	a := context.allocator
	for name, i in ([?]string{"local", "provider", "stall", "exhausted", "clock", "gate"}) {
		sub := fmt.aprintf("%s/%s", dir, name)
		defer delete(sub)
		_ = os.make_directory(sub)
		switch i {
		case 0: scenario_local_then_smaller(sub, a)
		case 1: scenario_provider_then_smaller(sub, a)
		case 2: scenario_stall_and_fence(sub, a)
		case 3: scenario_exhausted_and_stale(sub, a)
		case 4: scenario_clock_and_crash(sub, a)
		case 5: scenario_review_gate(sub, a)
		}
	}
	leaks := len(track.allocation_map)
	bad := len(track.bad_free_array)
	fmt.printf("recovery consumer failures=%d leaks=%d bad_frees=%d\n", failures, leaks, bad)
	if failures != 0 || leaks != 0 || bad != 0 {os.exit(1)}
}
