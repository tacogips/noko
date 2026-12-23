#+build darwin
#+test
package main

// Native tests of the --loop-views host over real runstore files written by the
// real review host. Expected values are written here by hand from the fixture
// scripts. The IO boundary is counted through the injected source.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import fixture "../../../tests/graphql_loop_views/fixture"

@(private = "file")
Lv_Fault :: enum u8 {None, Lost_Lock, Failed_Close, Refused_Settlement, Failed_Open, Corrupt_Before_Confirm}

@(private = "file")
Lv_Probe :: struct {
	inner:          Loop_Source,
	server:         ^Loop_Server,
	root:           string,
	fault:          Lv_Fault,
	opens, loads:   int,
	confirms:       int,
	closes, reads:  int,
}

@(private = "file")
Lv_World :: struct {
	root:                       string,
	definition:                 string,
	rev2, rev10, rev3, rev4:    u64,
}

@(private = "file")
lv_open :: proc(ctx: rawptr, root: string, allocator: mem.Allocator) -> (rawptr, bool) {
	p := (^Lv_Probe)(ctx)
	p.opens += 1
	if p.fault == .Failed_Open { return nil, false }
	return p.inner.open(p.inner.ctx, root, allocator)
}

@(private = "file")
lv_load :: proc(ctx, handle: rawptr, id, revision: u64, definition: [32]u8, out: ^runhost.Loop_Facts) -> runhost.Loop_Reason {
	p := (^Lv_Probe)(ctx)
	p.loads += 1
	return p.inner.load(p.inner.ctx, handle, id, revision, definition, out)
}

@(private = "file")
lv_confirm :: proc(ctx, handle: rawptr) -> runhost.Loop_Reason {
	p := (^Lv_Probe)(ctx)
	p.confirms += 1
	#partial switch p.fault {
	case .Lost_Lock:
		// Replace the permanent lock inode after projection.
		path := strings.concatenate({p.root, "/owner.lock"}, context.temp_allocator)
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		_ = posix.unlink(cpath)
		fd := posix.open(cpath, {.CREAT, .EXCL, .RDWR}, {.IRUSR, .IWUSR})
		if fd >= 0 { posix.close(fd) }
	case .Corrupt_Before_Confirm:
		lv_damage(p.root, "h-0000000000000002/source")
	}
	return p.inner.confirm(p.inner.ctx, handle)
}

@(private = "file")
lv_close :: proc(ctx, handle: rawptr) -> bool {
	p := (^Lv_Probe)(ctx)
	p.closes += 1
	p.reads = (^runhost.Loop_Reader)(handle).file_reads
	if p.fault == .Refused_Settlement { _ = rs.rs_hard_exit(&p.server.session) }
	closed := p.inner.close(p.inner.ctx, handle)
	return closed && p.fault != .Failed_Close
}

@(private = "file")
lv_damage :: proc(root, leaf: string) {
	path := strings.concatenate({root, "/", leaf}, context.temp_allocator)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	_ = posix.chmod(cpath, {.IRUSR, .IWUSR})
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 { return }
	data[len(data) / 2] ~= 1
	_ = os.write_entire_file(path, data)
}

@(private = "file")
lv_hex :: proc(d: [32]u8) -> string {
	b := strings.builder_make(context.temp_allocator)
	for v in d { fmt.sbprintf(&b, "%02x", v) }
	return strings.to_string(b)
}

@(private = "file")
lv_store :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil { testing.fail_now(t, "cannot resolve the Raven fixture directory") }
	n := len(string(parent))
	suffix := "/loop-views-XXXXXX"
	if n + len(suffix) >= len(buf^) { testing.fail_now(t, "fixture path too long") }
	copy(buf[n:], suffix)
	buf[n + len(suffix)] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the fixture store") }
	return string(buf[:n + len(suffix)])
}

// Runs 2 (repaired), 10 (clean), 3 (other verifier contract) and 4 (other source).
@(private = "file")
lv_world :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> Lv_World {
	w := Lv_World{root = lv_store(t, buf)}
	two, two_ok := fixture.produce(w.root, 2, .Repaired)
	ten, ten_ok := fixture.produce(w.root, 10, .Clean)
	three, three_ok := fixture.produce(w.root, 3, .Other_Contract)
	four, four_ok := fixture.produce(w.root, 4, .Other_Source)
	if !two_ok || !ten_ok || !three_ok || !four_ok { testing.fail_now(t, "fixture runs failed") }
	w.definition = lv_hex(two.identity.definition)
	w.rev2, w.rev10, w.rev3, w.rev4 = two.revision, ten.revision, three.revision, four.revision
	return w
}

@(private = "file")
Lv_Answer :: struct {
	body:   string,
	probe:  Lv_Probe,
	cause:  runhost.Loop_Reason,
}

// One request through a fresh server, session and source.
@(private = "file")
lv_ask :: proc(
	t: ^testing.T, w: Lv_World, ids, revisions: []u64, query: string, extra := "", fault := Lv_Fault.None,
	uid_skew: u32 = 0, again := false,
) -> Lv_Answer {
	server := new(Loop_Server, context.allocator)
	defer free(server)
	probe := new(Lv_Probe, context.temp_allocator)
	probe^ = {inner = loop_store_source(), server = server, root = w.root, fault = fault}
	source := Loop_Source{ctx = probe, open = lv_open, load = lv_load, confirm = lv_confirm, close = lv_close}
	if !loop_server_init(server, w.root, w.definition, ids, revisions, source, context.allocator) {
		testing.fail_now(t, "server init")
	}
	server.uid += uid_skew
	testing.expect(t, loop_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
	body := fmt.tprintf(`{{"query":%q%s}}`, query, extra)
	rounds := 2 if again else 1
	answer: Lv_Answer
	for _ in 0 ..< rounds {
		response, err := loop_server_execute_proc(server, loop_principal(server), transmute([]u8)body, flowapi.service_limits(), context.allocator)
		testing.expect(t, err == .None)
		answer.body = strings.clone(string(response.body), context.temp_allocator)
		delete(response.body)
		testing.expect(t, rs.rs_invariant(&server.session))
		testing.expect(t, server.handle == nil && server.session.read != .Granted)
	}
	answer.probe, answer.cause = probe^, server.cause
	return answer
}

@(private = "file")
LV_RESOLVER :: `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}`
@(private = "file")
LV_FORBIDDEN :: `{"errors":[{"message":"Forbidden","extensions":{"code":"FORBIDDEN"}}]}`

@(test)
loop_serve_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	d := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	opts, help, ok := loop_serve_parse({"--loop-views", d, "2@7", "10@4096", "--store", "/s", "--once"})
	testing.expect(t, ok && !help && opts.n == 2 && opts.ids[1] == 10 && opts.revisions[1] == 4096)
	_, help, ok = loop_serve_parse({"--loop-views", "--help"})
	testing.expect(t, ok && help)
	bad := [][]string{
		{"--loop-views"}, {"--loop-views", d, "--store", "/s", "--once"},
		{"--loop-views", d, "2@0", "--store", "/s", "--once"}, {"--loop-views", d, "0@1", "--store", "/s", "--once"},
		{"--loop-views", d, "02@1", "--store", "/s", "--once"}, {"--loop-views", d, "2@4097", "--store", "/s", "--once"},
		{"--loop-views", d, "2", "--store", "/s", "--once"}, {"--loop-views", d, "2@1@1", "--store", "/s", "--once"},
		{"--loop-views", d, "2@1", "2@2", "--store", "/s", "--once"}, {"--loop-views", d[:63], "2@1", "--store", "/s", "--once"},
		{"--loop-views", d, "2@1", "--store", "s", "--once"}, {"--loop-views", d, "2@1", "--store", "/s", "--once", "--runtime"},
		{"--loop-views", d, "1@1", "2@1", "3@1", "4@1", "5@1", "6@1", "7@1", "8@1", "9@1", "--store", "/s", "--once"},
	}
	for tail in bad {
		_, _, accepted := loop_serve_parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
loop_reads_return_independent_expected_values :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	w := lv_world(t, &buf)
	ids := []u64{10, 2}
	revs := []u64{w.rev10, w.rev2}
	evidence := lv_ask(t, w, ids, revs,
		`{ loopEvidence(sessionId: "2") { sessionId revision workflow status steps { stepId executionId status } gates { decision stepId executionId } } }`)
	want := fmt.tprintf(
		`{{"data":{{"loopEvidence":{{"sessionId":"2","revision":"%d","workflow":"%s","status":"succeeded","steps":[` +
		`{{"stepId":1,"executionId":"1","status":"success"}},{{"stepId":2,"executionId":"2","status":"success"}},` +
		`{{"stepId":3,"executionId":"3","status":"success"}},{{"stepId":1,"executionId":"4","status":"success"}},` +
		`{{"stepId":2,"executionId":"5","status":"success"}},{{"stepId":4,"executionId":"6","status":"success"}}],"gates":[` +
		`{{"decision":"rejected","stepId":2,"executionId":"2"}},{{"decision":"passed","stepId":2,"executionId":"5"}},` +
		`{{"decision":"accepted","stepId":4,"executionId":"6"}}]}}}}}}`, w.rev2, w.definition)
	testing.expect_value(t, evidence.body, want)
	testing.expect_value(t, evidence.probe.loads, 1)

	lists := lv_ask(t, w, ids, revs,
		`query($n: Int = 50) { all: loopWorkflowStats { ...T } one: loopWorkflowStats(limit: 1) { ...T } ` +
		`rejected: loopWorkflowStats(gateDecision: "rejected") { ...T } none: loopWorkflowStats(status: "failed") { ...T } ` +
		`loopSessions(limit: $n) { sessionId status gates { decision } } empty: loopSessions(status: "incomplete") { sessionId } } ` +
		`fragment T on LoopWorkflowStats { sessions gates }`)
	testing.expect_value(t, lists.body,
		`{"data":{"all":{"sessions":2,"gates":5},"one":{"sessions":1,"gates":3},"rejected":{"sessions":1,"gates":3},` +
		`"none":{"sessions":0,"gates":0},"loopSessions":[{"sessionId":"2","status":"succeeded","gates":[{"decision":"rejected"},` +
		`{"decision":"passed"},{"decision":"accepted"}]},{"sessionId":"10","status":"succeeded","gates":[{"decision":"passed"},` +
		`{"decision":"accepted"}]}],"empty":[]}}`)
	// Aliases and roots share one load per run.
	testing.expect_value(t, lists.probe.loads, 2)
	testing.expect_value(t, lists.probe.opens, 1)

	diff := lv_ask(t, w, ids, revs,
		`query($id: String!, $base: String!) { loopEvidenceDiff(sessionId: $id, baselineSessionId: $base) { path before after } ` +
		`self: loopEvidenceDiff(sessionId: $id, baselineSessionId: $id) { path } }`,
		`,"variables":{"id":"2","base":"10"}`)
	testing.expect_value(t, diff.body,
		`{"data":{"loopEvidenceDiff":[{"path":"/0/decision","before":"\"passed\"","after":"\"rejected\""},` +
		`{"path":"/1/decision","before":"\"accepted\"","after":"\"passed\""},` +
		`{"path":"/1/executionId","before":"\"3\"","after":"\"5\""},{"path":"/1/stepId","before":"4","after":"2"},` +
		`{"path":"/2","before":null,"after":"{\"decision\":\"accepted\",\"executionId\":\"6\",\"stepId\":4}"}],"self":[]}}`)
	testing.expect_value(t, diff.probe.loads, 2)
}

@(test)
loop_denied_documents_open_no_store :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	w := lv_world(t, &buf)
	ids := []u64{2, 10}
	revs := []u64{w.rev2, w.rev10}
	denied := []string{
		`{ loopEvidence(sessionId: "3") { sessionId } }`,
		`{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "3") { path } }`,
		`{ loopEvidenceDiff(sessionId: "3", baselineSessionId: "2") { path } }`,
		`{ a: loopEvidence(sessionId: "2") { sessionId } b: loopEvidence(sessionId: "3") { sessionId } }`,
		`{ loopEvidence(sessionId: "2") { sessionId } loopEvidence3: loopEvidence(sessionId: "3") @skip(if: true) { sessionId } }`,
		`{ loopSessions(workflow: "0000000000000000000000000000000000000000000000000000000000000000") { sessionId } }`,
	}
	for query in denied {
		answer := lv_ask(t, w, ids, revs, query)
		testing.expectf(t, answer.body == LV_FORBIDDEN, "%s answered %s", query, answer.body)
		testing.expect_value(t, answer.probe.opens, 0)
	}
	// Shape refusals have their own body. One invalid root refuses the batch,
	// even behind an ungranted one or inside a skipped selection.
	invalid := []string{
		`{ loopEvidence(sessionId: "02") { sessionId } }`,
		`{ ...F } fragment F on Query { loopSessions(workflow: "00") { sessionId } }`,
		`{ loopSessions(status: "done") { sessionId } }`,
		`{ loopSessions(gateDecision: "needs_work") { sessionId } }`,
		`{ loopSessions(limit: 0) { sessionId } }`,
		`{ loopWorkflowStats(limit: 51) { gates } }`,
		`{ a: loopEvidence(sessionId: "3") { sessionId } b: loopSessions(limit: 0) { sessionId } }`,
		`{ a: loopSessions { sessionId } b: loopSessions(limit: 51) @skip(if: true) { sessionId } }`,
	}
	for query in invalid {
		answer := lv_ask(t, w, ids, revs, query)
		testing.expectf(t, answer.body == LOOP_INVALID_INPUT, "%s answered %s", query, answer.body)
		testing.expect_value(t, answer.probe.opens, 0)
	}
	other := lv_ask(t, w, ids, revs,
		`query A { loopEvidence(sessionId: "2") { sessionId } } query B { loopEvidence(sessionId: "3") { sessionId } }`,
		`,"operationName":"A"`)
	testing.expect_value(t, other.body, LV_FORBIDDEN)
	testing.expect_value(t, other.probe.opens, 0)
	// An unknown local owner is refused for both operands.
	owner := lv_ask(t, w, ids, revs, `{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "10") { path } }`, uid_skew = 1)
	testing.expect_value(t, owner.body, LV_FORBIDDEN)
	testing.expect_value(t, owner.probe.opens, 0)
	// Skipped roots are authorized but demand nothing.
	skipped := lv_ask(t, w, ids, revs, `{ loopSessions @skip(if: true) { sessionId } }`)
	testing.expect_value(t, skipped.body, `{"data":{}}`)
	testing.expect_value(t, skipped.probe.opens, 0)
	bad := []string{
		`mutation { loopSessions { sessionId } }`, `{ loopEvidence(sessionId: "2") { cost } }`,
		`{ loopSessions(limit: "1") { sessionId } }`, `{ loopSessions(severity: "high") { sessionId } }`,
	}
	for query in bad {
		answer := lv_ask(t, w, ids, revs, query)
		testing.expectf(t, strings.has_prefix(answer.body, `{"errors":`), "%s answered %s", query, answer.body)
		testing.expect_value(t, answer.probe.opens, 0)
	}
}

@(test)
loop_unavailable_reads_publish_nothing_and_never_retry :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	w := lv_world(t, &buf)
	two := `{ a: loopEvidence(sessionId: "2") { sessionId } b: loopEvidence(sessionId: "2") { sessionId } }`
	// Stale revision, another definition and another verifier contract.
	stale := lv_ask(t, w, {2}, {w.rev2 - 1}, two)
	testing.expect_value(t, stale.body, LV_RESOLVER)
	testing.expect_value(t, stale.cause, runhost.Loop_Reason.Stale)
	testing.expect_value(t, stale.probe.loads, 1)
	source := lv_ask(t, w, {4}, {w.rev4}, `{ loopSessions { sessionId } }`)
	testing.expect_value(t, source.body, LV_RESOLVER)
	testing.expect_value(t, source.cause, runhost.Loop_Reason.Mismatch)
	contract := lv_ask(t, w, {2, 3}, {w.rev2, w.rev3}, `{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "3") { path } }`)
	testing.expect_value(t, contract.body, LV_RESOLVER)
	// The absent run is granted, so authorization passes and the store read fails.
	missing := lv_ask(t, w, {99}, {1}, `{ loopEvidence(sessionId: "99") { sessionId } }`)
	testing.expect_value(t, missing.body, LV_RESOLVER)
	testing.expect_value(t, missing.cause, runhost.Loop_Reason.Unavailable)
	// A spent server never reads again, even after a success.
	spent := lv_ask(t, w, {2}, {w.rev2}, two, again = true)
	testing.expect_value(t, spent.body, LV_RESOLVER)
	testing.expect_value(t, spent.probe.opens, 1)
	for fault in ([]Lv_Fault{.Failed_Close, .Refused_Settlement, .Failed_Open}) {
		answer := lv_ask(t, w, {2}, {w.rev2}, two, fault = fault)
		testing.expectf(t, answer.body == LV_RESOLVER, "%v answered %s", fault, answer.body)
		testing.expect_value(t, answer.probe.opens, 1)
	}
	lost := lv_ask(t, w, {2}, {w.rev2}, two, fault = .Lost_Lock)
	testing.expect_value(t, lost.body, LV_RESOLVER)
	testing.expect_value(t, lost.cause, runhost.Loop_Reason.Ownership_Lost)
	replaced := lv_ask(t, w, {2}, {w.rev2}, two, fault = .Corrupt_Before_Confirm)
	testing.expect_value(t, replaced.body, LV_RESOLVER)
	testing.expect_value(t, replaced.probe.confirms, 1)
}

@(test)
loop_invalid_receipt_is_typed_and_stops_the_read :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	w := lv_world(t, &buf)
	lv_damage(w.root, "h-0000000000000002/receipt")
	answer := lv_ask(t, w, {2, 10}, {w.rev2, w.rev10}, `{ loopSessions { sessionId } loopWorkflowStats { gates } }`)
	testing.expect_value(t, answer.body, LV_RESOLVER)
	testing.expect_value(t, answer.cause, runhost.Loop_Reason.Invalid_Receipt)
	testing.expect_value(t, answer.probe.loads, 1)
	testing.expect_value(t, answer.probe.reads, 1)
	// A valid receipt of another run is a mismatch, not an invalid receipt.
	other, err := os.read_entire_file(strings.concatenate({w.root, "/h-000000000000000a/receipt"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, err == nil)
	path := strings.concatenate({w.root, "/h-0000000000000002/receipt"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, other) == nil)
	swapped := lv_ask(t, w, {2}, {w.rev2}, `{ loopEvidence(sessionId: "2") { sessionId } }`)
	testing.expect_value(t, swapped.cause, runhost.Loop_Reason.Mismatch)
}

// Forwards to backing until the allowance is spent, then every new allocation
// fails. Frees always pass, so the tracked test allocator still sees leaks.
@(private = "file")
Lv_Budget :: struct {
	backing: mem.Allocator,
	left:    int,
	refused: bool,
}

@(private = "file")
lv_budget_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	b := (^Lv_Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left == 0 {
			b.refused = true
			return nil, .Out_Of_Memory
		}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Both diff directions refuse each unusable operand. Every case uses a fresh
// server, so no refusal depends on an earlier one.
@(test)
loop_both_diff_directions_refuse_and_allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	w := lv_world(t, &buf)
	forward := `{ loopEvidenceDiff(sessionId: "2", baselineSessionId: "10") { path } }`
	reverse := `{ loopEvidenceDiff(sessionId: "10", baselineSessionId: "2") { path } }`
	for query in ([]string{forward, reverse}) {
		owner := lv_ask(t, w, {2, 10}, {w.rev2, w.rev10}, query, uid_skew = 1)
		testing.expect_value(t, owner.body, LV_FORBIDDEN)
		testing.expect_value(t, owner.probe.opens, 0)
		ungranted := lv_ask(t, w, {2}, {w.rev2}, query)
		testing.expect_value(t, ungranted.body, LV_FORBIDDEN)
		testing.expect_value(t, ungranted.probe.opens, 0)
		stale_two := lv_ask(t, w, {2, 10}, {w.rev2 - 1, w.rev10}, query)
		testing.expect_value(t, stale_two.body, LV_RESOLVER)
		testing.expect_value(t, stale_two.cause, runhost.Loop_Reason.Stale)
		stale_ten := lv_ask(t, w, {2, 10}, {w.rev2, w.rev10 - 1}, query)
		testing.expect_value(t, stale_ten.body, LV_RESOLVER)
		testing.expect_value(t, stale_ten.cause, runhost.Loop_Reason.Stale)
	}
	// Run 3 has another verifier contract and run 4 another source.
	for other in ([]u64{3, 4}) {
		revision := w.rev3 if other == 3 else w.rev4
		for flip in ([]bool{false, true}) {
			query := fmt.tprintf(
				`{{ loopEvidenceDiff(sessionId: "%d", baselineSessionId: "%d") {{ path }} }}`,
				other if flip else 2, 2 if flip else other)
			answer := lv_ask(t, w, {2, other}, {w.rev2, revision}, query)
			testing.expectf(t, answer.body == LV_RESOLVER, "%s answered %s", query, answer.body)
		}
	}

	// Fail each store-side allocation in turn until one request succeeds.
	want := `{"data":{"loopEvidence":{"sessionId":"2"}}}`
	body := `{"query":"{ loopEvidence(sessionId: \"2\") { sessionId } }"}`
	refusals := 0
	succeeded := false
	for allowance in 0 ..< 4096 {
		budget := Lv_Budget{backing = context.allocator, left = allowance}
		server := new(Loop_Server, context.allocator)
		defer free(server)
		if !loop_server_init(server, w.root, w.definition, {2}, {w.rev2}, loop_store_source(),
			mem.Allocator{lv_budget_proc, &budget}) {
			testing.fail_now(t, "server init")
		}
		testing.expect(t, loop_server_mount_ok(server))
		testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
		testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
		response, err := loop_server_execute_proc(server, loop_principal(server), transmute([]u8)body,
			flowapi.service_limits(), context.allocator)
		testing.expect(t, err == .None)
		testing.expect(t, server.handle == nil && server.session.read != .Granted)
		testing.expect(t, rs.rs_invariant(&server.session))
		answer := string(response.body)
		if budget.refused && answer != want {
			testing.expectf(t, answer == LV_RESOLVER, "allowance %d answered %s", allowance, answer)
			refusals += 1
		} else {
			testing.expect_value(t, answer, want)
			succeeded = !budget.refused
		}
		delete(response.body)
		if succeeded { break }
	}
	testing.expect(t, succeeded && refusals > 0)
}

@(test)
loop_stopped_runs_keep_rejections_and_never_accept :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	w := Lv_World{root = lv_store(t, &buf)}
	repeat, repeat_ok := fixture.produce(w.root, 5, .Repeat)
	drift, drift_ok := fixture.produce(w.root, 6, .Drift)
	testing.expect(t, repeat_ok && drift_ok)
	w.definition = lv_hex(repeat.identity.definition)
	answer := lv_ask(t, w, {5, 6}, {repeat.revision, drift.revision},
		`{ loopSessions { sessionId status gates { decision executionId } } passed: loopSessions(gateDecision: "passed") { sessionId } ` +
		`accepted: loopWorkflowStats(gateDecision: "accepted") { sessions gates } }`)
	testing.expect_value(t, answer.body,
		`{"data":{"loopSessions":[{"sessionId":"5","status":"failed","gates":[{"decision":"rejected","executionId":"2"},` +
		`{"decision":"rejected","executionId":"5"}]},{"sessionId":"6","status":"failed","gates":[{"decision":"passed","executionId":"2"}]}],` +
		`"passed":[{"sessionId":"6"}],"accepted":{"sessions":0,"gates":0}}}`)
}
