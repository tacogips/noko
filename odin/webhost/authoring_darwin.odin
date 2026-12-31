#+build darwin
package webhost

import "core:mem"
import "core:strings"
import "core:sys/posix"
import we "../webeditor"
import fr "../flowrun"

// One source worker owns a session. Editor, its lock, and the draft store
// stay private. The admission callback is borrowed until author_close.
Author_Admission :: struct {
	user: rawptr,
	check: proc(user: rawptr) -> bool,
}

Author_Session :: distinct rawptr

@(private)
AUTHOR_COPY_PUBLICATION_TEST :: #config(AUTHOR_COPY_PUBLICATION_TEST, false)

@(private)
Author_Owner :: struct {
	editor: ^Editor,
	slot: int,
	base: Author_Head,
	choice: int,
	admission: Author_Admission,
	uncertain: bool,
	copy_publication: Author_Head,
}

Author_Head :: struct {
	source, node: we.Small,
	source_revision, copy_revision, asset_revision: we.Revision,
	counter: u64,
	choices: [2]we.Small,
	current: int,
}

Author_Draft :: struct {
	id: we.Token,
	state: we.Draft_State,
	revision: we.Revision,
	document: string, // borrowed until the next session operation
	issue: we.Issue_Text,
	editable: bool,
	choice: int,
	uncertain: bool,
}

author_open :: proc(grant: Editor_Grant, profile: string, generation: u64, a: mem.Allocator) -> (Author_Session, we.Status) {
	e, opened := editor_open(grant, profile, generation, a)
	if !opened {return nil, .Unavailable}
	s, err := new(Author_Owner, a)
	if err != nil {
		editor_close(e)
		return nil, .Unavailable
	}
	s^ = {editor = e, slot = -1, choice = -1}
	return Author_Session(s), .Ok
}

@(private)
author_owner :: proc(session: ^Author_Session) -> ^Author_Owner {
	return (^Author_Owner)(session^) if session != nil else nil
}

author_close :: proc(session: ^Author_Session) {
	s := author_owner(session)
	if s == nil {return}
	a := s.editor.allocator
	editor_close(s.editor)
	free(s, a)
	session^ = nil
}

author_check :: proc(session: ^Author_Session) -> we.Status {
	s := author_owner(session)
	if s == nil {return .Unavailable}
	e := s.editor
	project := open_project(e.root, e.grant.profile)
	if project < 0 {return .Unavailable}
	device, inode, ok := identity(project)
	closed := posix.close(posix.FD(project)) == .OK
	return .Ok if ok && closed && device == e.device && inode == e.inode else .Unavailable
}

author_drafter :: proc(session: ^Author_Session, d: Drafter, gate: Author_Admission) -> bool {
	s := author_owner(session)
	if s == nil || s.slot >= 0 || s.editor.drafts.agent.start != nil {return false}
	if d.start == nil || d.poll == nil || d.cancel == nil || d.stop == nil || gate.check == nil {return false}
	s.editor.drafts.agent, s.admission = d, gate
	return true
}

@(private)
author_allowed :: proc(s: ^Author_Owner) -> bool {
	return s.admission.check != nil && s.admission.check(s.admission.user)
}

@(private)
author_locked :: proc(s: ^Author_Owner, writes: bool) -> (i32, we.Status) {
	if s == nil {return -1, .Unavailable}
	if writes && !s.editor.grant.writable {return -1, .Denied}
	return editor_lock(s.editor)
}

// Reads a source or a specific editable copy. A missing copy returns the
// source head, so creating the copy still requires a fresh explicit action.
author_head :: proc(session: ^Author_Session, source, node: string) -> (Author_Head, we.Status) {
	s := author_owner(session)
	if !we.draft_source_ok(source) || (node != "" && !we.public_id(node)) {return {}, .Invalid}
	project, locked := author_locked(s, false)
	if locked != .Ok {return {}, locked}
	defer close_fd(project)
	e := s.editor
	if node == "" {
		base, status := load_source(e, project, source)
		if status != .Ok {return {}, status}
		defer delete(base, e.allocator)
		return {source = we.small(source), source_revision = we.source_revision(e.grant.profile, source, base)}, .Ok
	}
	c, status := load_copy(e, project, source)
	if status == .Missing {
		base, found := load_source(e, project, source)
		if found != .Ok {return {}, found}
		defer delete(base, e.allocator)
		return {source = we.small(source), source_revision = we.source_revision(e.grant.profile, source, base)}, .Missing
	}
	if status != .Ok {return {}, status}
	defer copy_release(e, c)
	return author_copy_head(e, c, source, node)
}

@(private)
author_copy_head :: proc(e: ^Editor, c: ^Copy, source, node: string) -> (Author_Head, we.Status) {
	step, supported := we.editable(&c.graph, node)
	if !supported {return {}, .Unsupported}
	span, _, found := we.node_span(c.record.current, node)
	current, known := we.choice_of(&c.graph, step, c.now.steps[step].text)
	if !found || !known {return {}, .Corrupt}
	return {
		source = we.small(source), node = we.small(node), counter = c.record.counter, current = current,
		source_revision = we.source_revision(e.grant.profile, source, c.record.base),
		copy_revision = we.copy_revision(e.grant.profile, source, c.record.base, c.record.counter, c.record.current),
		asset_revision = we.asset_revision(node, c.record.current[span.lo:span.hi]),
		choices = {we.small(c.graph.steps[step].text), we.small(c.graph.steps[step].equals)},
	}, .Ok
}

author_copy :: proc(session: ^Author_Session, source: string, using_expected: we.Revision) -> we.Status {
	s := author_owner(session)
	expected := using_expected
	if !we.draft_source_ok(source) {return .Invalid}
	project, locked := author_locked(s, true)
	if locked != .Ok {return locked}
	defer close_fd(project)
	if s.uncertain {return .Uncertain}
	when AUTHOR_COPY_PUBLICATION_TEST {
		// The offscreen authoring driver opts in on a private fixture. Use the
		// editor's existing interruption point, after rename and before sync.
		original_fault := s.editor.fault
		if string(posix.getenv("NOKO_TEST_UNSYNCED_COPY")) == source {s.editor.fault = .Stop_Published}
	}
	request := we.Request{revision = we.small(string(expected[:]))}
	status := op_copy(s.editor, project, source, &request, nil)
	when AUTHOR_COPY_PUBLICATION_TEST {s.editor.fault = original_fault}
	if status == .Uncertain {
		s.uncertain = true
		s.copy_publication = {source = we.small(source), source_revision = expected}
	}
	return status
}

author_start :: proc(session: ^Author_Session, source, description, model: string, supplied := Author_Head{}) -> we.Status {
	s := author_owner(session)
	head := supplied
	if !we.draft_source_ok(source) || description == "" || len(description) > we.DESCRIPTION_MAX ||
	   !we.document_text_ok(description) || !we.model_text_ok(model) {return .Invalid}
	project, locked := author_locked(s, true)
	if locked != .Ok {return locked}
	defer close_fd(project)
	if s.uncertain {return .Uncertain}
	if s.slot >= 0 {return .Conflict}
	if !author_allowed(s) {return .Denied}
	e := s.editor
	slot: int
	status: we.Status
	if head.node.n == 0 {
		slot, status = draft_start_locked(e, project, source, description, model, s.admission)
	} else {
		if head.source != we.small(source) {return .Conflict}
		c, loaded := author_load_pin(e, project, head)
		if loaded != .Ok {return loaded}
		defer copy_release(e, c)
		if head.counter == max(u64) {return .Conflict}
		prompt, err := strings.concatenate({"Return one exact choice with no other text. Choices: ",
			we.text(&head.choices[0]), " and ", we.text(&head.choices[1]), ".\nDescription:\n", description}, e.allocator)
		if err != nil {return .Unavailable}
		defer delete(prompt, e.allocator)
		slot, status = draft_launch(e, source, prompt, model, s.admission)
	}
	if status == .Accepted {s.slot, s.base = slot, head}
	return status
}

@(private)
author_load_pin :: proc(e: ^Editor, project: i32, seen: Author_Head) -> (^Copy, we.Status) {
	head := seen
	source, node := we.text(&head.source), we.text(&head.node)
	c, status := load_copy(e, project, source)
	if status != .Ok {return nil, status}
	got, inspected := author_copy_head(e, c, source, node)
	if inspected == .Ok && got == head {return c, .Ok}
	copy_release(e, c)
	return nil, .Conflict
}

@(private)
author_candidate :: proc(e: ^Editor, c: ^Copy, seen: Author_Head, choice: int) -> (we.Checked, we.Status) {
	h := seen
	_, _, planned := we.plan_change(h.current, h.counter, {.Choose, choice})
	if planned != .Ok {return {}, planned}
	source, node := c.record.source, we.text(&h.node)
	step, found := we.editable(&c.graph, node)
	if !found {return {}, .Unsupported}
	bytes, rewritten := we.rewrite(c.record.base, c.record.current, node, c.graph.steps[step].id, choice, e.allocator)
	if !rewritten {return {}, .Unavailable}
	defer delete(bytes, e.allocator)
	checked := draft_judge(e, source, string(bytes))
	if checked.state != .Ready {return checked, .Unsupported}
	if we.derivation(&c.graph, c.record.base, bytes, e.allocator) != .Match {
		delete(checked.document, e.allocator)
		return {}, .Corrupt
	}
	graph, err := new(we.Graph, e.allocator)
	if err != nil {
		delete(checked.document, e.allocator)
		return {}, .Unavailable
	}
	defer free(graph, e.allocator)
	plan, projected := compile_graph(e, bytes, c.record.source, graph)
	if projected != .Ok {
		delete(checked.document, e.allocator)
		return {}, projected
	}
	fr.plan_release(&plan)
	return checked, .Ok
}

@(private)
author_answer :: proc(e: ^Editor, slot: int, answer: string, user: rawptr) -> we.Checked {
	s := (^Author_Owner)(user)
	if slot != s.slot {return {state = .Failed, reason = "selection_changed"}}
	project, locked := editor_lock(e)
	if locked != .Ok {return {state = .Failed, reason = "project_changed"}}
	defer close_fd(project)
	if !author_allowed(s) {return {state = .Failed, reason = "selection_changed"}}
	if s.base.node.n == 0 {
		source := we.text(&e.drafts.store.drafts[slot].source)
		if draft_source_state(project, source) != .Missing {return {state = .Failed, reason = "source_changed"}}
		return draft_answer(e, slot, answer)
	}
	c, status := author_load_pin(e, project, s.base)
	if status != .Ok {return {state = .Failed, reason = "copy_changed"}}
	defer copy_release(e, c)
	for &option, i in s.base.choices {
		if answer != we.text(&option) {continue}
		checked, built := author_candidate(e, c, s.base, i)
		if built == .Ok {
			s.choice = i
			return checked
		}
		delete(checked.document, e.allocator)
		break
	}
	return draft_rejected("The answer must be a single permitted choice that changes the copy.")
}

author_poll :: proc(session: ^Author_Session) -> Author_Draft {
	s := author_owner(session)
	if s == nil || s.slot < 0 {return {}}
	drafts_advance(s.editor, author_answer, s)
	return author_view(session)
}

author_view :: proc(session: ^Author_Session) -> Author_Draft {
	s := author_owner(session)
	if s == nil || s.slot < 0 {return {}}
	d := &s.editor.drafts.store.drafts[s.slot]
	return {d.id, d.state, d.revision, string(d.document), d.issue, d.editable, s.choice, s.uncertain}
}

author_discard :: proc(session: ^Author_Session) {
	s := author_owner(session)
	if s == nil || s.slot < 0 || s.uncertain {return}
	d := &s.editor.drafts
	if d.store.drafts[s.slot].live {
		d.agent.cancel(d.agent.user, s.slot)
		d.agent.stop(d.agent.user)
		d.store.drafts[s.slot].live = false
	}
	_, _ = we.draft_discard(&d.store, s.slot)
	s.slot, s.choice, s.base = -1, -1, {}
}

author_edit :: proc(session: ^Author_Session, using_expected: we.Revision, document: string, choice := -1) -> we.Status {
	s := author_owner(session)
	expected := using_expected
	if s == nil || s.slot < 0 || s.uncertain {return .Conflict}
	if s.base.node.n == 0 {
		if document == "" {return .Invalid}
		if len(document) > we.DRAFT_MAX {return .Too_Large}
		return draft_edit_document(s.editor, s.slot, string(expected[:]), document)
	}
	project, locked := author_locked(s, true)
	if locked != .Ok {return locked}
	defer close_fd(project)
	e := s.editor
	c, loaded := author_load_pin(e, project, s.base)
	if loaded != .Ok {return loaded}
	defer copy_release(e, c)
	store := &e.drafts.store
	d := &store.drafts[s.slot]
	if d.revision != expected || (d.state != .Ready && d.state != .Rejected) {return .Conflict}
	checked, built := author_candidate(e, c, s.base, choice)
	if built != .Ok {
		delete(checked.document, e.allocator)
		return built
	}
	status := we.draft_edit(store, s.slot, string(expected[:]), checked)
	if status == .Ok {s.choice = choice}
	else {delete(checked.document, e.allocator)}
	return status
}

author_save :: proc(session: ^Author_Session, using_expected: we.Revision, supplied := Author_Head{}) -> we.Status {
	s := author_owner(session)
	expected := using_expected
	head := supplied
	if s == nil || s.slot < 0 || s.base != head {return .Conflict}
	if s.uncertain {return .Uncertain}
	e := s.editor
	if status := we.draft_save_check(&e.drafts.store, s.slot, string(expected[:])); status != .Ok {return status}
	project, locked := author_locked(s, true)
	if locked != .Ok {return locked}
	defer close_fd(project)
	if !author_allowed(s) {return .Denied}
	status: we.Status
	if head.node.n == 0 {
		status = draft_save_locked(e, project, s.slot)
	} else {
		c, loaded := author_load_pin(e, project, head)
		if loaded != .Ok {return loaded}
		defer copy_release(e, c)
		checked, built := author_candidate(e, c, head, s.choice)
		defer delete(checked.document, e.allocator)
		if built != .Ok {return built}
		if string(checked.document) != string(e.drafts.store.drafts[s.slot].document) {return .Conflict}
		req := we.Request{source = head.source, node = head.node,
			revision = we.small(string(head.copy_revision[:])), asset = we.small(string(head.asset_revision[:]))}
		status = op_settings(e, project, &req, {.Choose, s.choice}, nil)
		if status == .Ok || status == .Uncertain {we.draft_saved(&e.drafts.store, s.slot)}
	}
	if status == .Uncertain {s.uncertain = true}
	return status
}

// Inspection after publication compares exact bytes and the expected identity.
// Uncertainty continues to forbid writes for this session.
author_reopen :: proc(session: ^Author_Session) -> we.Status {
	s := author_owner(session)
	d := author_view(session)
	if d.state != .Saved {return .Conflict}
	e := s.editor
	source := we.text(&e.drafts.store.drafts[s.slot].source)
	project, locked := author_locked(s, false)
	if locked != .Ok {return locked}
	defer close_fd(project)
	if s.base.node.n == 0 {
		doc, status := load_source(e, project, source)
		if status != .Ok {return status}
		defer delete(doc, e.allocator)
		return .Ok if string(doc) == d.document else .Conflict
	}
	c, status := load_copy(e, project, source)
	if status != .Ok {return status}
	defer copy_release(e, c)
	if c.record.counter != s.base.counter + 1 ||
	   we.source_revision(e.grant.profile, source, c.record.base) != s.base.source_revision ||
	   string(c.record.current) != d.document {return .Conflict}
	return .Ok
}

// A separate operator confirmation upgrades the already pinned project.
author_grant_write :: proc(session: ^Author_Session) -> we.Status {
	s := author_owner(session)
	status := author_check(session)
	if status == .Ok {s.editor.grant.writable = true}
	return status
}

author_detach_drafter :: proc(session: ^Author_Session) {
	s := author_owner(session)
	if s == nil {return}
	if d := &s.editor.drafts.agent; d.stop != nil {d.stop(d.user)}
	s.editor.drafts.agent = {}
	s.admission = {}
}

author_reopen_copy :: proc(session: ^Author_Session) -> we.Status {
	s := author_owner(session)
	if s == nil {return .Unavailable}
	pin := &s.copy_publication
	if pin.source.n == 0 {return .Conflict}
	project, locked := author_locked(s, false)
	if locked != .Ok {return locked}
	defer close_fd(project)
	e := s.editor
	source := we.text(&pin.source)
	c, status := load_copy(e, project, source)
	if status != .Ok {return status}
	defer copy_release(e, c)
	if c.record.counter != 0 || string(c.record.base) != string(c.record.current) ||
	   we.source_revision(e.grant.profile, source, c.record.base) != pin.source_revision {return .Conflict}
	return .Ok
}

// The app uses the editor's ACL check for its independently owned route grant.
author_private_descriptor :: proc(fd: i32) -> bool {
	return fd >= 0 && no_grants(fd)
}
