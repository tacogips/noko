#+test
package flowrun

// Runner tests for tagged windows. The plan and set are built by hand so the
// runner is checked without the compiler. Fake host records are independent
// of the code under test.

import "../flowcore"
import "core:testing"

@(private = "file")
Fixture :: struct {
	plan:  Plan,
	set:   Window_Set,
	spans: [WINDOW_MAX_ITEMS]Span,
	pool:  [WINDOW_MAX_ITEMS * 8 + 64]u8,
	used:  int,
}

@(private = "file")
add_text :: proc(f: ^Fixture, s: string) -> Span {
	sp := Span{u32(f.used), u32(len(s))}
	copy(f.pool[f.used:], s)
	f.used += len(s)
	return sp
}

// Steps: 0 literal source, 1 worker of `kind`, 2 pass join (finish).
@(private = "file")
fixture_build :: proc(f: ^Fixture, items: []string, c: u32, worker: Node_Kind) {
	f.plan.pool = f.pool[:]
	f.plan.nodes[0] = Node{id = add_text(f, "a"), kind = .Literal, text = add_text(f, "go")}
	f.plan.nodes[1] = Node{id = add_text(f, "w"), kind = worker}
	f.plan.nodes[2] = Node{id = add_text(f, "j"), kind = .Pass}
	f.plan.n_nodes, f.plan.n_steps = 3, 3
	f.plan.steps[0] = Step{id = add_text(f, "s"), node = 0, succ = .Fanout, a = 1, b = 2, conc = c}
	f.plan.steps[1] = Step{id = add_text(f, "x"), node = 1, role = .Worker, follow = 2, succ = .Finish}
	f.plan.steps[2] = Step{id = add_text(f, "y"), node = 2, role = .Join, succ = .Finish}
	if worker == .Agent {
		f.plan.agents = 1
	}
	f.plan.admitted = true
	for text, i in items {
		f.spans[i] = add_text(f, text)
	}
	f.set.rows[0] = Window_Row{true, 1, 2, 0, u32(len(items)), c}
	f.set.items, f.set.pool = f.spans[:len(items)], f.pool[:]
}

@(private = "file")
fill :: proc(items: []string) {
	for &s in items {
		s = "x"
	}
}

@(private = "file")
Fake :: struct {
	pending:   [MAX_CONCURRENCY]^Job,
	started:   [WINDOW_MAX_ITEMS]int,
	joined:    [WINDOW_MAX_ITEMS]int,
	n_started: int,
	live:      int,
	peak:      int,
	hold0:     bool, // keep item 0 until every other item returned
	returned:  int,
	total:     int, // operands in the window
	cancel_at: int, // cancel once this many starts happened, zero for never
	zero_seen: bool, // item 2 started while item 0 was still blocked
	order:     [WINDOW_MAX_ITEMS]u32,
}

@(private = "file")
fake_start :: proc(ctx: rawptr, job: ^Job) -> bool {
	f := (^Fake)(ctx)
	for i in 0 ..< MAX_CONCURRENCY {
		if f.pending[i] == nil {
			f.pending[i] = job
			item := job.eff.ticket.item
			f.started[item] += 1
			f.order[f.n_started] = item
			f.n_started += 1
			f.live += 1
			f.peak = max(f.peak, f.live)
			if item == 2 && f.hold0 {
				for p in f.pending {
					if p != nil && p.eff.ticket.item == 0 {f.zero_seen = true}
				}
			}
			return true
		}
	}
	return false
}

@(private = "file")
fake_join :: proc(ctx: rawptr, job: ^Job) {
	f := (^Fake)(ctx)
	f.joined[job.eff.ticket.item] += 1
}

@(private = "file")
fake_wait :: proc(ctx: rawptr, ms: u64) {
	f := (^Fake)(ctx)
	pick := -1
	for p, i in f.pending {
		if p == nil {continue}
		if f.hold0 && p.eff.ticket.item == 0 && (f.live > 1 || f.n_started < f.total) {continue}
		if pick < 0 || p.eff.ticket.item > f.pending[pick].eff.ticket.item {pick = i}
	}
	if pick < 0 {
		return
	}
	job := f.pending[pick]
	f.pending[pick] = nil
	f.live -= 1
	f.returned += 1
	text := [?]u8{'r', '0' + u8(job.eff.ticket.item % 10)}
	job_complete(job, .Ok, text[:])
}

@(private = "file")
fake_now :: proc(ctx: rawptr) -> u64 {
	return 1
}

@(private = "file")
fake_cancelled :: proc(ctx: rawptr) -> bool {
	f := (^Fake)(ctx)
	return f.cancel_at != 0 && f.n_started >= f.cancel_at
}

@(private = "file")
fake_host :: proc(f: ^Fake) -> Host {
	return Host{ctx = f, start = fake_start, join = fake_join, wait = fake_wait, now_ms = fake_now, cancelled = fake_cancelled}
}

@(private = "file")
pass_host :: proc() -> Host {
	return Host{now_ms = fake_now}
}

@(private = "file")
cfg_of :: proc(steps: u32, grant: ^Grant = nil) -> Run_Config {
	return Run_Config{run_id = 9, max_steps = steps, deadline_ms = 1000, grant = grant}
}

@(test)
window_runs_mixed_operands_in_input_order :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	items := [?]string{"a", "b\"q", "c\\d", "e\nf", "é☃", "same", "same", "", "tab\t", "7", "8", "9", "10", "11", "12", "13", "14"}
	fixture_build(f,items[:], 2, .Pass)
	res := run_windows(&f.plan, &f.set, cfg_of(256), pass_host(), context.allocator)
	defer run_result_release(&res)
	testing.expect_value(t, res.code, Code.None)
	testing.expect_value(t, res.used, u32(19))
	testing.expect_value(t, string(result_bytes(&res)), `["a","b\"q","c\\d","e\u000af","é☃","same","same","","tab\u0009","7","8","9","10","11","12","13","14"]`)
}

@(test)
window_empty_singleton_and_capacity_one :: proc(t: ^testing.T) {
	cases := [?]struct {
		n, c: int,
		want: string,
		used: u32,
	}{{0, 1, "[]", 2}, {0, 2, "[]", 2}, {1, 1, `["x"]`, 3}, {1, 2, `["x"]`, 3}, {3, 1, `["x","x","x"]`, 5}}
	for k in cases {
		f := new(Fixture)
		defer free(f)
		items: [3]string; fill(items[:])
		fixture_build(f,items[:k.n], u32(k.c), .Pass)
		res := run_windows(&f.plan, &f.set, cfg_of(256), pass_host(), context.allocator)
		defer run_result_release(&res)
		testing.expect_value(t, res.code, Code.None)
		testing.expect_value(t, res.used, k.used)
		testing.expect_value(t, string(result_bytes(&res)), k.want)
	}
}

@(test)
window_budget_is_exact_and_one_short_fails_before_the_source :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	items: [17]string; fill(items[:])
	fixture_build(f,items[:], 2, .Pass)
	ok := run_windows(&f.plan, &f.set, cfg_of(19), pass_host(), context.allocator)
	defer run_result_release(&ok)
	testing.expect_value(t, ok.code, Code.None)
	short := run_windows(&f.plan, &f.set, cfg_of(18), pass_host(), context.allocator)
	defer run_result_release(&short)
	testing.expect_value(t, short.code, Code.Step_Limit)
	testing.expect_value(t, short.used, u32(0)) // the source never started
	fixture_build(f,nil, 2, .Pass)
	empty := run_windows(&f.plan, &f.set, cfg_of(2), pass_host(), context.allocator)
	defer run_result_release(&empty)
	testing.expect_value(t, empty.code, Code.None)
	none := run_windows(&f.plan, &f.set, cfg_of(1), pass_host(), context.allocator)
	defer run_result_release(&none)
	testing.expect_value(t, none.code, Code.Step_Limit)
}

@(test)
window_refills_while_item_zero_stays_blocked :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	items: [6]string; fill(items[:])
	fixture_build(f,items[:], 2, .Agent)
	fake := new(Fake)
	defer free(fake)
	fake.hold0, fake.total = true, 6
	grant := Grant{executable = "/bin/x", working_dir = "/tmp", home = "/tmp"}
	res := run_windows(&f.plan, &f.set, cfg_of(256, &grant), fake_host(fake), context.allocator)
	defer run_result_release(&res)
	testing.expect_value(t, res.code, Code.None)
	testing.expect_value(t, fake.peak, 2)
	testing.expect(t, fake.zero_seen, "item 2 started while item 0 was blocked")
	for i in 0 ..< 6 {
		testing.expect_value(t, fake.started[i], 1)
		testing.expect_value(t, fake.joined[i], 1)
	}
	testing.expect_value(t, string(result_bytes(&res)), `["r0","r1","r2","r3","r4","r5"]`)
}

@(test)
window_failed_worker_stops_and_joins_every_started_job :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	items: [4]string; fill(items[:])
	fixture_build(f,items[:], 2, .Fail)
	res := run_windows(&f.plan, &f.set, cfg_of(256), pass_host(), context.allocator)
	defer run_result_release(&res)
	testing.expect_value(t, res.code, Code.Failed)
	testing.expect_value(t, res.used, u32(2))
	testing.expect_value(t, len(result_bytes(&res)), 0)
}

@(test)
window_cancellation_leaves_no_started_job_unjoined :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	items: [6]string; fill(items[:])
	fixture_build(f,items[:], 2, .Agent)
	fake := new(Fake)
	defer free(fake)
	fake.cancel_at = 3
	grant := Grant{executable = "/bin/x", working_dir = "/tmp", home = "/tmp"}
	res := run_windows(&f.plan, &f.set, cfg_of(256, &grant), fake_host(fake), context.allocator)
	defer run_result_release(&res)
	testing.expect_value(t, res.code, Code.Cancelled)
	testing.expect(t, fake.n_started <= 3, "no start after the cancellation")
	for i in 0 ..< 6 {
		testing.expect_value(t, fake.joined[i], fake.started[i])
	}
}

@(test)
window_set_is_checked_before_any_effect :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	items: [2]string; fill(items[:])
	fixture_build(f,items[:], 2, .Pass)
	f.set.rows[0].n = 1 // exact count no longer matches the operand slice
	bad := run_windows(&f.plan, &f.set, cfg_of(256), pass_host(), context.allocator)
	defer run_result_release(&bad)
	testing.expect_value(t, bad.code, Code.Internal)
	fixture_build(f,items[:], 2, .Pass)
	f.plan.steps[1].role = .Ordinary
	role := run_windows(&f.plan, &f.set, cfg_of(256), pass_host(), context.allocator)
	defer run_result_release(&role)
	testing.expect_value(t, role.code, Code.Internal)
	fixture_build(f,items[:], 2, .Pass)
	f.set.rows[0].c = 3
	wide := run_windows(&f.plan, &f.set, cfg_of(256), pass_host(), context.allocator)
	defer run_result_release(&wide)
	testing.expect_value(t, wide.code, Code.Internal)
	fixture_build(f,items[:], 2, .Pass)
	none := run_windows(&f.plan, nil, cfg_of(256), pass_host(), context.allocator)
	defer run_result_release(&none)
	testing.expect_value(t, none.code, Code.Internal)
	// The legacy entry point never accepts a tagged source.
	legacy := run(&f.plan, cfg_of(256), pass_host(), context.allocator)
	defer run_result_release(&legacy)
	testing.expect_value(t, legacy.code, Code.Internal)
}

@(test)
window_escaped_matches_the_encoder :: proc(t: ^testing.T) {
	text := [?]u8{'a', '"', '\\', 0x1f, 0xc3, 0xa9}
	dst: [64]u8
	pos := 0
	testing.expect(t, flowcore.emit_string(dst[:], &pos, text[:]), "fits")
	testing.expect_value(t, u32(pos), window_escaped(text[:]))
}
