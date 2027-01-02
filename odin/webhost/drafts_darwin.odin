#+build darwin
package webhost

// Workflow drafts in the editor mount (docs/migration/noko-workflow-draft.md).
// Decisions are in ../webeditor. The agent is behind Drafter; nothing here
// starts a process.

import "core:strings"
import "core:sys/posix"
import fp "../flowplan"
import fr "../flowrun"
import we "../webeditor"

// Everything is borrowed for the call. slot is below we.DRAFTS and has no turn.
Draft_Launch :: struct {
	slot:   int,
	id:     string,
	prompt: string,
	model:  string, // "" selects the configured model
}

Draft_Outcome :: enum u8 {
	Running,
	Answered,
	Failed,
}

// Borrowed until serve returns. The zero value means no agent. All calls come
// from the listener thread. start answers Ok, Invalid (model) or Unavailable,
// and only Ok leaves a turn. poll returns Answered or Failed once, after the
// worker is joined. answer is owned by the caller through allocator, reason is
// static. cancel only asks. stop cancels and joins every turn.
Drafter :: struct {
	user:   rawptr,
	start:  proc(user: rawptr, launch: ^Draft_Launch) -> we.Status,
	poll:   proc(user: rawptr, slot: int, allocator := context.allocator) -> (outcome: Draft_Outcome, answer: string, reason: string),
	cancel: proc(user: rawptr, slot: int),
	stop:   proc(user: rawptr),
}

// A fresh random name of 32 lowercase hexadecimal digits.
draft_token :: proc() -> (we.Token, bool) {
	return new_token()
}

@(private)
Drafts :: struct {
	store: we.Draft_Store,
	agent: Drafter,
}

foreign import drafts_libc "system:c"

@(default_calling_convention = "c")
foreign drafts_libc {
	@(private, link_name = "renameatx_np")
	draft_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
DRAFT_RENAME_EXCL :: 4
@(private)
DRAFT_STAGE :: ".draft-stage"

@(private)
ISSUE_NO_DOCUMENT :: "the answer holds no single workflow document"
@(private)
ISSUE_TOO_LARGE :: "the workflow document is larger than 524288 bytes"
@(private)
ISSUE_TEXT :: "the workflow document holds a character that is not allowed"
@(private)
ISSUE_JSON :: "the workflow document is not valid JSON"
@(private)
ISSUE_LIMIT :: "the workflow document exceeds a size limit"
@(private)
ISSUE_FORMAT :: "the document does not follow the noko-local-v1 workflow format"
@(private)
ISSUE_ID :: "the workflow id must equal the source id"
@(private)
ISSUE_STEP_ID :: "step and node ids must be 1 to 64 letters, digits, '_' or '-'"

@(private)
drafts_stop :: proc(e: ^Editor) {
	d := &e.drafts
	if d.agent.stop != nil {d.agent.stop(d.agent.user)}
	we.draft_store_destroy(&d.store)
}

@(private)
drafts_advance :: proc(e: ^Editor, judge: proc(e: ^Editor, slot: int, answer: string, user: rawptr) -> we.Checked = nil, user: rawptr = nil) {
	d := &e.drafts
	if d.agent.poll == nil {return}
	for slot in 0 ..< d.store.capacity {
		if !d.store.drafts[slot].live {continue}
		outcome, answer, reason := d.agent.poll(d.agent.user, slot, e.allocator)
		if outcome == .Running {continue}
		checked := we.Checked{state = .Failed, reason = reason}
		if outcome == .Answered && d.store.drafts[slot].state == .Running {
			if judge != nil {
				checked = judge(e, slot, answer, user)
			} else {
				checked = draft_answer(e, slot, answer)
			}
		}
		delete(answer, e.allocator)
		if !we.draft_finish(&d.store, slot, checked) {delete(checked.document, e.allocator)}
	}
}

@(private)
draft_answer :: proc(e: ^Editor, slot: int, answer: string) -> we.Checked {
	source := we.text(&e.drafts.store.drafts[slot].source)
	document, found := we.extract_document(answer)
	return draft_judge(e, source, document) if found else draft_rejected(ISSUE_NO_DOCUMENT)
}

@(private)
draft_rejected :: proc(issue: string) -> we.Checked {
	return {state = .Rejected, issue = we.issue_text(issue)}
}

// Judge one document with the grammar of noko workflow run. The result owns a
// copy of every document that the reply can carry.
@(private)
draft_judge :: proc(e: ^Editor, source, document: string) -> we.Checked {
	if len(document) > we.DRAFT_MAX {return draft_rejected(ISSUE_TOO_LARGE)}
	if !we.document_text_ok(document) {return draft_rejected(ISSUE_TEXT)}
	kept, err := make([]u8, len(document), e.allocator)
	if err != nil {return {state = .Failed, reason = "out_of_memory"}}
	copy(kept, document)
	checked := we.Checked{state = .Ready, document = kept}
	issue := ""
	plan, code := editor_compile(kept, e.allocator)
	// The one plan serves the identifier rules and the editor projection.
	defer if code == .None {fr.plan_release(&plan)}
	#partial switch code {
	case .None:
		if !we.root_id_is(kept, source) {issue = ISSUE_ID}
		for i in 0 ..< plan.n_steps {
			step := u32(i)
			if !we.public_id(fr.plan_step_id(plan, step)) || !we.public_id(fr.plan_node_id(plan, step)) {issue = ISSUE_STEP_ID}
		}
	case .Limit: issue = ISSUE_LIMIT
	case .Invalid_Json: issue = ISSUE_JSON
	case .Invalid_Plan:
		issue = ISSUE_FORMAT
		other, diagnostic := fp.compile(kept, nil, e.allocator)
		if other != nil {
			fp.release(&other)
			break
		}
		if diagnostic.code == .Out_Of_Memory {
			delete(kept, e.allocator)
			return {state = .Failed, reason = "out_of_memory"}
		}
		text: [we.ISSUE_MAX]u8
		if n, ok := fp.format_diagnostic(diagnostic, text[:]); ok {
			checked.state, checked.issue = .Rejected, we.issue_text(string(text[:n]))
			return checked
		}
	case:
		delete(kept, e.allocator)
		return {state = .Failed, reason = "out_of_memory" if code == .Out_Of_Memory else "check_failed"}
	}
	if issue != "" {
		checked.state, checked.issue = .Rejected, we.issue_text(issue)
		return checked
	}
	graph, graph_err := new(we.Graph, e.allocator)
	if graph_err != nil {
		delete(kept, e.allocator)
		return {state = .Failed, reason = "out_of_memory"}
	}
	defer free(graph, e.allocator)
	checked.editable = code == .None && project_graph(plan, kept, source, graph) == .Ok
	return checked
}

// Missing means that the name is free.
@(private)
draft_source_state :: proc(project: i32, source: string) -> we.Status {
	sources, found := open_private(project, "sources")
	if found != .Ok {return .Unavailable if found == .Missing else found}
	defer close_fd(sources)
	name: [we.ID_MAX + 8]u8
	st: posix.stat_t
	if posix.fstatat(posix.FD(sources), record_name(&name, source, ""), &st, {.SYMLINK_NOFOLLOW}) == .OK {return .Conflict}
	return .Missing if posix.errno() == .ENOENT else .Corrupt
}

@(private)
draft_start :: proc(e: ^Editor, request: ^we.Draft_Request, out: ^strings.Builder) -> we.Status {
	d := &e.drafts
	source := request.values[.Source_Id]
	if d.agent.start == nil {return .No_Agent}
	project, locked := editor_lock(e)
	if locked != .Ok {return locked}
	defer close_fd(project)
	slot, status := draft_start_locked(e, project, source, request.values[.Description], request.values[.Model])
	if status == .Accepted {we.draft_body(out, &d.store.drafts[slot])}
	return status
}

@(private)
draft_start_locked :: proc(e: ^Editor, project: i32, source, description, model: string, gate := Author_Admission{}) -> (int, we.Status) {
	if state := draft_source_state(project, source); state != .Missing {return -1, state}
	prompt, built := we.draft_prompt(source, description, e.allocator)
	if !built {return -1, .Unavailable}
	defer delete(prompt, e.allocator)
	return draft_launch(e, source, prompt, model, gate)
}

@(private)
draft_launch :: proc(e: ^Editor, source, prompt, model: string, gate := Author_Admission{}) -> (int, we.Status) {
	d := &e.drafts
	if d.agent.start == nil {return -1, .No_Agent}
	slot, room := we.draft_room(&d.store)
	if room != .Ok {return -1, room}
	if d.store.serial == max(u64) {return -1, .Unavailable}
	id, minted := new_token()
	if !minted {return -1, .Unavailable}
	if gate.check != nil && !gate.check(gate.user) {return -1, .Denied}
	launch := Draft_Launch{slot, string(id[:]), prompt, model}
	if started := d.agent.start(d.agent.user, &launch); started != .Ok {return -1, started}
	we.draft_begin(&d.store, slot, id, source)
	return slot, .Accepted
}

@(private)
draft_edit :: proc(e: ^Editor, slot: int, request: ^we.Draft_Request, out: ^strings.Builder) -> we.Status {
	status := draft_edit_document(e, slot, request.values[.Expected_Revision], request.values[.Document])
	if status == .Ok {we.draft_body(out, &e.drafts.store.drafts[slot])}
	return status
}

@(private)
draft_edit_document :: proc(e: ^Editor, slot: int, expected, document: string) -> we.Status {
	store := &e.drafts.store
	if !we.document_text_ok(document) {return .Invalid}
	// A stale edit is refused before anything is compiled.
	// we.draft_edit applies the same guard again when it takes the judgment.
	current := &store.drafts[slot]
	if (current.state != .Ready && current.state != .Rejected) ||
	   string(current.revision[:]) != expected {return .Conflict}
	checked := draft_judge(e, we.text(&store.drafts[slot].source), document)
	status := we.draft_edit(store, slot, expected, checked)
	if status != .Ok {
		delete(checked.document, e.allocator)
		return status
	}
	return .Ok
}

// Remove an abandoned stage, only when it is our private folder and file.
@(private)
draft_stage_clear :: proc(sources: i32) -> bool {
	stage, found := open_private(sources, DRAFT_STAGE)
	if found == .Missing {return true}
	if found != .Ok {return false}
	defer close_fd(stage)
	return recover_stage(stage, "workflow.json") &&
	       posix.unlinkat(posix.FD(sources), DRAFT_STAGE, {.REMOVEDIR}) == .OK
}

// True only when the stage, its file and both of their closes succeeded.
@(private)
draft_stage_fill :: proc(sources: i32, document: []u8) -> bool {
	if posix.mkdirat(posix.FD(sources), DRAFT_STAGE, transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	stage, found := open_private(sources, DRAFT_STAGE)
	if found != .Ok {return false}
	filled := draft_stage_write(stage, document) && posix.fsync(posix.FD(stage)) == .OK
	closed := close_stage(stage)
	return filled && closed
}

@(private = "file")
draft_stage_write :: proc(stage: i32, document: []u8) -> bool {
	fd := i32(posix.openat(posix.FD(stage), "workflow.json", {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return false}
	written := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK && write_fd(fd, document) &&
	           posix.fsync(posix.FD(fd)) == .OK
	closed := close_stage(fd)
	return written && closed
}

// Create sources/SOURCE/workflow.json. An existing name is never replaced.
// visible reports that the source exists, also when the final sync failed.
@(private)
publish_source :: proc(e: ^Editor, project: i32, source: string, document: []u8) -> (status: we.Status, visible: bool) {
	sources, found := open_private(project, "sources")
	if found != .Ok {return .Unavailable if found == .Missing else found, false}
	defer close_fd(sources)
	if !draft_stage_clear(sources) {return .Corrupt, false}
	filled := draft_stage_fill(sources, document)
	outcome := we.Publication.Staging_Failed
	if e.fault == .Stop_Staged {return we.publication_status(outcome)}
	taken := false
	if filled && e.fault != .Fail_Staged {
		name: [we.ID_MAX + 8]u8
		if draft_renameatx(sources, DRAFT_STAGE, sources, record_name(&name, source, ""), DRAFT_RENAME_EXCL) == 0 {
			outcome = .Unsynced
			if e.fault != .Stop_Published && posix.fsync(posix.FD(sources)) == .OK {outcome = .Durable}
		} else {
			errno := posix.errno()
			taken = errno == .EEXIST || errno == .ENOTEMPTY
		}
	}
	status, visible = we.publication_status(outcome)
	if !visible {_ = draft_stage_clear(sources)}
	if taken {return .Conflict, false}
	return status, visible
}

@(private)
draft_save :: proc(e: ^Editor, slot: int, request: ^we.Draft_Request, out: ^strings.Builder) -> we.Status {
	store := &e.drafts.store
	if status := we.draft_save_check(store, slot, request.values[.Expected_Revision]); status != .Ok {return status}
	project, locked := editor_lock(e)
	if locked != .Ok {return locked}
	defer close_fd(project)
	status := draft_save_locked(e, project, slot)
	if status == .Ok {we.draft_body(out, &store.drafts[slot])}
	return status
}

@(private)
draft_save_locked :: proc(e: ^Editor, project: i32, slot: int) -> we.Status {
	store := &e.drafts.store
	d := &store.drafts[slot]
	status, visible := publish_source(e, project, we.text(&d.source), d.document)
	if visible {we.draft_saved(store, slot)}
	return status
}

// Only start and save use the project folder, so only they take its lock.
@(private)
drafts_operate :: proc(e: ^Editor, route: ^we.Route, profile: string, body: []u8, out: ^strings.Builder) -> we.Status {
	allowed, required: we.Draft_Fields
	#partial switch route.op {
	case .Draft_Start: allowed, required = {.Source_Id, .Description, .Model}, {.Source_Id, .Description}
	case .Draft_Edit: allowed, required = {.Expected_Revision, .Document}, {.Expected_Revision, .Document}
	case .Draft_Save: allowed, required = {.Expected_Revision}, {.Expected_Revision}
	}
	request: we.Draft_Request
	defer we.draft_request_release(&request, e.allocator)
	if route.op != .Draft_Status {
		decoded: we.Status
		request, decoded = we.decode_draft(body, allowed, required, e.allocator)
		if decoded != .Ok {return decoded}
	}
	if route.op == .Draft_Start {
		if !we.public_id(request.values[.Source_Id]) || !we.document_text_ok(request.values[.Description]) {return .Invalid}
		if .Model in request.present && !we.model_text_ok(request.values[.Model]) {return .Invalid}
	}
	if admitted := we.admit_request(e.grant, profile, true, route.op != .Draft_Status); admitted != .Ok {return admitted}
	if route.op == .Draft_Start {return draft_start(e, &request, out)}
	slot, found := we.draft_find(&e.drafts.store, we.text(&route.a))
	if !found {return .Missing}
	#partial switch route.op {
	case .Draft_Edit: return draft_edit(e, slot, &request, out)
	case .Draft_Save: return draft_save(e, slot, &request, out)
	case .Draft_Discard:
		cancel, status := we.draft_discard(&e.drafts.store, slot)
		if status != .Ok {return status}
		if cancel {e.drafts.agent.cancel(e.drafts.agent.user, slot)}
	}
	we.draft_body(out, &e.drafts.store.drafts[slot])
	return .Ok
}
