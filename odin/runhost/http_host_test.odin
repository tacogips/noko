#+build darwin
#+test
package runhost

// Focused tests of the typed durable HTTP host
// (docs/migration/noko-grant-durable-host.md). Private synthetic fixtures only.
// Activated settlement uses the ODIN_TEST seam of flowrun, which replaces only
// the final settle step. Admission, manifest, ledger issue, store, pool, join
// and collector stay real. No network, DNS or credential is involved.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import agent "../../vendor/miko/agent"
import policy "../agentpolicy"
import fr "../flowrun"
import "../httpgrant"
import rs "../runstate"
import "../turnprofile"

@(private = "file")
HX_SOURCE :: `{"format":"noko-local-v1","id":"hx","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"work","nodeId":"ag"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
HX_PLAIN :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
Hx :: struct {
	cap:                         Cap2,
	source:                      string,
	now:                         u64,
	now_ok:                      bool,
	boot:                        [16]u8,
	id:                          httpgrant.Identity, // last observed attempt
	seen, leases, redeems, settles: int,
	skew:                        bool, // the broker attests a different revision
	vendor:                      string,
	lease_end:                   u64,
	fail_settle:                 bool, // synthetic settlement without success
	offers:                     [1]fr.Turn_Offer,
}

@(private = "file")
hx_init :: proc(f: ^Hx, source: string) {
	f.source = source
	f.now, f.now_ok, f.boot = 1000, true, arr16(1)
	f.vendor = "openai"
	f.lease_end = 10_000_000
	f.offers[0] = {node_id = "ag", handle = {issuer = 3, id = 1, generation = 1}}
}

@(private = "file")
hx_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return cap2_write(&(^Hx)(ctx).cap, stream, data)
}

@(private = "file")
hx_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	f := (^Hx)(ctx)
	buf, err := make([]u8, len(f.source), a)
	if err != nil {
		return {status = .Out_Of_Memory}
	}
	copy(buf, f.source)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
hx_now :: proc(ctx: rawptr) -> (u64, bool) {
	f := (^Hx)(ctx)
	return f.now, f.now_ok
}

@(private = "file")
hx_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {
	return (^Hx)(ctx).boot, true
}

@(private = "file")
hx_platform :: proc(f: ^Hx) -> Platform {
	return {
		ctx = f, write = hx_write, snapshot = hx_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = hx_now, boot_uuid = hx_boot,
	}
}

// The synthetic broker attests exactly the identity the host derived and
// observed. A skewed broker attests another dispatch revision.
@(private = "file")
hx_lease :: proc(ctx: rawptr, h: httpgrant.Handle) -> (httpgrant.Lease, bool) {
	f := (^Hx)(ctx)
	f.leases += 1
	id := f.id
	if f.skew {
		id.dispatch_revision += 1
	}
	base := turnprofile.base_of(turnprofile.profile_of(f.vendor))
	return {handle = h, identity = id, provider = f.vendor, model = "model-1", endpoint = base, clock_id = 9, end_ms = f.lease_end}, true
}

@(private = "file")
hx_redeem :: proc(ctx: rawptr, h: httpgrant.Handle, use: httpgrant.Redeem_Use, user: rawptr) -> bool {
	(^Hx)(ctx).redeems += 1
	return false
}

@(private = "file")
hx_revoked :: proc(ctx: rawptr) -> bool {
	return false
}

@(private = "file")
hx_observe :: proc(ctx: rawptr, id: httpgrant.Identity) {
	f := (^Hx)(ctx)
	f.id = id
	f.seen += 1
}

@(private = "file")
hx_settle :: proc(ctx: rawptr, o: httpgrant.Offer, a: httpgrant.Authority, alloc: mem.Allocator) -> httpgrant.Dispatch {
	f := (^Hx)(ctx)
	f.settles += 1
	if f.fail_settle {
		return {
			result = .Settled,
			outcome = {verdict = .Transport, charged = true, attempts = 1, redeems = 1, runs = 1, unresolved = true},
		}
	}
	text, _ := strings.clone("synthetic reply", alloc)
	return {
		result = .Settled,
		outcome = {verdict = .Ok, published = true, charged = true, attempts = 1, redeems = 1, runs = 1, usage_present = true, events = 1},
		text = text,
		usage = agent.Usage{input_tokens = 5, output_tokens = 7, total_tokens = 12},
	}
}

@(private = "file")
hx_ctx :: proc(f: ^Hx) -> fr.Turn_Context {
	return {
		broker = {ctx = f, issuer = 3, lease = hx_lease, redeem = hx_redeem},
		offers = f.offers[:],
		revoke = {ctx = f, revoked = hx_revoked},
		plan = 11, owner_epoch = 5, execution = 21, clock_id = 9,
	}
}

@(private = "file")
HX_CAPS :: policy.Limits{10000, 8192, 4096, 20}

@(private = "file")
hx_turn :: proc(node, vendor: string) -> fr.Turn_Request {
	base := turnprofile.base_of(turnprofile.profile_of(vendor))
	r := policy.Request{vendor = vendor, model = "model-1", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
	permit := policy.Http_Permit{true, base}
	l := policy.Launcher{id = 20, revision = 3, vendor = vendor, model = r.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = HX_CAPS, http = permit}
	w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = HX_CAPS, http = permit}
	p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = HX_CAPS, http = permit}
	return {node_id = node, request = r, authority = p, launcher = l, workspace = w, limits = policy.Limits{5000, 4096, 2048, 10}}
}

@(private = "file")
hx_run :: proc(f: ^Hx, root, id: string, turns: []fr.Turn_Request, ctx: fr.Turn_Context, usage: ^fr.Usage_Collector, out: ^Report) -> int {
	req, kind := parse_request("run", {"--store", root, "--run-id", id, "wf.json"})
	if kind != .Ok {
		return -1
	}
	return execute_with_turns(req, hx_platform(f), turns, ctx, usage, context.allocator, out)
}

@(private = "file")
hx_verb :: proc(f: ^Hx, verb, root, id: string, turns: []fr.Turn_Request, ctx: fr.Turn_Context, usage: ^fr.Usage_Collector, out: ^Report) -> int {
	req, kind := parse_request(verb, {"--store", root, "--run-id", id})
	if kind != .Ok {
		return -1
	}
	return execute_with_turns(req, hx_platform(f), turns, ctx, usage, context.allocator, out)
}

@(private = "file")
hx_status_plain :: proc(f: ^Hx, root, id: string, out: ^Report) -> int {
	req, kind := parse_request("status", {"--store", root, "--run-id", id})
	if kind != .Ok {
		return -1
	}
	return execute(req, hx_platform(f), context.allocator, out)
}

@(private = "file")
differs :: proc(t: ^testing.T, want: [32]u8, run: u64, turns: []fr.Turn_Request, ctx: fr.Turn_Context, label: string) {
	d, ok := http_manifest_digest(run, turns, ctx, context.allocator)
	testing.expectf(t, ok && d != want, "%s must change the digest", label)
}

@(private = "file")
refuse :: proc(t: ^testing.T, turns: []fr.Turn_Request, ctx: fr.Turn_Context, label: string) {
	_, ok := http_manifest_digest(7, turns, ctx, context.allocator)
	testing.expectf(t, !ok, "%s must be refused", label)
}

@(private = "file")
hx_expect_denied :: proc(t: ^testing.T, f: ^Hx, root, verb: string, turns: []fr.Turn_Request, ctx: fr.Turn_Context, label: string) {
	out: Report
	code := hx_verb(f, verb, root, "121", turns, ctx, nil, &out)
	testing.expectf(t, code != 0 && out.kind == .Error && report_code(&out) == "denied", "%s (%s)", label, verb)
}

@(private = "file")
hx_succeeded :: proc(out: ^Report) -> bool {
	return out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded
}

@(private = "file")
hx_agent_receipt :: proc(out: ^Report) -> (rs.Receipt, bool) {
	for i in 0 ..< out.view.receipt_count {
		if out.view.receipts[i].ticket.serial == 2 {
			return out.view.receipts[i], true
		}
	}
	return {}, false
}

// ---------------------------------------------------------------------------
// Pure checks
// ---------------------------------------------------------------------------

@(test)
http_magic_is_distinct_and_replay_safe :: proc(t: ^testing.T) {
	testing.expect(t, BINDING_MAGIC_HTTP == "NOKOHTP1" && len(BINDING_MAGIC_HTTP) == 8)
	for foreign_magic in ([?]string{BINDING_MAGIC, BINDING_MAGIC_V2, BINDING_MAGIC_V3, BINDING_MAGIC_PLAN, BINDING_MAGIC_PLAN_MODEL, BINDING_MAGIC_PLAN_PROFILE, "NOKOHST4", "NOKODRV1", "NOKOHSR1", "NOKOPLN4"}) {
		testing.expect(t, foreign_magic != BINDING_MAGIC_HTTP)
	}
	h := rs.Header{identity = {run_id = 7, definition = arr32(1)}, limit = 4, start_ms = 1000, deadline_ms = 5000}
	boot, fp, pin := arr16(1), arr32(9), arr32(3)
	base := policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	pol, pok := plan_policy_digest(.Http, h.identity.definition, pin, base)
	other, ook := plan_policy_digest(.Ordinary, h.identity.definition, pin, base)
	testing.expect(t, pok && ook && pol != other)
	h.identity.policy = pol
	bytes, bok := build_binding_plan(.Http, h, boot, fp)
	testing.expect(t, bok && string(bytes[:8]) == BINDING_MAGIC_HTTP)
	info, dok := decode_binding_info(bytes[:])
	testing.expect(t, dok && info.kind == .Http && info.version == .Plan_1)
	testing.expect(t, binding_policy_ok(info, pin))
	testing.expect(t, !binding_is_v2(bytes[:]) && !binding_is_v3(bytes[:]))
	// A wrong pin never verifies.
	testing.expect(t, !binding_policy_ok(info, arr32(4)))
	// A swapped domain never verifies as HTTP and never as the other domain.
	swapped := bytes
	copy(swapped[:8], BINDING_MAGIC_PLAN)
	sinfo, sok := decode_binding_info(swapped[:])
	testing.expect(t, !sok || !binding_policy_ok(sinfo, pin))
	// Foreign, truncated and unknown magic is invalid.
	other_domain := bytes
	copy(other_domain[:8], "NOKOHST4")
	_, fok := decode_binding_info(other_domain[:])
	testing.expect(t, !fok)
	_, tok := decode_binding_info(bytes[:BINDING_BYTES - 1])
	testing.expect(t, !tok)
	unknown := bytes
	copy(unknown[:8], "NOKOHTP2")
	_, uok := decode_binding_info(unknown[:])
	testing.expect(t, !uok)
	// Existing domains classify exactly as before.
	h.identity.policy = other
	ordinary, rok := build_binding_plan(.Ordinary, h, boot, fp)
	okind, over := binding_class(ordinary[:])
	testing.expect(t, rok && okind == .Ordinary && over == .Plan_1)
	hkind, hver := binding_class(bytes[:])
	testing.expect(t, hkind == .Http && hver == .Plan_1)
	skind, sver := binding_class(transmute([]u8)string("NOKOHTP1"))
	testing.expect(t, skind == .Invalid && sver == .Invalid) // wrong length is invalid
}

@(test)
http_manifest_is_canonical_and_binds_every_input :: proc(t: ^testing.T) {
	a := context.allocator
	turns := [2]fr.Turn_Request{hx_turn("a", "openai"), hx_turn("b", "gemini")}
	offers := [2]fr.Turn_Offer{
		{node_id = "a", handle = {issuer = 3, id = 1, generation = 1}},
		{node_id = "b", handle = {issuer = 3, id = 2, generation = 1}},
	}
	c := fr.Turn_Context{broker = {issuer = 3}, offers = offers[:], plan = 11, owner_epoch = 5, execution = 21, clock_id = 9}
	want, ok := http_manifest_digest(7, turns[:], c, a)
	testing.expect(t, ok && want != ([32]u8{}))
	// Reordering equivalent rows keeps the digest.
	rt := [2]fr.Turn_Request{turns[1], turns[0]}
	ro := [2]fr.Turn_Offer{offers[1], offers[0]}
	rc := c
	rc.offers = ro[:]
	got, rok := http_manifest_digest(7, rt[:], rc, a)
	testing.expect(t, rok && got == want)
	// The live owner epoch is bound at dispatch, not here.
	ec := c
	ec.owner_epoch = 6
	eg, eok := http_manifest_digest(7, turns[:], ec, a)
	testing.expect(t, eok && eg == want)

	m := turns
	m[0].launcher.ceilings.events += 1
	differs(t, want, 7, m[:], c, "launcher ceiling")
	m = turns
	m[0].workspace.ceilings.deadline_ms += 1
	differs(t, want, 7, m[:], c, "workspace ceiling above the request")
	m = turns
	m[0].authority.ceilings.result_bytes -= 1
	differs(t, want, 7, m[:], c, "policy ceiling")
	m = turns
	m[0].limits.events -= 1
	differs(t, want, 7, m[:], c, "requested limit")
	m = turns
	m[1] = hx_turn("b", "anthropic")
	differs(t, want, 7, m[:], c, "provider and endpoint")
	m = turns
	m[0].authority.revision += 1
	differs(t, want, 7, m[:], c, "policy revision")
	m = turns
	m[0].workspace.revision += 1
	differs(t, want, 7, m[:], c, "workspace revision")
	m = turns
	m[0].launcher.restricted_profile = false
	differs(t, want, 7, m[:], c, "launcher restriction")
	differs(t, want, 8, turns[:], c, "run id")
	oc := c
	oo := offers
	oo[0].handle.generation = 2
	oc.offers = oo[:]
	differs(t, want, 7, turns[:], oc, "handle generation")
	oo = offers
	oo[1].handle.id = 9
	oc.offers = oo[:]
	differs(t, want, 7, turns[:], oc, "handle id")
	for field in 0 ..< 4 {
		cc := c
		switch field {
		case 0: cc.plan += 1
		case 1: cc.execution += 1
		case 2: cc.clock_id += 1
		case 3: cc.broker.issuer += 1
		}
		differs(t, want, 7, turns[:], cc, "context identity")
	}

	// Noncanonical input is refused, never clipped.
	long: [HTTP_FIELD_MAX + 1]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	m = turns
	m[0].request.model = string(long[:])
	refuse(t, m[:], c, "oversize string")
	m = turns
	m[0].request.prompt = "x"
	refuse(t, m[:], c, "request prompt")
	m = turns
	m[0].authority.operations = transmute(policy.Operations)u8(0x80)
	refuse(t, m[:], c, "unknown operation bit")
	m = turns
	m[0].workspace.outputs = transmute(policy.Outputs)u8(0x40)
	refuse(t, m[:], c, "unknown output bit")
	m = turns
	m[1].node_id = "a"
	refuse(t, m[:], c, "duplicate node")
	refuse(t, turns[:1], c, "missing offer")
	mo := offers
	mo[1].node_id = "zz"
	oc.offers = mo[:]
	refuse(t, turns[:], oc, "unmatched offer")
	_, zok := http_manifest_digest(0, turns[:], c, a)
	testing.expect(t, !zok)
	_, nok := http_manifest_digest(7, nil, fr.Turn_Context{}, a)
	testing.expect(t, !nok)
}

@(test)
http_session_clock_never_reads_loss_as_time :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	c := Http_Clock{platform = hx_platform(&f), boot = arr16(1), start_ms = 1000}
	testing.expect(t, http_clock_now(&c) == 1000 && !http_clock_revoked(&c))
	f.now = 1500
	testing.expect(t, http_clock_now(&c) == 1500 && !http_clock_revoked(&c))
	// A sample below the admission start refuses and latches the probe.
	f.now = 999
	testing.expect(t, http_clock_now(&c) == max(u64))
	f.now = 2000
	testing.expect(t, http_clock_revoked(&c))
	// Read failure, boot change and a zero start are never a timestamp.
	f.now = 1000
	c2 := Http_Clock{platform = hx_platform(&f), boot = arr16(1), start_ms = 1000}
	f.now_ok = false
	testing.expect(t, http_clock_now(&c2) == max(u64) && http_clock_revoked(&c2))
	f.now_ok = true
	c3 := Http_Clock{platform = hx_platform(&f), boot = arr16(1), start_ms = 1000}
	f.boot = arr16(2)
	testing.expect(t, http_clock_now(&c3) == max(u64) && http_clock_revoked(&c3))
	f.boot = arr16(1)
	c4 := Http_Clock{platform = hx_platform(&f), boot = arr16(1), start_ms = 0}
	testing.expect(t, http_clock_now(&c4) == max(u64))
	testing.expect(t, http_clock_now(nil) == max(u64) && http_clock_revoked(nil))
}

@(test)
http_prompt_gate_is_strict :: proc(t: ^testing.T) {
	testing.expect(t, http_prompt_ok("go"))
	testing.expect(t, !http_prompt_ok(""))
	testing.expect(t, !http_prompt_ok(" \n\t"))
	testing.expect(t, !http_prompt_ok("a\x00b"))
	testing.expect(t, !http_prompt_ok("\xff\xfe"))
	big, _ := strings.repeat("a", turnprofile.MAX_PROMPT_BYTES + 1)
	defer delete(big)
	testing.expect(t, !http_prompt_ok(big))
}

// ---------------------------------------------------------------------------
// Typed host through the real coordinator, pool, store and collector
// ---------------------------------------------------------------------------

@(test)
http_empty_typed_inputs_keep_plain_behavior :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_PLAIN)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-plain-XXXXXX")
	req, kind := parse_request("run", {"--store", root, "--run-id", "61", "wf.json"})
	testing.expect(t, kind == .Ok)
	plain: Report
	pc := execute(req, hx_platform(&f), context.allocator, &plain)
	typed: Report
	req2, _ := parse_request("run", {"--store", root, "--run-id", "62", "wf.json"})
	tc := execute_with_turns(req2, hx_platform(&f), nil, {}, nil, context.allocator, &typed)
	testing.expect(t, pc == 0 && tc == 0 && hx_succeeded(&plain) && hx_succeeded(&typed))
	testing.expect(t, plain.view.used == typed.view.used)
	testing.expect(t, f.seen == 0 && f.leases == 0 && f.redeems == 0)
	// A typed collector or context with no node request confers nothing.
	usage: fr.Usage_Collector
	req3, _ := parse_request("run", {"--store", root, "--run-id", "63", "wf.json"})
	bad: Report
	bc := execute_with_turns(req3, hx_platform(&f), nil, {}, &usage, context.allocator, &bad)
	testing.expect(t, bc != 0 && bad.kind == .Error && report_code(&bad) == "denied")
	var_ctx := hx_ctx(&f)
	req4, _ := parse_request("run", {"--store", root, "--run-id", "64", "wf.json"})
	bad2: Report
	bc2 := execute_with_turns(req4, hx_platform(&f), nil, var_ctx, nil, context.allocator, &bad2)
	testing.expect(t, bc2 != 0 && bad2.kind == .Error && report_code(&bad2) == "denied")
	probe: Report
	_ = hx_status_plain(&f, root, "63", &probe)
	testing.expect(t, probe.kind == .Error)
	_ = hx_status_plain(&f, root, "64", &probe)
	testing.expect(t, probe.kind == .Error)
}

@(test)
http_admission_refusals_change_nothing :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-deny-XXXXXX")
	good := [1]fr.Turn_Request{hx_turn("ag", "openai")}

	Case :: enum {
		Offer_Count, Unknown_Node, Duplicate_Turn, Wrong_Issuer, Zero_Execution, Zero_Plan, Zero_Clock, Bad_Endpoint,
		Prompt_In_Template, No_Revoke_Probe, No_Broker, Unconsented, Not_Isolated, Zero_Generation, Zero_Handle, Unused_Node,
	}
	ids := [16]string{"71", "72", "73", "74", "75", "76", "77", "78", "79", "80", "81", "82", "83", "84", "85", "86"}
	for c, i in Case {
		turns := good
		ctx := hx_ctx(&f)
		offers := f.offers
		two: [2]fr.Turn_Request
		pair: [2]fr.Turn_Offer
		switch c {
		case .Offer_Count:
			pair[0], pair[1] = offers[0], offers[0]
			ctx.offers = pair[:]
		case .Unknown_Node:
			offers[0].node_id = "zz"
			turns[0].node_id = "zz"
			ctx.offers = offers[:]
		case .Duplicate_Turn:
			two[0], two[1] = good[0], good[0]
			pair[0], pair[1] = offers[0], offers[0]
			ctx.offers = pair[:]
		case .Wrong_Issuer: offers[0].handle.issuer = 4; ctx.offers = offers[:]
		case .Zero_Execution: ctx.execution = 0
		case .Zero_Plan: ctx.plan = 0
		case .Zero_Clock: ctx.clock_id = 0
		case .Bad_Endpoint: turns[0].request.endpoint = "https://example.invalid"
		case .Prompt_In_Template: turns[0].request.prompt = "x"
		case .No_Revoke_Probe: ctx.revoke = {}
		case .No_Broker: ctx.broker.lease = nil
		case .Unconsented: turns[0].authority.consent = false
		case .Not_Isolated: turns[0].workspace.isolated = false
		case .Zero_Generation: offers[0].handle.generation = 0; ctx.offers = offers[:]
		case .Zero_Handle: offers[0].handle.id = 0; ctx.offers = offers[:]
		case .Unused_Node:
			two[0], two[1] = good[0], hx_turn("extra", "openai")
			pair[0] = offers[0]
			pair[1] = {node_id = "extra", handle = {issuer = 3, id = 2, generation = 1}}
			ctx.offers = pair[:]
		}
		id := ids[i]
		out: Report
		code: int
		usage: fr.Usage_Collector
		if c == .Duplicate_Turn || c == .Unused_Node {
			code = hx_run(&f, root, id, two[:], ctx, &usage, &out)
		} else {
			code = hx_run(&f, root, id, turns[:], ctx, &usage, &out)
		}
		testing.expectf(t, code != 0 && out.kind == .Error && report_code(&out) == "denied", "case %v", c)
		testing.expectf(t, usage.count == 0 && !usage.failed, "case %v", c)
		probe: Report
		_ = hx_status_plain(&f, root, id, &probe)
		testing.expectf(t, probe.kind == .Error, "case %v must create no run", c)
	}
	testing.expect(t, f.seen == 0 && f.leases == 0 && f.settles == 0 && f.redeems == 0)

	// A plan with no agent node takes no typed input.
	nograntfix: Hx
	hx_init(&nograntfix, HX_PLAIN)
	plain_out: Report
	plain_code := hx_run(&nograntfix, root, "90", good[:], hx_ctx(&nograntfix), nil, &plain_out)
	testing.expect(t, plain_code != 0 && report_code(&plain_out) == "denied")
	// Typed input never mixes with a legacy grant.
	mixed, _ := parse_request("run", {"--store", root, "--run-id", "91", "wf.json"})
	mixed.has_grant = true
	mixed.grant = fr.Grant{executable = "/bin/claude", working_dir = "/tmp", home = "/tmp"}
	mixed_out: Report
	mixed_code := execute_with_turns(mixed, hx_platform(&f), good[:], hx_ctx(&f), nil, context.allocator, &mixed_out)
	testing.expect(t, mixed_code != 0 && mixed_out.kind == .Error)
	mixed_probe: Report
	_ = hx_status_plain(&f, root, "91", &mixed_probe)
	testing.expect(t, mixed_probe.kind == .Error)
}

@(test)
http_shipping_transport_fails_closed_without_redemption :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	// No synthetic settlement: the real httpgrant.dispatch refuses the public
	// transport, because it is not ready. The observer only reads the identity.
	fr.turn_test_settle_set(nil, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-ship-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	_ = hx_run(&f, root, "101", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, f.seen == 1)
	testing.expect(t, f.redeems == 0 && f.settles == 0)
	testing.expect(t, usage.count == 0 && !usage.failed)
	testing.expect(t, !hx_succeeded(&out))
	if r, has := hx_agent_receipt(&out); has {
		testing.expect(t, r.disposition != .Success)
	}
}

@(test)
http_activated_synthetic_grant_runs_once_and_collects_once :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-live-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	code := hx_run(&f, root, "111", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, code == 0 && hx_succeeded(&out))
	testing.expect(t, f.seen == 1 && f.settles == 1 && f.redeems == 0)
	// The checked identity: actual run, plan, epoch, execution, one based step
	// and node, ticket serial, and distinct store counters.
	id := f.id
	testing.expect(t, id.run == 111 && id.plan == 11 && id.owner_epoch == 5 && id.execution == 21)
	testing.expect(t, id.step == 2 && id.node == 2 && id.serial == 2 && id.execution_index == 2)
	testing.expect(t, id.slot_generation == 2 && id.attempt_ordinal >= 1 && id.dispatch_revision > 1)
	r, has := hx_agent_receipt(&out)
	testing.expect(t, has && r.disposition == .Success && r.attempt == id.attempt_ordinal)
	testing.expect(t, id.dispatch_revision < r.revision)
	// One collector row, for the agent ticket only.
	testing.expect(t, usage.count == 1 && !usage.failed)
	testing.expect(t, !usage.rows[0].valid && usage.rows[1].valid)
	row := usage.rows[1]
	testing.expect(t, row.route == .Http_Turn && row.ticket.serial == 2 && row.usage.input_tokens == 5 && row.usage.total_tokens == 12)

	// Reopen with the same inputs reads the committed result once, sends nothing
	// and reconstructs no usage.
	again: fr.Usage_Collector
	view: Report
	rc := hx_verb(&f, "status", root, "111", turns[:], hx_ctx(&f), &again, &view)
	testing.expect(t, rc == 0 && hx_succeeded(&view) && again.count == 0)
	view2: Report
	rc2 := hx_verb(&f, "resume", root, "111", turns[:], hx_ctx(&f), &again, &view2)
	testing.expect(t, rc2 == 0 && hx_succeeded(&view2) && again.count == 0)
	plain: Report
	pc := hx_status_plain(&f, root, "111", &plain)
	testing.expect(t, pc == 0 && hx_succeeded(&plain))
	testing.expect(t, f.seen == 1 && f.settles == 1 && f.leases >= 1)

	// A second run of the same id is stale and never a second attempt.
	second: Report
	usage2: fr.Usage_Collector
	sc := hx_run(&f, root, "111", turns[:], hx_ctx(&f), &usage2, &second)
	testing.expect(t, sc != 0 && second.kind == .Error)
	testing.expect(t, f.seen == 1 && f.settles == 1 && usage2.count == 0)
}

@(test)
http_reopen_fails_closed_on_any_changed_input :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-reopen-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	out: Report
	testing.expect(t, hx_run(&f, root, "121", turns[:], hx_ctx(&f), nil, &out) == 0 && hx_succeeded(&out))
	seen, settles := f.seen, f.settles

	for verb in ([?]string{"status", "resume"}) {
		changed := turns
		changed[0].launcher.ceilings.events += 1
		hx_expect_denied(t, &f, root, verb, changed[:], hx_ctx(&f), "changed ceiling")
		changed = turns
		changed[0].limits.deadline_ms += 1
		hx_expect_denied(t, &f, root, verb, changed[:], hx_ctx(&f), "changed request limit")
		other := [1]fr.Turn_Request{hx_turn("ag", "anthropic")}
		hx_expect_denied(t, &f, root, verb, other[:], hx_ctx(&f), "changed endpoint")
		// The context borrows f.offers, so the change is visible through it.
		moved := hx_ctx(&f)
		f.offers[0].handle.generation = 2
		hx_expect_denied(t, &f, root, verb, turns[:], moved, "changed handle generation")
		f.offers[0].handle.generation = 1
		moved = hx_ctx(&f)
		moved.clock_id += 1
		hx_expect_denied(t, &f, root, verb, turns[:], moved, "changed clock")
		moved = hx_ctx(&f)
		moved.execution += 1
		hx_expect_denied(t, &f, root, verb, turns[:], moved, "changed execution")
		moved = hx_ctx(&f)
		moved.broker.issuer += 1
		hx_expect_denied(t, &f, root, verb, turns[:], moved, "changed issuer")
		moved = hx_ctx(&f)
		moved.plan += 1
		hx_expect_denied(t, &f, root, verb, turns[:], moved, "changed plan")
	}
	testing.expect(t, f.seen == seen && f.settles == settles)
	// Nothing was repaired or appended: the plain status is unchanged.
	after: Report
	testing.expect(t, hx_status_plain(&f, root, "121", &after) == 0 && hx_succeeded(&after) && after.view.revision == out.view.revision)
}

@(test)
http_stale_broker_attestation_never_reaches_settlement :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	f.skew = true
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-stale-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	_ = hx_run(&f, root, "131", turns[:], hx_ctx(&f), &usage, &out)
	// The broker attests another revision: issue is refused, nothing settles,
	// nothing is collected and the attempt is never retried.
	testing.expect(t, f.seen == 1 && f.settles == 0 && f.redeems == 0)
	testing.expect(t, usage.count == 0 && !hx_succeeded(&out))
}

@(test)
http_lost_clock_refuses_before_issue :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-clock-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	// A zero admission clock is refused before any durable state exists.
	f.now = 0
	usage: fr.Usage_Collector
	out: Report
	code := hx_run(&f, root, "141", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, code != 0 && out.kind == .Error)
	probe: Report
	_ = hx_status_plain(&f, root, "141", &probe)
	testing.expect(t, probe.kind == .Error)
	// A clock that cannot be read is refused the same way.
	f.now, f.now_ok = 1000, false
	out2: Report
	code2 := hx_run(&f, root, "142", turns[:], hx_ctx(&f), &usage, &out2)
	testing.expect(t, code2 != 0 && out2.kind == .Error)
	testing.expect(t, f.seen == 0 && f.settles == 0 && f.redeems == 0 && usage.count == 0)
}

@(test)
http_every_profile_runs_once_and_collects_once :: proc(t: ^testing.T) {
	for vendor in ([?]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}) {
		f: Hx
		hx_init(&f, HX_SOURCE)
		f.vendor = vendor
		fr.turn_test_settle_set(hx_settle, &f, hx_observe)
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &tmpl, "/rh-http-prov-XXXXXX")
		turns := [1]fr.Turn_Request{hx_turn("ag", vendor)}
		usage: fr.Usage_Collector
		out: Report
		code := hx_run(&f, root, "151", turns[:], hx_ctx(&f), &usage, &out)
		fr.turn_test_settle_set(nil, nil)
		testing.expectf(t, code == 0 && hx_succeeded(&out), "%s must complete", vendor)
		testing.expectf(t, f.seen == 1 && f.settles == 1 && f.redeems == 0 && usage.count == 1, "%s runs and collects once", vendor)
		// A nil collector never changes the committed run.
		tmpl2: [posix.PATH_MAX + 1]u8
		root2 := fixture_store(t, &tmpl2, "/rh-http-prov-XXXXXX")
		g: Hx
		hx_init(&g, HX_SOURCE)
		g.vendor = vendor
		fr.turn_test_settle_set(hx_settle, &g, hx_observe)
		out2: Report
		code2 := hx_run(&g, root2, "152", turns[:], hx_ctx(&g), nil, &out2)
		fr.turn_test_settle_set(nil, nil)
		testing.expectf(t, code2 == 0 && hx_succeeded(&out2) && g.settles == 1, "%s without collector", vendor)
	}
}

@(test)
http_mismatched_lease_is_refused_before_dispatch :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-pre-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	f.vendor = "anthropic" // the broker attests another provider than the request
	code := hx_run(&f, root, "161", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, code != 0 && out.kind == .Error && report_code(&out) == "denied")
	testing.expect(t, f.seen == 0 && f.settles == 0 && f.redeems == 0 && usage.count == 0)
}

@(test)
http_typed_cancel_of_foreign_manifest_is_denied :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-cancel-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	out: Report
	testing.expect(t, hx_run(&f, root, "121", turns[:], hx_ctx(&f), nil, &out) == 0 && hx_succeeded(&out))
	other := [1]fr.Turn_Request{hx_turn("ag", "gemini")}
	hx_expect_denied(t, &f, root, "cancel", other[:], hx_ctx(&f), "foreign manifest cancel")
}

// The run budget is a relative duration. A host clock far above its numeric
// value still admits a run.
@(test)
http_large_monotonic_clock_is_not_compared_to_budget :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	f.now = 5_000_000
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-clk-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	code := hx_run(&f, root, "171", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, code == 0 && hx_succeeded(&out))
	testing.expect(t, f.seen == 1 && f.settles == 1 && usage.count == 1)
}

// A lease ending at the sampled time is refused before Dispatch.
@(test)
http_expired_lease_equality_is_refused_before_dispatch :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	f.lease_end = f.now
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-exp-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	code := hx_run(&f, root, "172", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, code != 0 && out.kind == .Error)
	testing.expect(t, f.seen == 0 && f.settles == 0 && f.redeems == 0 && usage.count == 0)
}

// A lost clock at admission mints nothing.
@(test)
http_lost_clock_at_admission_is_refused :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	f.now_ok = false
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-lost-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	code := hx_run(&f, root, "173", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, code != 0 && out.kind == .Error)
	testing.expect(t, f.seen == 0 && f.settles == 0 && f.redeems == 0 && usage.count == 0)
}

// A charged attempt without conclusive success: no collector row, no success
// and no retry on a later resume.
@(test)
http_failed_synthetic_settlement_collects_nothing_and_never_retries :: proc(t: ^testing.T) {
	f: Hx
	hx_init(&f, HX_SOURCE)
	f.fail_settle = true
	fr.turn_test_settle_set(hx_settle, &f, hx_observe)
	defer fr.turn_test_settle_set(nil, nil)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-fail-XXXXXX")
	turns := [1]fr.Turn_Request{hx_turn("ag", "openai")}
	usage: fr.Usage_Collector
	out: Report
	code := hx_run(&f, root, "174", turns[:], hx_ctx(&f), &usage, &out)
	testing.expect(t, !(code == 0 && hx_succeeded(&out)))
	testing.expect(t, usage.count == 0 && !usage.failed)
	testing.expect(t, f.settles == 1 && f.seen == 1 && f.redeems == 0)
	out2: Report
	_ = hx_verb(&f, "resume", root, "174", turns[:], hx_ctx(&f), &usage, &out2)
	testing.expect(t, f.settles == 1 && f.seen == 1 && usage.count == 0)
}

// Commands have no typed route: a mixed plan is refused before any durable change.
@(test)
http_typed_entry_refuses_a_command_grant :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"hx","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cmd","kind":"command","command":{"argv":["/bin/true"],"output":"status"}}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"work","nodeId":"ag"},{"id":"after","nodeId":"cmd"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}},{"fromStepId":"work","target":{"kind":"local","toStepId":"after"}}]}`
	f: Hx
	hx_init(&f, source)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-command-XXXXXX")
	req, kind := parse_request("run", {"--store", root, "--run-id", "63", "--commands", "/tmp", "--authorize-launch", "wf.json"})
	testing.expect(t, kind == .Ok && req.commands)
	turns := []fr.Turn_Request{hx_turn("ag", f.vendor)}
	out: Report
	rc := execute_with_turns(req, hx_platform(&f), turns, hx_ctx(&f), nil, context.allocator, &out)
	testing.expectf(t, rc == 1 && report_code(&out) == "denied", "rc=%d code=%s", rc, report_code(&out))
	testing.expect(t, f.leases == 0 && f.settles == 0 && f.redeems == 0)
	status: Report
	code := hx_status_plain(&f, root, "63", &status)
	testing.expectf(t, code == 1 && report_code(&status) == "missing_read", "rc=%d code=%s", code, report_code(&status))
}

// Data and sleep steps have no typed route either.
@(test)
http_typed_entry_refuses_a_data_step :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"hx","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"dat","kind":"data","data":{"op":"noko/json-compose","config":{"payload":{}}}}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"work","nodeId":"ag"},{"id":"after","nodeId":"dat"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}},{"fromStepId":"work","target":{"kind":"local","toStepId":"after"}}]}`
	f: Hx
	hx_init(&f, source)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-data-XXXXXX")
	req, kind := parse_request("run", {"--store", root, "--run-id", "64", "wf.json"})
	testing.expect(t, kind == .Ok)
	turns := []fr.Turn_Request{hx_turn("ag", f.vendor)}
	out: Report
	rc := execute_with_turns(req, hx_platform(&f), turns, hx_ctx(&f), nil, context.allocator, &out)
	testing.expectf(t, rc == 1 && report_code(&out) == "unsupported", "rc=%d code=%s", rc, report_code(&out))
	testing.expect(t, f.leases == 0 && f.settles == 0 && f.redeems == 0)
	status: Report
	code := hx_status_plain(&f, root, "64", &status)
	testing.expectf(t, code == 1 && report_code(&status) == "missing_read", "rc=%d code=%s", code, report_code(&status))
}

// A typed caller cannot run a records step, even with a state grant.
@(test)
http_typed_entry_refuses_a_state_grant :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"hx","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"rec","kind":"records","records":{"op":"noko/kv-get","config":{"key":"k"}}}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"work","nodeId":"ag"},{"id":"after","nodeId":"rec"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}},{"fromStepId":"work","target":{"kind":"local","toStepId":"after"}}]}`
	f: Hx
	hx_init(&f, source)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-http-state-XXXXXX")
	req, kind := parse_request("run", {"--store", root, "--run-id", "65", "--state", "/tmp", "wf.json"})
	testing.expect(t, kind == .Ok && req.state)
	turns := []fr.Turn_Request{hx_turn("ag", f.vendor)}
	out: Report
	rc := execute_with_turns(req, hx_platform(&f), turns, hx_ctx(&f), nil, context.allocator, &out)
	testing.expectf(t, rc == 1 && report_code(&out) == "denied", "rc=%d code=%s", rc, report_code(&out))
	testing.expect(t, f.leases == 0 && f.settles == 0 && f.redeems == 0)
	status: Report
	code := hx_status_plain(&f, root, "65", &status)
	testing.expectf(t, code == 1 && report_code(&status) == "missing_read", "rc=%d code=%s", code, report_code(&status))
}
