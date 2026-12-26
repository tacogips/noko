#+test
package workflow_draft_suite

// Workflow drafts through the public API only
// (docs/migration/noko-workflow-draft.md, section 8). The expected values come
// from that document and from hand-written literals. The two revisions below
// are SHA-256 digests computed outside Odin over the parts "source", "team",
// "report" and the document, each after its length as 8 little-endian bytes.

import "core:mem"
import "core:strings"
import "core:testing"

import fr "../../../odin/flowrun"
import we "../../../odin/webeditor"

@(private = "file")
ID_A :: "0123456789abcdef0123456789abcdef"
@(private = "file")
QUOTED_DOC :: "{\"a\":\"\\\"\n"
@(private = "file")
QUOTED_REV :: "89b93c951b9ba2efc99e3cbbee6a0f897198f8d8b35617b3acab96abf7e11505"
@(private = "file")
EMPTY_REV :: "527432ce2a272e5261347d9414b242f396164b4a97c031c019e379c9a19979b4"

@(private = "file")
token :: proc(text: string) -> (id: we.Token) {
	copy(id[:], text)
	return id
}

// A judged result whose document the store takes. On false or a refusal the
// caller frees it.
@(private = "file")
judged :: proc(state: we.Draft_State, document: string) -> we.Checked {
	out, err := make([]u8, len(document), context.allocator)
	if err != nil {return {state = .Failed, reason = "out_of_memory"}}
	copy(out, document)
	return {state = state, document = out}
}

@(private = "file")
finish :: proc(s: ^we.Draft_Store, slot: int, c: we.Checked) -> bool {
	took := we.draft_finish(s, slot, c)
	if !took {delete(c.document, context.allocator)}
	return took
}

@(private = "file")
edit :: proc(s: ^we.Draft_Store, slot: int, expected: string, c: we.Checked) -> we.Status {
	status := we.draft_edit(s, slot, expected, c)
	if status != .Ok {delete(c.document, context.allocator)}
	return status
}

@(private = "file")
start :: proc(t: ^testing.T, s: ^we.Draft_Store, id: string, loc := #caller_location) -> int {
	slot, status := we.draft_room(s)
	testing.expect_value(t, status, we.Status.Ok, loc = loc)
	if status != .Ok {return 0}
	we.draft_begin(s, slot, token(id), "report")
	return slot
}

@(private = "file")
body_of :: proc(s: ^we.Draft_Store, slot: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	we.draft_body(&b, &s.drafts[slot])
	return strings.to_string(b)
}

// The revision of a draft, copied so that a later change cannot alter it.
@(private = "file")
revision_of :: proc(s: ^we.Draft_Store, slot: int) -> string {
	return strings.clone(string(s.drafts[slot].revision[:]), context.temp_allocator)
}

@(test)
routes_are_exact :: proc(t: ^testing.T) {
	Row :: struct {
		method, target: string,
		op: we.Op,
		id: string,
	}
	rows := []Row {
		{"POST", "/api/v1/workflow-editor/drafts", .Draft_Start, ""},
		{"GET", "/api/v1/workflow-editor/drafts/abc", .Draft_Status, "abc"},
		{"POST", "/api/v1/workflow-editor/drafts/abc/edit", .Draft_Edit, "abc"},
		{"POST", "/api/v1/workflow-editor/drafts/abc/save", .Draft_Save, "abc"},
		{"POST", "/api/v1/workflow-editor/drafts/abc/discard", .Draft_Discard, "abc"},
		{"GET", "/api/v1/workflow-editor/drafts", .None, ""},
		{"POST", "/api/v1/workflow-editor/drafts/", .None, ""},
		{"POST", "/api/v1/workflow-editor/drafts/a/b/save", .None, ""},
		{"POST", "/api/v1/workflow-editor/drafts/a/save?x", .None, ""},
		{"POST", "/api/v1/workflow-editor/draftsx", .None, ""},
		{"POST", "/api/v1/workflow-editor/drafts/a", .None, ""},
		{"GET", "/api/v1/workflow-editor/drafts/a/edit", .None, ""},
		{"PUT", "/api/v1/workflow-editor/drafts", .None, ""},
		{"PUT", "/api/v1/workflow-editor/drafts/abc", .None, ""},
		{"POST", "/api/v1/workflow-editor/generations", .None, ""},
	}
	for r in rows {
		route := we.match(r.method, r.target)
		testing.expectf(t, route.op == r.op, "%v %v gave %v", r.method, r.target, route.op)
		if r.op != .None {
			testing.expectf(t, we.text(&route.a) == r.id, "%v %v id", r.method, r.target)
			testing.expectf(t, we.op_is_draft(route.op), "%v is a draft operation", route.op)
			testing.expectf(t, we.op_is_post(route.op) == (r.method == "POST"), "%v post", route.op)
		}
	}
	testing.expect(t, !we.op_is_draft(.Definition) && !we.op_is_draft(.None))
}

@(private = "file")
decode_start :: proc(body: string) -> (we.Draft_Request, we.Status) {
	return we.decode_draft(transmute([]u8)body, {.Source_Id, .Description, .Model}, {.Source_Id, .Description}, context.allocator)
}

@(test)
requests_are_strict :: proc(t: ^testing.T) {
	refused := []string {
		`{"sourceId":"a","sourceId":"b","description":"d"}`,
		`{"sourceId":"a","source\u0049d":"b","description":"d"}`,
		`{"sourceId":"a","description":"d","x":"1"}`,
		`{"sourceId":"a","description":"d","document":"x"}`,
		`{"sourceId":"a","description":null}`,
		`{"sourceId":"a","description":{"a":"b"}}`,
		`{"sourceId":"a","description":["d"]}`,
		`{"sourceId":"a","description":""}`,
		`{"sourceId":"a","description":"d"} x`,
		`{"sourceId":"a","description":"d",}`,
		`{"sourceId":"a"}`,
		`[]`,
		``,
		// A name the compiler can never save, written plainly or escaped.
		`{"sourceId":"_report","description":"d"}`,
		`{"sourceId":"-report","description":"d"}`,
		`{"sourceId":"\u005freport","description":"d"}`,
		`{"sourceId":"\u002dreport","description":"d"}`,
	}
	for body in refused {
		r, status := decode_start(body)
		testing.expectf(t, status == .Invalid, "%q gave %v", body, status)
		we.draft_request_release(&r, context.allocator)
	}
	r, status := decode_start(`{"sourceId":"a","description":"\u0041"}`)
	testing.expect_value(t, status, we.Status.Ok)
	testing.expect_value(t, r.values[.Source_Id], "a")
	testing.expect_value(t, r.values[.Description], "A")
	testing.expect(t, r.present == {.Source_Id, .Description})
	we.draft_request_release(&r, context.allocator)

	for body in ([]string{`{"sourceId":"r_1","description":"d"}`, `{"sourceId":"r-1","description":"d"}`, `{"sourceId":"9","description":"d"}`}) {
		kept, accepted := decode_start(body)
		testing.expectf(t, accepted == .Ok, "%q gave %v", body, accepted)
		we.draft_request_release(&kept, context.allocator)
	}
	prompt, built := we.draft_prompt("report", "d", context.allocator)
	defer delete(prompt)
	testing.expect(t, built && strings.contains(prompt, `"_" or "-", and begin with a letter or a digit.`))
}

@(private = "file")
filled :: proc(prefix: string, byte: u8, count: int, suffix: string) -> string {
	out, err := make([]u8, len(prefix) + count + len(suffix), context.temp_allocator)
	if err != nil {return ""}
	n := copy(out, prefix)
	for i in 0 ..< count {out[n + i] = byte}
	copy(out[n + count:], suffix)
	return string(out)
}

@(test)
limits_are_exact :: proc(t: ^testing.T) {
	Row :: struct {
		body: string,
		want: we.Status,
	}
	rows := []Row {
		{filled(`{"sourceId":"a","description":"`, 'a', 16_384, `"}`), .Ok},
		{filled(`{"sourceId":"a","description":"`, 'a', 16_385, `"}`), .Too_Large},
		{filled(`{"description":"d","sourceId":"`, 'a', 64, `"}`), .Ok},
		{filled(`{"description":"d","sourceId":"`, 'a', 65, `"}`), .Invalid},
		{filled(`{"sourceId":"a","description":"d","model":"`, 'm', 256, `"}`), .Ok},
		{filled(`{"sourceId":"a","description":"d","model":"`, 'm', 257, `"}`), .Invalid},
	}
	for row, i in rows {
		r, status := decode_start(row.body)
		testing.expectf(t, status == row.want, "row %d gave %v", i, status)
		we.draft_request_release(&r, context.allocator)
	}
	Edit :: struct {
		size: int,
		want: we.Status,
	}
	for row in ([]Edit{{524_288, .Ok}, {524_289, .Too_Large}}) {
		body := filled(`{"expectedRevision":"r","document":"`, 'a', row.size, `"}`)
		r, status := we.decode_draft(transmute([]u8)body, {.Expected_Revision, .Document}, {.Expected_Revision, .Document}, context.allocator)
		testing.expectf(t, status == row.want, "document of %d gave %v", row.size, status)
		if status == .Ok {testing.expect_value(t, len(r.values[.Document]), row.size)}
		we.draft_request_release(&r, context.allocator)
	}
	testing.expect(t, !we.model_text_ok("") && !we.model_text_ok("-m") && !we.model_text_ok("a b") && !we.model_text_ok("é"))
	testing.expect(t, we.model_text_ok("claude-x.1/y:z"))
	testing.expect(t, we.document_text_ok("{\t\r\n}") && !we.document_text_ok("{\x00}") && !we.document_text_ok("{\x1b}") && !we.document_text_ok("\xff"))
}

@(test)
one_document_is_extracted :: proc(t: ^testing.T) {
	Row :: struct {
		answer, document: string,
	}
	accepted := []Row {
		{`{"a":1}`, `{"a":1}`},
		{"  {\"a\":1}\n", `{"a":1}`},
		{"```json\n{\"a\":1}\n```", `{"a":1}`},
		{"```\n{}\n```\n", `{}`},
		{"Here it is:\n```json\n{\"a\":1}\n```\nDone.", `{"a":1}`},
	}
	for r in accepted {
		document, ok := we.extract_document(r.answer)
		testing.expectf(t, ok && document == r.document, "%q gave %q %v", r.answer, document, ok)
	}
	refused := []string {
		"```\n{}\n```\n```\n{}\n```",
		"```json\n{}",
		"[1]",
		"```\n[1]\n```",
		"I cannot write that.",
		"",
	}
	for answer in refused {
		_, ok := we.extract_document(answer)
		testing.expectf(t, !ok, "%q was accepted", answer)
	}
}

@(test)
replies_are_exact :: proc(t: ^testing.T) {
	s: we.Draft_Store
	we.draft_store_init(&s, "team", we.DRAFTS, we.DRAFT_TURNS, context.allocator)
	defer we.draft_store_destroy(&s)
	slot := start(t, &s, ID_A)
	testing.expect_value(t, body_of(&s, slot),
		`{"draftId":"0123456789abcdef0123456789abcdef","sourceId":"report","state":"running","revision":null,"document":null,"issue":null,"reason":null,"editable":false}`)

	ready := judged(.Ready, QUOTED_DOC)
	ready.editable = true
	testing.expect(t, finish(&s, slot, ready))
	testing.expect_value(t, body_of(&s, slot),
		`{"draftId":"0123456789abcdef0123456789abcdef","sourceId":"report","state":"ready","revision":"` + QUOTED_REV +
		`","document":"{\"a\":\"\\\"\n","issue":null,"reason":null,"editable":true}`)

	rejected := judged(.Rejected, "")
	rejected.issue = we.issue_text(`bad "x"`)
	testing.expect_value(t, edit(&s, slot, QUOTED_REV, rejected), we.Status.Ok)
	testing.expect_value(t, body_of(&s, slot),
		`{"draftId":"0123456789abcdef0123456789abcdef","sourceId":"report","state":"rejected","revision":"` + EMPTY_REV +
		`","document":"","issue":"bad \"x\"","reason":null,"editable":false}`)

	again := judged(.Ready, QUOTED_DOC)
	testing.expect_value(t, edit(&s, slot, EMPTY_REV, again), we.Status.Ok)
	we.draft_saved(&s, slot)
	testing.expect_value(t, body_of(&s, slot),
		`{"draftId":"0123456789abcdef0123456789abcdef","sourceId":"report","state":"saved","revision":"` + QUOTED_REV +
		`","document":"{\"a\":\"\\\"\n","issue":null,"reason":null,"editable":false}`)

	failed := start(t, &s, ID_A)
	testing.expect(t, finish(&s, failed, {state = .Failed, reason = "timed_out"}))
	testing.expect_value(t, body_of(&s, failed),
		`{"draftId":"0123456789abcdef0123456789abcdef","sourceId":"report","state":"failed","revision":null,"document":null,"issue":null,"reason":"timed_out","editable":false}`)

	_, status := we.draft_discard(&s, failed)
	testing.expect_value(t, status, we.Status.Ok)
	testing.expect_value(t, body_of(&s, failed),
		`{"draftId":"0123456789abcdef0123456789abcdef","sourceId":"report","state":"discarded","revision":null,"document":null,"issue":null,"reason":null,"editable":false}`)
}

@(test)
a_full_reply_fits :: proc(t: ^testing.T) {
	s: we.Draft_Store
	we.draft_store_init(&s, "team", we.DRAFTS, we.DRAFT_TURNS, context.allocator)
	defer we.draft_store_destroy(&s)
	slot := start(t, &s, ID_A)
	full := judged(.Ready, filled("", '"', 524_288, ""))
	testing.expect(t, finish(&s, slot, full))
	body := body_of(&s, slot)
	testing.expectf(t, len(body) > 2 * 524_288 && len(body) <= 2 * 1024 * 1024, "%d bytes", len(body))
}

@(private = "file")
Stage :: enum u8 {
	None,
	Failed,
	Running,
	Ready,
	Rejected,
	Discarded_Live,
	Discarded_Idle,
	Saved,
}

// A store of one slot in the stage, built by the public operations.
@(private = "file")
reach :: proc(t: ^testing.T, s: ^we.Draft_Store, stage: Stage) {
	we.draft_store_init(s, "team", 1, 1, context.allocator)
	if stage == .None {return}
	slot := start(t, s, ID_A)
	switch stage {
	case .None, .Running:
	case .Failed: finish(s, slot, {state = .Failed, reason = "x"})
	case .Ready: finish(s, slot, judged(.Ready, "{}"))
	case .Rejected: finish(s, slot, judged(.Rejected, "{"))
	case .Discarded_Live: _, _ = we.draft_discard(s, slot)
	case .Discarded_Idle:
		_, _ = we.draft_discard(s, slot)
		finish(s, slot, {state = .Failed, reason = "x"})
	case .Saved:
		finish(s, slot, judged(.Ready, "{}"))
		we.draft_saved(s, slot)
	}
}

@(test)
the_states_follow_the_table :: proc(t: ^testing.T) {
	// The table of section 5: what edit, save and discard do from each state,
	// and whether a new draft may begin.
	Row :: struct {
		stage: Stage,
		begins: bool,
		edit, save, discard: we.Status,
		after_discard: we.Draft_State,
		cancel: bool,
	}
	rows := []Row {
		{.None, true, .Conflict, .Conflict, .Ok, .Discarded, false},
		{.Failed, true, .Conflict, .Conflict, .Ok, .Discarded, false},
		{.Running, false, .Conflict, .Conflict, .Ok, .Discarded, true},
		{.Ready, false, .Ok, .Ok, .Ok, .Discarded, false},
		{.Rejected, false, .Ok, .Unsupported, .Ok, .Discarded, false},
		{.Discarded_Live, false, .Conflict, .Conflict, .Ok, .Discarded, true},
		{.Discarded_Idle, true, .Conflict, .Conflict, .Ok, .Discarded, false},
		{.Saved, true, .Conflict, .Conflict, .Conflict, .Saved, false},
	}
	for r in rows {
		s: we.Draft_Store
		reach(t, &s, r.stage)
		_, room := we.draft_room(&s)
		testing.expectf(t, (room == .Ok) == r.begins, "%v begin %v", r.stage, room)
		current := revision_of(&s, 0)
		testing.expectf(t, we.draft_save_check(&s, 0, current) == r.save, "%v save", r.stage)
		if r.edit == .Ok {
			testing.expectf(t, edit(&s, 0, "stale", judged(.Ready, "{}")) == .Conflict, "%v stale edit", r.stage)
			testing.expectf(t, we.draft_save_check(&s, 0, "stale") == .Conflict, "%v stale save", r.stage)
			testing.expectf(t, edit(&s, 0, current, {state = .Failed, reason = "x"}) == .Unavailable, "%v failed edit", r.stage)
			testing.expectf(t, revision_of(&s, 0) == current, "%v a refused edit changed the draft", r.stage)
		}
		testing.expectf(t, edit(&s, 0, current, judged(.Rejected, "{ }")) == r.edit, "%v edit", r.stage)
		if r.edit == .Ok {
			testing.expect_value(t, s.drafts[0].state, we.Draft_State.Rejected)
			testing.expectf(t, edit(&s, 0, revision_of(&s, 0), judged(.Ready, "{}")) == .Ok, "%v edit back", r.stage)
			testing.expect_value(t, s.drafts[0].state, we.Draft_State.Ready)
		}
		we.draft_store_destroy(&s)

		// save from Ready ends in Saved.
		if r.stage == .Ready {
			reach(t, &s, r.stage)
			testing.expect_value(t, we.draft_save_check(&s, 0, revision_of(&s, 0)), we.Status.Ok)
			we.draft_saved(&s, 0)
			testing.expect_value(t, s.drafts[0].state, we.Draft_State.Saved)
			we.draft_store_destroy(&s)
		}

		reach(t, &s, r.stage)
		cancel, discarded := we.draft_discard(&s, 0)
		testing.expectf(t, discarded == r.discard && cancel == r.cancel, "%v discard %v %v", r.stage, discarded, cancel)
		testing.expectf(t, s.drafts[0].state == r.after_discard, "%v after discard %v", r.stage, s.drafts[0].state)
		we.draft_store_destroy(&s)
	}

	// The three answers of a running draft, and of a discarded live one.
	Answer :: struct {
		kind: we.Draft_State,
	}
	for a in ([]Answer{{.Ready}, {.Rejected}, {.Failed}}) {
		s: we.Draft_Store
		reach(t, &s, .Running)
		c := judged(a.kind, "{}") if a.kind != .Failed else we.Checked{state = .Failed, reason = "x"}
		testing.expect(t, finish(&s, 0, c))
		testing.expectf(t, s.drafts[0].state == a.kind && !s.drafts[0].live, "%v answer", a.kind)
		we.draft_store_destroy(&s)

		reach(t, &s, .Discarded_Live)
		late := judged(a.kind, "{}") if a.kind != .Failed else we.Checked{state = .Failed, reason = "x"}
		testing.expectf(t, !finish(&s, 0, late), "%v late answer was taken", a.kind)
		testing.expectf(t, s.drafts[0].state == .Discarded && !s.drafts[0].live, "%v after late answer", a.kind)
		testing.expect_value(t, len(s.drafts[0].document), 0)
		we.draft_store_destroy(&s)
	}

	s: we.Draft_Store
	reach(t, &s, .Running)
	defer we.draft_store_destroy(&s)
	found, ok := we.draft_find(&s, ID_A)
	testing.expect(t, ok && found == 0)
	_, other := we.draft_find(&s, "ffffffffffffffffffffffffffffffff")
	testing.expect(t, !other)
}

@(test)
slots_are_bounded_and_reused_oldest_first :: proc(t: ^testing.T) {
	testing.expect_value(t, we.DRAFTS, 16)
	testing.expect_value(t, we.DRAFT_TURNS, 2)
	s: we.Draft_Store
	we.draft_store_init(&s, "team", we.DRAFTS, we.DRAFT_TURNS, context.allocator)
	defer we.draft_store_destroy(&s)
	first := start(t, &s, ID_A)
	second := start(t, &s, ID_A)
	testing.expect(t, first == 0 && second == 1)
	_, busy := we.draft_room(&s)
	testing.expect_value(t, busy, we.Status.Unavailable)
	testing.expect(t, finish(&s, first, {state = .Failed, reason = "x"}))
	testing.expect(t, finish(&s, second, {state = .Failed, reason = "x"}))

	// Unused slots go first, then the failed ones, so slot k gets serial k+1
	// for k from 2 to 15 and slots 0 and 1 get 17 and 18.
	for i in 0 ..< 16 {
		slot := start(t, &s, ID_A)
		want := i + 2 if i < 14 else i - 14
		testing.expectf(t, slot == want, "start %d took slot %d, want %d", i, slot, want)
		testing.expect(t, finish(&s, slot, judged(.Ready, "{}")))
	}
	before: [we.DRAFTS]we.Draft_State
	serials: [we.DRAFTS]u64
	for d, i in s.drafts {before[i], serials[i] = d.state, d.serial}
	refused_slot, full := we.draft_room(&s)
	testing.expect(t, full == .Unavailable && refused_slot < 0)
	for d, i in s.drafts {
		testing.expectf(t, d.state == before[i] && d.serial == serials[i] && !d.live, "slot %d changed", i)
	}
	_, _ = we.draft_discard(&s, 5)
	_, _ = we.draft_discard(&s, 3)
	_, _ = we.draft_discard(&s, 0)
	oldest, again := we.draft_room(&s)
	testing.expect(t, again == .Ok && oldest == 3)

	// A discarded draft keeps its slot while its turn is live.
	held := start(t, &s, ID_A)
	_, _ = we.draft_discard(&s, held)
	next, open := we.draft_room(&s)
	testing.expectf(t, open == .Ok && next != held, "slot %d reused while live", next)

	bounded: we.Draft_Store
	we.draft_store_init(&bounded, "team", 2, 1, context.allocator)
	defer we.draft_store_destroy(&bounded)
	_ = start(t, &bounded, ID_A)
	_, one := we.draft_room(&bounded)
	testing.expect_value(t, one, we.Status.Unavailable)
}

// Fails the allocation whose number reaches limit and every later one.
@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	count, limit: int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count >= f.limit {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
failed_allocation_keeps_the_draft :: proc(t: ^testing.T) {
	s: we.Draft_Store
	we.draft_store_init(&s, "team", we.DRAFTS, we.DRAFT_TURNS, context.allocator)
	defer we.draft_store_destroy(&s)
	slot := start(t, &s, ID_A)
	testing.expect(t, finish(&s, slot, judged(.Ready, "{}")))
	kept := strings.clone(body_of(&s, slot), context.temp_allocator)

	body := `{"sourceId":"a","description":"d","model":"m"}`
	for limit in 1 ..= 3 {
		f := Failing{backing = context.allocator, limit = limit}
		a := mem.Allocator{procedure = failing_proc, data = &f}
		r, status := we.decode_draft(transmute([]u8)body, {.Source_Id, .Description, .Model}, {.Source_Id, .Description}, a)
		testing.expectf(t, status == .Unavailable, "failure at %d gave %v", limit, status)
		we.draft_request_release(&r, a)
	}
	f := Failing{backing = context.allocator, limit = 1}
	_, built := we.draft_prompt("report", "d", mem.Allocator{procedure = failing_proc, data = &f})
	testing.expect(t, !built)
	testing.expect_value(t, body_of(&s, slot), kept)

	prompt, ok := we.draft_prompt("report", "Summarize the news.", context.allocator)
	defer delete(prompt, context.allocator)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(prompt, "\n\nThe \"id\" of this workflow is \"report\".\n\nDescription:\nSummarize the news.\n"))
}

@(test)
the_example_is_a_workflow :: proc(t: ^testing.T) {
	data := transmute([]u8)string(we.DRAFT_EXAMPLE)
	plan, code := fr.plan_compile(data, context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect(t, we.root_id_is(data, "example"))
	fr.plan_release(&plan)
}
