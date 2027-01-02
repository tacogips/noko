#+build darwin
package workflow_usage_native

// Independent importer of the public flowrun, flowusage and cli surfaces.
// Every expectation is a literal written here. No settlement is implemented
// in this file. Synthetic outcomes only: no process, provider or secret.

import "core:mem"
import "core:testing"
import agent "../../../vendor/miko/agent"
import adapter "../../../odin/adapter"
import fr "../../../odin/flowrun"
import fu "../../../odin/flowusage"
import cli "../../../odin/planhost/cli"

RUN :: u64(1)

tk :: proc(serial: u32, step: u32 = 0, wave: u32 = 0, item: u32 = 0) -> fr.Ticket {
	return fr.Ticket{run_id = RUN, serial = serial, step = step, wave = wave, item = item}
}

snap :: proc(t: fr.Ticket, u: agent.Usage, route: fr.Grant_Route = .Claude_Code) -> fr.Usage_Snapshot {
	return fr.Usage_Snapshot{valid = true, ticket = t, route = route, usage = u}
}

full :: proc(i, o, c: u64, cost: f64) -> agent.Usage {
	return agent.Usage{
		present = {.Input, .Output, .Cached_Input, .Cost_USD},
		input_tokens = i, output_tokens = o, cached_input_tokens = c, cost_usd = cost,
	}
}

collect :: proc(c: ^fr.Usage_Collector, s: fr.Usage_Snapshot) {
	fr.usage_collect(c, RUN, s.ticket, s, false)
}

line_of :: proc(t: ^testing.T, c: ^fr.Usage_Collector) -> (string, fr.Code) {
	@(static) buf: [fu.MAX_LINE]u8
	return fu.summary_line(c, RUN, buf[:], context.allocator)
}

new_collector :: proc() -> ^fr.Usage_Collector {
	c := new(fr.Usage_Collector)
	return c
}

@(test)
two_claude_replies_match_fixture_line :: proc(t: ^testing.T) {
	c := new_collector()
	defer free(c)
	// The offline Claude fixture: input 3+4+5, output 2, cache read 5, cost 0.5.
	u := agent.Usage{present = {.Input, .Output, .Cached_Input, .Cost_USD}, input_tokens = 12, output_tokens = 2, cached_input_tokens = 5, cost_usd = 0.5}
	collect(c, snap(tk(2, 1), u))
	collect(c, snap(tk(1, 0), u))
	line, code := line_of(t, c)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, line, "noko: workflow usage attempts=2 input=24 output=4 cached=10 total=? reasoning=? cost_usd=1.000000000\n")
}

@(test)
zero_attempts_prints_unknown :: proc(t: ^testing.T) {
	c := new_collector()
	defer free(c)
	line, code := line_of(t, c)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, line, "noko: workflow usage attempts=0 input=? output=? cached=? total=? reasoning=? cost_usd=?\n")
}

@(test)
missing_versus_explicit_zero_and_partial :: proc(t: ^testing.T) {
	c := new_collector()
	defer free(c)
	// Empty usage still counts as an attempt and makes every field partial.
	collect(c, snap(tk(1), agent.Usage{}))
	collect(c, snap(tk(2), agent.Usage{present = {.Input, .Total}}))
	line, code := line_of(t, c)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, line, "noko: workflow usage attempts=2 input=? output=? cached=? total=? reasoning=? cost_usd=?\n")

	z := new_collector()
	defer free(z)
	collect(z, snap(tk(1), agent.Usage{present = {.Input, .Total, .Cost_USD}}))
	line2, code2 := line_of(t, z)
	testing.expect_value(t, code2, fr.Code.None)
	testing.expect_value(t, line2, "noko: workflow usage attempts=1 input=0 output=? cached=? total=0 reasoning=? cost_usd=0.000000000\n")
}

@(test)
absent_garbage_is_ignored :: proc(t: ^testing.T) {
	c := new_collector()
	defer free(c)
	collect(c, snap(tk(1), agent.Usage{present = {.Input}, input_tokens = 7, output_tokens = 99, cost_usd = -5}))
	line, code := line_of(t, c)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, line, "noko: workflow usage attempts=1 input=7 output=? cached=? total=? reasoning=? cost_usd=?\n")
}

@(test)
two_maximum_u64_inputs_sum_exactly :: proc(t: ^testing.T) {
	c := new_collector()
	defer free(c)
	m := agent.Usage{present = {.Input}, input_tokens = max(u64)}
	collect(c, snap(tk(1), m))
	collect(c, snap(tk(256, 127, 255, 7), m))
	line, code := line_of(t, c)
	// serial 256 with wave 255 and item 7 is a valid wave key.
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, line, "noko: workflow usage attempts=2 input=36893488147419103230 output=? cached=? total=? reasoning=? cost_usd=?\n")
}

@(test)
cost_rounding_boundaries :: proc(t: ^testing.T) {
	cases := [?]struct{usd: f64, want: string}{
		{0.25, "0.250000000"},
		{1.0e-9, "0.000000001"},
		{12.5, "12.500000000"},
	}
	for tc in cases {
		c := new_collector()
		defer free(c)
		collect(c, snap(tk(1), agent.Usage{present = {.Cost_USD}, cost_usd = tc.usd}))
		line, code := line_of(t, c)
		testing.expect_value(t, code, fr.Code.None)
		testing.expect_value(t, line[len(line) - 1 - len(tc.want):len(line) - 1], tc.want)
	}
	// Invalid cost values never produce a line.
	for bad in ([?]f64{-1.0, transmute(f64)u64(0x7ff8000000000000), transmute(f64)u64(0x7ff0000000000000), 1.0e-12}) {
		c := new_collector()
		defer free(c)
		collect(c, snap(tk(1), agent.Usage{present = {.Cost_USD}, cost_usd = bad}))
		line, code := line_of(t, c)
		testing.expect_value(t, code, fr.Code.Internal)
		testing.expect_value(t, line, "")
	}
}

@(test)
conflict_duplicate_and_foreign_tickets :: proc(t: ^testing.T) {
	a := snap(tk(1), full(1, 2, 3, 0.5))
	// Exact redelivery is ignored.
	c := new_collector()
	defer free(c)
	collect(c, a)
	collect(c, a)
	testing.expect_value(t, c.count, u32(1))
	testing.expect(t, !c.failed)
	// Conflicting reuse keeps the first evidence and latches the defect.
	collect(c, snap(tk(1), full(9, 9, 9, 0.5)))
	testing.expect(t, c.failed)
	testing.expect_value(t, c.rows[0].usage.input_tokens, u64(1))
	line, code := line_of(t, c)
	testing.expect_value(t, code, fr.Code.Internal)
	testing.expect_value(t, line, "")

	// Foreign run, serial zero, serial beyond the bound and a mismatched
	// snapshot ticket are all rejected.
	bad := [?]struct{t: fr.Ticket, s: fr.Usage_Snapshot}{
		{fr.Ticket{run_id = 2, serial = 1}, snap(fr.Ticket{run_id = 2, serial = 1}, {})},
		{tk(0), snap(tk(0), {})},
		{tk(257), snap(tk(257), {})},
		{tk(3), snap(tk(4), {})},
		{tk(3), fr.Usage_Snapshot{}},
	}
	for b in bad {
		d := new_collector()
		defer free(d)
		fr.usage_collect(d, RUN, b.t, b.s, false)
		testing.expect(t, d.failed && d.count == 0)
	}
}

@(test)
recovery_substitution_is_excluded :: proc(t: ^testing.T) {
	c := new_collector()
	defer free(c)
	fr.usage_collect(c, RUN, tk(1), fr.Usage_Snapshot{}, true)
	testing.expect(t, !c.failed && c.count == 0)
	// An accepted agent without a capture and without the recovery flag fails.
	fr.usage_collect(c, RUN, tk(2), fr.Usage_Snapshot{}, false)
	testing.expect(t, c.failed)
}

// Routes without a ledger provider are counted in their own fold, never
// dropped and never relabeled. Unreported fields stay unknown.
@(test)
unmapped_routes_are_counted_without_relabeling :: proc(t: ^testing.T) {
	routes := [?]fr.Grant_Route{.Antigravity, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}
	for r in routes {
		c := new_collector()
		defer free(c)
		collect(c, snap(tk(1), full(1, 2, 3, 0.5), r))
		line, code := line_of(t, c)
		testing.expect_value(t, code, fr.Code.None)
		testing.expect_value(t, line, "noko: workflow usage attempts=1 input=1 output=2 cached=3 total=? reasoning=? cost_usd=0.500000000\n")

		e := new_collector()
		defer free(e)
		collect(e, snap(tk(1), agent.Usage{}, r))
		line2, code2 := line_of(t, e)
		testing.expect_value(t, code2, fr.Code.None)
		testing.expect_value(t, line2, "noko: workflow usage attempts=1 input=? output=? cached=? total=? reasoning=? cost_usd=?\n")
	}

	// A mixed run is known only where every row reported the field.
	m := new_collector()
	defer free(m)
	collect(m, snap(tk(1), full(1, 2, 3, 0.5)))
	collect(m, snap(tk(2, 1), agent.Usage{present = {.Input, .Output}, input_tokens = 10, output_tokens = 20}, .Antigravity))
	collect(m, snap(tk(3, 2), agent.Usage{present = {.Input, .Total}, input_tokens = 100, total_tokens = 7}, .Pi_Rpc))
	line3, code3 := line_of(t, m)
	testing.expect_value(t, code3, fr.Code.None)
	testing.expect_value(t, line3, "noko: workflow usage attempts=3 input=111 output=? cached=? total=? reasoning=? cost_usd=?\n")

	// An explicit zero is known and a protocol only run has no ledger rows.
	z := new_collector()
	defer free(z)
	collect(z, snap(tk(1), agent.Usage{present = {.Input, .Cached_Input}}, .Cursor_Acp))
	line4, code4 := line_of(t, z)
	testing.expect_value(t, code4, fr.Code.None)
	testing.expect_value(t, line4, "noko: workflow usage attempts=1 input=0 output=? cached=0 total=? reasoning=? cost_usd=?\n")
}

@(test)
unmapped_route_bad_key_and_bad_cost_fail_closed :: proc(t: ^testing.T) {
	bad := [?]fr.Usage_Snapshot{
		snap(tk(1, 128), full(1, 1, 1, 0.5), .Antigravity),
		snap(tk(1, 0, 1, 0), full(1, 1, 1, 0.5), .Muse_Acp),
		snap(tk(1), agent.Usage{present = {.Cost_USD}, cost_usd = -1}, .Kiro_Acp),
		snap(tk(1), agent.Usage{present = {.Cost_USD}, cost_usd = 1.0e-12}, .Pi_Rpc),
	}
	for b in bad {
		c := new_collector()
		defer free(c)
		collect(c, b)
		line, code := line_of(t, c)
		testing.expect_value(t, code, fr.Code.Internal)
		testing.expect_value(t, line, "")
	}
}

@(test)
unsupported_route_and_bad_key_fail_closed :: proc(t: ^testing.T) {
	d := new_collector()
	defer free(d)
	collect(d, snap(tk(1, 128), full(1, 1, 1, 0.5))) // step out of range
	_, code2 := line_of(t, d)
	testing.expect_value(t, code2, fr.Code.Internal)

	e := new_collector()
	defer free(e)
	collect(e, snap(tk(1, 0, 1, 0), full(1, 1, 1, 0.5))) // wave must be below serial
	_, code3 := line_of(t, e)
	testing.expect_value(t, code3, fr.Code.Internal)
}

@(test)
foreign_or_misplaced_rows_fail_closed :: proc(t: ^testing.T) {
	for r in ([?]fr.Grant_Route{.Claude_Code, .Muse_Acp}) {
		c := new_collector()
		defer free(c)
		collect(c, snap(tk(1), full(1, 2, 3, 0.5), r))
		c.rows[0].ticket.run_id = 2
		_, foreign_code := line_of(t, c)
		testing.expect_value(t, foreign_code, fr.Code.Internal)

		c.rows[0].ticket.run_id = RUN
		c.rows[1] = c.rows[0]
		c.rows[0] = {}
		_, misplaced := line_of(t, c)
		testing.expect_value(t, misplaced, fr.Code.Internal)
	}
}

@(test)
short_buffers_and_allocation_failure :: proc(t: ^testing.T) {
	c := new_collector()
	defer free(c)
	collect(c, snap(tk(1), full(1, 2, 3, 0.5)))
	totals, tcode := fu.settle(c, RUN, context.allocator)
	testing.expect_value(t, tcode, fr.Code.None)
	big: [fu.MAX_LINE]u8
	full_line, fcode := fu.render(totals, big[:])
	testing.expect_value(t, fcode, fr.Code.None)
	small: [fu.MAX_LINE]u8
	line, code := fu.summary_line(c, RUN, small[:len(full_line) - 1], context.allocator)
	testing.expect_value(t, code, fr.Code.Internal)
	testing.expect_value(t, line, "")
	for n in 0 ..< len(full_line) {
		tiny: [fu.MAX_LINE]u8
		_, rc := fu.render(totals, tiny[:n])
		testing.expect_value(t, rc, fr.Code.Internal)
	}
	exact: [fu.MAX_LINE]u8
	exact_line, ecode := fu.render(totals, exact[:len(full_line)])
	testing.expect_value(t, ecode, fr.Code.None)
	testing.expect_value(t, exact_line, full_line)
	_, ocode := fu.settle(c, RUN, mem.Allocator{procedure = refuse})
	testing.expect_value(t, ocode, fr.Code.Out_Of_Memory)
}

refuse :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// ---------------------------------------------------------------------------
// Production capture decision on synthetic adapter outcomes
// ---------------------------------------------------------------------------

grant :: proc() -> fr.Grant {
	return fr.Grant{executable = "/x", working_dir = "/x", home = "/x", model = "m"}
}

outcome_ok :: proc(u: agent.Usage) -> adapter.Step_Outcome {
	return adapter.Step_Outcome{evidence = adapter.ALL_EVIDENCE, usage = u}
}

@(test)
capture_keeps_only_clean_successes :: proc(t: ^testing.T) {
	g := grant()
	job := new(fr.Job)
	defer free(job)
	job.eff.ticket = tk(3, 1)

	ok := outcome_ok(full(1, 2, 3, 0.5))
	fr.usage_capture(job, &g, tk(3, 1), &ok)
	testing.expect(t, job.usage.valid && job.usage.ticket == tk(3, 1) && job.usage.route == .Claude_Code)
	testing.expect_value(t, job.usage.usage.input_tokens, u64(1))

	// Each defect clears any earlier evidence and leaves no snapshot.
	defects: [6]adapter.Step_Outcome
	for &d in defects { d = outcome_ok(full(1, 2, 3, 0.5)) }
	defects[0].reason = .Cancelled
	defects[1].reason = .Timed_Out
	defects[2].evidence = {}
	defects[3].cleanup_failed = true
	defects[4].unknown_outcome = true
	defects[5].reason = .Out_Of_Memory
	for &d in defects {
		job.usage = snap(tk(3, 1), {})
		fr.usage_capture(job, &g, tk(3, 1), &d)
		testing.expect(t, job.usage == fr.Usage_Snapshot{})
	}
	// Wrong ticket and a missing grant also leave no snapshot.
	fr.usage_capture(job, &g, tk(4, 1), &ok)
	testing.expect(t, !job.usage.valid)
	fr.usage_capture(job, nil, tk(3, 1), &ok)
	testing.expect(t, !job.usage.valid)
	fr.usage_capture(nil, &g, tk(3, 1), &ok)
}

@(test)
capture_keeps_route_without_relabeling :: proc(t: ^testing.T) {
	job := new(fr.Job)
	defer free(job)
	job.eff.ticket = tk(1)
	ok := outcome_ok({})
	for r in ([?]fr.Grant_Route{.Claude_Code, .Codex, .Antigravity}) {
		g := grant()
		g.route = r
		fr.usage_capture(job, &g, tk(1), &ok)
		testing.expect(t, job.usage.valid && job.usage.route == r)
	}
}

@(test)
copy_requires_join_match_and_verified_text :: proc(t: ^testing.T) {
	g := grant()
	job := new(fr.Job)
	defer free(job)
	job.eff.ticket = tk(5, 2)
	job.used = true
	ok := outcome_ok(full(4, 5, 6, 0.25))
	fr.usage_capture(job, &g, tk(5, 2), &ok)
	text := "answer"
	fr.job_complete(job, .Ok, transmute([]u8)text)

	// Not joined yet: a ready poll alone gives no authority.
	_, copied := fr.job_usage_copy(job, tk(5, 2))
	testing.expect(t, !copied)

	job.used = false // physical join retires the slot
	s, ok2 := fr.job_usage_copy(job, tk(5, 2))
	testing.expect(t, ok2 && s.valid && s.usage.input_tokens == 4)
	_, wrong := fr.job_usage_copy(job, tk(6, 2))
	testing.expect(t, !wrong)
	_, nilcopy := fr.job_usage_copy(nil, tk(5, 2))
	testing.expect(t, !nilcopy)

	// The copy survives slot reuse and is isolated from later mutation.
	job.usage = {}
	job.status = .Failed
	testing.expect(t, s.valid && s.usage.output_tokens == 5)
	_, after := fr.job_usage_copy(job, tk(5, 2))
	testing.expect(t, !after)
}

@(test)
copy_rejects_failed_unverified_and_invalid_text :: proc(t: ^testing.T) {
	g := grant()
	job := new(fr.Job)
	defer free(job)
	job.eff.ticket = tk(1)
	ok := outcome_ok({})
	fr.usage_capture(job, &g, tk(1), &ok)
	fr.job_complete(job, .Failed, nil)
	_, c1 := fr.job_usage_copy(job, tk(1))
	testing.expect(t, !c1)
	bad := []u8{0xff, 0xfe}
	fr.job_complete(job, .Ok, bad)
	_, c2 := fr.job_usage_copy(job, tk(1))
	testing.expect(t, !c2)
	text := "fine"
	fr.job_complete(job, .Ok, transmute([]u8)text)
	_, c3 := fr.job_usage_copy(job, tk(1))
	testing.expect(t, c3)
	job.verified = false
	_, c4 := fr.job_usage_copy(job, tk(1))
	testing.expect(t, !c4)
}

// ---------------------------------------------------------------------------
// Flag parsing
// ---------------------------------------------------------------------------

@(test)
strip_usage_shapes :: proc(t: ^testing.T) {
	buf: [cli.MAX_USAGE_TAIL]string
	// Absent is returned unchanged.
	a0 := []string{"--max-steps", "4", "f.json"}
	r0, u0, ok0 := cli.strip_usage(a0, buf[:])
	testing.expect(t, ok0 && !u0 && len(r0) == 3)

	cases := [?]struct{in_: []string, want: []string}{
		{{"--usage", "f.json"}, {"f.json"}},
		{{"--max-steps", "4", "--usage", "f.json"}, {"--max-steps", "4", "f.json"}},
		{{"--file", "f.json", "--usage"}, {"--file", "f.json"}},
		{{"--file", "f.json", "--max-steps", "4", "--usage", "--deadline-ms", "9"}, {"--file", "f.json", "--max-steps", "4", "--deadline-ms", "9"}},
		{{"--authorize-launch", "--usage", "--claude", "/c", "f.json"}, {"--authorize-launch", "--claude", "/c", "f.json"}},
	}
	for tc in cases {
		got, used, ok := cli.strip_usage(tc.in_, buf[:])
		testing.expect(t, ok && used && len(got) == len(tc.want))
		if len(got) == len(tc.want) {
			for i in 0 ..< len(got) { testing.expect_value(t, got[i], tc.want[i]) }
		}
	}

	rejected := [?][]string{
		{"--usage", "--usage", "f.json"},
		{"f.json", "--usage"}, // displaced behind the operand
		{"--usage"},
		{"--file", "--usage"},
		{"--max-steps", "--usage", "3", "f.json"}, // value position
		{"--model", "--usage", "f.json"},
		{"--help", "--usage"},
		{"--usage", "--help", "f.json"},
		{"--file", "f.json", "--help", "--usage"},
	}
	for r in rejected {
		_, used, ok := cli.strip_usage(r, buf[:])
		testing.expect(t, !ok && !used)
	}
	// Equals forms are not this flag. They stay for the shared decision.
	eq := []string{"--usage=1", "f.json"}
	re, ue, oke := cli.strip_usage(eq, buf[:])
	testing.expect(t, oke && !ue && len(re) == 2)

	// An oversized tail is rejected before any copy.
	long: [17]string
	for &s in long { s = "--x" }
	long[3] = "--usage"
	_, _, okl := cli.strip_usage(long[:], buf[:])
	testing.expect(t, !okl)
}

@(test)
strip_usage_maximal_invocations :: proc(t: ^testing.T) {
	buf: [cli.MAX_USAGE_TAIL]string
	// Strict form: --file FILE, every option and --usage make 16 tokens.
	strict := []string{
		"--file", "f.json", "--max-steps", "4", "--deadline-ms", "9", "--authorize-launch",
		"--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m", "--usage",
	}
	testing.expect_value(t, len(strict), 16)
	got, used, ok := cli.strip_usage(strict, buf[:])
	testing.expect(t, ok && used && len(got) == 15)
	for i in 0 ..< len(got) { testing.expect_value(t, got[i], strict[i]) }

	// Plain form with the flag first has 15 tokens with FILE last.
	plain := []string{
		"--usage", "--max-steps", "4", "--deadline-ms", "9", "--authorize-launch",
		"--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m", "f.json",
	}
	pgot, pused, pok := cli.strip_usage(plain, buf[:])
	testing.expect(t, pok && pused && len(pgot) == 14)
	for i in 0 ..< len(pgot) { testing.expect_value(t, pgot[i], plain[i + 1]) }

	// One token more than the maximum is refused.
	over := make([]string, 17)
	defer delete(over)
	for &s in over { s = "--authorize-launch" }
	over[2] = "--usage"
	_, oused, ook := cli.strip_usage(over, buf[:])
	testing.expect(t, !ook && !oused)
}
