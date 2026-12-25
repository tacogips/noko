#+test
package workcli

import operator "../operator"
import wb "../workboard"
import wp "../workplan"
import "core:crypto/ed25519"
import "core:strings"
import "core:testing"

@(private)
hex_of :: proc(data: []u8) -> string {
	out := make([]u8, 2 * len(data), context.temp_allocator)
	for c, i in data {
		out[2 * i] = HEX[c >> 4]
		out[2 * i + 1] = HEX[c & 0xf]
	}
	return string(out)
}

@(private)
SIGNED_NAMES := [7]struct {
	name:   string,
	action: wb.Action,
	op:     wp.Operation,
} {
	{"assign", .Assign, .Assign},
	{"deliver", .Deliver, .Deliver},
	{"reject", .Reject, .Reject},
	{"retry", .Retry, .Retry},
	{"supersede", .Supersede, .Supersede},
	{"accept", .Accept, .Accept},
	{"reopen", .Reopen, .Reopen},
}

@(private)
SIG_HEX :: SIG_QUARTER + SIG_QUARTER + SIG_QUARTER + SIG_QUARTER

@(private)
SIG_QUARTER :: "abababababababababababababababab"

@(private)
sample_request :: proc(action: wb.Action, topic_text: string, payload: string, finding: string) -> wb.Request {
	tp, _ := wb.topic_make(topic_text)
	return wb.Request {
		action = action,
		topic = tp,
		task = 2,
		version = 3,
		revision = 1,
		generation = 1,
		attempt = 1,
		payload = transmute([]u8)payload,
		finding = finding,
	}
}

@(private)
request_hex :: proc(req: wb.Request) -> string {
	r := req
	return hex_of(wb.request_canonical(&r, context.temp_allocator))
}

@(test)
parse_builds_signed_requests :: proc(t: ^testing.T) {
	for c in SIGNED_NAMES {
		req := sample_request(c.action, "topic:demo", c.action == .Deliver ? "evidence" : "", c.action == .Reject ? "found" : "")
		p, why := parse(edit_args(c.name, "--request", request_hex(req), "--signature", SIG_HEX))
		testing.expectf(t, why == .None, "%s: %v", c.name, why)
		testing.expect_value(t, p.op, c.op)
		testing.expect_value(t, p.cap.expected, u64(3))
		testing.expect_value(t, p.cap.op, c.op)
		h, ok := p.request.(wp.Handover_Req)
		testing.expect(t, ok)
		testing.expect(t, h.signed.action == c.action && h.signed.task == 2 && h.signed.version == 3 && h.signed.generation == 1)
		testing.expect_value(t, string(h.signed.payload), c.action == .Deliver ? "evidence" : "")
		testing.expect_value(t, h.signed.finding, c.action == .Reject ? "found" : "")
		testing.expect(t, h.sig[0] == 0xab && h.sig[63] == 0xab)
		op, _ := wp.operation_of(p.request)
		testing.expect_value(t, op, c.op)
		parsed_release(&p)
	}
}

@(test)
parse_refuses_malformed_signed_inputs :: proc(t: ^testing.T) {
	good := request_hex(sample_request(.Assign, "topic:demo", "", ""))
	deliver := request_hex(sample_request(.Deliver, "topic:demo", "x", ""))
	huge := strings.repeat("00", wp.MAX_SIGNED_WIRE + 1, context.temp_allocator)
	short_sig := SIG_HEX[:len(SIG_HEX) - 2]
	cases := []struct {
		args: []string,
		want: Usage,
	} {
		{edit_args("assign", "--signature", SIG_HEX), .Missing_Request},
		{edit_args("assign", "--request", good), .Missing_Signature},
		{edit_args("assign", "--request", "", "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", strings.to_upper(good, context.temp_allocator), "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", good[:len(good) - 1], "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", good[:len(good) - 2], "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", strings.concatenate({good, "00"}, context.temp_allocator), "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", strings.concatenate({"0x", good}, context.temp_allocator), "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", huge, "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", deliver, "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("deliver", "--request", good, "--signature", SIG_HEX), .Invalid_Request},
		{edit_args("assign", "--request", good, "--signature", short_sig), .Invalid_Signature},
		{edit_args("assign", "--request", good, "--signature", strings.concatenate({SIG_HEX, "ab"}, context.temp_allocator)), .Invalid_Signature},
		{edit_args("assign", "--request", good, "--signature", strings.to_upper(SIG_HEX, context.temp_allocator)), .Invalid_Signature},
		{edit_args("assign", "--request", good, "--signature", strings.repeat("zz", 64, context.temp_allocator)), .Invalid_Signature},
		{edit_args("assign", "--request", good, "--request", good, "--signature", SIG_HEX), .Repeated_Option},
		{edit_args("assign", "--request", good, "--signature", SIG_HEX, "extra"), .Wrong_Arguments},
		{edit_args("create", "--request", good, "--signature", SIG_HEX, "task", "x"), .Unknown_Option},
		{{"handover-show", "--store", "/a/b", "--topic", "topic:demo", "--request", good, "2"}, .Write_Option_On_Read},
		{{"handover-show", "--store", "/a/b", "--topic", "topic:demo", "--write", "2"}, .Write_Option_On_Read},
	}
	for c, i in cases {
		p, why := parse(c.args)
		testing.expectf(t, why == c.want, "case %d: got %v want %v", i, why, c.want)
		parsed_release(&p)
	}
}

@(test)
parse_builds_handover_show :: proc(t: ^testing.T) {
	base := []string{"handover-show", "--store", "/a/b", "--topic", "topic:demo"}
	args := make([dynamic]string, context.temp_allocator)
	append(&args, ..base)
	append(&args, "--json", "3")
	p, why := parse(args[:])
	testing.expect_value(t, why, Usage.None)
	s, ok := p.request.(wp.Handover_Show_Req)
	testing.expect(t, ok && s.task == 3 && p.json && p.op == .Handover_Show)
	testing.expect(t, !wp.is_edit(p.op))
	testing.expect_value(t, len(p.wire), 0)
	for bad in ([]string{"0", "x", "01", "1x"}) {
		a := make([dynamic]string, context.temp_allocator)
		append(&a, ..base)
		append(&a, bad)
		_, bwhy := parse(a[:])
		testing.expectf(t, bwhy == .Invalid_Number, "%q", bad)
	}
	_, why = parse(base)
	testing.expect_value(t, why, Usage.Wrong_Arguments)
	a := make([dynamic]string, context.temp_allocator)
	append(&a, ..base)
	append(&a, "1", "2")
	_, why = parse(a[:])
	testing.expect_value(t, why, Usage.Wrong_Arguments)
	hp, hwhy := parse({"handover-show", "--help"})
	testing.expect(t, hwhy == .None && hp.help && !hp.any_help && hp.op == .Handover_Show)
	// Every signed action also answers its own help.
	for c in SIGNED_NAMES {
		sp, swhy := parse({c.name, "-h"})
		testing.expect(t, swhy == .None && sp.help && sp.op == c.op)
	}
}

@(private)
run_args :: proc(args: []string) -> (text: string, code: int) {
	out: Buffer
	defer buffer_release(&out)
	c, _ := execute(args, &out)
	return strings.clone(string(out.data[:]), context.temp_allocator), c
}

@(test)
signed_edits_are_refused_before_any_store_io :: proc(t: ^testing.T) {
	for c in SIGNED_NAMES {
		req := sample_request(c.action, "topic:demo", c.action == .Deliver ? "secret-evidence" : "", "")
		rhex := request_hex(req)
		// The signed topic differs from the selected topic.
		other := request_hex(sample_request(c.action, "topic:other", "", ""))
		text, code := run_args(edit_args(c.name, "--json", "--request", other, "--signature", SIG_HEX))
		testing.expect_value(t, code, 1)
		testing.expect(t, strings.contains(text, `"outcome":"denied"`) && strings.contains(text, `"reason":"denied_topic"`))
		// A grant for a different operation never admits the edit.
		args := []string{c.name, "--json", "--store", "/a/b", "--topic", "topic:demo", "--profile", "local", "--target", "local", "--operation", "noko.work.status", "--write", "--expected", "3", "--request", rhex, "--signature", SIG_HEX}
		text, code = run_args(args)
		testing.expect_value(t, code, 1)
		testing.expect(t, strings.contains(text, `"reason":"denied_operation"`))
		// No request, signature or payload byte appears in a result.
		testing.expect(t, !strings.contains(text, rhex) && !strings.contains(text, SIG_HEX) && !strings.contains(text, "secret-evidence"))
		// Without --write the edit is denied.
		args = []string{c.name, "--json", "--store", "/a/b", "--topic", "topic:demo", "--profile", "local", "--target", "local", "--operation", strings.concatenate({"noko.work.", c.name}, context.temp_allocator), "--expected", "3", "--request", rhex, "--signature", SIG_HEX}
		text, code = run_args(args)
		testing.expect_value(t, code, 1)
		testing.expect(t, strings.contains(text, `"reason":"denied_write"`))
		// A bad request is a usage error with its own exit code.
		text, code = run_args(edit_args(c.name, "--request", "zz", "--signature", SIG_HEX))
		testing.expect_value(t, code, 2)
		testing.expect(t, strings.contains(text, "--request must be lowercase hex"))
	}
}

@(test)
registry_lists_every_handover_action_last :: proc(t: ^testing.T) {
	ids := [8]string{"noko.work.assign", "noko.work.deliver", "noko.work.reject", "noko.work.retry", "noko.work.supersede", "noko.work.accept", "noko.work.reopen", "noko.work.handover-show"}
	for id, i in ids {
		e, ok := operator.lookup(id)
		testing.expectf(t, ok, "%s", id)
		testing.expect_value(t, int(e.op), int(operator.Operation.Work_Assign) + i)
		testing.expect_value(t, e.group, operator.Group.Handover)
		testing.expect(t, strings.has_prefix(e.syntax, "noko work "))
		edit := i < 7
		testing.expect_value(t, e.grant, edit ? operator.Grant.Store_Write : operator.Grant.None)
		testing.expect_value(t, e.effect, edit ? operator.Effects{.Reads_Store, .Writes_Store} : operator.Effects{.Reads_Store})
		op, pok := wp.op_parse_id(id)
		testing.expect(t, pok && wp.is_edit(op) == edit)
	}
	e, _ := operator.lookup("noko.work.deliver")
	testing.expect_value(t, e.syntax, "noko work deliver EDIT --request HEX --signature HEX")
	e, _ = operator.lookup("noko.work.handover-show")
	testing.expect_value(t, e.syntax, "noko work handover-show READ TASK")
}

@(test)
help_names_the_handover_actions :: proc(t: ^testing.T) {
	text, code := run_args({"--help"})
	testing.expect_value(t, code, 0)
	for c in SIGNED_NAMES {
		testing.expect(t, strings.contains(text, strings.concatenate({"noko.work.", c.name, "  "}, context.temp_allocator)))
	}
	testing.expect(t, strings.contains(text, "noko.work.handover-show  "))
	testing.expect(t, strings.contains(text, "--request HEX --signature HEX"))
	testing.expect(t, strings.contains(text, "never reads or stores a private key"))
	// Earlier entries stay in the group, in front of the new ones.
	testing.expect(t, strings.index(text, "noko.work.show  ") < strings.index(text, "noko.work.assign  "))
	for c in SIGNED_NAMES {
		one, ocode := run_args({c.name, "--help"})
		testing.expect_value(t, ocode, 0)
		testing.expect(t, strings.contains(one, strings.concatenate({"noko work ", c.name, " EDIT --request HEX --signature HEX"}, context.temp_allocator)))
		testing.expect(t, strings.contains(one, strings.concatenate({"--operation noko.work.", c.name}, context.temp_allocator)))
		testing.expect(t, strings.contains(one, "Ed25519"))
	}
	one, ocode := run_args({"handover-show", "--help"})
	testing.expect_value(t, ocode, 0)
	testing.expect(t, strings.contains(one, "noko work handover-show READ TASK"))
}

// ---- in-memory rendering and fences ----------------------------------------

@(private)
Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}

@(private)
actor_make :: proc(seed: u8) -> Actor {
	a: Actor
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	keyed := ed25519.private_key_set_bytes(&a.priv, raw[:])
	assert(keyed)
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return a
}

@(private)
STORE_NONCE :: [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

@(private)
signed_step :: proc(s: ^wb.State, who: ^Actor, action: wb.Action, tp: wb.Topic_ID, task: wb.Task_ID, worker, reviewer: ^Actor, payload: string, finding: string) -> (r: wb.Result, req: wb.Request, sig: wb.Signature) {
	req.action, req.topic, req.task, req.actor = action, tp, task, who.key
	req.nonce = STORE_NONCE
	req.device, req.inode, req.version = s.handover.device, s.handover.inode, s.version
	ti := wb.find_task(s, task)
	req.revision = s.tasks[ti].revision
	req.content = wb.task_content(&s.tasks[ti])
	if mi := wb.managed_index(&s.handover, task); mi >= 0 {
		m := s.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		if action == .Reject || action == .Accept {req.ref = m.delivery}
	}
	if worker != nil {req.worker = worker.key}
	if reviewer != nil {req.reviewer = reviewer.key}
	req.payload, req.finding = transmute([]u8)payload, finding
	canon := wb.request_canonical(&req, context.temp_allocator)
	ed25519.sign(&who.priv, canon, sig[:])
	r = wb.handover_apply(s, req.version, req, sig)
	return
}

@(private)
board_with_task :: proc() -> (s: wb.State, tp: wb.Topic_ID, task: wb.Task_ID) {
	s = wb.state_init()
	s.handover.device, s.handover.inode = 11, 22
	tp = topic("topic:demo")
	r := wb.apply(&s, 0, wb.Create{topic = tp, kind = .Task, title = "one"})
	// Assignment requires a Todo task; a new task starts in the backlog.
	ti := wb.find_task(&s, r.task)
	st := wb.apply(&s, s.version, wb.Set_Status{id = r.task, status = .Todo, expected_revision = s.tasks[ti].revision})
	assert(st.reason == .None)
	return s, tp, r.task
}

@(test)
show_reports_absence_before_enrollment :: proc(t: ^testing.T) {
	s, tp, task := board_with_task()
	defer wb.state_release(&s)
	offer := [16]u8{0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf, 0xb0}
	view, ok := handover_view_make(&s, task, offer)
	testing.expect(t, ok && !view.bound && !view.managed)
	_, missing := handover_view_make(&s, 99, offer)
	testing.expect(t, !missing)
	before := wb.state_digest(&s)
	rep := Report {
		op          = .Handover_Show,
		outcome     = .Ok,
		topic       = tp,
		has_version = true,
		version     = s.version,
		handover    = &view,
	}
	b: Buffer
	defer buffer_release(&b)
	render(&rep, false, &b)
	text := string(b.data[:])
	testing.expect(t, strings.contains(text, "handover: unbound\n"))
	testing.expect(t, strings.contains(text, "store-device: 11\nstore-inode: 22\n"))
	testing.expect(t, strings.contains(text, "nonce-offered: a1a2a3a4a5a6a7a8a9aaabacadaeafb0\n"))
	testing.expect(t, strings.contains(text, "managed: no\n"))
	testing.expect(t, strings.contains(text, "content: "))
	b2: Buffer
	defer buffer_release(&b2)
	render(&rep, true, &b2)
	js := string(b2.data[:])
	testing.expect(t, strings.contains(js, `"handover":{"bound":false,"device":"11","inode":"22","nonce_offered":"a1a2a3a4a5a6a7a8a9aaabacadaeafb0"`))
	testing.expect(t, strings.contains(js, `"managed":null}`) && strings.has_suffix(js, "}\n"))
	// A read changes nothing.
	testing.expect_value(t, wb.state_digest(&s), before)
	testing.expect(t, !s.handover.bound)
}

@(test)
show_and_fence_follow_the_signed_history :: proc(t: ^testing.T) {
	s, tp, task := board_with_task()
	defer wb.state_release(&s)
	owner, worker, reviewer := actor_make(1), actor_make(50), actor_make(100)
	r, req, sig := signed_step(&s, &owner, .Assign, tp, task, &worker, &reviewer, "", "")
	testing.expect_value(t, r.reason, wb.Reason.None)
	entry := wb.entry_id(&req, sig)
	f, fok := fence_of(&s, s.version, task, entry)
	testing.expect(t, fok && f.generation == 1 && f.attempt == 1 && f.phase == .Active && f.entry == entry)
	// A snapshot of another version or another entry reports no fence.
	_, fok = fence_of(&s, s.version + 1, task, entry)
	testing.expect(t, !fok)
	_, fok = fence_of(&s, s.version, task, wb.Digest{0 = 9})
	testing.expect(t, !fok)
	_, fok = fence_of(&s, s.version, task + 1, entry)
	testing.expect(t, !fok)

	r, _, _ = signed_step(&s, &worker, .Deliver, tp, task, nil, nil, "evidence bytes", "")
	testing.expect_value(t, r.reason, wb.Reason.None)
	r, _, _ = signed_step(&s, &reviewer, .Reject, tp, task, nil, nil, "", `say "no"`)
	testing.expect_value(t, r.reason, wb.Reason.None)

	view, ok := handover_view_make(&s, task, [16]u8{0 = 0xee})
	testing.expect(t, ok && view.bound && view.managed && view.rec.phase == .Returned)
	rep := Report {
		op          = .Handover_Show,
		outcome     = .Ok,
		topic       = tp,
		has_version = true,
		version     = s.version,
		handover    = &view,
	}
	b: Buffer
	defer buffer_release(&b)
	render(&rep, false, &b)
	text := string(b.data[:])
	testing.expect(t, strings.contains(text, "handover: bound\n"))
	testing.expect(t, strings.contains(text, "nonce: 0102030405060708090a0b0c0d0e0f10\n"))
	testing.expect(t, !strings.contains(text, "nonce-offered"))
	testing.expect(t, strings.contains(text, "managed: yes\n") && strings.contains(text, "phase: returned\n"))
	testing.expect(t, strings.contains(text, "generation: 1\nattempt: 1\n"))
	testing.expect(t, strings.contains(text, "finding-seq: 3\n"))
	testing.expect(t, strings.contains(text, "entry 1 assign ") && strings.contains(text, "entry 2 deliver ") && strings.contains(text, "entry 3 reject "))
	testing.expect(t, strings.contains(text, `finding="say \"no\""`))
	testing.expect(t, strings.contains(text, "payload-bytes=14"))
	// Payload bytes are never exported, in text or as hex.
	evidence := "evidence bytes"
	testing.expect(t, !strings.contains(text, "evidence bytes") && !strings.contains(text, hex_of(transmute([]u8)evidence)))
	owner_hex := hex_of(owner.key[:])
	testing.expect(t, strings.contains(text, strings.concatenate({"owner: ", owner_hex, "\n"}, context.temp_allocator)))

	b2: Buffer
	defer buffer_release(&b2)
	render(&rep, true, &b2)
	js := string(b2.data[:])
	testing.expect(t, strings.contains(js, `"handover":{"bound":true,`) && strings.contains(js, `"nonce":"0102030405060708090a0b0c0d0e0f10"`))
	testing.expect(t, strings.contains(js, `"phase":"returned"`) && strings.contains(js, `"finding_seq":"3"`))
	testing.expect(t, strings.contains(js, `"finding":"say \"no\""`) && strings.contains(js, `"payload_bytes":14`))
	testing.expect(t, strings.contains(js, `"history":[{"seq":"1","action":"assign"`))
	testing.expect(t, !strings.contains(js, "evidence bytes"))

	// A fence renders both ways and a plain result keeps its exact bytes.
	rep2 := Report {
		op          = .Assign,
		outcome     = .Ok,
		topic       = tp,
		has_version = true,
		version     = 2,
		changed     = true,
		has_fence   = true,
		fence       = f,
	}
	b3: Buffer
	defer buffer_release(&b3)
	render(&rep2, false, &b3)
	t3 := string(b3.data[:])
	testing.expect(t, strings.contains(t3, "generation: 1\nattempt: 1\nphase: active\nentry: "))
	b4: Buffer
	defer buffer_release(&b4)
	render(&rep2, true, &b4)
	testing.expect(t, strings.contains(string(b4.data[:]), `"fence":{"generation":"1","attempt":"1","phase":"active","entry":"`))
	rep3 := Report {
		op      = .Create,
		outcome = .Ok,
		topic   = tp,
	}
	b5: Buffer
	defer buffer_release(&b5)
	render(&rep3, true, &b5)
	testing.expect(t, !strings.contains(string(b5.data[:]), "fence") && !strings.contains(string(b5.data[:]), "handover"))
}
