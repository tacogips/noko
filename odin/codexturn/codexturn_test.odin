package codexturn

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import policy "../agentpolicy"
import agent "../../vendor/miko/agent"

@(private = "file")
good_facts :: proc() -> Finish_Facts {
	return Finish_Facts{
		returned        = true,
		receipt_present = true,
		receipt_matches = true,
		admission_ok    = true,
		vendor_codex    = true,
		spent           = true,
		done_lifecycle  = true,
		charged         = true,
		attempts        = 1,
		cause           = .None,
		primary         = .None,
		close           = .None,
		cleanup_ok      = true,
		verdict_ok      = true,
		published       = true,
		end_turn        = true,
		output_valid    = true,
		output_shape_ok = true,
		usage_valid     = true,
		usage_present   = true,
		usage_committed = true,
		stop_class      = .End_Turn,
		verdict         = .Ok,
	}
}

@(test)
test_assemble_bounds :: proc(t: ^testing.T) {
	dst := make([]u8, MAX_PROMPT_BYTES)
	defer delete(dst)
	// Exact fit plain and with handover suffixes (Lean equality witnesses).
	text, code := assemble(strings_repeat("a", 65536), 0, false, dst)
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, len(text), 65536)
	_, code = assemble(strings_repeat("a", 65537), 0, false, dst)
	testing.expect_value(t, code, Code.Prompt_Too_Large)
	_, code = assemble(strings_repeat("a", 65517), 7, true, dst)
	testing.expect_value(t, code, Code.None)
	text, _ = assemble(strings_repeat("a", 65517), 7, true, dst)
	testing.expect_value(t, len(text), 65536)
	_, code = assemble(strings_repeat("a", 65518), 7, true, dst)
	testing.expect_value(t, code, Code.Prompt_Too_Large)
	_, code = assemble("hello", 0, true, dst)
	testing.expect_value(t, code, Code.Invalid_Prompt)
	_, code = assemble("   ", 0, false, dst)
	testing.expect_value(t, code, Code.Invalid_Prompt)
	_, code = assemble("", 0, false, dst)
	testing.expect_value(t, code, Code.Invalid_Prompt)
}

@(private = "file")
strings_repeat :: proc(s: string, n: int) -> string {
	buf := make([dynamic]u8, 0, n, context.temp_allocator)
	for _ in 0 ..< n {
		append(&buf, s[0])
	}
	return string(buf[:])
}

@(test)
test_state_denial_zero_entries :: proc(t: ^testing.T) {
	st := state_init(ai_ticket())
	testing.expect(t, state_begin(&st, ai_ticket(), false, .Denied))
	testing.expect_value(t, st.entries, u8(0))
	testing.expect_value(t, st.terminals, u8(1))
	testing.expect_value(t, st.code, Code.Denied)
	// Done absorbs everything.
	testing.expect(t, !state_enter(&st, ai_ticket(), .None))
	testing.expect(t, !state_finish(&st, ai_ticket(), good_facts()))
	testing.expect_value(t, st.terminals, u8(1))
}

@(test)
test_state_single_entry_and_terminal :: proc(t: ^testing.T) {
	st := state_init(ai_ticket())
	testing.expect(t, state_begin(&st, ai_ticket(), true, .None))
	testing.expect(t, state_enter(&st, ai_ticket(), .None))
	testing.expect_value(t, st.entries, u8(1))
	testing.expect(t, !state_enter(&st, ai_ticket(), .None))
	testing.expect(t, state_observe(&st, ai_ticket(), 1, .TextDelta, 5, true))
	testing.expect(t, state_finish(&st, ai_ticket(), good_facts()))
	testing.expect_value(t, st.code, Code.None)
	testing.expect(t, st.published)
	// Second finish and stop are inert.
	testing.expect(t, !state_finish(&st, ai_ticket(), good_facts()))
	testing.expect(t, !state_stop(&st, ai_ticket(), .Cancelled))
	testing.expect_value(t, st.code, Code.None)
}

@(test)
test_state_malformed_event_rejected :: proc(t: ^testing.T) {
	st := state_init(ai_ticket())
	_ = state_begin(&st, ai_ticket(), true, .None)
	_ = state_enter(&st, ai_ticket(), .None)
	// Wrong ordinal: rejected without counter mutation, latched to Stopping.
	testing.expect(t, !state_observe(&st, ai_ticket(), 3, .TextDelta, 5, true))
	testing.expect_value(t, st.events, u32(0))
	testing.expect_value(t, st.phase, Phase.Stopping)
	// Stopping cannot publish even with perfect facts.
	testing.expect(t, state_finish(&st, ai_ticket(), good_facts()))
	testing.expect(t, st.code != .None)
	testing.expect(t, !st.published)
}

@(test)
test_state_foreign_ticket_inert :: proc(t: ^testing.T) {
	st := state_init(ai_ticket())
	other := workflow_ticket(9, 2, 0, 0)
	_ = state_begin(&st, ai_ticket(), true, .None)
	testing.expect(t, !state_enter(&st, other, .None))
	testing.expect_value(t, st.phase, Phase.Ready)
	testing.expect_value(t, st.entries, u8(0))
	testing.expect(t, state_enter(&st, ai_ticket(), .None))
	testing.expect(t, !state_observe(&st, other, 1, .TextDelta, 1, true))
	testing.expect_value(t, st.events, u32(0))
}

@(test)
test_classify_precedence :: proc(t: ^testing.T) {
	mk :: proc() -> (State, Finish_Facts) {
		st := state_init(ai_ticket())
		_ = state_begin(&st, ai_ticket(), true, .None)
		_ = state_enter(&st, ai_ticket(), .None)
		f := good_facts()
		return st, f
	}
	{
		st, f := mk()
		f.unknown_outcome = true
		st.uncertain = true
		testing.expect_value(t, classify_finish(&st, f), Code.Ambiguous)
	}
	{
		st, f := mk()
		f.primary = .Codex
		testing.expect_value(t, classify_finish(&st, f), Code.Provider_Error)
	}
	{
		st, f := mk()
		f.primary = .Protocol
		testing.expect_value(t, classify_finish(&st, f), Code.Protocol)
	}
	{
		// EmptyResponse is the session invalid-output signal: design
		// item 7 maps it to unverified (documented divergence from
		// Lean's generic primaryErrorToCode; see machine.odin).
		st, f := mk()
		f.primary = .EmptyResponse
		testing.expect_value(t, classify_finish(&st, f), Code.Unverified)
	}
	{
		// Inconsistent identity maps to internal even with a worker cause
		// (Lean inconsistent_identity_maps_internal).
		st, f := mk()
		f.receipt_matches = false
		f.cause = .Permission_Denied
		testing.expect_value(t, classify_finish(&st, f), Code.Internal)
	}
	{
		// Tool_Use stop class denies the worker (Lean classifyFinish).
		st, f := mk()
		f.stop_class = .Tool_Use
		f.verdict = .Tool_Stop
		f.end_turn = false
		testing.expect_value(t, classify_finish(&st, f), Code.Denied_Worker)
	}
	{
		st, f := mk()
		f.close = .Process
		f.cleanup_ok = false
		testing.expect_value(t, classify_finish(&st, f), Code.Cleanup_Failed)
	}
	{
		// Simultaneous primary+close: primary wins (typed detail retains
		// both kinds in Receipt_Facts; CLI code is the primary's).
		st, f := mk()
		f.primary = .Codex
		f.close = .Process
		f.cleanup_ok = false
		testing.expect_value(t, classify_finish(&st, f), Code.Provider_Error)
	}
	{
		st, f := mk()
		f.receipt_matches = false
		testing.expect_value(t, classify_finish(&st, f), Code.Internal)
	}
	{
		st, f := mk()
		f.cause = .Permission_Denied
		testing.expect_value(t, classify_finish(&st, f), Code.Denied_Worker)
	}
	{
		// Latched stop wins over perfect worker facts.
		st, f := mk()
		_ = state_stop(&st, ai_ticket(), .Cancelled)
		testing.expect_value(t, classify_finish(&st, f), Code.Cancelled)
	}
}

@(test)
test_preflight_static :: proc(t: ^testing.T) {
	good := Profile {
		executable = "/x/codex", cwd = "/x/ws", home = "/x/ws/home",
		codex_home = "/x/ws/chome", model = "gpt-1", consent = true,
		restricted_profile = true,
	}
	testing.expect_value(t, preflight_static(good, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.None)
	bad := good
	bad.restricted_profile = false
	testing.expect_value(t, preflight_static(bad, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.Denied)
	bad = good
	bad.consent = false
	testing.expect_value(t, preflight_static(bad, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.Denied)
	bad = good
	bad.codex_home = good.home
	testing.expect_value(t, preflight_static(bad, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.Denied)
	bad = good
	bad.home = "/x/ws/cc"
	bad.codex_home = "/x/ws/cc/sub"
	testing.expect_value(t, preflight_static(bad, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.Denied)
	bad = good
	bad.model = "-bad"
	testing.expect_value(t, preflight_static(bad, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.Denied)
	bad = good
	bad.cwd = "/x/ws/"
	testing.expect_value(t, preflight_static(bad, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.Denied)
	bad = good
	bad.executable = "relative"
	testing.expect_value(t, preflight_static(bad, .Text, MAX_RESULT_BYTES_WORKFLOW), Code.Denied)
}

@(test)
test_tickets :: proc(t: ^testing.T) {
	testing.expect(t, ticket_valid(ai_ticket()))
	a := workflow_ticket(7, 3, 0, 0)
	b := workflow_ticket(7, 4, 0, 0)
	testing.expect(t, ticket_valid(a))
	testing.expect(t, a != b)
	testing.expect_value(t, a.attempt.step, u64(1))
	testing.expect_value(t, b.serial, u64(4))
	testing.expect(t, !ticket_valid(workflow_ticket(0, 1, 0, 0)))
}

@(test)
test_format_usage :: proc(t: ^testing.T) {
	buf: [256]u8
	none := format_usage(buf[:], 1, agent.Usage{})
	testing.expect_value(t, none, "noko: codex usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?\n")
	u := agent.Usage{present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Window},
		input_tokens = 7, output_tokens = 3, cached_input_tokens = 0, total_tokens = 42,
		reasoning_output_tokens = 1, context_window = 200000}
	got := format_usage(buf[:], 3, u)
	testing.expect_value(t, got, "noko: codex usage serial=3 input=7 output=3 cached=0 total=42 reasoning=1 window=200000 cost_usd=?\n")
}

@(test)
test_run_denied_before_child :: proc(t: ^testing.T) {
	// Static denial: restricted profile not asserted. No filesystem touched,
	// no worker entry, exactly one terminal via the sealed state.
	p := Profile {
		executable = "/x/codex", cwd = "/x/ws", home = "/x/ws/home",
		codex_home = "/x/ws/chome", model = "gpt-1", consent = true,
		restricted_profile = false,
	}
	input := Input{ticket = ai_ticket(), prompt = "hello", mode = .Text, result_cap = MAX_RESULT_BYTES_AI, remaining_ms = 1000}
	res := run(p, input, Hooks{}, context.allocator)
	testing.expect_value(t, res.code, Code.Denied)
	testing.expect_value(t, res.text, "")
	release(&res)
	release(&res) // safe twice
}

// --- Allocation-failure probes ----------------------------------------------

@(private = "file")
Count_Alloc :: struct {
	backing:   mem.Allocator,
	allocs:    int,
	frees:     int,
	allow:     int, // number of allocations allowed to succeed; -1 = unlimited
}

@(private = "file")
count_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Count_Alloc)(data)
	if mode == .Alloc && c.allow >= 0 && c.allocs >= c.allow {
		return nil, .Out_Of_Memory
	}
	bytes, err := c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err == .None {
		if mode == .Alloc {
			c.allocs += 1
		} else if mode == .Free {
			c.frees += 1
		}
	}
	return bytes, err
}

@(private = "file")
count_allocator :: proc(c: ^Count_Alloc) -> mem.Allocator {
	return mem.Allocator{count_alloc_proc, c}
}

@(test)
test_run_alloc_fail_first :: proc(t: ^testing.T) {
	ca := Count_Alloc{backing = context.allocator, allow = 0}
	p := Profile {
		executable = "/x/codex", cwd = "/x/ws", home = "/x/ws/home",
		codex_home = "/x/ws/chome", model = "gpt-1", consent = true,
		restricted_profile = true,
	}
	input := Input{ticket = ai_ticket(), prompt = "hello", mode = .Text, result_cap = MAX_RESULT_BYTES_AI, remaining_ms = 1000}
	res := run(p, input, Hooks{}, count_allocator(&ca))
	testing.expect_value(t, res.code, Code.Out_Of_Memory)
	testing.expect_value(t, ca.allocs, 0)
}

// valid_sweep_profile builds a profile that passes BOTH static and
// filesystem preflight (real temp dirs, /usr/bin/true as the executable),
// so allocation sweeps reach policy/worker allocations instead of exiting
// on an early static denial. The worker fails deterministically (/usr/bin/
// true exits without speaking app-server), so every sweep run must end in
// a non-None code with balanced counting-allocator accounting.
@(private = "file")
valid_sweep_profile :: proc(t: ^testing.T, name: string) -> (Profile, string) {
	td, terr := os.temp_directory(context.temp_allocator)
	testing.expect(t, terr == nil)
	base := fmt.tprintf("%s/codexturn-sweep-%s", td, name)
	if strings.has_prefix(base, "/tmp/") {
		base = strings.concatenate({"/private/tmp/", base[5:]}, context.temp_allocator)
	}
	_ = os.remove_all(base)
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/home", base)) == nil)
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/chome", base)) == nil)
	p := Profile {
		executable         = "/usr/bin/true",
		cwd                = base,
		home               = fmt.tprintf("%s/home", base),
		codex_home         = fmt.tprintf("%s/chome", base),
		model              = "gpt-1",
		consent            = true,
		restricted_profile = true,
	}
	testing.expect_value(t, preflight(p, .Text, MAX_RESULT_BYTES_AI), Code.None)
	return p, base
}

@(test)
test_run_alloc_fail_second_no_leak :: proc(t: ^testing.T) {
	// Assembly buffer (alloc 1) succeeds; the next allocation inside the
	// worker path fails. Balanced accounting, no success, no leak.
	p, base := valid_sweep_profile(t, "second")
	defer os.remove_all(base)
	ca := Count_Alloc{backing = context.allocator, allow = 1}
	input := Input{ticket = ai_ticket(), prompt = "hello", mode = .Text, result_cap = MAX_RESULT_BYTES_AI, remaining_ms = 5000}
	res := run(p, input, Hooks{}, count_allocator(&ca))
	testing.expect(t, res.code != .None)
	testing.expect_value(t, res.text, "")
	release(&res)
	testing.expect_value(t, ca.allocs, 1)
	testing.expect_value(t, ca.allocs, ca.frees)
}

// Lean/Odin differential witnesses: each expectation is a named theorem in
// proofs/Codexturn.lean (assembleFit_exact_65536_handover_max,
// decDigits_u64_max, u64_add_one_nezero, workflowTicket_step_no_wrap).
@(test)
test_lean_differential_witnesses :: proc(t: ^testing.T) {
	dst := make([]u8, MAX_PROMPT_BYTES)
	defer delete(dst)
	// assembleFit_exact_65536_handover_max: 65498 + 38-byte suffix (max u64,
	// 20 digits) == 65536 exactly; one more byte rejected.
	text, code := assemble(strings_repeat("a", 65498), max(u64), true, dst)
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, len(text), 65536)
	_, code = assemble(strings_repeat("a", 65499), max(u64), true, dst)
	testing.expect_value(t, code, Code.Prompt_Too_Large)
	// assembleFit_zero_prior_rejected / handoverSuffixLen zero prior.
	_, code = assemble("hello", 0, true, dst)
	testing.expect_value(t, code, Code.Invalid_Prompt)
	// workflowTicket_step_no_wrap + u64_add_one_ne_zero at u32 max.
	big := workflow_ticket(9, max(u32), max(u32), max(u32))
	testing.expect(t, ticket_valid(big))
	testing.expect_value(t, big.attempt.step, u64(4294967296))
	testing.expect_value(t, big.attempt.node, u64(4294967296))
	testing.expect_value(t, big.attempt.owner, u64(max(u32)))
	// workflowTicket_injective_serial: serial is recoverable from the ticket.
	testing.expect_value(t, big.serial, u64(max(u32)))
}

@(test)
test_classify_usage_and_conjunction :: proc(t: ^testing.T) {
	mk :: proc() -> (State, Finish_Facts) {
		st := state_init(ai_ticket())
		_ = state_begin(&st, ai_ticket(), true, .None)
		_ = state_enter(&st, ai_ticket(), .None)
		return st, good_facts()
	}
	{ // usage_present without committed sample: conjunction fails.
		st, f := mk()
		f.usage_committed = false
		testing.expect_value(t, classify_finish(&st, f), Code.Unverified)
	}
	{ // committed without present: conjunction fails the other way.
		st, f := mk()
		f.usage_present = false
		testing.expect_value(t, classify_finish(&st, f), Code.Unverified)
	}
	{ // unresolved charged failure never publishes (Lean: uncertain/unresolved).
		st, f := mk()
		f.unresolved = true
		testing.expect_value(t, classify_finish(&st, f), Code.Unverified)
	}
	{ // not spent / wrong attempts: conjunction fails.
		st, f := mk()
		f.spent = false
		testing.expect_value(t, classify_finish(&st, f), Code.Unverified)
		st2, f2 := mk()
		f2.attempts = 2
		testing.expect_value(t, classify_finish(&st2, f2), Code.Unverified)
	}
	{ // oom primary maps before close/output evidence.
		st, f := mk()
		f.out_of_memory = true
		testing.expect_value(t, classify_finish(&st, f), Code.Out_Of_Memory)
	}
}

@(test)
test_run_alloc_sweep_no_leak :: proc(t: ^testing.T) {
	// Real allocation-failure sweep over a fully valid profile: every
	// allowance 0..16 fails (OOM inside the worker path, or the
	// deterministic /usr/bin/true protocol failure once enough
	// allocations succeed) with balanced accounting and no leak. The
	// sweep must reach beyond the assembly allocation (allocs grows
	// with allowance), proving it is not a static-denial no-op.
	p, base := valid_sweep_profile(t, "sweep")
	defer os.remove_all(base)
	max_allocs := 0
	for allow in 0 ..= 16 {
		ca := Count_Alloc{backing = context.allocator, allow = allow}
		input := Input{ticket = ai_ticket(), prompt = "hello", mode = .Text, result_cap = MAX_RESULT_BYTES_AI, remaining_ms = 5000}
		res := run(p, input, Hooks{}, count_allocator(&ca))
		if allow == 0 {
			testing.expect_value(t, res.code, Code.Out_Of_Memory)
		} else {
			testing.expect(t, res.code != .None)
		}
		testing.expect_value(t, res.text, "")
		release(&res)
		testing.expect_value(t, ca.allocs, ca.frees)
		if ca.allocs > max_allocs {
			max_allocs = ca.allocs
		}
	}
	testing.expect(t, max_allocs >= 4)
}

@(test)
test_observe_permission_and_absent_usage :: proc(t: ^testing.T) {
	// PermissionDenied progress is rejected and latches Denied_Worker
	// (Lean in_turn_permission_refusal_witness), without uncertainty.
	st := state_init(ai_ticket())
	_ = state_begin(&st, ai_ticket(), true, .None)
	_ = state_enter(&st, ai_ticket(), .None)
	testing.expect(t, !state_observe(&st, ai_ticket(), 1, .PermissionDenied, 0, true))
	testing.expect_value(t, st.events, u32(0))
	testing.expect_value(t, st.phase, Phase.Stopping)
	testing.expect_value(t, st.cause, policy.Stop_Cause.Permission_Denied)
	testing.expect(t, !st.uncertain)
	testing.expect(t, state_finish(&st, ai_ticket(), good_facts()))
	testing.expect_value(t, st.code, Code.Denied_Worker)
	testing.expect(t, !st.published)
	// Absent usage (present=false, committed=false) still publishes.
	st2 := state_init(ai_ticket())
	_ = state_begin(&st2, ai_ticket(), true, .None)
	_ = state_enter(&st2, ai_ticket(), .None)
	f := good_facts()
	f.usage_present = false
	f.usage_committed = false
	testing.expect(t, state_finish(&st2, ai_ticket(), f))
	testing.expect_value(t, st2.code, Code.None)
	testing.expect(t, st2.published && !st2.usage_ok && st2.charged && !st2.unresolved)
	// Premature finish (returned=false) is inert.
	st3 := state_init(ai_ticket())
	_ = state_begin(&st3, ai_ticket(), true, .None)
	_ = state_enter(&st3, ai_ticket(), .None)
	f3 := good_facts()
	f3.returned = false
	testing.expect(t, !state_finish(&st3, ai_ticket(), f3))
	testing.expect_value(t, st3.phase, Phase.Active)
	testing.expect_value(t, st3.terminals, u8(0))
}

@(test)
test_assemble_small_dst :: proc(t: ^testing.T) {
	dst := make([]u8, 4)
	defer delete(dst)
	_, code := assemble("hello world", 0, false, dst)
	testing.expect_value(t, code, Code.Prompt_Too_Large)
}
