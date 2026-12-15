#+test
package flowrun

// Native tests: no process, no network, no provider. A scripted fake Host
// stands in for agent workers, so launches are counted from independent
// records (what the fake saw), never from the code under test.

import "base:runtime"
import "core:mem"
import "core:testing"

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

EXAMPLE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],
 "transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
 "joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

// ask -> agent a; "green" -> agent b -> end; otherwise -> literal stop
CHAIN :: `{"format":"noko-local-v1","id":"chain","entryStepId":"start",
 "nodes":[{"id":"ask","kind":"literal","text":"ask"},{"id":"ag","kind":"agent"},
 {"id":"cp","kind":"pass"},{"id":"halt","kind":"literal","text":"stop"}],
 "steps":[{"id":"start","nodeId":"ask"},{"id":"a","nodeId":"ag"},{"id":"b","nodeId":"ag"},
 {"id":"end","nodeId":"cp"},{"id":"stop","nodeId":"halt"}],
 "transitions":[
 {"fromStepId":"b","target":{"kind":"local","toStepId":"end"}},
 {"fromStepId":"stop","target":{"kind":"local","toStepId":"end"}},
 {"fromStepId":"a","target":{"kind":"local","toStepId":"stop","otherwise":true}},
 {"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"green"}},
 {"fromStepId":"start","target":{"kind":"local","toStepId":"a"}}]}`

// two agent children over x and y, then an agent join
AGENT_WAVE :: `{"format":"noko-local-v1","id":"w","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"ag"}],
 "transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
 "joinStepId":"end","fanoutDecl":{"items":["x","y"],"concurrency":2}}}]}`

H :: `{"format":"noko-local-v1","id":"m","entryStepId":"s",`
NODE :: `"nodes":[{"id":"n","kind":"literal","text":"t"}],`
STEP :: `"steps":[{"id":"s","nodeId":"n"}],`

grant :: proc() -> Grant {
	return Grant{executable = "/opt/claude", working_dir = "/tmp/work", home = "/tmp/home"}
}

compile_code :: proc(json: string) -> Code {
	p, code := plan_compile(transmute([]u8)json, context.allocator)
	plan_release(&p)
	return code
}

// ---------------------------------------------------------------------------
// Scripted fake host
// ---------------------------------------------------------------------------

Fake :: struct {
	now, tick:       u64,
	starts, joins:   int,
	waits:           int,
	prompts:         [8][256]u8,
	prompt_len:      [8]int,
	first_reply:     string,
	fail_prompt:     string,
	reverse_one:     bool, // deliver one pending job per wait, highest item first
	hold:            bool, // never deliver
	fail_start_at:   int,
	cancel_at_start: int,
	pend:            [2]^Job,
	n_pend:          int,
}

fake_prompt :: proc(f: ^Fake, k: int) -> string {
	return string(f.prompts[k][:f.prompt_len[k]])
}

fake_remove :: proc(f: ^Fake, job: ^Job) {
	for i in 0 ..< f.n_pend {
		if f.pend[i] == job {
			f.pend[i] = f.pend[f.n_pend - 1]
			f.pend[f.n_pend - 1] = nil
			f.n_pend -= 1
			return
		}
	}
}

fake_start :: proc(ctx: rawptr, job: ^Job) -> bool {
	f := (^Fake)(ctx)
	f.starts += 1
	if f.fail_start_at == f.starts {
		return false
	}
	if f.starts <= len(f.prompts) {
		f.prompt_len[f.starts - 1] = copy(f.prompts[f.starts - 1][:], job.eff.input)
	}
	f.pend[f.n_pend] = job
	f.n_pend += 1
	return true
}

fake_deliver :: proc(f: ^Fake, job: ^Job) {
	input := job.eff.input
	fake_remove(f, job)
	switch {
	case f.fail_prompt != "" && input == f.fail_prompt:
		job_complete(job, .Failed, nil)
	case input == "ask":
		job_complete(job, .Ok, transmute([]u8)f.first_reply)
	case input == "green":
		job_complete(job, .Ok, transmute([]u8)string("done"))
	case:
		job_complete(job, .Ok, transmute([]u8)input)
	}
}

fake_wait :: proc(ctx: rawptr, ms: u64) {
	f := (^Fake)(ctx)
	f.waits += 1
	if f.hold || f.n_pend == 0 {
		return
	}
	if f.reverse_one {
		best := 0
		for i in 1 ..< f.n_pend {
			if f.pend[i].eff.ticket.item > f.pend[best].eff.ticket.item {
				best = i
			}
		}
		fake_deliver(f, f.pend[best])
		return
	}
	for f.n_pend > 0 {
		fake_deliver(f, f.pend[0])
	}
}

// A revoked job is finished by the host before it is joined, like a worker
// that observed the stop flag.
fake_join :: proc(ctx: rawptr, job: ^Job) {
	f := (^Fake)(ctx)
	if job.done == 0 {
		job_complete(job, .Cancelled, nil)
	}
	fake_remove(f, job)
	f.joins += 1
}

fake_now :: proc(ctx: rawptr) -> u64 {
	f := (^Fake)(ctx)
	v := f.now
	f.now += f.tick
	return v
}

fake_cancelled :: proc(ctx: rawptr) -> bool {
	f := (^Fake)(ctx)
	return f.cancel_at_start > 0 && f.starts >= f.cancel_at_start
}

fake_host :: proc(f: ^Fake) -> Host {
	return Host{ctx = f, start = fake_start, join = fake_join, wait = fake_wait, now_ms = fake_now, cancelled = fake_cancelled}
}

run_json :: proc(json: string, f: ^Fake, max_steps: u32, deadline: u64, g: ^Grant) -> (res: Run_Result, code: Code) {
	plan, pcode := plan_compile(transmute([]u8)json, context.allocator)
	if pcode != .None {
		return {}, pcode
	}
	res = run(plan, Run_Config{run_id = 7, max_steps = max_steps, deadline_ms = deadline, grant = g}, fake_host(f), context.allocator)
	plan_release(&plan)
	return res, res.code
}

// ---------------------------------------------------------------------------
// Plans
// ---------------------------------------------------------------------------

@(test)
test_plan_accepts_closed_dialect :: proc(t: ^testing.T) {
	testing.expect_value(t, compile_code(EXAMPLE), Code.None)
	testing.expect_value(t, compile_code(CHAIN), Code.None)
	testing.expect_value(t, compile_code(AGENT_WAVE), Code.None)
	testing.expect_value(t, compile_code(H + NODE + STEP + `"transitions":[]}`), Code.None)
	// Escaped values decode before comparison.
	testing.expect_value(t, compile_code(`{"format":"noko-local-v1","id":"m","entryStepId":"s",` +
		`"nodes":[{"id":"n","kind":"literal","text":"aé\n"}],` + STEP + `"transitions":[]}`), Code.None)
}

@(test)
test_plan_rejects_whole_input_before_effects :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		json: string,
		want: Code,
	}
	cases := [?]Case {
		{"empty", ``, .Invalid_Json},
		{"junk suffix", H + NODE + STEP + `"transitions":[]} x`, .Invalid_Json},
		{"unknown root key", H + NODE + STEP + `"transitions":[],"x":1}`, .Invalid_Plan},
		{"duplicate root key", H + NODE + NODE + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"escaped duplicate key", H + `"id":"x",` + NODE + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"wrong format", `{"format":"noko-local-v2","id":"m","entryStepId":"s",` + NODE + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"null text", H + `"nodes":[{"id":"n","kind":"literal","text":null}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"blank text", H + `"nodes":[{"id":"n","kind":"literal","text":"  \t"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"nul text", H + `"nodes":[{"id":"n","kind":"literal","text":"a\u0000b"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"unsupported node field", H + `"nodes":[{"id":"n","kind":"literal","text":"t","command":"sh"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"shell kind", H + `"nodes":[{"id":"n","kind":"shell","text":"t"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"agent with model field", H + `"nodes":[{"id":"n","kind":"agent","model":"x"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"agent entry", H + `"nodes":[{"id":"n","kind":"agent"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"pass entry", H + `"nodes":[{"id":"n","kind":"pass"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"missing entry step", `{"format":"noko-local-v1","id":"m","entryStepId":"q",` + NODE + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"unused node", H + `"nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"u","kind":"pass"}],` + STEP + `"transitions":[]}`, .Invalid_Plan},
		{"dangling node", H + NODE + `"steps":[{"id":"s","nodeId":"zz"}],"transitions":[]}`, .Invalid_Plan},
		{"bad id", H + `"nodes":[{"id":"a..b","kind":"literal","text":"t"}],"steps":[{"id":"s","nodeId":"a..b"}],"transitions":[]}`, .Invalid_Plan},
		{"duplicate step", H + NODE + `"steps":[{"id":"s","nodeId":"n"},{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Plan},
		{"self cycle", H + NODE + STEP + `"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"s"}}]}`, .Invalid_Plan},
		{"unreachable step", H + `"nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"u","nodeId":"p"}],"transitions":[]}`, .Invalid_Plan},
		{"dangling target", H + NODE + STEP + `"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"zz"}}]}`, .Invalid_Plan},
		{"fail with successor", H + `"nodes":[{"id":"n","kind":"fail"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"u","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"u"}}]}`, .Invalid_Plan},
		{"two unconditional", H + `"nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"u","nodeId":"p"},{"id":"v","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"u"}},{"fromStepId":"s","target":{"kind":"local","toStepId":"v"}}]}`, .Invalid_Plan},
		{"two otherwise", H + `"nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"u","nodeId":"p"},{"id":"v","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"u","otherwise":true}},{"fromStepId":"s","target":{"kind":"local","toStepId":"v","otherwise":true}}]}`, .Invalid_Plan},
		{"branch same target", H + `"nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"u","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"u","otherwise":true}},{"fromStepId":"s","target":{"kind":"local","toStepId":"u","equals":"a"}}]}`, .Invalid_Plan},
		{"equals and otherwise", H + `"nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"u","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"u","equals":"a","otherwise":true}}]}`, .Invalid_Plan},
		{"otherwise false", H + `"nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"u","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"u","otherwise":false}}]}`, .Invalid_Plan},
		{"nine items", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a","a","a","a","a","a","a","a","a"],"concurrency":2}}}]}`, .Invalid_Plan},
		{"concurrency three", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a","b","c"],"concurrency":3}}}]}`, .Invalid_Plan},
		{"concurrency decimal", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a","b"],"concurrency":1.0}}}]}`, .Invalid_Plan},
		{"concurrency above items", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a"],"concurrency":2}}}]}`, .Invalid_Plan},
		{"worker with successor", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a"],"concurrency":1}}},{"fromStepId":"w","target":{"kind":"local","toStepId":"j"}}]}`, .Invalid_Plan},
		{"local edge into worker", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"x","nodeId":"p"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}},{"fromStepId":"x","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a"],"concurrency":1}}},{"fromStepId":"s","target":{"kind":"local","toStepId":"w","otherwise":true}}]}`, .Invalid_Plan},
		{"literal join", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a"],"concurrency":1}}}]}`, .Invalid_Plan},
		{"shared worker", `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"},{"id":"k","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["a"],"concurrency":1}}},{"fromStepId":"j","target":{"kind":"fanout","targetStepId":"w","joinStepId":"k","fanoutDecl":{"items":["a"],"concurrency":1}}}]}`, .Invalid_Plan},
		{"rust label", H + NODE + STEP + `"transitions":[{"fromStepId":"s","label":"x","target":{"kind":"local","toStepId":"s"}}]}`, .Invalid_Plan},
	}
	for c in cases {
		testing.expect_value(t, compile_code(c.json), c.want)
	}
}

@(test)
test_plan_scan_limits :: proc(t: ^testing.T) {
	deep := [66]u8{}
	for i in 0 ..< 65 {
		deep[i] = '['
	}
	testing.expect_value(t, compile_code(string(deep[:65])), Code.Limit)
}

@(test)
test_route_uses_actual_text_not_edge_order :: proc(t: ^testing.T) {
	p, code := plan_compile(transmute([]u8)string(CHAIN), context.allocator)
	defer plan_release(&p)
	testing.expect_value(t, code, Code.None)
	// Step 1 is `a`: "green" goes to b (index 2), everything else to stop (4).
	green := plan_route(p, 1, transmute([]u8)string("green"))
	testing.expect_value(t, green.kind, Route_Kind.Local)
	testing.expect_value(t, green.next, u32(2))
	for other in ([?]string{"red", "green ", "Green", "", "green!"}) {
		r := plan_route(p, 1, transmute([]u8)other)
		testing.expect_value(t, r.next, u32(4))
	}
	testing.expect_value(t, p.agents, 2)
}

// ---------------------------------------------------------------------------
// Scheduler
// ---------------------------------------------------------------------------

@(test)
test_sched_admission_and_widths :: proc(t: ^testing.T) {
	p, _ := plan_compile(transmute([]u8)string(EXAMPLE), context.allocator)
	defer plan_release(&p)
	_, ok := sched_init(nil, 1, 4)
	testing.expect(t, !ok, "a missing plan is refused")
	_, ok = sched_init(p, 0, 4)
	testing.expect(t, !ok, "run ID zero is refused")
	_, ok = sched_init(p, 1, 0)
	testing.expect(t, !ok, "budget zero is refused")
	_, ok = sched_init(p, 1, 257)
	testing.expect(t, !ok, "budget above 256 is refused")
	forged := Plan{}
	_, ok = sched_init(&forged, 1, 4)
	testing.expect(t, !ok, "an unadmitted plan is refused")
	s: Sched
	s, ok = sched_init(p, 1, 256)
	testing.expect(t, ok, "256 is the largest budget")
	// 256 issues and refusal beyond the budget, with a long chain of ordinary steps.
	for i in 0 ..< 256 {
		tk, issued := sched_issue(&s)
		testing.expect(t, issued && tk.serial == u32(i + 1), "serial increments by one")
		s.has_ready, s.ready = true, 0 // a generated plan would route to the next step
		s.live_n = 0
		s.live = {}
	}
	_, issued := sched_issue(&s)
	testing.expect(t, !issued && s.cause == .Step_Limit && s.used == 256, "no wrap, no issue beyond the budget")
}

@(test)
test_sched_rejects_each_mutated_ticket_field :: proc(t: ^testing.T) {
	p, _ := plan_compile(transmute([]u8)string(EXAMPLE), context.allocator)
	defer plan_release(&p)
	s, _ := sched_init(p, 3, 4)
	good, _ := sched_issue(&s)
	before := s
	m := [5]Ticket{good, good, good, good, good}
	m[0].run_id += 1
	m[1].serial += 1
	m[2].step += 1
	m[3].wave += 1
	m[4].item += 1
	for bad in m {
		testing.expect(t, !sched_settle_success(&s, bad, Route{kind = .Sink}), "mutated ticket is rejected")
		testing.expect(t, !sched_settle_fail(&s, bad, .Failed), "mutated ticket cannot fail the run")
		testing.expect(t, s == before, "a rejected settlement changes nothing")
	}
	testing.expect(t, sched_settle_success(&s, good, Route{kind = .Sink}), "the exact ticket settles")
	testing.expect(t, !sched_settle_success(&s, good, Route{kind = .Sink}), "a duplicate is rejected")
}

@(test)
test_sched_terminal_is_final :: proc(t: ^testing.T) {
	p, _ := plan_compile(transmute([]u8)string(EXAMPLE), context.allocator)
	defer plan_release(&p)
	s, _ := sched_init(p, 1, 4)
	tk, _ := sched_issue(&s)
	sched_stop(&s, .Cancelled)
	frozen := s
	_, issued := sched_issue(&s)
	testing.expect(t, !issued, "no issue after stop")
	testing.expect(t, !sched_settle_success(&s, tk, Route{kind = .Sink}), "a late success is inert")
	testing.expect(t, !sched_settle_fail(&s, tk, .Failed), "a late failure is inert")
	sched_stop(&s, .Timeout)
	testing.expect(t, s == frozen && s.cause == .Cancelled, "the first terminal decision wins")
}

@(test)
test_remaining_ms_guards :: proc(t: ^testing.T) {
	r, ok := remaining_ms(10, 10, 5)
	testing.expect(t, ok && r == 5, "full budget at the start")
	_, ok = remaining_ms(10, 15, 5)
	testing.expect(t, !ok, "expired exactly at the budget")
	_, ok = remaining_ms(10, 9, 5)
	testing.expect(t, !ok, "a clock regression is expiry")
	MAXU :: max(u64)
	r, ok = remaining_ms(MAXU - 1, MAXU, 3)
	testing.expect(t, ok && r == 2, "no wrap at the maximal clock")
	_, ok = remaining_ms(0, MAXU, 86_399_000)
	testing.expect(t, !ok, "a huge elapsed time never wraps")
}

// ---------------------------------------------------------------------------
// Runner
// ---------------------------------------------------------------------------

@(test)
test_runner_example_costs_four :: proc(t: ^testing.T) {
	for limit, want in ([?]struct{ limit: u32, code: Code, used: u32 }{{2, .Step_Limit, 1}, {3, .Step_Limit, 3}, {4, .None, 4}, {256, .None, 4}}) {
		_ = want
		f := Fake{}
		res, code := run_json(EXAMPLE, &f, limit.limit, 1000, nil)
		testing.expect_value(t, code, limit.code)
		testing.expect_value(t, res.used, limit.used)
		testing.expect_value(t, f.starts, 0)
		if code == .None {
			testing.expect_value(t, string(result_bytes(&res)), `["left","right"]`)
		} else {
			testing.expect(t, res.output == nil, "no output on failure")
		}
		run_result_release(&res)
		run_result_release(&res) // idempotent
	}
}

@(test)
test_runner_agent_chain_branches_on_actual_output :: proc(t: ^testing.T) {
	g := grant()
	f := Fake{first_reply = "green"}
	res, code := run_json(CHAIN, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, string(result_bytes(&res)), "done")
	testing.expect_value(t, f.starts, 2)
	testing.expect_value(t, fake_prompt(&f, 0), "ask")
	testing.expect_value(t, fake_prompt(&f, 1), "green")
	testing.expect_value(t, res.used, u32(4)) // start, a, b, end
	run_result_release(&res)

	f = Fake{first_reply = "red"}
	res, code = run_json(CHAIN, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, string(result_bytes(&res)), "stop")
	testing.expect_value(t, f.starts, 1) // the unchosen agent never launches
	testing.expect_value(t, res.used, u32(4)) // start, a, stop, end
	run_result_release(&res)
}

@(test)
test_runner_denies_agents_without_authority_before_any_effect :: proc(t: ^testing.T) {
	f := Fake{first_reply = "green"}
	res, code := run_json(CHAIN, &f, 256, 1000, nil)
	testing.expect_value(t, code, Code.Denied)
	testing.expect_value(t, f.starts, 0)
	testing.expect_value(t, f.waits, 0)
	testing.expect(t, res.output == nil, "no output")
}

@(test)
test_runner_fanout_order_independent :: proc(t: ^testing.T) {
	g := grant()
	for reverse in ([?]bool{false, true}) {
		f := Fake{reverse_one = reverse}
		res, code := run_json(AGENT_WAVE, &f, 256, 1000, &g)
		testing.expect_value(t, code, Code.None)
		testing.expect_value(t, string(result_bytes(&res)), `["x","y"]`)
		testing.expect_value(t, f.starts, 3) // two children and exactly one join
		testing.expect_value(t, fake_prompt(&f, 0), "x")
		testing.expect_value(t, fake_prompt(&f, 1), "y")
		testing.expect_value(t, fake_prompt(&f, 2), `["x","y"]`)
		testing.expect_value(t, f.joins, 3)
		run_result_release(&res)
	}
}

@(test)
test_runner_failing_child_stops_and_joins_siblings :: proc(t: ^testing.T) {
	g := grant()
	f := Fake{fail_prompt = "y", reverse_one = true}
	res, code := run_json(AGENT_WAVE, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.Failed)
	testing.expect_value(t, f.starts, 2) // no join, no later batch
	testing.expect_value(t, f.joins, 2) // every started worker was joined
	testing.expect(t, res.output == nil, "no partial output")
}

@(test)
test_runner_start_failure_consumes_the_ticket :: proc(t: ^testing.T) {
	g := grant()
	f := Fake{first_reply = "green", fail_start_at = 1}
	res, code := run_json(CHAIN, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.Internal) // worker infrastructure could not start
	testing.expect_value(t, f.starts, 1) // never retried
	testing.expect_value(t, res.used, u32(2))
}

@(test)
test_runner_timeout_cancellation_and_revocation :: proc(t: ^testing.T) {
	g := grant()
	f := Fake{hold = true, tick = 3}
	res, code := run_json(CHAIN, &f, 256, 10, &g)
	testing.expect_value(t, code, Code.Timeout)
	testing.expect_value(t, f.starts, 1)
	testing.expect_value(t, f.joins, 1) // the revoked worker was still joined

	f = Fake{hold = true, cancel_at_start = 1}
	res, code = run_json(CHAIN, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.Cancelled)
	testing.expect_value(t, f.starts, 1)
	testing.expect_value(t, f.joins, 1)

	// A clock that moves backwards is a timeout.
	f = Fake{hold = true}
	plan, _ := plan_compile(transmute([]u8)string(CHAIN), context.allocator)
	defer plan_release(&plan)
	host := fake_host(&f)
	host.now_ms = proc(ctx: rawptr) -> u64 {
		f := (^Fake)(ctx)
		f.now += 1
		return 100 - f.now // regresses after the start sample
	}
	res = run(plan, Run_Config{run_id = 1, max_steps = 8, deadline_ms = 50, grant = &g}, host, context.allocator)
	testing.expect_value(t, res.code, Code.Timeout)
}

@(test)
test_runner_stale_and_duplicate_completions :: proc(t: ^testing.T) {
	g := grant()
	plan, _ := plan_compile(transmute([]u8)string(CHAIN), context.allocator)
	defer plan_release(&plan)
	f := Fake{}
	sched, _ := sched_init(plan, 5, 8)
	final, _ := make([]u8, MAX_JOINED_BYTES)
	defer delete(final)
	rn := new(Runner)
	defer free(rn)
	rn.plan, rn.sched, rn.host, rn.grant, rn.final = plan, sched, fake_host(&f), &g, final
	rn.run_id, rn.budget_ms = 5, 1000

	first, _ := sched_issue(&rn.sched)
	wrong_run := first
	wrong_run.run_id = 6
	testing.expect(t, !settle(rn, Completion{ticket = wrong_run, status = .Ok, data = transmute([]u8)string("ask")}), "wrong run")
	fabricated := first
	fabricated.item = 3
	testing.expect(t, !settle(rn, Completion{ticket = fabricated, status = .Failed}), "fabricated index")
	testing.expect(t, settle(rn, Completion{ticket = first, status = .Ok, data = transmute([]u8)string("ask")}), "exact ticket")
	testing.expect(t, !settle(rn, Completion{ticket = first, status = .Failed}), "a duplicate cannot fail the run")
	testing.expect(t, !terminal(rn), "the duplicate changed nothing")
	// Out of order: a ticket from a later step that was never issued.
	second, _ := sched_issue(&rn.sched)
	early := second
	early.serial += 1
	testing.expect(t, !settle(rn, Completion{ticket = early, status = .Ok, data = transmute([]u8)string("green")}), "unissued serial")
	// An agent result that breaks the text rule fails the step.
	testing.expect(t, settle(rn, Completion{ticket = second, status = .Ok, data = transmute([]u8)string("  ")}), "blank accepted as a failure")
	testing.expect_value(t, rn.sched.cause, Term.Failed)
	// Late after terminal.
	testing.expect(t, !settle(rn, Completion{ticket = second, status = .Ok, data = transmute([]u8)string("green")}), "late success")
	testing.expect_value(t, rn.sched.cause, Term.Failed)
}

@(test)
test_join_array_encoding :: proc(t: ^testing.T) {
	slots: [MAX_ITEMS][MAX_TEXT_BYTES]u8
	lens: [MAX_ITEMS]int
	lens[0] = copy(slots[0][:], "a\"b\\c/é")
	lens[1] = copy(slots[1][:], "x\ny\x01\x1f")
	dst: [64]u8
	n, ok := join_array(&slots, &lens, 2, dst[:])
	testing.expect(t, ok, "fits")
	testing.expect_value(t, string(dst[:n]), "[\"a\\\"b\\\\c/é\",\"x\\u000ay\\u0001\\u001f\"]")
	_, ok = join_array(&slots, &lens, 2, dst[:10])
	testing.expect(t, !ok, "capacity is checked before every append")
}

@(test)
test_join_array_worst_case_fits :: proc(t: ^testing.T) {
	slots: [MAX_ITEMS][MAX_TEXT_BYTES]u8
	lens: [MAX_ITEMS]int
	for i in 0 ..< MAX_ITEMS {
		lens[i] = MAX_TEXT_BYTES
		for k in 0 ..< MAX_TEXT_BYTES {
			slots[i][k] = 1 // six bytes each when escaped
		}
	}
	dst := make([]u8, MAX_JOINED_BYTES)
	defer delete(dst)
	n, ok := join_array(&slots, &lens, MAX_ITEMS, dst)
	testing.expect(t, ok, "worst case fits")
	testing.expect_value(t, n, MAX_JOINED_BYTES)
}

// ---------------------------------------------------------------------------
// Allocation failure
// ---------------------------------------------------------------------------

Fail_Alloc :: struct {
	count, fail_at, live: int,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	fa := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			return nil, .Out_Of_Memory
		}
		fa.live += 1
	case .Free:
		if old_memory != nil {
			fa.live -= 1
		}
	case .Resize, .Resize_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_every_allocation_failure_is_clean :: proc(t: ^testing.T) {
	json := EXAMPLE
	for at in 1 ..= 4 {
		fa := Fail_Alloc{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
		plan, pcode := plan_compile(transmute([]u8)json, a)
		f := Fake{}
		res: Run_Result
		code := pcode
		if pcode == .None {
			res = run(plan, Run_Config{run_id = 1, max_steps = 8, deadline_ms = 1000}, fake_host(&f), a)
			code = res.code
		}
		testing.expect_value(t, code, Code.Out_Of_Memory)
		testing.expect_value(t, f.starts, 0)
		testing.expect(t, res.output == nil, "no output after an allocation failure")
		plan_release(&plan)
		testing.expect_value(t, fa.live, 0)
	}
	// Without a failure the same sequence succeeds and balances.
	fa := Fail_Alloc{}
	a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
	plan, _ := plan_compile(transmute([]u8)json, a)
	f := Fake{}
	res := run(plan, Run_Config{run_id = 1, max_steps = 8, deadline_ms = 1000}, fake_host(&f), a)
	testing.expect_value(t, res.code, Code.None)
	testing.expect_value(t, fa.live, 3) // plan, pool and the output the caller still owns
	run_result_release(&res)
	plan_release(&plan)
	testing.expect_value(t, fa.live, 0)
}

// ---------------------------------------------------------------------------
// Argv
// ---------------------------------------------------------------------------

@(test)
test_decide_argv :: proc(t: ^testing.T) {
	Case :: struct {
		args: []string,
		want: Code,
	}
	full := []string{"--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}
	cases := [?]Case {
		{{"f.json"}, .None},
		{{"--help"}, .None},
		{{"--max-steps", "1", "--deadline-ms", "86399000", "f.json"}, .None},
		{{"f.json", "--max-steps", "256"}, .None},
		{full, .None},
		{{}, .Usage},
		{{"--help", "f.json"}, .Usage},
		{{"--max-steps", "0", "f.json"}, .Usage},
		{{"--max-steps", "257", "f.json"}, .Usage},
		{{"--max-steps", "99999999999999999999999", "f.json"}, .Usage},
		{{"--max-steps", "+1", "f.json"}, .Usage},
		{{"--max-steps=4", "f.json"}, .Usage},
		{{"--max-steps", "4", "--max-steps", "4", "f.json"}, .Usage},
		{{"--deadline-ms", "86399001", "f.json"}, .Usage},
		{{"--deadline-ms", "0", "f.json"}, .Usage},
		{{"f.json", "g.json"}, .Usage},
		{{"-"}, .Usage},
		{{"--", "f.json"}, .Usage},
		{{"-f.json"}, .Usage},
		{{"--max-steps", "-1", "f.json"}, .Usage},
		{{"--authorize-launch", "f.json"}, .Usage},
		{{"--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}, .Usage},
		{{"--authorize-launch", "--claude", "c", "--workdir", "/w", "--home", "/h", "f.json"}, .Usage},
		{{"--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "-x", "f.json"}, .Usage},
		{{"--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "a b", "f.json"}, .Usage},
		{{"--model", "m", "f.json"}, .Usage},
		{{"--stdin", "f.json"}, .Usage},
		{{"--claude", "", "f.json"}, .Usage},
		{{"f\x00.json"}, .Usage},
	}
	for c in cases {
		_, code := decide(c.args)
		testing.expect_value(t, code, c.want)
	}
	req, _ := decide(full)
	testing.expect(t, req.has_grant && req.grant.executable == "/c" && req.grant.home == "/h", "group captured")
	testing.expect_value(t, req.max_steps, u32(256))
	testing.expect_value(t, req.deadline_ms, u64(DEFAULT_DEADLINE_MS))
}

// ---------------------------------------------------------------------------
// CLI shell with injected host
// ---------------------------------------------------------------------------

Cli_Fake :: struct {
	out, err:    [512]u8,
	out_n, err_n: int,
	snapshots:   int,
	arms:        int,
	fail_write:  bool,
	file:        string,
	snap_status: Snapshot_Status,
	inner:       Fake,
}

cli_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	c := (^Cli_Fake)(ctx)
	if c.fail_write {
		return false
	}
	if stream == .Out {
		c.out_n += copy(c.out[c.out_n:], data)
	} else {
		c.err_n += copy(c.err[c.err_n:], data)
	}
	return true
}

cli_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	c := (^Cli_Fake)(ctx)
	c.snapshots += 1
	if c.snap_status != .Ok {
		return Snapshot{status = c.snap_status}
	}
	buf, _ := make([]u8, len(c.file), a)
	copy(buf, c.file)
	return Snapshot{status = .Ok, bytes = buf, backing = buf}
}

cli_arm :: proc(ctx: rawptr) -> bool {
	c := (^Cli_Fake)(ctx)
	c.arms += 1
	return true
}

cli_disarm :: proc(ctx: rawptr) {}

cli_host :: proc(c: ^Cli_Fake) -> Cli_Host {
	return Cli_Host {
		ctx = c,
		snapshot = cli_snapshot,
		write = cli_write,
		arm = cli_arm,
		disarm = cli_disarm,
		run = fake_host(&c.inner),
	}
}

@(test)
test_cli_help_usage_and_no_file :: proc(t: ^testing.T) {
	c := Cli_Fake{}
	testing.expect_value(t, execute({"--help"}, cli_host(&c), context.allocator), 0)
	testing.expect_value(t, string(c.out[:c.out_n]), HELP_TEXT)
	testing.expect_value(t, c.err_n, 0)
	testing.expect_value(t, c.snapshots, 0)

	c = Cli_Fake{}
	testing.expect_value(t, execute({"--bogus"}, cli_host(&c), context.allocator), 2)
	testing.expect_value(t, string(c.err[:c.err_n]), "noko: workflow run: usage\n")
	testing.expect_value(t, c.out_n, 0)
	testing.expect_value(t, c.snapshots, 0)

	c = Cli_Fake{fail_write = true}
	testing.expect_value(t, execute({"--help"}, cli_host(&c), context.allocator), 1)
}

@(test)
test_cli_success_and_failure_bytes :: proc(t: ^testing.T) {
	c := Cli_Fake{file = EXAMPLE}
	testing.expect_value(t, execute({"f.json"}, cli_host(&c), context.allocator), 0)
	testing.expect_value(t, string(c.out[:c.out_n]), "[\"left\",\"right\"]\n")
	testing.expect_value(t, c.err_n, 0)

	c = Cli_Fake{file = EXAMPLE}
	testing.expect_value(t, execute({"--max-steps", "3", "f.json"}, cli_host(&c), context.allocator), 1)
	testing.expect_value(t, string(c.err[:c.err_n]), "noko: workflow run: step_limit\n")
	testing.expect_value(t, c.out_n, 0)

	c = Cli_Fake{file = "{"}
	testing.expect_value(t, execute({"f.json"}, cli_host(&c), context.allocator), 1)
	testing.expect_value(t, string(c.err[:c.err_n]), "noko: workflow run: invalid_json\n")
	testing.expect_value(t, c.arms, 0)

	c = Cli_Fake{snap_status = .Io}
	testing.expect_value(t, execute({"f.json"}, cli_host(&c), context.allocator), 1)
	testing.expect_value(t, string(c.err[:c.err_n]), "noko: workflow run: io\n")

	c = Cli_Fake{file = EXAMPLE, fail_write = true}
	testing.expect_value(t, execute({"f.json"}, cli_host(&c), context.allocator), 1)
}

@(test)
test_cli_denies_agent_plan_without_group_before_any_launch :: proc(t: ^testing.T) {
	c := Cli_Fake{file = CHAIN, inner = Fake{first_reply = "green"}}
	testing.expect_value(t, execute({"f.json"}, cli_host(&c), context.allocator), 1)
	testing.expect_value(t, string(c.err[:c.err_n]), "noko: workflow run: denied\n")
	testing.expect_value(t, c.out_n, 0)
	testing.expect_value(t, c.inner.starts, 0)
	testing.expect_value(t, c.arms, 0)

	c = Cli_Fake{file = CHAIN, inner = Fake{first_reply = "green"}}
	args := []string{"--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}
	testing.expect_value(t, execute(args, cli_host(&c), context.allocator), 0)
	testing.expect_value(t, string(c.out[:c.out_n]), "done\n")
	testing.expect_value(t, c.inner.starts, 2)
}

@(test)
test_exit_codes_and_texts :: proc(t: ^testing.T) {
	testing.expect_value(t, exit_code(.None), 0)
	testing.expect_value(t, exit_code(.Usage), 2)
	testing.expect_value(t, exit_code(.Cancelled), 130)
	testing.expect_value(t, exit_code(.Timeout), 124)
	testing.expect_value(t, exit_code(.Failed), 1)
	testing.expect_value(t, exit_code(.Out_Of_Memory), 1)
	testing.expect_value(t, code_text(.Step_Limit), "step_limit")
}
