#+test
#+build darwin
package main

import "core:crypto/ed25519"
import "core:mem"
import "core:strings"
import "core:testing"
import rs "../../runtimesession"
import wb "../../workboard"
import workcli "../../workcli"
import wcn "../../workcontrol"
import wp "../../workplan"
import gql "../../../vendor/odin-graphql/graphql"

WC_ROOT :: "/CANARY-ROOT-SENTINEL/store"
WC_OP :: "noko.work.accept"

// Synthetic owner. It counts entries at the typed boundary and never opens a
// store. The result is what a confirmed signed apply would report.
Fake_Work :: struct {
	calls:  int,
	status: workcli.Signed_Status,
	result: workcli.Signed_Result,
	root:   string,
	op:     wp.Operation,
	task:   wb.Task_ID,
	seen:   wb.Digest,
}

fake_work_run :: proc(ctx: rawptr, root: string, sc: workcli.Signed_Scope, req: wp.Handover_Req, out: ^workcli.Signed_Result) -> workcli.Signed_Status {
	f := cast(^Fake_Work)ctx
	f.calls += 1
	f.root, f.op, f.task = root, sc.op, sc.task
	signed := req.signed
	f.seen = wb.entry_id(&signed, req.sig)
	if f.status == .Confirmed { out^ = f.result }
	return f.status
}

// A scripted monotonic clock. Reads past the script repeat the last value. A
// failing read is marked by fail_at.
Fake_Clock :: struct {
	values:  []u64,
	reads:   int,
	fail_at: int,
}

fake_clock_read :: proc(ctx: rawptr) -> (u64, bool) {
	c := cast(^Fake_Clock)ctx
	i := c.reads
	c.reads += 1
	if c.fail_at > 0 && c.reads == c.fail_at { return 0, false }
	if len(c.values) == 0 { return 0, true }
	return c.values[min(i, len(c.values) - 1)], true
}

// One fixture signer and one request of a given action, signed offline.
WC_Signed :: struct {
	rhex:  string,
	shex:  string,
	entry: wb.Digest,
	key:   wb.Key,
}

@(private = "file")
wc_hex :: proc(data: []u8) -> string {
	digits := "0123456789abcdef"
	out := make([]u8, 2 * len(data), context.temp_allocator)
	for c, i in data {
		out[2 * i] = digits[c >> 4]
		out[2 * i + 1] = digits[c & 0xf]
	}
	return string(out)
}

@(private = "file")
wc_signed :: proc(seed: u8, topic_text: string, task: wb.Task_ID, version, revision: u64, action := wb.Action.Accept, generation := u64(1)) -> WC_Signed {
	priv: ed25519.Private_Key
	raw: [32]u8
	for i in 0 ..< 32 { raw[i] = seed + u8(i) }
	_ = ed25519.private_key_set_bytes(&priv, raw[:])
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &priv)
	out: WC_Signed
	ed25519.public_key_bytes(&pub, out.key[:])
	tp, _ := wb.topic_make(topic_text)
	req := wb.Request {
		action     = action,
		topic      = tp,
		task       = task,
		actor      = out.key,
		nonce      = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
		device     = 11,
		inode      = 22,
		version    = version,
		revision   = revision,
		generation = generation,
		attempt    = 1,
		payload    = nil,
		finding    = "",
	}
	canon := wb.request_canonical(&req, context.temp_allocator)
	sig: wb.Signature
	ed25519.sign(&priv, canon, sig[:])
	out.rhex = wc_hex(canon)
	out.shex = wc_hex(sig[:])
	out.entry = wb.entry_id(&req, sig)
	return out
}

Work_Rig :: struct {
	fake:   Fake_Work,
	clock:  Fake_Clock,
	server: Work_Control_Server,
	signed: WC_Signed,
	ticks:  [4]u64,
}

WC_SECOND :: u64(1_000_000_000)

// A server driven to the point where the transport authenticated one request.
// The grant lives ten seconds. The clock reads one second at every check.
@(private = "file")
wc_rig :: proc(t: ^testing.T, rig: ^Work_Rig, action := wb.Action.Accept, identified := true) {
	rig.signed = wc_signed(7, "topic:demo", 2, 5, 3, action)
	rig.fake = Fake_Work {
		status = .Confirmed,
		result = {version = 6, revision = 4, generation = 1, attempt = 1, phase = .Accepted, entry = rig.signed.entry},
	}
	rig.ticks = {WC_SECOND, WC_SECOND, WC_SECOND, WC_SECOND}
	rig.clock = Fake_Clock{values = rig.ticks[:]}
	tp, _ := wb.topic_make("topic:demo")
	op, _ := wp.action_operation(action)
	sc := workcli.Signed_Scope {
		op = op, topic = tp, task = 2, caller = rig.signed.key, version = 5, revision = 3, entry = rig.signed.entry,
	}
	text := strings.concatenate({"noko.work.", wp.op_name(op)}, context.temp_allocator)
	testing.expect(t, work_control_server_init(&rig.server, WC_ROOT, sc, text, "5", "3", 10 * WC_SECOND, fake_work_run, &rig.fake, fake_clock_read, &rig.clock))
	testing.expect(t, work_control_server_mount_ok(&rig.server))
	testing.expect(t, rs.rs_prepare(&rig.server.session, true) && rs.rs_bind(&rig.server.session, true))
	testing.expect(t, rs.rs_begin(&rig.server.session))
	if identified { testing.expect(t, rs.rs_identify(&rig.server.session, true)) }
}

@(private = "file")
wc_body :: proc(rig: ^Work_Rig, operation := "", expected := "5", revision := "3", request := "", signature := "") -> []byte {
	op := operation if len(operation) > 0 else rig.server.operation
	rq := request if len(request) > 0 else rig.signed.rhex
	sg := signature if len(signature) > 0 else rig.signed.shex
	text := strings.concatenate(
		{`{"query":"`, WORK_CONTROL_DOCUMENT, `","variables":{"operation":"`, op, `","expected":"`, expected, `","revision":"`, revision, `","request":"`, rq, `","signature":"`, sg, `"}}`},
		context.temp_allocator,
	)
	return transmute([]byte)text
}

@(private = "file")
wc_run :: proc(rig: ^Work_Rig, body: []byte, allocator := context.allocator) -> (text: string, outcome: gql.Outcome) {
	response, err := work_control_server_execute_proc(rawptr(&rig.server), work_control_principal(&rig.server), body, work_control_limits(), allocator)
	defer gql.destroy_response(&response, allocator)
	if err != .None || response.body == nil { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

@(private = "file")
wc_pad :: proc(text: string, width: int) -> string {
	return strings.concatenate({`"`, text, `"`, strings.repeat(" ", width - len(text), context.temp_allocator)}, context.temp_allocator)
}

// The success envelope of the design, in selection order.
@(private = "file")
wc_expected :: proc(version, revision, generation, attempt: string, phase: string, entry: wb.Digest) -> string {
	e := wb.Digest(entry)
	return strings.concatenate(
		{
			`{"data":{"workHandover":{"storeVersion":`, wc_pad(version, 20), `,"revision":`, wc_pad(revision, 20),
			`,"generation":`, wc_pad(generation, 20), `,"attempt":`, wc_pad(attempt, 20), `,"phase":`, wc_pad(phase, 8),
			`,"entry":"`, wc_hex(e[:]), `"}}}`,
		},
		context.temp_allocator,
	)
}

@(private = "file")
wc_failure_ok :: proc(t: ^testing.T, text: string, outcome: gql.Outcome, rig: ^Work_Rig) {
	testing.expect_value(t, outcome, gql.Outcome.Failed)
	testing.expect(t, strings.has_prefix(text, `{"data":null,"errors":[`), text)
	testing.expect(t, strings.contains(text, "RESOLVER"), text)
	// The fixed error carries no request, proof, store or key bytes.
	testing.expect(t, !strings.contains(text, rig.signed.rhex[:32]) && !strings.contains(text, rig.signed.shex[:32]))
	testing.expect(t, !strings.contains(text, "CANARY") && !strings.contains(text, wc_hex(rig.signed.entry[:])[:16]))
}

@(test)
work_control_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	key := strings.repeat("ab", 32, context.temp_allocator)
	entry := strings.repeat("cd", 32, context.temp_allocator)
	good := []string {
		"--store", WC_ROOT, "--topic", "topic:demo", "--write-once", "--profile", "local", "--target", "local", "--operation", WC_OP,
		"--write", "--task", "2", "--caller", key, "--expected", "5", "--if-revision", "3", "--entry", entry, "--ttl", "10",
	}
	opts, help, ok := work_control_parse(good)
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.sc.op, wp.Operation.Accept)
	testing.expect_value(t, opts.sc.task, wb.Task_ID(2))
	testing.expect_value(t, opts.sc.version, u64(5))
	testing.expect_value(t, opts.sc.revision, u64(3))
	testing.expect_value(t, opts.ttl_ns, 10 * WC_SECOND)
	testing.expect_value(t, opts.operation, WC_OP)
	for action in ([]string{"assign", "deliver", "reject", "retry", "supersede", "accept", "reopen"}) {
		tail := make([]string, len(good), context.temp_allocator)
		copy(tail, good)
		tail[10] = strings.concatenate({"noko.work.", action}, context.temp_allocator)
		_, _, accepted := work_control_parse(tail)
		testing.expect(t, accepted, action)
	}
	_, help2, ok2 := work_control_parse({"--write-once", "--help"})
	testing.expect(t, ok2 && help2)
	// Every single replaced operand and every single dropped or added token is refused.
	mutations := []struct {
		at:   int,
		text: string,
	} {
		{0, "--root"}, {1, "relative"}, {1, "/a/../b"}, {2, "--topics"}, {3, "demo"}, {3, "topic:Demo"}, {4, "--once"}, {5, "--target"},
		{6, "remote"}, {7, "--profile"}, {8, "Local"}, {9, "--op"}, {10, "noko.work.register"}, {10, "noko.work.request"},
		{10, "noko.work.takeover"}, {10, "noko.work.handover-show"}, {10, "noko.work.ACCEPT"}, {10, "work.accept"}, {10, "noko.work."},
		{11, "--writes"}, {12, "--tasks"}, {13, "0"}, {13, "02"}, {13, "-2"}, {13, "18446744073709551615"}, {13, "2x"},
		{14, "--caller-key"}, {15, "ab"}, {15, "AB"}, {16, "--version"}, {17, "0"}, {17, "05"}, {17, "18446744073709551615"},
		{17, "18446744073709551616"}, {18, "--revision"}, {19, "0"}, {19, "+3"}, {19, "18446744073709551615"}, {20, "--entries"},
		{21, "cd"}, {21, "00000000000000000000000000000000000000000000000000000000000000000"}, {22, "--expires"}, {23, "0"}, {23, "61"},
		{23, "010"}, {23, "-1"}, {23, "1.5"}, {23, ""},
	}
	for m in mutations {
		tail := make([]string, len(good), context.temp_allocator)
		copy(tail, good)
		tail[m.at] = m.text
		_, _, accepted := work_control_parse(tail)
		testing.expect(t, !accepted, m.text)
	}
	zero_entry := make([]string, len(good), context.temp_allocator)
	copy(zero_entry, good)
	zero_entry[21] = strings.repeat("00", 32, context.temp_allocator)
	_, _, accepted := work_control_parse(zero_entry)
	testing.expect(t, !accepted, "zero entry")
	testing.expect(t, work_control_parse_refuses(good[:23]), "short")
	extra := make([]string, len(good) + 1, context.temp_allocator)
	copy(extra, good)
	extra[len(good)] = "--write-once"
	testing.expect(t, work_control_parse_refuses(extra), "repeat")
	for tail in ([][]string{{}, {"--help"}, {"--write-once"}, {"--write-once", "--help", "x"}, {"--help", "--write-once"}, {"--once", "--write-once", "--help"}}) {
		testing.expect(t, work_control_parse_refuses(tail), "stub")
	}
	// Mixed modes of the read host never parse as a write.
	_, _, mixed := work_control_parse({"--store", WC_ROOT, "--topic", "topic:demo", "--once", "--write-once"})
	testing.expect(t, !mixed)
	// The read host keeps refusing the write token.
	_, _, read_ok := work_serve_parse(good)
	testing.expect(t, !read_ok)
}

@(private = "file")
work_control_parse_refuses :: proc(tail: []string) -> bool {
	_, help, ok := work_control_parse(tail)
	return !ok && !help
}

@(test)
work_control_help_documents_the_fixed_document_and_the_exclusions :: proc(t: ^testing.T) {
	help := WORK_CONTROL_HELP
	// The document is wrapped in the help text and is the fixed one without line breaks.
	flat, _ := strings.replace_all(help, "\n", "", context.temp_allocator)
	testing.expect(t, strings.contains(flat, WORK_CONTROL_DOCUMENT))
	testing.expect(t, strings.has_prefix(help, WORK_CONTROL_USAGE[:len(WORK_CONTROL_USAGE) - 1]))
	testing.expect(t, strings.contains(help, "Legacy request, answer, takeover, lease, cancellation and export"))
	testing.expect(t, strings.contains(help, "Nothing signs\nfor you."))
	// The read help bytes are untouched.
	testing.expect(t, strings.has_prefix(WORK_SERVE_HELP, "usage: noko work serve --store ROOT --topic TOPIC --once\n"))
}

@(test)
work_control_success_fills_every_slot :: proc(t: ^testing.T) {
	rig: Work_Rig
	wc_rig(t, &rig)
	text, outcome := wc_run(&rig, wc_body(&rig))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, wc_expected("6", "4", "1", "1", "accepted", rig.signed.entry))
	testing.expect_value(t, rig.fake.calls, 1)
	testing.expect_value(t, rig.fake.root, WC_ROOT)
	testing.expect_value(t, rig.fake.op, wp.Operation.Accept)
	testing.expect_value(t, rig.fake.task, wb.Task_ID(2))
	testing.expect_value(t, rig.fake.seen, rig.signed.entry)
	testing.expect_value(t, rig.server.dispatches, 1)
	testing.expect_value(t, rig.server.applies, 1)
	testing.expect_value(t, rig.server.settlements, 1)
	testing.expect(t, wcn.wc_invariant(&rig.server.grant))
	testing.expect_value(t, rig.server.grant.replies, u8(1))
	testing.expect_value(t, rig.server.session.read, rs.Read_State.Succeeded)
	testing.expect(t, rig.server.request_hex == nil && rig.server.signature_hex == nil, "captured proof is released")
}

@(test)
work_control_every_action_confirms_its_own_phase :: proc(t: ^testing.T) {
	phases := [?]struct {
		action: wb.Action,
		phase:  wb.Phase,
		text:   string,
	}{{.Assign, .Active, "active"}, {.Deliver, .Pending, "pending"}, {.Reject, .Returned, "returned"}, {.Retry, .Active, "active"}, {.Supersede, .Active, "active"}, {.Accept, .Accepted, "accepted"}, {.Reopen, .Active, "active"}}
	for p in phases {
		rig: Work_Rig
		wc_rig(t, &rig, p.action)
		rig.fake.result.phase = p.phase
		text, outcome := wc_run(&rig, wc_body(&rig))
		testing.expect_value(t, outcome, gql.Outcome.Data)
		testing.expect_value(t, text, wc_expected("6", "4", "1", "1", p.text, rig.signed.entry))
		testing.expect_value(t, rig.fake.calls, 1)
	}
}

// Every refused document reaches no owner, no dispatch and no store.
@(test)
work_control_refused_documents_perform_no_dispatch :: proc(t: ^testing.T) {
	rig: Work_Rig
	wc_rig(t, &rig)
	rq, sg := rig.signed.rhex, rig.signed.shex
	vars := strings.concatenate({`"variables":{"operation":"`, WC_OP, `","expected":"5","revision":"3","request":"`, rq, `","signature":"`, sg, `"}`}, context.temp_allocator)
	doc := WORK_CONTROL_DOCUMENT
	alias, _ := strings.replace(doc, "workHandover(", "x:workHandover(", 1, context.temp_allocator)
	duplicate, _ := strings.replace(doc, "{storeVersion", "{storeVersion storeVersion", 1, context.temp_allocator)
	narrower, _ := strings.replace(doc, " attempt phase entry", "", 1, context.temp_allocator)
	directive, _ := strings.replace(doc, "{storeVersion", "@include(if:true){storeVersion", 1, context.temp_allocator)
	fragment := strings.concatenate({`mutation Work(`, `$operation:String!,$expected:String!,$revision:String!,$request:String!,$signature:String!){...F} fragment F on Mutation{workHandover(operation:$operation,expected:$expected,revision:$revision,request:$request,signature:$signature){storeVersion revision generation attempt phase entry}}`}, context.temp_allocator)
	defaulted, _ := strings.replace(doc, "$expected:String!", `$expected:String!=\"5\"`, 1, context.temp_allocator)
	extra_arg, _ := strings.replace(doc, "signature:$signature)", "signature:$signature,path:$operation)", 1, context.temp_allocator)
	second, _ := strings.replace(doc, "{workHandover", "{a:__typename workHandover", 1, context.temp_allocator)
	bodies := []string {
		strings.concatenate({`{"query":"`, alias, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, duplicate, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, narrower, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, directive, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, fragment, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, defaulted, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, extra_arg, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, second, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, ` `, `",`, vars, `}`}, context.temp_allocator),
		// A query is never served, not even the placeholder.
		`{"query":"{ workUnavailable }"}`,
		`{"query":"query { workHandover }"}`,
		// Duplicate keys at both levels, including an escaped spelling.
		strings.concatenate({`{"query":"`, doc, `","query":"`, doc, `",`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, `",`, vars, `,`, vars, `}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, `","variables":{"operation":"`, WC_OP, `","operation":"x","expected":"5","revision":"3","request":"`, rq, `","signature":"`, sg, `"}}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, `",`, vars, `,"operationName":"Work"}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, `",`, vars, `,"extensions":{}}`}, context.temp_allocator),
		// An extra or wrong typed variable.
		strings.concatenate({`{"query":"`, doc, `","variables":{"operation":"`, WC_OP, `","expected":"5","revision":"3","request":"`, rq, `","signature":"`, sg, `","path":"/x"}}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, `","variables":{"operation":"`, WC_OP, `","expected":5,"revision":"3","request":"`, rq, `","signature":"`, sg, `"}}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, `","variables":{"operation":"`, WC_OP, `","expected":"5","revision":"3","request":"`, rq, `"}}`}, context.temp_allocator),
		strings.concatenate({`{"query":"`, doc, `"}`}, context.temp_allocator),
		`not json`,
		`{}`,
		`[]`,
	}
	for body in bodies {
		text, outcome := wc_run(&rig, transmute([]byte)body)
		testing.expect(t, outcome != .Data, body)
		testing.expect(t, !strings.contains(text, "storeVersion\":\"") && !strings.contains(text, "CANARY"), text)
		testing.expect_value(t, rig.fake.calls, 0)
		testing.expect_value(t, rig.server.dispatches, 0)
		testing.expect_value(t, rig.server.applies, 0)
		testing.expect(t, rig.server.request_hex == nil && rig.server.signature_hex == nil)
	}
	// Launch bindings of the variables.
	for variant in ([]struct {
		op, expected, revision: string,
	}{{"noko.work.deliver", "5", "3"}, {"noko.work.accept ", "5", "3"}, {WC_OP, "6", "3"}, {WC_OP, "05", "3"}, {WC_OP, "5", "4"}, {WC_OP, "5", "03"}, {WC_OP, "", "3"}}) {
		// Each variant gets a fresh generation, so a refusal never comes from an
		// earlier latched denial.
		fresh: Work_Rig
		wc_rig(t, &fresh)
		text, outcome := wc_run(&fresh, wc_body(&fresh, variant.op, variant.expected, variant.revision))
		testing.expect(t, outcome != .Data, text)
		testing.expect(t, strings.has_prefix(text, `{"data":null,"errors":[`), text)
		testing.expect_value(t, fresh.server.probe_calls, 0)
		testing.expect_value(t, fresh.fake.calls, 0)
		testing.expect_value(t, fresh.server.dispatches, 0)
	}
	// Oversized body, odd and oversized request hex and a short signature.
	huge := strings.repeat("ab", 20000, context.temp_allocator)
	for shape in 0 ..< 4 {
		fresh: Work_Rig
		wc_rig(t, &fresh)
		body: []byte
		switch shape {
		case 0: body = wc_body(&fresh, request = huge)
		case 1: body = wc_body(&fresh, request = rq[:len(rq) - 1])
		case 2: body = wc_body(&fresh, signature = sg[:127])
		case 3: body = wc_body(&fresh, signature = strings.concatenate({sg, "ab"}, context.temp_allocator))
		}
		text, outcome := wc_run(&fresh, body)
		testing.expect(t, outcome != .Data, text)
		// The oversized body is refused by a limit, before the data envelope exists.
		if shape != 0 {testing.expect(t, strings.has_prefix(text, `{"data":null,"errors":[`), text)}
		testing.expect_value(t, fresh.fake.calls, 0)
		testing.expect_value(t, fresh.server.dispatches, 0)
		testing.expect_value(t, fresh.server.applies, 0)
		testing.expect(t, fresh.server.request_hex == nil && fresh.server.signature_hex == nil)
	}
}

// Static proof failures spend the attempt and open nothing.
@(test)
work_control_proof_and_scope_mismatches_never_reach_the_owner :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:    string,
		seed:    u8,
		topic:   string,
		task:    wb.Task_ID,
		version: u64,
		rev:     u64,
		action:  wb.Action,
	} {
		{"other signer", 9, "topic:demo", 2, 5, 3, .Accept},
		{"other topic", 7, "topic:other", 2, 5, 3, .Accept},
		{"other task", 7, "topic:demo", 3, 5, 3, .Accept},
		{"stale version", 7, "topic:demo", 2, 4, 3, .Accept},
		{"newer version", 7, "topic:demo", 2, 6, 3, .Accept},
		{"stale revision", 7, "topic:demo", 2, 5, 2, .Accept},
		{"other action", 7, "topic:demo", 2, 5, 3, .Reopen},
		// A different valid proof for the same scope has another entry ID.
		{"alternate proof", 7, "topic:demo", 2, 5, 3, .Accept},
	}
	for c in cases {
		rig: Work_Rig
		wc_rig(t, &rig)
		// The alternate proof signs the exact scope again with another generation.
		// Its signature is valid and its entry ID differs from the launch entry.
		generation := u64(2) if c.name == "alternate proof" else u64(1)
		other := wc_signed(c.seed, c.topic, c.task, c.version, c.rev, c.action, generation)
		body := wc_body(&rig, request = other.rhex, signature = other.shex)
		text, outcome := wc_run(&rig, body)
		testing.expect(t, outcome == .Failed || outcome == .Rejected, c.name)
		testing.expect(t, !strings.contains(text, "storeVersion\":\""), c.name)
		testing.expect_value(t, rig.fake.calls, 0)
		testing.expect_value(t, rig.server.dispatches, 0)
		testing.expect_value(t, rig.server.applies, 0)
		testing.expect(t, wcn.wc_invariant(&rig.server.grant))
	}
	// An altered signature of the exact request.
	rig: Work_Rig
	wc_rig(t, &rig)
	flipped := strings.clone(rig.signed.shex, context.temp_allocator)
	flipped_bytes := transmute([]u8)flipped
	flipped_bytes[0] = 'b' if flipped_bytes[0] == 'a' else 'a'
	text, outcome := wc_run(&rig, wc_body(&rig, signature = flipped))
	wc_failure_ok(t, text, outcome, &rig)
	testing.expect_value(t, rig.fake.calls, 0)
	testing.expect_value(t, rig.server.dispatches, 0)
	// The refusal spent the one attempt. The exact proof cannot be tried again.
	text, outcome = wc_run(&rig, wc_body(&rig))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, rig.fake.calls, 0)
}

@(test)
work_control_owner_outcomes_are_fixed_errors_with_no_success :: proc(t: ^testing.T) {
	statuses := [?]workcli.Signed_Status{.Refused, .Indeterminate}
	for status in statuses {
		rig: Work_Rig
		wc_rig(t, &rig)
		rig.fake.status = status
		text, outcome := wc_run(&rig, wc_body(&rig))
		wc_failure_ok(t, text, outcome, &rig)
		testing.expect_value(t, rig.fake.calls, 1)
		testing.expect_value(t, rig.server.dispatches, 1)
		testing.expect_value(t, rig.server.grant.confirmed, u8(0))
		testing.expect_value(t, rig.server.grant.replies, u8(0))
		testing.expect(t, wcn.wc_invariant(&rig.server.grant))
		// No second try, no rearm.
		text, outcome = wc_run(&rig, wc_body(&rig))
		testing.expect(t, outcome != .Data, text)
		testing.expect_value(t, rig.fake.calls, 1)
	}
	// A confirmation that is not exactly V + 1, R + 1 and E is never a success.
	mutations := [?]proc(r: ^workcli.Signed_Result){
		proc(r: ^workcli.Signed_Result) { r.version = 5 },
		proc(r: ^workcli.Signed_Result) { r.version = 7 },
		proc(r: ^workcli.Signed_Result) { r.revision = 3 },
		proc(r: ^workcli.Signed_Result) { r.revision = 5 },
		proc(r: ^workcli.Signed_Result) { r.entry[0] ~= 1 },
	}
	for m in mutations {
		rig: Work_Rig
		wc_rig(t, &rig)
		m(&rig.fake.result)
		text, outcome := wc_run(&rig, wc_body(&rig))
		wc_failure_ok(t, text, outcome, &rig)
		testing.expect_value(t, rig.fake.calls, 1)
		testing.expect_value(t, rig.server.grant.replies, u8(0))
	}
}

@(test)
work_control_expiry_retires_before_open_and_suppresses_late_success :: proc(t: ^testing.T) {
	// Expired at equality before dispatch, so no owner call.
	rig: Work_Rig
	wc_rig(t, &rig)
	rig.ticks = {10 * WC_SECOND, 10 * WC_SECOND, 10 * WC_SECOND, 10 * WC_SECOND}
	text, outcome := wc_run(&rig, wc_body(&rig))
	wc_failure_ok(t, text, outcome, &rig)
	testing.expect_value(t, rig.fake.calls, 0)
	testing.expect_value(t, rig.server.dispatches, 0)
	testing.expect(t, rig.server.grant.retired)
	// One tick before the deadline succeeds.
	rig = {}
	wc_rig(t, &rig)
	rig.ticks = {10 * WC_SECOND - 1, 10 * WC_SECOND - 1, 10 * WC_SECOND - 1, 10 * WC_SECOND - 1}
	text, outcome = wc_run(&rig, wc_body(&rig))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, rig.fake.calls, 1)
	// Expiry between the dispatch and the handoff to apply.
	rig = {}
	wc_rig(t, &rig)
	rig.ticks = {WC_SECOND, 10 * WC_SECOND, 10 * WC_SECOND, 10 * WC_SECOND}
	text, outcome = wc_run(&rig, wc_body(&rig))
	wc_failure_ok(t, text, outcome, &rig)
	testing.expect_value(t, rig.fake.calls, 0)
	testing.expect_value(t, rig.server.dispatches, 1)
	testing.expect_value(t, rig.server.applies, 0)
	testing.expect(t, wcn.wc_invariant(&rig.server.grant))
	// Expiry after the owner committed suppresses the reply and never undoes it.
	rig = {}
	wc_rig(t, &rig)
	rig.ticks = {WC_SECOND, WC_SECOND, 10 * WC_SECOND, 10 * WC_SECOND}
	text, outcome = wc_run(&rig, wc_body(&rig))
	wc_failure_ok(t, text, outcome, &rig)
	testing.expect_value(t, rig.fake.calls, 1)
	testing.expect_value(t, rig.server.grant.confirmed, u8(1))
	testing.expect_value(t, rig.server.grant.replies, u8(0))
	testing.expect(t, wcn.wc_invariant(&rig.server.grant))
	// A clock failure at any read retires the grant.
	for fail_at in 1 ..= 3 {
		rig = {}
		wc_rig(t, &rig)
		rig.clock.fail_at = fail_at
		text, outcome = wc_run(&rig, wc_body(&rig))
		wc_failure_ok(t, text, outcome, &rig)
		testing.expect(t, rig.server.grant.retired, "clock failure retires")
		testing.expect(t, rig.server.grant.replies == 0)
		testing.expect(t, rig.fake.calls == (1 if fail_at == 3 else 0))
	}
}

@(test)
work_control_serves_at_most_one_dispatch :: proc(t: ^testing.T) {
	rig: Work_Rig
	wc_rig(t, &rig)
	_, outcome := wc_run(&rig, wc_body(&rig))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	// A repeat of the exact request on the same generation is refused.
	for _ in 0 ..< 3 {
		text, again := wc_run(&rig, wc_body(&rig))
		testing.expect(t, again != .Data, text)
	}
	testing.expect_value(t, rig.fake.calls, 1)
	testing.expect_value(t, rig.server.dispatches, 1)
	testing.expect_value(t, rig.server.applies, 1)
	testing.expect_value(t, rig.server.grant.replies, u8(1))
	testing.expect(t, wcn.wc_invariant(&rig.server.grant))
	// Retirement is permanent.
	_ = wcn.wc_retire(&rig.server.grant)
	testing.expect(t, !wcn.wc_can_rearm(&rig.server.grant))
}

@(test)
work_control_foreign_principal_and_unidentified_requests_dispatch_nothing :: proc(t: ^testing.T) {
	rig: Work_Rig
	wc_rig(t, &rig, identified = false)
	other: u8
	response, err := work_control_server_execute_proc(rawptr(&rig.server), rawptr(&other), wc_body(&rig), work_control_limits(), context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, response.code, gql.Error_Code.Unauthenticated)
	gql.destroy_response(&response, context.allocator)
	response, err = work_control_server_execute_proc(rawptr(&rig.server), nil, wc_body(&rig), work_control_limits(), context.allocator)
	testing.expect_value(t, response.code, gql.Error_Code.Unauthenticated)
	gql.destroy_response(&response, context.allocator)
	response, err = work_control_server_execute_proc(nil, rawptr(&other), wc_body(&rig), work_control_limits(), context.allocator)
	testing.expect_value(t, response.code, gql.Error_Code.Unauthenticated)
	gql.destroy_response(&response, context.allocator)
	// The correct principal without wrapper identity is denied by the wrapper.
	text, outcome := wc_run(&rig, wc_body(&rig))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, rig.fake.calls, 0)
	testing.expect_value(t, rig.server.dispatches, 0)
}

// A fixed allocator that fails the nth allocation and delegates the rest.
Fail_Alloc :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
}

fail_alloc_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Fail_Alloc)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// Every single allocation failure either leaves the owner untouched or still
// produces the one exact success. Never a partial or unconfirmed success.
@(test)
work_control_allocation_failure_never_reports_a_partial_success :: proc(t: ^testing.T) {
	probe: Work_Rig
	wc_rig(t, &probe)
	counter := Fail_Alloc{backing = context.allocator}
	_, ok_outcome := wc_run(&probe, wc_body(&probe), mem.Allocator{procedure = fail_alloc_proc, data = &counter})
	testing.expect_value(t, ok_outcome, gql.Outcome.Data)
	total := counter.count
	testing.expect(t, total > 3)
	for n in 1 ..= total {
		rig: Work_Rig
		wc_rig(t, &rig)
		faulty := Fail_Alloc{backing = context.allocator, fail_at = n}
		text, outcome := wc_run(&rig, wc_body(&rig), mem.Allocator{procedure = fail_alloc_proc, data = &faulty})
		success := wc_expected("6", "4", "1", "1", "accepted", rig.signed.entry)
		if rig.fake.calls == 0 {
			testing.expect(t, outcome != .Data, text)
			testing.expect_value(t, rig.server.dispatches, 0)
		} else {
			testing.expect_value(t, rig.fake.calls, 1)
			testing.expect_value(t, text, success)
		}
		testing.expect(t, rig.server.request_hex == nil && rig.server.signature_hex == nil, "captured proof is released")
		testing.expect(t, wcn.wc_invariant(&rig.server.grant))
	}
}

@(test)
work_control_limits_allow_exactly_one_root_field :: proc(t: ^testing.T) {
	limits := work_control_limits()
	testing.expect_value(t, limits.root_fields, 1)
	testing.expect_value(t, limits.body_bytes, 32768)
	testing.expect_value(t, limits.document_bytes, 8192)
	testing.expect_value(t, limits.response_bytes, 65536)
	testing.expect(t, len(WORK_CONTROL_DOCUMENT) < limits.document_bytes)
	// The widest signed wire fits the body limit after hex encoding.
	testing.expect(t, 2 * wp.MAX_SIGNED_WIRE + len(WORK_CONTROL_DOCUMENT) + 600 < limits.body_bytes)
}
