#+build darwin
#+test
package flowrun

// Gate A production execution checks of run_with_turns
// (docs/migration/noko-workflow-http-grants.md). Every test calls the real
// run_with_turns, which prepares the typed state, checks the whole plan, runs the
// existing scheduler and reaches turn_job, the real httpgrant ledger issue and
// the real agentpolicy resolve. Only the final settle step is replaced through
// the ODIN_TEST seam of turns_darwin.odin, exactly like odin/runhost
// http_host_test.odin. A few tests leave the seam empty so the real
// httpgrant.dispatch runs with its closed public transport. The broker, the
// revocation probe and the clock are synthetic and private. No network, DNS,
// credential, file or provider is involved.
//
// Counts come from independent records of the fixture (what the broker, the
// settle seam and the host saw), never from the code under test.

import "core:mem"
import "core:strings"
import "core:testing"
import agent "../../vendor/miko/agent"
import policy "../agentpolicy"
import "../httpgrant"
import "../turnprofile"

@(private = "file")
TT_VENDORS :: [5]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}

@(private = "file")
TT_CAPS :: policy.Limits{10000, 8192, 4096, 20}

@(private = "file")
TT_WIDE :: policy.Limits{10000, 65536, 65536, 20}

@(private = "file")
TT_LIMITS :: policy.Limits{5000, 4096, 2048, 10}

@(private = "file")
TT_REPLY :: "synthetic reply"

@(private = "file")
TT_RUN_ID :: 7

@(private = "file")
TT_START_MS :: 1000

@(private = "file")
TT_DEADLINE_MS :: 5000

@(private = "file")
TT_LEASE_END_MS :: 10_000_000

@(private = "file")
TT_ONE :: `{"format":"noko-local-v1","id":"tt","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"work","nodeId":"ag"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
TT_SAME_NODE_TWICE :: `{"format":"noko-local-v1","id":"tt","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"w1","nodeId":"ag"},{"id":"w2","nodeId":"ag"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"w1"}},{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]}`

@(private = "file")
TT_TWO_NODES :: `{"format":"noko-local-v1","id":"tt","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"a1","kind":"agent"},{"id":"a2","kind":"agent"}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"s1","nodeId":"a1"},{"id":"s2","nodeId":"a2"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"s1"}},{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2"}}]}`

@(private = "file")
TT_PLAIN :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"seed"}],"transitions":[]}`

// What the settle seam reports for the one dispatch.
@(private = "file")
Tt_Mode :: enum {
	Ok,
	Refused_Revoked,
	Refused_Expired,
	Refused_Fenced,
	Refused_Stale,
	Unresolved_Published,
	Unresolved_Lost,
	Invalid_Usage,
	Cause_Timeout,
	Cause_Cancelled,
	Cause_Revoked,
	Cause_Sink_Closed,
	Out_Of_Memory,
	Empty_Text,
	Nul_Text,
	Bad_Utf8,
	Blank_Text,
	Oversize_Text,
}

// One field of the broker attestation is changed at a time.
@(private = "file")
Tt_Lease_Mut :: enum {
	None,
	Skew_Revision,
	Provider,
	Model,
	Endpoint,
	Clock,
	Handle,
	End_Equal,
	End_Zero,
	Refuse,
	Revoke_In_Lease,
}

@(private = "file")
Tt :: struct {
	now, jump_to:                         u64,
	starts, joins:                        int,
	observed, leases, redeems, settles:   int,
	progress:                             int,
	cancel, revoked, cancel_after_start:  bool,
	mode:                                 Tt_Mode,
	lease_mut:                            Tt_Lease_Mut,
	lease_end:                            u64,
	usage:                                agent.Usage,
	model:                                string,
	vendors:                              [2]string,
	offers:                               [2]Turn_Offer,
	id:                                   httpgrant.Identity,
	ids:                                  [4]httpgrant.Identity,
	leased:                               [4]u64,
	// What the last settle call saw.
	seen_prompt:                          [64]u8,
	seen_prompt_len:                      int,
	seen_model:                           [256]u8,
	seen_model_len:                       int,
	seen_endpoint_exact, seen_attempt_ok: bool,
	seen_model_private:                   bool,
	seen_limits:                          policy.Limits,
	seen_handle:                          httpgrant.Handle,
	orig_model:                           ^u8,
}

@(private = "file")
tt_init :: proc(f: ^Tt, vendor: string) {
	f^ = Tt {
		now        = TT_START_MS,
		lease_end  = TT_LEASE_END_MS,
		model      = "model-1",
		vendors    = {vendor, vendor},
		usage      = agent.Usage{present = {.Input, .Output, .Total}, input_tokens = 5, output_tokens = 7, total_tokens = 12},
	}
	f.offers[0] = {node_id = "ag", handle = {issuer = 3, id = 1, generation = 1}}
}

@(private = "file")
tt_init_two :: proc(f: ^Tt) {
	tt_init(f, "openai")
	f.vendors = {"openai", "gemini"}
	f.offers[0] = {node_id = "a1", handle = {issuer = 3, id = 1, generation = 1}}
	f.offers[1] = {node_id = "a2", handle = {issuer = 3, id = 2, generation = 1}}
}

@(private = "file")
tt_now :: proc(ctx: rawptr) -> u64 {
	return (^Tt)(ctx).now
}

@(private = "file")
tt_cancelled :: proc(ctx: rawptr) -> bool {
	return (^Tt)(ctx).cancel
}

@(private = "file")
tt_wait :: proc(ctx: rawptr, ms: u64) {
}

@(private = "file")
tt_join :: proc(ctx: rawptr, job: ^Job) {
	(^Tt)(ctx).joins += 1
}

// The scheduling host runs the real worker body inline, after the same effect
// gate the Darwin host applies. A refused start owes no join.
@(private = "file")
tt_start :: proc(ctx: rawptr, job: ^Job) -> bool {
	f := (^Tt)(ctx)
	if job.turn != nil && !turn_effect_ok(job) {
		return false
	}
	f.starts += 1
	if f.jump_to != 0 {
		f.now = f.jump_to
	}
	turn_job(job, context.allocator)
	if f.cancel_after_start {
		f.cancel = true
	}
	return true
}

@(private = "file")
tt_host :: proc(f: ^Tt) -> Host {
	return Host{ctx = f, start = tt_start, join = tt_join, wait = tt_wait, now_ms = tt_now, cancelled = tt_cancelled}
}

@(private = "file")
tt_revoked :: proc(ctx: rawptr) -> bool {
	return (^Tt)(ctx).revoked
}

@(private = "file")
tt_progress :: proc(ctx: rawptr, record: httpgrant.Progress) -> bool {
	(^Tt)(ctx).progress += 1
	return true
}

@(private = "file")
tt_observe :: proc(ctx: rawptr, id: httpgrant.Identity) {
	f := (^Tt)(ctx)
	if f.observed < len(f.ids) {
		f.ids[f.observed] = id
	}
	f.observed += 1
	f.id = id
}

// The synthetic broker attests exactly the identity the host derived and
// observed, unless one field is changed on purpose.
@(private = "file")
tt_lease :: proc(ctx: rawptr, h: httpgrant.Handle) -> (httpgrant.Lease, bool) {
	f := (^Tt)(ctx)
	if f.leases < len(f.leased) {
		f.leased[f.leases] = h.id
	}
	f.leases += 1
	idx := int(h.id) - 1
	if idx < 0 || idx >= len(f.vendors) {
		idx = 0
	}
	vendor := f.vendors[idx]
	lease := httpgrant.Lease {
		handle   = h,
		identity = f.id,
		provider = vendor,
		model    = f.model,
		endpoint = turnprofile.base_of(turnprofile.profile_of(vendor)),
		clock_id = 9,
		end_ms   = f.lease_end,
	}
	switch f.lease_mut {
	case .None:
	case .Skew_Revision:
		lease.identity.dispatch_revision += 1
	case .Provider:
		lease.provider = "anthropic"
	case .Model:
		lease.model = "model-2"
	case .Endpoint:
		lease.endpoint = "https://example.invalid"
	case .Clock:
		lease.clock_id = 10
	case .Handle:
		lease.handle.id += 1
	case .End_Equal:
		lease.end_ms = f.now
	case .End_Zero:
		lease.end_ms = 0
	case .Refuse:
		return {}, false
	case .Revoke_In_Lease:
		f.revoked = true
	}
	return lease, true
}

@(private = "file")
tt_redeem :: proc(ctx: rawptr, h: httpgrant.Handle, use: httpgrant.Redeem_Use, user: rawptr) -> bool {
	(^Tt)(ctx).redeems += 1
	return false
}

@(private = "file")
tt_text :: proc(s: string, alloc: mem.Allocator) -> string {
	out, _ := strings.clone(s, alloc)
	return out
}

@(private = "file")
tt_settle :: proc(ctx: rawptr, o: httpgrant.Offer, a: httpgrant.Authority, alloc: mem.Allocator) -> httpgrant.Dispatch {
	f := (^Tt)(ctx)
	f.settles += 1
	f.seen_prompt_len = copy(f.seen_prompt[:], o.request.prompt)
	f.seen_model_len = copy(f.seen_model[:], o.request.model)
	f.seen_endpoint_exact = o.request.endpoint == turnprofile.base_of(turnprofile.profile_of(o.request.vendor))
	f.seen_attempt_ok = o.request.attempt == httpgrant.attempt_of(o.identity) && o.authority.request == o.request
	f.seen_model_private = f.orig_model == nil || raw_data(o.request.model) != f.orig_model
	f.seen_limits = o.limits
	f.seen_handle = a.handle

	good := httpgrant.Outcome{verdict = .Ok, published = true, charged = true, attempts = 1, redeems = 1, runs = 1, usage_present = true, events = 1}
	text := TT_REPLY
	out := good
	switch f.mode {
	case .Ok:
	case .Refused_Revoked:
		return {result = .Revoked}
	case .Refused_Expired:
		return {result = .Expired}
	case .Refused_Fenced:
		return {result = .Fenced}
	case .Refused_Stale:
		return {result = .Stale}
	case .Unresolved_Published:
		out.unresolved, out.uncertain = true, true
	case .Unresolved_Lost:
		out = {verdict = .Transport, charged = true, attempts = 1, redeems = 1, runs = 1, unresolved = true, uncertain = true}
		text = ""
	case .Invalid_Usage:
		out = {verdict = .Invalid_Usage, charged = true, attempts = 1, redeems = 1, runs = 1}
	case .Cause_Timeout:
		out = {verdict = .Stopped, cause = .Timeout, charged = true}
	case .Cause_Cancelled:
		out = {verdict = .Stopped, cause = .Cancelled, charged = true}
	case .Cause_Revoked:
		out = {verdict = .Stopped, cause = .Revoked, charged = true}
	case .Cause_Sink_Closed:
		out = {verdict = .Stopped, cause = .Sink_Closed, charged = true}
	case .Out_Of_Memory:
		out = {verdict = .Out_Of_Memory, charged = true}
	case .Empty_Text:
		text = ""
	case .Nul_Text:
		text = "a\x00b"
	case .Bad_Utf8:
		text = "\xff\xfe"
	case .Blank_Text:
		text = " \n\t"
	case .Oversize_Text:
		big, _ := strings.repeat("a", MAX_TEXT_BYTES + 1, alloc)
		return {result = .Settled, outcome = out, text = big, usage = f.usage}
	}
	return {result = .Settled, outcome = out, text = tt_text(text, alloc), usage = f.usage}
}

// Arms the seam. The caller clears it again with a defer.
@(private = "file")
tt_arm :: proc(f: ^Tt) {
	turn_test_settle_set(tt_settle, f, tt_observe)
}

// Arms only the identity observer, so the real httpgrant.dispatch settles.
@(private = "file")
tt_arm_real :: proc(f: ^Tt) {
	turn_test_settle_set(nil, f, tt_observe)
}

@(private = "file")
tt_ctx :: proc(f: ^Tt, n: int) -> Turn_Context {
	return {
		broker = {ctx = f, issuer = 3, lease = tt_lease, redeem = tt_redeem},
		offers = f.offers[:n],
		revoke = {ctx = f, revoked = tt_revoked},
		progress = {ctx = f, emit = tt_progress},
		plan = 11,
		owner_epoch = 5,
		execution = 21,
		clock_id = 9,
	}
}

@(private = "file")
tt_turn :: proc(node, vendor: string) -> Turn_Request {
	base := turnprofile.base_of(turnprofile.profile_of(vendor))
	r := policy.Request{vendor = vendor, model = "model-1", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
	permit := policy.Http_Permit{true, base}
	l := policy.Launcher{id = 20, revision = 3, vendor = vendor, model = r.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = TT_CAPS, http = permit}
	w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = TT_CAPS, http = permit}
	p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = TT_CAPS, http = permit}
	return {node_id = node, request = r, authority = p, launcher = l, workspace = w, limits = TT_LIMITS}
}

@(private = "file")
tt_ceilings :: proc(r: ^Turn_Request, c: policy.Limits) {
	r.authority.ceilings, r.launcher.ceilings, r.workspace.ceilings = c, c, c
}

@(private = "file")
tt_run :: proc(f: ^Tt, json: string, turns: []Turn_Request, ctx: Turn_Context, usage: ^Usage_Collector = nil, deadline: u64 = TT_DEADLINE_MS) -> Run_Result {
	plan, pcode := plan_compile(transmute([]u8)json, context.allocator)
	if pcode != .None {
		return Run_Result{code = pcode}
	}
	defer plan_release(&plan)
	cfg := Run_Config{run_id = TT_RUN_ID, max_steps = 16, deadline_ms = deadline, usage = usage}
	return run_with_turns(plan, cfg, tt_host(f), turns, ctx, context.allocator)
}

// No start, no identity, no lease, no redemption, no settlement, no usage.
@(private = "file")
tt_expect_quiet :: proc(t: ^testing.T, f: ^Tt, label: string) {
	testing.expectf(t, f.starts == 0 && f.observed == 0 && f.leases == 0 && f.redeems == 0 && f.settles == 0, "%s: effects starts=%d observed=%d leases=%d redeems=%d settles=%d", label, f.starts, f.observed, f.leases, f.redeems, f.settles)
}

@(private = "file")
tt_expect_success :: proc(t: ^testing.T, res: ^Run_Result, label: string) {
	testing.expectf(t, res.code == .None && res.term == .Succeeded, "%s: code %v term %v", label, res.code, res.term)
	testing.expectf(t, string(result_bytes(res)) == TT_REPLY, "%s: output", label)
}

// ---------------------------------------------------------------------------
// Every row
// ---------------------------------------------------------------------------

@(test)
turns_every_row_issues_settles_and_collects_once :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	for vendor in TT_VENDORS {
		f: Tt
		tt_init(&f, vendor)
		tt_arm(&f)
		turns := [1]Turn_Request{tt_turn("ag", vendor)}
		usage: Usage_Collector
		res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1), &usage)
		tt_expect_success(t, &res, vendor)
		run_result_release(&res)

		testing.expectf(t, f.starts == 1 && f.joins == 1 && f.observed == 1 && f.leases == 1 && f.settles == 1 && f.redeems == 0, "%s: one attempt only", vendor)
		// Nothing is delivered or sent twice, and nothing is redeemed by the seam.
		id := f.id
		testing.expectf(t, id.run == TT_RUN_ID && id.plan == 11 && id.owner_epoch == 5 && id.execution == 21, "%s: run identity", vendor)
		testing.expectf(t, id.step == 2 && id.node == 2 && id.serial == 2 && id.execution_index == 2 && id.step_index == 1 && id.node_index == 1, "%s: step identity", vendor)
		testing.expectf(t, id.slot_generation == 2 && id.attempt_ordinal == 2 && id.dispatch_revision == 2, "%s: standalone counters name the serial", vendor)
		testing.expectf(t, f.leased[0] == 1 && f.seen_handle == f.offers[0].handle, "%s: the offered handle", vendor)
		// The actual prompt and identity are resolved at dispatch.
		testing.expectf(t, string(f.seen_prompt[:f.seen_prompt_len]) == "go", "%s: prompt", vendor)
		testing.expectf(t, f.seen_endpoint_exact && f.seen_attempt_ok, "%s: exact endpoint and bound attempt", vendor)
		testing.expectf(t, f.seen_limits == TT_LIMITS, "%s: requested limits unchanged", vendor)
		// The template is never mutated or filled in.
		testing.expectf(t, turns[0].request.prompt == "" && turns[0].request.attempt == (policy.Attempt{}), "%s: template untouched", vendor)
		testing.expectf(t, usage.count == 1 && !usage.failed && usage.rows[1].valid && !usage.rows[0].valid, "%s: one usage row", vendor)
		row := usage.rows[1]
		testing.expectf(t, row.route == .Http_Turn && row.ticket.serial == 2 && row.ticket.run_id == TT_RUN_ID, "%s: usage ticket", vendor)
		testing.expectf(t, row.usage.input_tokens == 5 && row.usage.output_tokens == 7 && row.usage.total_tokens == 12, "%s: usage values", vendor)
	}
}

@(test)
turns_slash_model_is_exact_and_gemini_refuses_it :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openrouter")
	f.model = "vendor/model-2"
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openrouter")}
	m := "vendor/model-2"
	turns[0].request.model, turns[0].authority.request.model, turns[0].launcher.model = m, m, m
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1))
	tt_expect_success(t, &res, "openrouter")
	run_result_release(&res)
	testing.expect(t, f.settles == 1 && string(f.seen_model[:f.seen_model_len]) == m)

	for vendor in ([4]string{"cursor-api", "openai", "anthropic", "gemini"}) {
		g: Tt
		tt_init(&g, vendor)
		g.model = m
		tt_arm(&g)
		other := [1]Turn_Request{tt_turn("ag", vendor)}
		other[0].request.model, other[0].authority.request.model, other[0].launcher.model = m, m, m
		got := tt_run(&g, TT_ONE, other[:], tt_ctx(&g, 1))
		tt_expect_success(t, &got, vendor)
		testing.expectf(t, string(g.seen_model[:g.seen_model_len]) == m, "%s model changed", vendor)
		run_result_release(&got)
	}

	// A dot segment cannot be a Gemini path segment.
	dots: Tt
	tt_init(&dots, "gemini")
	dots.model = ".."
	tt_arm(&dots)
	refused := [1]Turn_Request{tt_turn("ag", "gemini")}
	refused[0].request.model, refused[0].authority.request.model, refused[0].launcher.model = "..", "..", ".."
	denied := tt_run(&dots, TT_ONE, refused[:], tt_ctx(&dots, 1))
	testing.expect(t, denied.code == .Denied, "gemini must refuse a dot segment")
	tt_expect_quiet(t, &dots, "gemini")
	run_result_release(&denied)
}

// ---------------------------------------------------------------------------
// Missing and malformed authority
// ---------------------------------------------------------------------------

@(private = "file")
Tt_Deny :: enum {
	Offer_Count,
	Unknown_Node,
	Duplicate_Turn,
	Wrong_Issuer,
	Zero_Execution,
	Zero_Plan,
	Zero_Owner_Epoch,
	Zero_Clock,
	Bad_Endpoint,
	Endpoint_Slash,
	Prompt_In_Template,
	Attempt_In_Template,
	No_Revoke_Probe,
	No_Broker_Lease,
	No_Broker_Redeem,
	No_Broker_Issuer,
	Unconsented,
	Not_Isolated,
	Not_Restricted,
	Zero_Generation,
	Zero_Handle,
	Unused_Node,
	Uncovered_Node,
	Template_Mismatch,
	Unknown_Vendor,
	Cli_Vendor,
	Vendor_Case,
	Model_Slash,
	Model_Empty,
	Model_Long,
	Operation_Decision,
	Operation_Fetch,
	Output_Approved,
	Feature_Bit,
	Permission_Invalid,
	Mask_Operations,
	Mask_Outputs,
	Local_Executable,
	Local_Cwd,
	Local_Home,
	Local_Credentials,
	No_Permit_Authority,
	No_Permit_Launcher,
	No_Permit_Workspace,
	Permit_Endpoint_Authority,
	Permit_Endpoint_Launcher,
	Permit_Endpoint_Workspace,
	Zero_Revision,
	Result_Cap_Plus_One,
	Result_And_Stream_At_Max,
	Stream_Under_Double,
	Limit_Over_Ceiling,
	Zero_Deadline,
}

@(test)
turns_missing_or_malformed_authority_is_denied_before_any_effect :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	long: [turnprofile.MAX_MODEL_BYTES + 1]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	for c in Tt_Deny {
		// Every denial is paired with a passing control on a fresh fixture.
		control: Tt
		tt_init(&control, "openai")
		tt_arm(&control)
		good := [1]Turn_Request{tt_turn("ag", "openai")}
		cres := tt_run(&control, TT_ONE, good[:], tt_ctx(&control, 1))
		tt_expect_success(t, &cres, "control")
		run_result_release(&cres)
		testing.expectf(t, control.settles == 1, "control for %v", c)

		f: Tt
		tt_init(&f, "openai")
		tt_arm(&f)
		turns := good
		ctx := tt_ctx(&f, 1)
		offers := f.offers
		two: [2]Turn_Request
		n_turns := 1
		#partial switch c {
		case .Offer_Count:
			offers[1] = offers[0]
			ctx.offers = offers[:2]
		case .Unknown_Node:
			offers[0].node_id = "zz"
			turns[0].node_id = "zz"
			ctx.offers = offers[:1]
		case .Duplicate_Turn:
			two[0], two[1] = good[0], good[0]
			offers[1] = offers[0]
			ctx.offers = offers[:2]
			n_turns = 2
		case .Wrong_Issuer:
			offers[0].handle.issuer = 4
			ctx.offers = offers[:1]
		case .Zero_Execution:
			ctx.execution = 0
		case .Zero_Plan:
			ctx.plan = 0
		case .Zero_Owner_Epoch:
			ctx.owner_epoch = 0
		case .Zero_Clock:
			ctx.clock_id = 0
		case .Bad_Endpoint:
			turns[0].request.endpoint = "https://example.invalid"
		case .Endpoint_Slash:
			turns[0].request.endpoint = "https://api.openai.com/v1/"
		case .Prompt_In_Template:
			turns[0].request.prompt = "x"
		case .Attempt_In_Template:
			turns[0].request.attempt = policy.Attempt{run = 1, generation = 1, owner = 1, execution = 1, step = 1, node = 1}
		case .No_Revoke_Probe:
			ctx.revoke = {}
		case .No_Broker_Lease:
			ctx.broker.lease = nil
		case .No_Broker_Redeem:
			ctx.broker.redeem = nil
		case .No_Broker_Issuer:
			ctx.broker.issuer = 0
		case .Unconsented:
			turns[0].authority.consent = false
		case .Not_Isolated:
			turns[0].workspace.isolated = false
		case .Not_Restricted:
			turns[0].launcher.restricted_profile = false
		case .Zero_Generation:
			offers[0].handle.generation = 0
			ctx.offers = offers[:1]
		case .Zero_Handle:
			offers[0].handle.id = 0
			ctx.offers = offers[:1]
		case .Unused_Node:
			two[0], two[1] = good[0], tt_turn("extra", "openai")
			offers[1] = {node_id = "extra", handle = {issuer = 3, id = 2, generation = 1}}
			ctx.offers = offers[:2]
			n_turns = 2
		case .Uncovered_Node:
			ctx.offers = offers[:0]
			n_turns = 0
		case .Template_Mismatch:
			turns[0].authority.request.model = "model-2"
		case .Unknown_Vendor:
			turns[0].request.vendor, turns[0].authority.request.vendor, turns[0].launcher.vendor = "unknown", "unknown", "unknown"
		case .Cli_Vendor:
			turns[0].request.vendor, turns[0].authority.request.vendor, turns[0].launcher.vendor = "claude-code", "claude-code", "claude-code"
		case .Vendor_Case:
			turns[0].request.vendor, turns[0].authority.request.vendor, turns[0].launcher.vendor = "OpenAI", "OpenAI", "OpenAI"
		case .Model_Slash:
			turns[0].request.model, turns[0].authority.request.model, turns[0].launcher.model = "a b", "a b", "a b"
		case .Model_Empty:
			turns[0].request.model, turns[0].authority.request.model, turns[0].launcher.model = "", "", ""
		case .Model_Long:
			turns[0].request.model, turns[0].authority.request.model, turns[0].launcher.model = string(long[:]), string(long[:]), string(long[:])
		case .Operation_Decision:
			turns[0].request.operation, turns[0].authority.request.operation = .Decision, .Decision
		case .Operation_Fetch:
			turns[0].request.operation, turns[0].authority.request.operation = .Subscription_Fetch, .Subscription_Fetch
		case .Output_Approved:
			turns[0].request.output, turns[0].authority.request.output = .Approved, .Approved
		case .Feature_Bit:
			turns[0].request.features, turns[0].authority.request.features = 1, 1
		case .Permission_Invalid:
			turns[0].request.permission, turns[0].authority.request.permission = .Invalid, .Invalid
		case .Mask_Operations:
			turns[0].authority.operations = transmute(policy.Operations)u8(0x80)
		case .Mask_Outputs:
			turns[0].workspace.outputs = transmute(policy.Outputs)u8(0x40)
		case .Local_Executable:
			turns[0].authority.executable = "/bin/x"
		case .Local_Cwd:
			turns[0].workspace.cwd = "/tmp"
		case .Local_Home:
			turns[0].workspace.home = "/tmp"
		case .Local_Credentials:
			turns[0].authority.codex_home = "/tmp"
		case .No_Permit_Authority:
			turns[0].authority.http.allow = false
		case .No_Permit_Launcher:
			turns[0].launcher.http.allow = false
		case .No_Permit_Workspace:
			turns[0].workspace.http.allow = false
		case .Permit_Endpoint_Authority:
			turns[0].authority.http.endpoint = "https://api.anthropic.com/v1"
		case .Permit_Endpoint_Launcher:
			turns[0].launcher.http.endpoint = "https://api.anthropic.com/v1"
		case .Permit_Endpoint_Workspace:
			turns[0].workspace.http.endpoint = "https://api.anthropic.com/v1"
		case .Zero_Revision:
			turns[0].authority.revision = 0
		case .Result_Cap_Plus_One:
			tt_ceilings(&turns[0], TT_WIDE)
			turns[0].limits = {5000, 8194, 4097, 10}
		case .Result_And_Stream_At_Max:
			tt_ceilings(&turns[0], TT_WIDE)
			turns[0].limits = {5000, 65536, 65536, 10}
		case .Stream_Under_Double:
			tt_ceilings(&turns[0], TT_WIDE)
			turns[0].limits = {5000, 8191, 4096, 10}
		case .Limit_Over_Ceiling:
			turns[0].limits.events = TT_CAPS.events + 1
		case .Zero_Deadline:
			turns[0].limits.deadline_ms = 0
		}
		usage: Usage_Collector
		selected: []Turn_Request
		switch n_turns {
		case 0:
			selected = turns[:0]
		case 2:
			selected = two[:]
		case:
			selected = turns[:]
		}
		res := tt_run(&f, TT_ONE, selected, ctx, &usage)
		testing.expectf(t, res.code == .Denied && res.output == nil, "%v: code %v", c, res.code)
		tt_expect_quiet(t, &f, "denied")
		testing.expectf(t, usage.count == 0 && !usage.failed, "%v: usage", c)
		run_result_release(&res)
	}
}

@(test)
turns_wide_ceilings_pass_only_with_the_host_text_cap :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openai")
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	tt_ceilings(&turns[0], TT_WIDE)
	// Result 4096 with stream 8192 is exactly at the host text and double stream caps.
	turns[0].limits = {5000, 8192, MAX_TEXT_BYTES, 10}
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1))
	tt_expect_success(t, &res, "caps")
	run_result_release(&res)
	testing.expect(t, f.settles == 1)
}

@(test)
turns_run_cannot_mix_with_a_legacy_grant_or_bad_inputs :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openai")
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	source := TT_ONE
	plan, pcode := plan_compile(transmute([]u8)source, context.allocator)
	testing.expect_value(t, pcode, Code.None)
	defer plan_release(&plan)
	g := grant()
	cfg := Run_Config{run_id = TT_RUN_ID, max_steps = 16, deadline_ms = TT_DEADLINE_MS, grant = &g}
	mixed := run_with_turns(plan, cfg, tt_host(&f), turns[:], tt_ctx(&f, 1), context.allocator)
	testing.expect_value(t, mixed.code, Code.Denied)
	tt_expect_quiet(t, &f, "mixed grant")

	cfg = Run_Config{run_id = TT_RUN_ID, max_steps = 16, deadline_ms = 0}
	zero := run_with_turns(plan, cfg, tt_host(&f), turns[:], tt_ctx(&f, 1), context.allocator)
	testing.expect_value(t, zero.code, Code.Usage)
	cfg.deadline_ms = MAX_DEADLINE_MS + 1
	over := run_with_turns(plan, cfg, tt_host(&f), turns[:], tt_ctx(&f, 1), context.allocator)
	testing.expect_value(t, over.code, Code.Usage)
	cfg.deadline_ms = TT_DEADLINE_MS
	cfg.run_id = 0
	no_id := run_with_turns(plan, cfg, tt_host(&f), turns[:], tt_ctx(&f, 1), context.allocator)
	testing.expect_value(t, no_id.code, Code.Internal)
	cfg.run_id = TT_RUN_ID
	no_clock := tt_host(&f)
	no_clock.now_ms = nil
	clockless := run_with_turns(plan, cfg, no_clock, turns[:], tt_ctx(&f, 1), context.allocator)
	testing.expect_value(t, clockless.code, Code.Internal)
	missing := run_with_turns(nil, cfg, tt_host(&f), turns[:], tt_ctx(&f, 1), context.allocator)
	testing.expect_value(t, missing.code, Code.Internal)
	tt_expect_quiet(t, &f, "bad inputs")

	// A clock sum that would wrap is refused before any state exists.
	f.now = max(u64) - TT_DEADLINE_MS + 1
	wrapped := run_with_turns(plan, cfg, tt_host(&f), turns[:], tt_ctx(&f, 1), context.allocator)
	testing.expect_value(t, wrapped.code, Code.Denied)
	tt_expect_quiet(t, &f, "clock wrap")
}

// ---------------------------------------------------------------------------
// Plans
// ---------------------------------------------------------------------------

@(test)
turns_plan_must_be_covered_exactly :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	// Invalid plans never reach the typed entry.
	f: Tt
	tt_init(&f, "openai")
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	bad := tt_run(&f, `{"format":"noko-local-v2","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, turns[:], tt_ctx(&f, 1))
	testing.expect_value(t, bad.code, Code.Invalid_Plan)
	tt_expect_quiet(t, &f, "invalid plan")

	// A plan with no agent node takes no request, and no context confers nothing.
	plain := tt_run(&f, TT_PLAIN, turns[:], tt_ctx(&f, 1))
	testing.expect_value(t, plain.code, Code.Denied)
	empty := tt_run(&f, TT_PLAIN, nil, Turn_Context{})
	testing.expect_value(t, empty.code, Code.Denied)
	tt_expect_quiet(t, &f, "plain plan")

	// Two agent nodes with one request are uncovered, and the whole plan is
	// refused before the first effect, including the literal step.
	g: Tt
	tt_init_two(&g)
	tt_arm(&g)
	pair := [2]Turn_Request{tt_turn("a1", "openai"), tt_turn("a2", "gemini")}
	uncovered := tt_run(&g, TT_TWO_NODES, pair[:1], tt_ctx(&g, 1))
	testing.expect_value(t, uncovered.code, Code.Denied)
	tt_expect_quiet(t, &g, "uncovered node")
	// A request for a node of another name is unknown, a swapped pair is not.
	renamed := pair
	renamed[1].node_id = "a3"
	g.offers[1].node_id = "a3"
	unknown := tt_run(&g, TT_TWO_NODES, renamed[:], tt_ctx(&g, 2))
	testing.expect_value(t, unknown.code, Code.Denied)
	tt_expect_quiet(t, &g, "unknown node")
	g.offers[1].node_id = "a2"
	// Offers for the same nodes in the other order are the same set.
	g.offers[0], g.offers[1] = g.offers[1], g.offers[0]
	swapped := [2]Turn_Request{pair[1], pair[0]}
	usage: Usage_Collector
	ok := tt_run(&g, TT_TWO_NODES, swapped[:], tt_ctx(&g, 2), &usage)
	tt_expect_success(t, &ok, "reordered rows")
	run_result_release(&ok)
	testing.expect(t, g.settles == 2 && g.observed == 2 && usage.count == 2)

	run_result_release(&bad)
	run_result_release(&plain)
	run_result_release(&empty)
	run_result_release(&uncovered)
	run_result_release(&unknown)
}

@(test)
turns_two_nodes_use_their_own_handle_row_and_serial :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init_two(&f)
	tt_arm(&f)
	turns := [2]Turn_Request{tt_turn("a1", "openai"), tt_turn("a2", "gemini")}
	usage: Usage_Collector
	res := tt_run(&f, TT_TWO_NODES, turns[:], tt_ctx(&f, 2), &usage)
	tt_expect_success(t, &res, "two nodes")
	run_result_release(&res)
	testing.expect(t, f.starts == 2 && f.observed == 2 && f.leases == 2 && f.settles == 2 && f.redeems == 0)
	testing.expect(t, f.leased[0] == 1 && f.leased[1] == 2)
	first, second := f.ids[0], f.ids[1]
	testing.expect(t, first.serial == 2 && second.serial == 3 && first.step == 2 && second.step == 3)
	testing.expect(t, first.node == 2 && second.node == 3 && first.attempt_ordinal != second.attempt_ordinal)
	testing.expect(t, usage.count == 2 && usage.rows[1].valid && usage.rows[2].valid && !usage.failed)
	testing.expect(t, usage.rows[1].ticket.serial == 2 && usage.rows[2].ticket.serial == 3)
	// The second node saw the first node's reply as its prompt.
	testing.expect(t, string(f.seen_prompt[:f.seen_prompt_len]) == TT_REPLY)
}

// ---------------------------------------------------------------------------
// One attempt only, refusal, cancellation, ambiguity
// ---------------------------------------------------------------------------

@(test)
turns_every_non_success_settlement_fails_the_run_once_without_usage :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	Row :: struct {
		mode: Tt_Mode,
		want: Code,
	}
	rows := [?]Row {
		{.Refused_Revoked, .Cancelled},
		{.Refused_Expired, .Timeout},
		{.Refused_Fenced, .Failed},
		{.Refused_Stale, .Failed},
		{.Unresolved_Published, .Failed},
		{.Unresolved_Lost, .Failed},
		{.Invalid_Usage, .Failed},
		{.Cause_Timeout, .Timeout},
		{.Cause_Cancelled, .Cancelled},
		{.Cause_Revoked, .Cancelled},
		{.Cause_Sink_Closed, .Cancelled},
		{.Out_Of_Memory, .Out_Of_Memory},
		{.Empty_Text, .Failed},
		{.Nul_Text, .Failed},
		{.Bad_Utf8, .Failed},
		{.Blank_Text, .Failed},
		{.Oversize_Text, .Failed},
	}
	for r in rows {
		f: Tt
		tt_init(&f, "openai")
		f.mode = r.mode
		tt_arm(&f)
		turns := [1]Turn_Request{tt_turn("ag", "openai")}
		usage: Usage_Collector
		// Two steps share the node: the second must never start after a failure.
		res := tt_run(&f, TT_SAME_NODE_TWICE, turns[:], tt_ctx(&f, 1), &usage)
		testing.expectf(t, res.code == r.want, "%v: code %v want %v", r.mode, res.code, r.want)
		testing.expectf(t, res.output == nil, "%v: no output", r.mode)
		testing.expectf(t, f.starts == 1 && f.joins <= 1 && f.observed == 1 && f.leases == 1 && f.settles == 1 && f.redeems == 0, "%v: one attempt only, no retry", r.mode)
		testing.expectf(t, usage.count == 0 && !usage.failed, "%v: no usage", r.mode)
		run_result_release(&res)
	}
}

@(test)
turns_same_node_twice_is_two_logical_attempts_and_never_one_reopened :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "anthropic")
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "anthropic")}
	usage: Usage_Collector
	res := tt_run(&f, TT_SAME_NODE_TWICE, turns[:], tt_ctx(&f, 1), &usage)
	tt_expect_success(t, &res, "twice")
	run_result_release(&res)
	testing.expect(t, f.starts == 2 && f.observed == 2 && f.leases == 2 && f.settles == 2 && f.redeems == 0)
	a, b := f.ids[0], f.ids[1]
	testing.expect(t, a.serial == 2 && b.serial == 3 && a.step != b.step && a.node == b.node)
	testing.expect(t, a.attempt_ordinal != b.attempt_ordinal && a.slot_generation != b.slot_generation)
	testing.expect(t, usage.count == 2 && usage.rows[1].valid && usage.rows[2].valid)
	// Each run owns a new ledger. The same inputs again are a new, independent run.
	g: Tt
	tt_init(&g, "anthropic")
	tt_arm(&g)
	again := tt_run(&g, TT_SAME_NODE_TWICE, turns[:], tt_ctx(&g, 1))
	tt_expect_success(t, &again, "second run")
	run_result_release(&again)
	testing.expect(t, g.settles == 2 && g.ids[0] == a && g.ids[1] == b)
}

@(test)
turns_nil_usage_stays_missing_and_zero_stays_present :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openai")
	f.usage = {}
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	usage: Usage_Collector
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1), &usage)
	tt_expect_success(t, &res, "missing usage")
	run_result_release(&res)
	testing.expect(t, usage.count == 1 && usage.rows[1].valid && usage.rows[1].usage.present == {} && usage.rows[1].usage.total_tokens == 0)

	g: Tt
	tt_init(&g, "openai")
	g.usage = agent.Usage{present = {.Total}}
	tt_arm(&g)
	zero_usage: Usage_Collector
	zres := tt_run(&g, TT_ONE, turns[:], tt_ctx(&g, 1), &zero_usage)
	tt_expect_success(t, &zres, "zero usage")
	run_result_release(&zres)
	testing.expect(t, zero_usage.count == 1 && zero_usage.rows[1].usage.present == {.Total} && zero_usage.rows[1].usage.total_tokens == 0)

	// No collector at all is the ordinary run API shape.
	h: Tt
	tt_init(&h, "openai")
	tt_arm(&h)
	plain := tt_run(&h, TT_ONE, turns[:], tt_ctx(&h, 1))
	tt_expect_success(t, &plain, "no collector")
	run_result_release(&plain)
	testing.expect(t, h.settles == 1)
}

@(test)
turns_cancel_after_the_commit_discards_output_and_usage :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openai")
	f.cancel_after_start = true
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	usage: Usage_Collector
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1), &usage)
	// The worker already settled once. The late stop neither retracts it nor
	// publishes it, and nothing is sent again.
	testing.expect_value(t, res.code, Code.Cancelled)
	testing.expect(t, res.output == nil && usage.count == 0 && !usage.failed)
	testing.expect(t, f.starts == 1 && f.settles == 1 && f.redeems == 0 && f.joins == 1)
	run_result_release(&res)
}

@(test)
turns_cancel_before_the_agent_issues_nothing :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openai")
	f.cancel = true
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1))
	testing.expect_value(t, res.code, Code.Cancelled)
	tt_expect_quiet(t, &f, "cancel before agent")
	run_result_release(&res)
}

@(test)
turns_revoked_probe_before_issue_never_reaches_the_broker :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openai")
	f.revoked = true
	tt_arm(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	usage: Usage_Collector
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1), &usage)
	testing.expect_value(t, res.code, Code.Cancelled)
	// The identity was derived, but no lease, redemption or settlement followed.
	testing.expect(t, f.starts == 1 && f.observed == 1 && f.leases == 0 && f.redeems == 0 && f.settles == 0)
	testing.expect(t, usage.count == 0)
	run_result_release(&res)
}

// ---------------------------------------------------------------------------
// Broker attestation, clock and deadline
// ---------------------------------------------------------------------------

@(test)
turns_one_changed_attestation_field_issues_nothing :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	Row :: struct {
		mut:  Tt_Lease_Mut,
		want: Code,
	}
	rows := [?]Row {
		{.Skew_Revision, .Failed},
		{.Provider, .Failed},
		{.Model, .Failed},
		{.Endpoint, .Failed},
		{.Clock, .Failed},
		{.Handle, .Failed},
		{.End_Equal, .Timeout},
		{.End_Zero, .Timeout},
		{.Refuse, .Failed},
	}
	for r in rows {
		f: Tt
		tt_init(&f, "openai")
		f.lease_mut = r.mut
		tt_arm(&f)
		turns := [1]Turn_Request{tt_turn("ag", "openai")}
		usage: Usage_Collector
		res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1), &usage)
		testing.expectf(t, res.code == r.want, "%v: code %v want %v", r.mut, res.code, r.want)
		testing.expectf(t, f.starts == 1 && f.observed == 1 && f.leases == 1 && f.settles == 0 && f.redeems == 0, "%v: no hold, send or redemption", r.mut)
		testing.expectf(t, usage.count == 0 && res.output == nil, "%v: no output", r.mut)
		run_result_release(&res)
	}
}

@(test)
turns_run_end_equality_expires_and_one_before_still_runs :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	// The run end is the admission sample plus the deadline. A sample equal to
	// it is expired and nothing is leased.
	f: Tt
	tt_init(&f, "openai")
	f.jump_to = TT_START_MS + TT_DEADLINE_MS
	tt_arm(&f)
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1))
	testing.expect_value(t, res.code, Code.Timeout)
	testing.expect(t, f.starts == 1 && f.observed == 1 && f.leases == 0 && f.settles == 0 && f.redeems == 0)
	run_result_release(&res)

	g: Tt
	tt_init(&g, "openai")
	g.jump_to = TT_START_MS + TT_DEADLINE_MS - 1
	tt_arm(&g)
	ok := tt_run(&g, TT_ONE, turns[:], tt_ctx(&g, 1))
	tt_expect_success(t, &ok, "one before the end")
	run_result_release(&ok)
	testing.expect(t, g.leases == 1 && g.settles == 1)

	// A clock that moves backwards after admission is expired, not extended.
	h: Tt
	tt_init(&h, "openai")
	h.jump_to = TT_START_MS - 1
	tt_arm(&h)
	back := tt_run(&h, TT_ONE, turns[:], tt_ctx(&h, 1))
	// The ledger only refuses a sample below its own previous one, so the issue
	// may pass. The scheduler samples the same clock and expires the run, and the
	// late result is discarded.
	testing.expect_value(t, back.code, Code.Timeout)
	testing.expect(t, back.output == nil && h.redeems == 0)
	run_result_release(&back)
}

// ---------------------------------------------------------------------------
// Real httpgrant.dispatch with the closed public transport
// ---------------------------------------------------------------------------

@(test)
turns_real_dispatch_holds_then_refuses_the_closed_transport_without_redeeming :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	for vendor in TT_VENDORS {
		f: Tt
		tt_init(&f, vendor)
		tt_arm_real(&f)
		turns := [1]Turn_Request{tt_turn("ag", vendor)}
		usage: Usage_Collector
		res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1), &usage)
		testing.expectf(t, res.code != .None && res.output == nil, "%s: no success on a closed transport", vendor)
		// One issue and one hold each check the lease. Nothing is redeemed or sent.
		testing.expectf(t, f.starts == 1 && f.observed == 1 && f.leases == 2 && f.redeems == 0 && f.progress == 0, "%s: leases=%d redeems=%d", vendor, f.leases, f.redeems)
		testing.expectf(t, usage.count == 0 && !usage.failed, "%s: no usage", vendor)
		run_result_release(&res)
	}
}

@(test)
turns_revoke_between_issue_and_hold_stops_before_the_hold :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "openai")
	f.lease_mut = .Revoke_In_Lease
	tt_arm_real(&f)
	turns := [1]Turn_Request{tt_turn("ag", "openai")}
	res := tt_run(&f, TT_ONE, turns[:], tt_ctx(&f, 1))
	// The issue sampled the probe before the lease. The hold sees the latch first.
	testing.expect_value(t, res.code, Code.Cancelled)
	testing.expect(t, f.observed == 1 && f.leases == 1 && f.redeems == 0 && f.progress == 0)
	run_result_release(&res)
}

// ---------------------------------------------------------------------------
// Ownership and reset
// ---------------------------------------------------------------------------

@(test)
turns_borrowed_strings_are_copied_and_reset_between_runs :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	for round in 0 ..< 2 {
		model, merr := strings.clone("model-1")
		testing.expect(t, merr == nil)
		f: Tt
		tt_init(&f, "openai")
		f.orig_model = raw_data(model)
		tt_arm(&f)
		turns := [1]Turn_Request{tt_turn("ag", "openai")}
		turns[0].request.model, turns[0].authority.request.model, turns[0].launcher.model = model, model, model
		before := turns
		offers := f.offers
		ctx := tt_ctx(&f, 1)
		res := tt_run(&f, TT_ONE, turns[:], ctx)
		tt_expect_success(t, &res, "borrowed")
		run_result_release(&res)
		// The run held its own copy, so a later wipe of the original changes nothing.
		testing.expectf(t, f.seen_model_private && string(f.seen_model[:f.seen_model_len]) == "model-1", "round %d: private model copy", round)
		testing.expectf(t, turns[0] == before[0] && f.offers == offers, "round %d: inputs not mutated", round)
		mem.zero(raw_data(model), len(model))
		delete(model)
		testing.expectf(t, f.settles == 1, "round %d: one settlement", round)
	}
}

// ---------------------------------------------------------------------------
// Real threaded host
// ---------------------------------------------------------------------------

@(test)
turns_run_through_the_real_darwin_host_settles_once :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	f: Tt
	tt_init(&f, "gemini")
	f.lease_end = max(u64) / 2
	tt_arm(&f)
	rc := Real_Ctx{a = context.allocator}
	host := Host{ctx = &rc, start = host_start, join = host_join, wait = host_wait, now_ms = host_now_ms, cancelled = host_cancelled}
	source := TT_ONE
	plan, pcode := plan_compile(transmute([]u8)source, context.allocator)
	testing.expect_value(t, pcode, Code.None)
	defer plan_release(&plan)
	turns := [1]Turn_Request{tt_turn("ag", "gemini")}
	usage: Usage_Collector
	cfg := Run_Config{run_id = TT_RUN_ID, max_steps = 16, deadline_ms = TT_DEADLINE_MS, usage = &usage}
	res := run_with_turns(plan, cfg, host, turns[:], tt_ctx(&f, 1), context.allocator)
	tt_expect_success(t, &res, "real host")
	run_result_release(&res)
	testing.expect(t, f.observed == 1 && f.leases == 1 && f.settles == 1 && f.redeems == 0)
	testing.expect(t, usage.count == 1 && usage.rows[1].route == .Http_Turn && !usage.failed)
}

// ---------------------------------------------------------------------------
// Ordinary run API and local regressions
// ---------------------------------------------------------------------------

@(test)
turns_leave_the_ordinary_run_api_and_local_grant_unchanged :: proc(t: ^testing.T) {
	defer turn_test_settle_set(nil, nil)
	// A local agent plan still needs the legacy grant and never touches the typed path.
	local: Fake
	g := grant()
	res, code := run_json(TT_ONE, &local, 16, TT_DEADLINE_MS, &g)
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, local.starts, 1)
	run_result_release(&res)

	none: Fake
	denied, dcode := run_json(TT_ONE, &none, 16, TT_DEADLINE_MS, nil)
	testing.expect_value(t, dcode, Code.Denied)
	testing.expect_value(t, none.starts, 0)
	run_result_release(&denied)

	// A plan without an agent runs through the ordinary entry as before, and the
	// typed entry refuses it without a context.
	plain: Fake
	pres, pcode := run_json(TT_PLAIN, &plain, 16, TT_DEADLINE_MS, nil)
	testing.expect_value(t, pcode, Code.None)
	testing.expect_value(t, string(result_bytes(&pres)), "hi")
	run_result_release(&pres)

	f: Tt
	tt_init(&f, "openai")
	tt_arm(&f)
	typed := tt_run(&f, TT_PLAIN, nil, Turn_Context{})
	testing.expect_value(t, typed.code, Code.Denied)
	tt_expect_quiet(t, &f, "typed entry without context")
	run_result_release(&typed)

	// The seam stays out of local runs: a typed observer saw nothing from them.
	testing.expect_value(t, f.observed, 0)
}
