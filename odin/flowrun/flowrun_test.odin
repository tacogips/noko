#+test
package flowrun

// Native tests: no process, no network, no provider. A scripted fake Host
// stands in for agent workers, so launches are counted from independent
// records (what the fake saw), never from the code under test.

import "base:runtime"
import "core:c"
import "core:mem"
import "core:strings"
import "core:testing"
import "../adapter"
import agentusage "../agentusage"
import agent "../../vendor/miko/agent"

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
	complete_in_start: bool, // the job finishes inside start, before any reap
	cancel_on_call:  int, // cancelled() turns true from its Nth sample on
	cancel_calls:    int,
	pend:            [2]^Job,
	n_pend:          int,
	usage:           agent.Usage, // carried on every Ok delivery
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
	if f.complete_in_start {
		fake_deliver(f, job)
	}
	return true
}

fake_deliver :: proc(f: ^Fake, job: ^Job) {
	input := job.eff.input
	fake_remove(f, job)
	job.usage = f.usage
	job.has_usage = true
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
	f.cancel_calls += 1
	if f.cancel_on_call > 0 && f.cancel_calls >= f.cancel_on_call {
		return true
	}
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
		{"duplicate key", H + `"id":"x",` + NODE + STEP + `"transitions":[]}`, .Invalid_Plan},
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
	// The budget domain of remainingU64 is 1..=MAX_DEADLINE_MS.
	_, ok = remaining_ms(10, 10, 0)
	testing.expect(t, !ok, "a zero budget is never positive time")
	_, ok = remaining_ms(0, 1, MAX_DEADLINE_MS + 1)
	testing.expect(t, !ok, "a budget above the maximum is outside the domain")
	r, ok = remaining_ms(0, 0, MAX_DEADLINE_MS)
	testing.expect(t, ok && r == MAX_DEADLINE_MS, "the maximal budget is accepted")
	_, ok = remaining_ms(5, 6, 1)
	testing.expect(t, !ok, "a budget of one is spent after one millisecond")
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
		{full, .None},
		// Options precede exactly one file: nothing may follow it.
		{{"f.json", "--max-steps", "256"}, .Usage},
		{{"f.json", "--deadline-ms", "5"}, .Usage},
		{{"f.json", "--authorize-launch"}, .Usage},
		{{"--max-steps", "1", "f.json", "--deadline-ms", "5"}, .Usage},
		{{"--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json", "--model", "m"}, .Usage},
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
	fail_err:    bool,
	file:        string,
	snap_status: Snapshot_Status,
	inner:       Fake,
}

cli_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	c := (^Cli_Fake)(ctx)
	if c.fail_write || (c.fail_err && stream == .Err) {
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
test_cli_usage_lines_claude_and_prior_success :: proc(t: ^testing.T) {
	u := agent.Usage{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Window, .Cost_USD},
		input_tokens = 9, output_tokens = 3, cached_input_tokens = 2, total_tokens = 42,
		reasoning_output_tokens = 1, context_window = 200000, cost_usd = 0.25}
	grp := []string{"--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}
	// CHAIN: serial 2 = agent a (prompt ask), serial 3 = agent b (green).
	// Serial 1 is the literal seed: no line for it.
	c := Cli_Fake{file = CHAIN, inner = Fake{first_reply = "green", usage = u}}
	args := []string{"--usage", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}
	_ = grp
	testing.expect_value(t, execute(args, cli_host(&c), context.allocator), 0)
	testing.expect_value(t, string(c.out[:c.out_n]), "done\n")
	want_err := "noko: claude usage serial=2 input=9 output=3 cached=2 total=42 reasoning=1 window=200000 cost_usd=0.250000000\n" +
		"noko: claude usage serial=3 input=9 output=3 cached=2 total=42 reasoning=1 window=200000 cost_usd=0.250000000\n"
	testing.expect_value(t, string(c.err[:c.err_n]), want_err)
	// Without the flag: no lines, same answer.
	c2 := Cli_Fake{file = CHAIN, inner = Fake{first_reply = "green", usage = u}}
	testing.expect_value(t, execute(grp, cli_host(&c2), context.allocator), 0)
	testing.expect_value(t, string(c2.out[:c2.out_n]), "done\n")
	testing.expect_value(t, c2.err_n, 0)
	// Duplicate flag admission denied before any snapshot/open.
	c3 := Cli_Fake{file = CHAIN, inner = Fake{first_reply = "green", usage = u}}
	testing.expect_value(t, execute([]string{"--usage", "--usage", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}, cli_host(&c3), context.allocator), 2)
	testing.expect_value(t, c3.snapshots, 0)
	testing.expect_value(t, c3.inner.starts, 0)
	// Prior success survives a later failure: a's line stands, b Discards.
	c4 := Cli_Fake{file = CHAIN, inner = Fake{first_reply = "green", fail_prompt = "green", usage = u}}
	testing.expect_value(t, execute(args, cli_host(&c4), context.allocator), 1)
	testing.expect_value(t, c4.out_n, 0)
	testing.expect_value(t, string(c4.err[:c4.err_n]),
		"noko: claude usage serial=2 input=9 output=3 cached=2 total=42 reasoning=1 window=200000 cost_usd=0.250000000\n" +
		"noko: workflow run: failed\n")
}

@(test)
test_cli_usage_overlap_reverse_order_and_drain :: proc(t: ^testing.T) {
	u := agent.Usage{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Window, .Cost_USD},
		input_tokens = 9, output_tokens = 3, cached_input_tokens = 2, total_tokens = 42,
		reasoning_output_tokens = 1, context_window = 200000, cost_usd = 0.25}
	args := []string{"--usage", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}
	l2 := "noko: claude usage serial=2 input=9 output=3 cached=2 total=42 reasoning=1 window=200000 cost_usd=0.250000000\n"
	l3 := "noko: claude usage serial=3 input=9 output=3 cached=2 total=42 reasoning=1 window=200000 cost_usd=0.250000000\n"
	l4 := "noko: claude usage serial=4 input=9 output=3 cached=2 total=42 reasoning=1 window=200000 cost_usd=0.250000000\n"
	want: [512]u8
	wn := copy(want[:], l2)
	wn += copy(want[wn:], l3)
	wn += copy(want[wn:], l4)
	// Overlapping children complete in reverse (y before x): lines still
	// emit in serial order 2,3, then the agent join at serial 4.
	c := Cli_Fake{file = AGENT_WAVE, inner = Fake{reverse_one = true, usage = u}}
	testing.expect_value(t, execute(args, cli_host(&c), context.allocator), 0)
	testing.expect_value(t, string(c.out[:c.out_n]), "[\"x\",\"y\"]\n")
	testing.expect_value(t, string(c.err[:c.err_n]), string(want[:wn]))
	testing.expect_value(t, c.inner.starts, 3)
	// Sibling failure under reverse delivery: y (serial 3) is delivered
	// and accepted first, so its line stands; x then fails with no line
	// and no join is issued.
	c2 := Cli_Fake{file = AGENT_WAVE, inner = Fake{reverse_one = true, fail_prompt = "x", usage = u}}
	testing.expect_value(t, execute(args, cli_host(&c2), context.allocator), 1)
	testing.expect_value(t, c2.out_n, 0)
	testing.expect_value(t, string(c2.err[:c2.err_n]),
		strings.concatenate({l3, "noko: workflow run: failed\n"}, context.temp_allocator))
	testing.expect_value(t, c2.inner.starts, 2)
	testing.expect_value(t, c2.inner.joins, 2)
}

@(test)
test_cli_usage_start_failure_and_broken_stderr :: proc(t: ^testing.T) {
	u := agent.Usage{present = {.Input, .Cost_USD}, input_tokens = 9, cost_usd = 0.25}
	args := []string{"--usage", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "f.json"}
	// Worker start failure: reservation sealed Unknown/Discard, no line,
	// ticket consumed exactly once, no retry.
	c := Cli_Fake{file = CHAIN, inner = Fake{first_reply = "green", fail_start_at = 1, usage = u}}
	testing.expect_value(t, execute(args, cli_host(&c), context.allocator), 1)
	testing.expect_value(t, c.out_n, 0)
	testing.expect_value(t, string(c.err[:c.err_n]), "noko: workflow run: internal\n")
	testing.expect_value(t, c.inner.starts, 1)
	// Broken stderr: usage writes stop at the first failure, stdout and
	// exit status are unchanged (best-effort emitter).
	c2 := Cli_Fake{file = CHAIN, fail_err = true, inner = Fake{first_reply = "green", usage = u}}
	testing.expect_value(t, execute(args, cli_host(&c2), context.allocator), 0)
	testing.expect_value(t, string(c2.out[:c2.out_n]), "done\n")
	testing.expect_value(t, c2.err_n, 0)
	testing.expect_value(t, c2.inner.starts, 2)
}

@(test)
test_usage_accounting_failure_withholds_output :: proc(t: ^testing.T) {
	// NaN reported cost: the seal candidate must be refused, the verified
	// text withheld, the run failed, and no retry issued.
	nan := transmute(f64)u64(0x7ff8000000000000)
	u := agent.Usage{present = {.Input, .Cost_USD}, input_tokens = 4, cost_usd = nan}
	g := grant()
	f := Fake{first_reply = "green", usage = u}
	res, code := run_json(CHAIN, &f, 256, 1000, &g)
	defer run_result_release(&res)
	testing.expect_value(t, code, Code.Failed)
	testing.expect(t, res.output == nil, "no output on accounting failure")
	testing.expect_value(t, f.starts, 1) // agent a only; never reissued
	row, st := agentusage.read(&res.acct, 2)
	testing.expect_value(t, st, agentusage.Status.Applied)
	testing.expect_value(t, row.disposition, agentusage.Disposition.Failed)
	testing.expect_value(t, row.known[int(agentusage.Add_Field.Cost)], u32(0))
	buf: [512]u8
	_, rst := agentusage.render(buf[:], &res.acct, 2)
	testing.expect_value(t, rst, agentusage.Status.Unpublished)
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

// ---------------------------------------------------------------------------
// Review repairs: graph roles, grant validation, text limits, escapes
// ---------------------------------------------------------------------------

// start -> branch(s1 on "x", s2 otherwise); s1 -> wave 1 (w1, j1); s2 -> wave 2 (w2, j2).
// The caller appends the transitions that leave j1.
JOIN_PREFIX :: `{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"p","kind":"pass"}],` +
	`"steps":[{"id":"s","nodeId":"n"},{"id":"s1","nodeId":"p"},{"id":"s2","nodeId":"p"},{"id":"w1","nodeId":"p"},{"id":"j1","nodeId":"p"},{"id":"w2","nodeId":"p"},{"id":"j2","nodeId":"p"}],` +
	`"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"s1","equals":"x"}},{"fromStepId":"s","target":{"kind":"local","toStepId":"s2","otherwise":true}},` +
	`{"fromStepId":"s1","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"j1","fanoutDecl":{"items":["x"],"concurrency":1}}},` +
	`{"fromStepId":"s2","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"j2","fanoutDecl":{"items":["x"],"concurrency":1}}},`

@(test)
test_join_may_only_lead_to_ordinary_steps :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		tail: string,
		want: Code,
	}
	cases := [?]Case {
		// Control: a join continues into an ordinary step.
		{"join to ordinary", `{"fromStepId":"j1","target":{"kind":"local","toStepId":"s2"}}]}`, .None},
		{"join to worker", `{"fromStepId":"j1","target":{"kind":"local","toStepId":"w2"}}]}`, .Invalid_Plan},
		{"join to join", `{"fromStepId":"j1","target":{"kind":"local","toStepId":"j2"}}]}`, .Invalid_Plan},
		{"join branch to worker", `{"fromStepId":"j1","target":{"kind":"local","toStepId":"w2","equals":"x"}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"s2","otherwise":true}}]}`, .Invalid_Plan},
		{"join branch to join", `{"fromStepId":"j1","target":{"kind":"local","toStepId":"s2","equals":"x"}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"j2","otherwise":true}}]}`, .Invalid_Plan},
		{"join branch to worker and join", `{"fromStepId":"j1","target":{"kind":"local","toStepId":"w2","equals":"x"}},{"fromStepId":"j1","target":{"kind":"local","toStepId":"j2","otherwise":true}}]}`, .Invalid_Plan},
	}
	for c in cases {
		json, _ := strings.concatenate({JOIN_PREFIX, c.tail})
		testing.expect_value(t, compile_code(json), c.want)
		delete(json)
	}
}

@(test)
test_plan_rejects_escaped_duplicate_key :: proc(t: ^testing.T) {
	// A unicode escape spelling of "id": backslash, u, 0069, d.
	bs := [7]u8{92, 'u', '0', '0', '6', '9', 'd'}
	esc := string(bs[:])
	root, _ := strings.concatenate({H, `"`, esc, `":"x",`, NODE, STEP, `"transitions":[]}`})
	defer delete(root)
	testing.expect_value(t, compile_code(root), Code.Invalid_Plan)
	inner, _ := strings.concatenate({H, `"nodes":[{"id":"n","kind":"literal","text":"t","`, esc, `":"m"}],`, STEP, `"transitions":[]}`})
	defer delete(inner)
	testing.expect_value(t, compile_code(inner), Code.Invalid_Plan)
	// Control: without the escaped key the same plan compiles.
	testing.expect_value(t, compile_code(H + NODE + STEP + `"transitions":[]}`), Code.None)
}

@(private = "file")
lit_plan :: proc(n: int) -> string {
	body, _ := strings.repeat("a", n)
	defer delete(body)
	j, _ := strings.concatenate({H, `"nodes":[{"id":"n","kind":"literal","text":"`, body, `"}],`, STEP, `"transitions":[]}`})
	return j
}

@(private = "file")
item_plan :: proc(n: int) -> string {
	body, _ := strings.repeat("a", n)
	defer delete(body)
	j, _ := strings.concatenate({
		`{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"},{"id":"p","kind":"pass"}],`,
		`"steps":[{"id":"s","nodeId":"n"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],`,
		`"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["`,
		body, `"],"concurrency":1}}}]}`,
	})
	return j
}

@(test)
test_plan_text_byte_limits :: proc(t: ^testing.T) {
	for n, want in ([?]struct{ n: int, want: Code }{{MAX_TEXT_BYTES, .None}, {MAX_TEXT_BYTES + 1, .Invalid_Plan}}) {
		_ = want
		j := lit_plan(n.n)
		testing.expect_value(t, compile_code(j), n.want)
		delete(j)
		j = item_plan(n.n)
		testing.expect_value(t, compile_code(j), n.want)
		delete(j)
	}
}

@(test)
test_agent_result_text_rules :: proc(t: ^testing.T) {
	g := grant()
	big, _ := strings.repeat("a", MAX_TEXT_BYTES + 1)
	defer delete(big)
	Case :: struct {
		name:  string,
		reply: string,
		want:  Code,
	}
	cases := [?]Case {
		{"maximum text", big[:MAX_TEXT_BYTES], .None},
		{"oversize result", big, .Failed},
		{"empty result", "", .Failed},
		{"blank result", " \t\n", .Failed},
		{"nul byte", "a\x00b", .Failed},
		{"invalid utf-8", "\xff\xfe", .Failed},
		{"truncated sequence", "\xe2\x82", .Failed},
	}
	for c in cases {
		f := Fake{first_reply = c.reply}
		res, code := run_json(CHAIN, &f, 256, 1000, &g)
		testing.expect_value(t, code, c.want)
		testing.expect_value(t, f.starts, 1) // the failing agent is never retried and nothing follows it
		if c.want == .None {
			testing.expect_value(t, string(result_bytes(&res)), "stop")
		} else {
			testing.expect(t, res.output == nil, c.name)
		}
		run_result_release(&res)
	}
}

@(test)
test_job_complete_never_publishes_oversize :: proc(t: ^testing.T) {
	rn := new(Runner)
	defer free(rn)
	job := new(Job)
	defer free(job)
	job.owner = rn
	big := make([]u8, MAX_TEXT_BYTES + 1)
	defer delete(big)
	job_complete(job, .Ok, big)
	testing.expect_value(t, job.status, Status.Failed)
	testing.expect_value(t, job.n, 0)
	testing.expect_value(t, job.done, u32(1))
	job.done = 0
	job_complete(job, .Ok, big[:MAX_TEXT_BYTES])
	testing.expect_value(t, job.status, Status.Ok)
	testing.expect_value(t, job.n, MAX_TEXT_BYTES)
}

@(test)
test_run_validates_every_grant_field_before_any_effect :: proc(t: ^testing.T) {
	long_dir, _ := strings.repeat("a", MAX_WORKDIR_BYTES)
	long_home, _ := strings.repeat("a", MAX_HOME_BYTES)
	long_exe, _ := strings.repeat("a", MAX_PATH_BYTES)
	defer delete(long_dir)
	defer delete(long_home)
	defer delete(long_exe)
	over_dir, _ := strings.concatenate({"/", long_dir})
	over_home, _ := strings.concatenate({"/", long_home})
	over_exe, _ := strings.concatenate({"/", long_exe})
	defer delete(over_dir)
	defer delete(over_home)
	defer delete(over_exe)
	at_dir, _ := strings.concatenate({"/", long_dir[1:]})
	defer delete(at_dir)

	bad := [?]Grant {
		{executable = "claude", working_dir = "/w", home = "/h"},
		{executable = "", working_dir = "/w", home = "/h"},
		{executable = "/c", working_dir = "w", home = "/h"},
		{executable = "/c", working_dir = "", home = "/h"},
		{executable = "/c", working_dir = "/w", home = "h"},
		{executable = "/c", working_dir = "/w", home = ""},
		{executable = "/c\x00x", working_dir = "/w", home = "/h"},
		{executable = "/c", working_dir = "/w\x00", home = "/h"},
		{executable = "/c", working_dir = "/w", home = "/h\x00"},
		{executable = "/\xff", working_dir = "/w", home = "/h"},
		{executable = "/c", working_dir = "/\xc3", home = "/h"},
		{executable = "/c", working_dir = "/w", home = "/\xe2\x82"},
		{executable = "/c", working_dir = "/w", home = "/h", model = "-x"},
		{executable = "/c", working_dir = "/w", home = "/h", model = "a b"},
		{executable = "/c", working_dir = "/w", home = "/h", model = ".x"},
		{executable = over_exe, working_dir = "/w", home = "/h"},
		{executable = "/c", working_dir = over_dir, home = "/h"},
		{executable = "/c", working_dir = "/w", home = over_home},
	}
	for candidate, i in bad {
		cand := candidate
		for json in ([?]string{CHAIN, EXAMPLE}) {
			f := Fake{tick = 1, first_reply = "green"}
			res, code := run_json(json, &f, 256, 1000, &cand)
			testing.expect_value(t, code, Code.Usage)
			testing.expect_value(t, f.starts, 0)
			testing.expect_value(t, f.waits, 0)
			testing.expect_value(t, f.now, u64(0)) // the clock was never sampled: no work began
			testing.expect_value(t, res.used, u32(0))
			testing.expect(t, res.output == nil, "no output")
			_ = i
		}
	}
	// Controls: the same fields at their exact limits are accepted.
	at := Grant{executable = "/c", working_dir = at_dir, home = "/h", model = "a.b_c:d-1"}
	f := Fake{first_reply = "green"}
	res, code := run_json(CHAIN, &f, 256, 1000, &at)
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, f.starts, 2)
	run_result_release(&res)
}

@(test)
test_input_is_not_borrowed_after_compile :: proc(t: ^testing.T) {
	buf := make([]u8, len(EXAMPLE))
	copy(buf, EXAMPLE)
	plan, code := plan_compile(buf, context.allocator)
	testing.expect_value(t, code, Code.None)
	// Poison and free the caller's bytes at once: the plan owns its own pool.
	mem.set(raw_data(buf), 0xAA, len(buf))
	delete(buf)
	f := Fake{}
	res := run(plan, Run_Config{run_id = 1, max_steps = 8, deadline_ms = 1000}, fake_host(&f), context.allocator)
	testing.expect_value(t, res.code, Code.None)
	// The owned output outlives the plan.
	plan_release(&plan)
	testing.expect_value(t, string(result_bytes(&res)), `["left","right"]`)
	run_result_release(&res)
}

@(test)
test_completion_bytes_are_copied_before_release :: proc(t: ^testing.T) {
	plan, _ := plan_compile(transmute([]u8)string(AGENT_WAVE), context.allocator)
	defer plan_release(&plan)
	g := grant()
	f := Fake{}
	sched, _ := sched_init(plan, 5, 16)
	final, _ := make([]u8, MAX_JOINED_BYTES)
	defer delete(final)
	rn := new(Runner)
	defer free(rn)
	rn.plan, rn.sched, rn.host, rn.grant, rn.final = plan, sched, fake_host(&f), &g, final
	rn.run_id, rn.budget_ms = 5, 1000
	testing.expect_value(t, agentusage.init(&rn.acct, 5), agentusage.Status.Applied)

	buf: [16]u8
	send :: proc(tt: ^testing.T, run_: ^Runner, tk: Ticket, bytes: []u8, text: string, what: string) {
		n := copy(bytes, text)
		testing.expect(tt, settle(run_, Completion{ticket = tk, status = .Ok, data = bytes[:n]}), what)
		for i in 0 ..< len(bytes) {
			bytes[i] = 0xAA // poison the producer's bytes immediately after settlement
		}
	}
	source, _ := sched_issue(&rn.sched)
	send(t, rn, source, buf[:], "go", "source")
	c0, ok0 := sched_issue(&rn.sched)
	c1, ok1 := sched_issue(&rn.sched)
	testing.expect(t, ok0 && ok1, "two children")
	// Coordinator reserve-before-launch, as dispatch does in production.
	testing.expect_value(t, agentusage.reserve(&rn.acct, acct_key(rn, c0)), agentusage.Status.Applied)
	testing.expect_value(t, agentusage.reserve(&rn.acct, acct_key(rn, c1)), agentusage.Status.Applied)
	send(t, rn, c1, buf[:], "y", "second child first")
	send(t, rn, c0, buf[:], "x", "first child")
	testing.expect_value(t, string(rn.cur[rn.cur_idx][:rn.cur_len]), `["x","y"]`)
	join_tk, okj := sched_issue(&rn.sched)
	testing.expect(t, okj, "the join is issued once")
	testing.expect_value(t, agentusage.reserve(&rn.acct, acct_key(rn, join_tk)), agentusage.Status.Applied)
	send(t, rn, join_tk, buf[:], "J", "join")
	testing.expect_value(t, string(rn.final[:rn.final_len]), "J")
	testing.expect_value(t, rn.sched.cause, Term.Succeeded)
}

@(test)
test_runner_start_failure_with_live_sibling :: proc(t: ^testing.T) {
	g := grant()
	f := Fake{fail_start_at = 2}
	res, code := run_json(AGENT_WAVE, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.Internal)
	testing.expect_value(t, f.starts, 2) // the second child never started, no join was launched
	testing.expect_value(t, f.joins, 1) // the live sibling was stopped and joined
	testing.expect_value(t, f.n_pend, 0)
	testing.expect_value(t, res.used, u32(3)) // source, first child, second child (its ticket is consumed)
	testing.expect(t, res.output == nil, "no partial output")
	testing.expect_value(t, fake_prompt(&f, 0), "x")
}

@(test)
test_runner_cancel_races_completed_success :: proc(t: ^testing.T) {
	g := grant()
	// The agent finished inside start. Cancellation is first sampled at the
	// boundary of the fifth sample, which is the one reap makes before it
	// settles the finished job: the cancel wins, the success is never applied.
	f := Fake{first_reply = "green", complete_in_start = true, cancel_on_call = 5}
	res, code := run_json(CHAIN, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.Cancelled)
	testing.expect_value(t, res.term, Term.Cancelled)
	testing.expect_value(t, f.cancel_calls, 5)
	testing.expect_value(t, f.starts, 1) // the branch decision of the finished agent never ran
	testing.expect_value(t, f.joins, 1)
	testing.expect_value(t, res.used, u32(2))
	testing.expect(t, res.output == nil, "a cancelled run publishes no output")

	// Control: one sample later the same run is not cancelled and succeeds.
	f = Fake{first_reply = "green", complete_in_start = true}
	res, code = run_json(CHAIN, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, string(result_bytes(&res)), "done")
	run_result_release(&res)
}

@(test)
test_outcome_mapping_requires_full_evidence_and_clean_teardown :: proc(t: ^testing.T) {
	o := adapter.Step_Outcome{reason = .None, evidence = adapter.ALL_EVIDENCE}
	testing.expect_value(t, map_outcome(&o), Status.Ok)
	o.cleanup_failed = true
	testing.expect_value(t, map_outcome(&o), Status.Failed) // cleanup_failed never publishes
	o.cleanup_failed = false
	o.evidence = {}
	testing.expect_value(t, map_outcome(&o), Status.Failed) // missing stop evidence never publishes
	o.evidence = adapter.ALL_EVIDENCE
	o.reason = .Cancelled
	testing.expect_value(t, map_outcome(&o), Status.Cancelled)
	o.reason = .Timed_Out
	testing.expect_value(t, map_outcome(&o), Status.Timed_Out)
	o.reason = .Out_Of_Memory
	testing.expect_value(t, map_outcome(&o), Status.Out_Of_Memory)
}

@(test)
test_cleanup_failure_fails_the_run_without_output :: proc(t: ^testing.T) {
	// A worker that reports Failed (what map_outcome yields for cleanup_failed)
	// ends the run as failed, publishes nothing and never launches the next step.
	g := grant()
	f := Fake{first_reply = "green", fail_prompt = "ask"}
	res, code := run_json(CHAIN, &f, 256, 1000, &g)
	testing.expect_value(t, code, Code.Failed)
	testing.expect_value(t, f.starts, 1)
	testing.expect(t, res.output == nil, "no output")
}

// ---------------------------------------------------------------------------
// Short reads, short writes and interrupted calls
// ---------------------------------------------------------------------------

Io_Fake :: struct {
	src:       []u8,
	pos:       int,
	sink:      [64]u8,
	sink_n:    int,
	max_chunk: int,
	calls:     int,
	eintr_at:  int,
	eagain_at: int,
	fail_at:   int,
	zero_at:   int,
	pauses:    int,
}

io_read :: proc(ctx: rawptr, dst: []u8) -> (int, int) {
	f := (^Io_Fake)(ctx)
	f.calls += 1
	if f.calls == f.eintr_at {
		return -1, EINTR
	}
	if f.calls == f.fail_at {
		return -1, 5
	}
	rest := len(f.src) - f.pos
	if rest == 0 {
		return 0, 0
	}
	n := min(rest, len(dst), f.max_chunk)
	copy(dst[:n], f.src[f.pos:f.pos + n])
	f.pos += n
	return n, 0
}

io_write :: proc(ctx: rawptr, src: []u8) -> (int, int) {
	f := (^Io_Fake)(ctx)
	f.calls += 1
	if f.calls == f.eintr_at {
		return -1, EINTR
	}
	if f.calls == f.eagain_at {
		return -1, EAGAIN
	}
	if f.calls == f.fail_at {
		return -1, 32 // EPIPE
	}
	if f.calls == f.zero_at {
		return 0, 0
	}
	n := min(len(src), f.max_chunk)
	copy(f.sink[f.sink_n:], src[:n])
	f.sink_n += n
	return n, 0
}

io_pause :: proc(ctx: rawptr) {
	(^Io_Fake)(ctx).pauses += 1
}

@(test)
test_short_reads_and_interrupts_fill_the_buffer :: proc(t: ^testing.T) {
	data := "0123456789"
	buf: [16]u8
	f := Io_Fake{src = transmute([]u8)data, max_chunk = 3, eintr_at = 2}
	total, ok := read_fill(&f, io_read, buf[:])
	testing.expect(t, ok, "short reads and one EINTR still succeed")
	testing.expect_value(t, total, 10)
	testing.expect_value(t, string(buf[:total]), data)

	// A full buffer stops without a further read past it.
	f = Io_Fake{src = transmute([]u8)data, max_chunk = 4}
	total, ok = read_fill(&f, io_read, buf[:6])
	testing.expect(t, ok, "full buffer")
	testing.expect_value(t, total, 6)
	testing.expect_value(t, f.pos, 6)

	f = Io_Fake{src = transmute([]u8)data, max_chunk = 3, fail_at = 3}
	_, ok = read_fill(&f, io_read, buf[:])
	testing.expect(t, !ok, "a hard error is reported")
}

@(test)
test_short_writes_and_interrupts_deliver_every_byte :: proc(t: ^testing.T) {
	data := "abcdefghij"
	f := Io_Fake{max_chunk = 3, eintr_at = 2, eagain_at = 4}
	testing.expect(t, write_all_bytes(&f, io_write, io_pause, transmute([]u8)data), "short writes, EINTR and EAGAIN")
	testing.expect_value(t, string(f.sink[:f.sink_n]), data)
	testing.expect_value(t, f.pauses, 1)

	f = Io_Fake{max_chunk = 3, fail_at = 2}
	testing.expect(t, !write_all_bytes(&f, io_write, io_pause, transmute([]u8)data), "EPIPE fails")
	f = Io_Fake{max_chunk = 3, zero_at = 2}
	testing.expect(t, !write_all_bytes(&f, io_write, io_pause, transmute([]u8)data), "a zero write fails")
	f = Io_Fake{max_chunk = 3}
	testing.expect(t, write_all_bytes(&f, io_write, io_pause, nil), "an empty write succeeds")
}

// ---------------------------------------------------------------------------
// Real host: descriptor and thread teardown (no process is ever launched)
// ---------------------------------------------------------------------------

open_fd_count :: proc() -> int {
	st: [STAT_BYTES / 8]u64
	n := 0
	for fd in 0 ..< 256 {
		if c_fstat(c.int(fd), raw_data(st[:])) == 0 {
			n += 1
		}
	}
	return n
}

@(test)
test_real_host_threads_and_descriptors_are_stable :: proc(t: ^testing.T) {
	rc := Real_Ctx{a = context.allocator}
	rn := new(Runner)
	defer free(rn)
	rn.host = Host{ctx = &rc, start = host_start, join = host_join, wait = host_wait, now_ms = host_now_ms, cancelled = host_cancelled}
	// No grant: the worker can only report Internal and can never launch.
	before := open_fd_count()
	for i in 0 ..< 50 {
		job := &rn.jobs[i % len(rn.jobs)]
		job.owner = rn
		job.used = true
		job.done = 0
		testing.expect(t, host_start(&rc, job), "the worker starts")
		host_join(&rc, job)
		testing.expect_value(t, job.done, u32(1))
		testing.expect_value(t, job.status, Status.Internal)
		testing.expect(t, job.handle == nil, "the thread record is destroyed by join")
		job.used = false
	}
	testing.expect_value(t, open_fd_count(), before)
	// Reading a regular file closes its descriptor on every path.
	for _ in 0 ..< 20 {
		snap := host_snapshot(nil, "/etc/hosts", context.allocator)
		delete(snap.backing, context.allocator)
	}
	_ = host_snapshot(nil, "/dev/null", context.allocator) // not a regular file
	_ = host_snapshot(nil, "/nonexistent-noko-flowrun", context.allocator)
	testing.expect_value(t, open_fd_count(), before)
}
