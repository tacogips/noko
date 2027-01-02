#+test
#+build darwin
package webhost

// Workflow draft journeys over a private synthetic project with a fake agent
// (docs/migration/noko-workflow-draft.md, section 8). check_drafts is called
// from a test that the older gates list by name. Expected states, issues and
// bytes are written here from section 3.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import we "../webeditor"

@(private = "file")
DRAFTS_URL :: "/api/v1/workflow-editor/drafts"

// A literal workflow with the given root id, step id and node members.
@(private = "file")
doc_of :: proc(id, step, node: string) -> string {
	return strings.concatenate({
		`{"format":"noko-local-v1","id":"`, id, `","entryStepId":"`, step,
		`","nodes":[{"id":"n",`, node, `}],"steps":[{"id":"`, step, `","nodeId":"n"}],"transitions":[]}`,
	}, context.temp_allocator)
}

@(private = "file")
GOOD_NODE :: `"kind":"literal","text":"hi"`

@(private = "file")
AGENT_DOC :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"},{"id":"w","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"w"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(private = "file")
Fake :: struct {
	starts, cancels, stops: int,
	refuse:                 we.Status, // start answers this when it is not Ok
	outcome:                [we.DRAFTS]Draft_Outcome,
	answer:                 [we.DRAFTS]string, // borrowed literals
	last_slot:              int,
}

@(private = "file")
fake_start :: proc(user: rawptr, launch: ^Draft_Launch) -> we.Status {
	f := (^Fake)(user)
	if f.refuse != .Ok {return f.refuse}
	f.starts += 1
	f.last_slot = launch.slot
	f.outcome[launch.slot] = .Running
	return .Ok
}

@(private = "file")
fake_poll :: proc(user: rawptr, slot: int, allocator := context.allocator) -> (outcome: Draft_Outcome, answer: string, reason: string) {
	f := (^Fake)(user)
	if f.outcome[slot] == .Running {return .Running, "", ""}
	if f.outcome[slot] == .Failed {return .Failed, "", "timed_out"}
	text, err := strings.clone(f.answer[slot], allocator)
	if err != nil {return .Failed, "", "out_of_memory"}
	return .Answered, text, ""
}

@(private = "file")
fake_cancel :: proc(user: rawptr, slot: int) {
	(^Fake)(user).cancels += 1
}

@(private = "file")
fake_stop :: proc(user: rawptr) {
	(^Fake)(user).stops += 1
}

@(private = "file")
fake_drafter :: proc(f: ^Fake) -> Drafter {
	return {user = f, start = fake_start, poll = fake_poll, cancel = fake_cancel, stop = fake_stop}
}

@(private = "file")
send :: proc(t: ^testing.T, e: ^Editor, method, target, body: string, want: int, loc := #caller_location) -> string {
	route := we.match(method, target)
	testing.expect(t, route.op != .None, loc = loc)
	out := strings.builder_make(context.temp_allocator)
	status := editor_handle(e, &route, "team", transmute([]u8)body, &out)
	testing.expectf(t, status == want, "%v %v: %v %v", method, target, status, strings.to_string(out), loc = loc)
	return strings.to_string(out)
}

@(private = "file")
member_of :: proc(reply, name: string) -> string {
	key := strings.concatenate({`"`, name, `":"`}, context.temp_allocator)
	at := strings.index(reply, key)
	if at < 0 {return ""}
	rest := reply[at + len(key):]
	return rest[:max(strings.index_byte(rest, '"'), 0)]
}

@(private = "file")
quoted_json :: proc(text: string) -> string {
	out, _ := strings.replace_all(text, `"`, `\"`, context.temp_allocator)
	return out
}

@(private = "file")
begin :: proc(t: ^testing.T, e: ^Editor, source: string, loc := #caller_location) -> string {
	body := strings.concatenate({`{"sourceId":"`, source, `","description":"Say hi."}`}, context.temp_allocator)
	reply := send(t, e, "POST", DRAFTS_URL, body, 202, loc)
	testing.expect(t, strings.contains(reply, `"state":"running"`), loc = loc)
	return member_of(reply, "draftId")
}

@(private = "file")
answer_with :: proc(e: ^Editor, f: ^Fake, text: string) {
	f.outcome[f.last_slot] = .Answered
	f.answer[f.last_slot] = text
	_ = editor_advance(e)
}

@(private = "file")
show :: proc(t: ^testing.T, e: ^Editor, id: string, loc := #caller_location) -> string {
	return send(t, e, "GET", strings.concatenate({DRAFTS_URL, "/", id}, context.temp_allocator), "", 200, loc)
}

@(private = "file")
act :: proc(t: ^testing.T, e: ^Editor, id, verb, body: string, want: int, loc := #caller_location) -> string {
	return send(t, e, "POST", strings.concatenate({DRAFTS_URL, "/", id, "/", verb}, context.temp_allocator), body, want, loc)
}

@(private = "file")
save_body :: proc(revision: string) -> string {
	return strings.concatenate({`{"expectedRevision":"`, revision, `"}`}, context.temp_allocator)
}

@(private = "file")
present :: proc(fd: i32, path: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(posix.FD(fd), path, &st, {.SYMLINK_NOFOLLOW}) == .OK
}

@(private = "file")
source_bytes_are :: proc(t: ^testing.T, e: ^Editor, source, want: string, loc := #caller_location) {
	project, status := editor_lock(e)
	testing.expect(t, status == .Ok, loc = loc)
	defer close_fd(project)
	data, read := load_source(e, project, source)
	defer delete(data, e.allocator)
	testing.expectf(t, read == .Ok && string(data) == want, "%v: %v %q", source, read, string(data), loc = loc)
}

@(private = "file")
nothing_started :: proc(t: ^testing.T, e: ^Editor, f: ^Fake, loc := #caller_location) {
	testing.expect_value(t, f.starts, 0, loc = loc)
	for d in e.drafts.store.drafts {
		testing.expect(t, d.state == .None && !d.live, loc = loc)
	}
}

// A ready draft of a literal workflow, and its revision.
@(private = "file")
ready :: proc(t: ^testing.T, e: ^Editor, f: ^Fake, source: string, loc := #caller_location) -> (id, revision: string) {
	id = strings.clone(begin(t, e, source, loc), context.temp_allocator)
	answer_with(e, f, doc_of(source, "s", GOOD_NODE))
	reply := show(t, e, id, loc)
	testing.expectf(t, strings.contains(reply, `"state":"ready"`), "%v", reply, loc = loc)
	return id, strings.clone(member_of(reply, "revision"), context.temp_allocator)
}

@(test)
editor_draft_launch_recovery :: proc(t: ^testing.T) {
	check_refused_starts(t)
}

@(test)
editor_draft_save_recovery :: proc(t: ^testing.T) {
	check_saves(t)
}

@(private)
check_drafts :: proc(t: ^testing.T) {
	check_refused_starts(t)
	check_answers(t)
	check_saves(t)
	check_edit_judgment(t)
}

// Refuses every allocation of one size.
// lifetime: the test restores the editor's allocator before the editor closes.
@(private = "file")
Deny :: struct {
	backing:       mem.Allocator,
	size, refused: int,
}

@(private = "file")
deny_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	d := (^Deny)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == d.size {
		d.refused += 1
		return nil, .Out_Of_Memory
	}
	return d.backing.procedure(d.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A stale edit compiles nothing and a judged one compiles once. A refused graph
// keeps the old draft, and the same edit then succeeds.
@(private = "file")
check_edit_judgment :: proc(t: ^testing.T) {
	project: Project
	root := project_make(t, &project)
	defer {
		close_fd(project.fd)
		_ = fr.remove_child(root)
	}
	fake: Fake
	e, ok := editor_open({root, true}, "team", 6, context.allocator, fake_drafter(&fake))
	testing.expect(t, ok)
	if !ok {return}
	defer editor_close(e)

	id, revision := ready(t, e, &fake, "report")
	changed := doc_of("report", "s", `"kind":"literal","text":"changed"`)
	stale := strings.concatenate({`{"expectedRevision":"stale","document":"`, quoted_json(changed), `"}`}, context.temp_allocator)
	body := strings.concatenate({`{"expectedRevision":"`, revision, `","document":"`, quoted_json(changed), `"}`}, context.temp_allocator)

	test_compiles = 0
	_ = act(t, e, id, "edit", stale, 409)
	testing.expect_value(t, test_compiles, 0)

	original := e.allocator
	deny := Deny{backing = original, size = size_of(we.Graph)}
	e.allocator = mem.Allocator{deny_proc, &deny}
	_ = act(t, e, id, "edit", body, 503)
	e.allocator = original
	testing.expect_value(t, deny.refused, 1)
	kept := show(t, e, id)
	testing.expect_value(t, member_of(kept, "revision"), revision)
	testing.expect_value(t, member_of(kept, "state"), "ready")
	testing.expectf(t, strings.contains(kept, quoted_json(`"text":"hi"`)) && !strings.contains(kept, "changed"), "%v", kept)

	test_compiles = 0
	edited := act(t, e, id, "edit", body, 200)
	testing.expect_value(t, test_compiles, 1)
	testing.expect_value(t, member_of(edited, "state"), "ready")
	testing.expect(t, strings.contains(edited, `"editable":true`) && strings.contains(edited, "changed"))
	_ = act(t, e, id, "edit", body, 409)
}

@(private = "file")
check_refused_starts :: proc(t: ^testing.T) {
	project: Project
	root := project_make(t, &project)
	defer {
		close_fd(project.fd)
		_ = fr.remove_child(root)
	}
	start_body := `{"sourceId":"demo","description":"x"}`

	fake: Fake
	e, ok := editor_open({root, true}, "team", 1, context.allocator, fake_drafter(&fake))
	testing.expect(t, ok)
	if !ok {return}
	reply := send(t, e, "POST", DRAFTS_URL, start_body, 409)
	testing.expect_value(t, member_of(reply, "error"), "conflict")
	nothing_started(t, e, &fake)
	for body in ([]string{
		`{"sourceId":"new","description":"a\u0001"}`,
		`{"sourceId":"a.b","description":"x"}`,
		`{"sourceId":"new","description":"x","model":"-m"}`,
	}) {
		_ = send(t, e, "POST", DRAFTS_URL, body, 400)
	}
	fake.refuse = .Invalid
	_ = send(t, e, "POST", DRAFTS_URL, `{"sourceId":"new","description":"x","model":"m"}`, 400)
	fake.refuse = .Unavailable
	_ = send(t, e, "POST", DRAFTS_URL, `{"sourceId":"new","description":"x"}`, 503)
	nothing_started(t, e, &fake)
	_ = send(t, e, "GET", DRAFTS_URL + "/0123456789abcdef0123456789abcdef", "", 404)
	source_bytes_are(t, e, "demo", SOURCE)
	fake.refuse = .Ok
	id := begin(t, e, "new")
	_ = act(t, e, id, "discard", `{}`, 200)
	answer_with(e, &fake, doc_of("new", "s", GOOD_NODE))
	testing.expect_value(t, fake.starts, 1)
	for d in e.drafts.store.drafts {
		testing.expect(t, !d.live)
	}
	editor_close(e)
	testing.expect_value(t, fake.stops, 1)

	read_only_fake: Fake
	read_only, opened := editor_open({root, false}, "team", 2, context.allocator, fake_drafter(&read_only_fake))
	testing.expect(t, opened)
	if opened {
		denied := send(t, read_only, "POST", DRAFTS_URL, `{"sourceId":"new","description":"x"}`, 403)
		testing.expect_value(t, member_of(denied, "error"), "write_denied")
		nothing_started(t, read_only, &read_only_fake)
		editor_close(read_only)
	}

	without, mounted := editor_open({root, true}, "team", 3, context.allocator)
	testing.expect(t, mounted)
	if mounted {
		refused := send(t, without, "POST", DRAFTS_URL, `{"sourceId":"new","description":"x"}`, 503)
		testing.expect_value(t, member_of(refused, "error"), "agent_unavailable")
		editor_close(without)
	}
}

@(private = "file")
check_answers :: proc(t: ^testing.T) {
	project: Project
	root := project_make(t, &project)
	defer {
		close_fd(project.fd)
		_ = fr.remove_child(root)
	}
	fake: Fake
	e, ok := editor_open({root, true}, "team", 4, context.allocator, fake_drafter(&fake))
	testing.expect(t, ok)
	if !ok {return}
	defer editor_close(e)

	Row :: struct {
		answer, state, issue: string,
		editable: bool,
	}
	good := doc_of("report", "s", GOOD_NODE)
	rows := []Row {
		{good, "ready", "", true},
		{strings.concatenate({"```json\n", good, "\n```"}, context.temp_allocator), "ready", "", true},
		{"I will not write that.", "rejected", "the answer holds no single workflow document", false},
		{doc_of("other", "s", GOOD_NODE), "rejected", "the workflow id must equal the source id", false},
		{doc_of("report", "a.b", GOOD_NODE), "rejected", "step and node ids must be 1 to 64 letters, digits, '_' or '-'", false},
		{doc_of("report", "s", `"kind":"literal"`), "rejected", "nodes[0].text", false},
		{"{not json", "rejected", "the workflow document is not valid JSON", false},
		{AGENT_DOC, "ready", "", false},
	}
	for r, i in rows {
		id := strings.clone(begin(t, e, "report"), context.temp_allocator)
		answer_with(e, &fake, r.answer)
		reply := show(t, e, id)
		testing.expectf(t, member_of(reply, "state") == r.state, "row %d: %v", i, reply)
		testing.expectf(t, strings.contains(reply, `"editable":true`) == r.editable, "row %d editable: %v", i, reply)
		if r.state == "rejected" {
			testing.expectf(t, strings.contains(reply, r.issue), "row %d issue: %v", i, reply)
		} else {
			testing.expectf(t, strings.contains(reply, `"issue":null`), "row %d: %v", i, reply)
		}
		_ = act(t, e, id, "discard", `{}`, 200)
	}

	// A failed turn carries its reason and no document.
	lost := strings.clone(begin(t, e, "report"), context.temp_allocator)
	fake.outcome[fake.last_slot] = .Failed
	_ = editor_advance(e)
	reply := show(t, e, lost)
	testing.expect_value(t, member_of(reply, "state"), "failed")
	testing.expect_value(t, member_of(reply, "reason"), "timed_out")
	testing.expect(t, strings.contains(reply, `"document":null`))

	// An answer after a discard changes nothing, and the slot is free.
	cancels := fake.cancels
	late := strings.clone(begin(t, e, "report"), context.temp_allocator)
	slot := fake.last_slot
	discarded := act(t, e, late, "discard", `{}`, 200)
	testing.expect_value(t, member_of(discarded, "state"), "discarded")
	testing.expect_value(t, fake.cancels, cancels + 1)
	testing.expect(t, e.drafts.store.drafts[slot].live)
	answer_with(e, &fake, good)
	testing.expect_value(t, member_of(show(t, e, late), "state"), "discarded")
	testing.expect(t, !e.drafts.store.drafts[slot].live)
	_ = act(t, e, late, "save", save_body("x"), 409)

	// A hand edit repairs a rejected draft. A control character is refused.
	bad := strings.clone(begin(t, e, "report"), context.temp_allocator)
	answer_with(e, &fake, "no document")
	revision := strings.clone(member_of(show(t, e, bad), "revision"), context.temp_allocator)
	_ = act(t, e, bad, "save", save_body(revision), 400)
	_ = act(t, e, bad, "edit", strings.concatenate({`{"expectedRevision":"`, revision, `","document":"{\u0001}"}`}, context.temp_allocator), 400)
	edit_body := strings.concatenate({`{"expectedRevision":"`, revision, `","document":"`, quoted_json(good), `"}`}, context.temp_allocator)
	repaired := act(t, e, bad, "edit", edit_body, 200)
	testing.expect_value(t, member_of(repaired, "state"), "ready")
	testing.expect(t, strings.contains(repaired, `"editable":true`))
	_ = act(t, e, bad, "edit", edit_body, 409)
}

@(private = "file")
check_saves :: proc(t: ^testing.T) {
	project: Project
	root := project_make(t, &project)
	defer {
		close_fd(project.fd)
		_ = fr.remove_child(root)
	}
	fake: Fake
	e, ok := editor_open({root, true}, "team", 5, context.allocator, fake_drafter(&fake))
	testing.expect(t, ok)
	if !ok {return}
	defer editor_close(e)
	stage_path: cstring = "team/sources/.draft-stage"

	id, revision := ready(t, e, &fake, "report")
	body := save_body(revision)
	_ = act(t, e, id, "save", save_body("stale"), 409)

	e.fault = .Fail_Staged
	failed := act(t, e, id, "save", body, 503)
	testing.expect_value(t, member_of(failed, "error"), "unavailable")
	testing.expect(t, !present(project.fd, "team/sources/report") && !present(project.fd, stage_path))
	testing.expect_value(t, member_of(show(t, e, id), "state"), "ready")

	e.fault = .Stop_Staged
	_ = act(t, e, id, "save", body, 503)
	testing.expect(t, !present(project.fd, "team/sources/report") && present(project.fd, stage_path))

	// The next save clears the abandoned stage, publishes and reports the
	// unconfirmed sync.
	e.fault = .Stop_Published
	uncertain := act(t, e, id, "save", body, 503)
	testing.expect_value(t, member_of(uncertain, "error"), "publication_uncertain")
	testing.expect(t, !present(project.fd, stage_path))
	testing.expect_value(t, member_of(show(t, e, id), "state"), "saved")
	source_bytes_are(t, e, "report", doc_of("report", "s", GOOD_NODE))
	_ = act(t, e, id, "discard", `{}`, 409)
	e.fault = .None

	second, second_revision := ready(t, e, &fake, "second")
	saved := act(t, e, second, "save", save_body(second_revision), 200)
	testing.expect_value(t, member_of(saved, "state"), "saved")
	source_bytes_are(t, e, "second", doc_of("second", "s", GOOD_NODE))

	// An empty folder of the source name appears after the draft started. A
	// plain rename would replace it.
	taken, taken_revision := ready(t, e, &fake, "taken")
	testing.expect(t, posix.mkdirat(posix.FD(project.fd), "team/sources/taken", transmute(posix.mode_t)u16(0o700)) == .OK)
	conflict := act(t, e, taken, "save", save_body(taken_revision), 409)
	testing.expect_value(t, member_of(conflict, "error"), "conflict")
	testing.expect(t, present(project.fd, "team/sources/taken") && !present(project.fd, "team/sources/taken/workflow.json"))
	testing.expect(t, !present(project.fd, stage_path))
	testing.expect_value(t, member_of(show(t, e, taken), "state"), "ready")

	// A stage that is a link or a file is refused and stays.
	third, third_revision := ready(t, e, &fake, "third")
	testing.expect(t, posix.symlinkat("demo", posix.FD(project.fd), stage_path) == .OK)
	_ = act(t, e, third, "save", save_body(third_revision), 500)
	testing.expect(t, present(project.fd, stage_path) && !present(project.fd, "team/sources/third"))
	testing.expect(t, present(project.fd, "team/sources/demo/workflow.json"))
	testing.expect(t, posix.unlinkat(posix.FD(project.fd), stage_path, {}) == .OK)
	fd := i32(posix.openat(posix.FD(project.fd), stage_path, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
	testing.expect(t, fd >= 0)
	close_fd(fd)
	_ = act(t, e, third, "save", save_body(third_revision), 500)
	testing.expect(t, present(project.fd, stage_path) && !present(project.fd, "team/sources/third"))
	check_stage_closes(t)
}

// A save whose staged file or folder does not close publishes nothing.
@(private = "file")
check_stage_closes :: proc(t: ^testing.T) {
	project: Project
	root := project_make(t, &project)
	defer {
		close_fd(project.fd)
		_ = fr.remove_child(root)
	}
	fake: Fake
	e, ok := editor_open({root, true}, "team", 6, context.allocator, fake_drafter(&fake))
	testing.expect(t, ok)
	if !ok {return}
	defer editor_close(e)
	defer test_stage_close = {}
	stage_path: cstring = "team/sources/.draft-stage"

	id, revision := ready(t, e, &fake, "report")
	// The first stage close is the file, the second the folder.
	for fail_at in 1 ..= 2 {
		test_stage_close = {fail_at = fail_at}
		failed := act(t, e, id, "save", save_body(revision), 503)
		testing.expect_value(t, member_of(failed, "error"), "unavailable")
		testing.expect_value(t, test_stage_close.calls, 2)
		testing.expect(t, !present(project.fd, "team/sources/report") && !present(project.fd, stage_path))
		reply := show(t, e, id)
		testing.expect_value(t, member_of(reply, "state"), "ready")
		testing.expect_value(t, member_of(reply, "revision"), revision)
	}
	test_stage_close = {}
	saved := act(t, e, id, "save", save_body(revision), 200)
	testing.expect_value(t, member_of(saved, "state"), "saved")
	testing.expect_value(t, test_stage_close.calls, 2)
	source_bytes_are(t, e, "report", doc_of("report", "s", GOOD_NODE))
}
