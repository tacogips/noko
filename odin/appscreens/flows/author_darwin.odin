#+build darwin
package flows_screen

import "core:mem"
import "core:strings"
import "core:sys/posix"
import appmodel "../../appmodel"
import fence "../fence"
import pv "../../providers"
import da "../../webhost/draftagent"
import wh "../../webhost"
import we "../../webeditor"

@(private)
VERB_AUTHOR :: u8(3)

@(private)
Author_Op :: enum u8 {
	Open,
	Project,
	Grant,
	New,
	Revise,
	Source,
	Node,
	Load,
	Copy,
	Describe,
	Model,
	Previous_Model,
	Approve,
	Generate,
	Document,
	Choice,
	Save,
	Inspect,
	Discard,
	Close,
}

@(private)
AUTHOR_CHOICES :: 2 * pv.MAX_VIEW_MODELS

@(private)
Author_View :: struct {
	stamp: u64,
	profile: Author_Profile,
	open, writable, revise, loaded, copy_missing, approved, document_inspected: bool,
	copy_uncertain, copy_inspected: bool,
	project, executable, description: string,
	instance: pv.Text,
	providers: [pv.MAX_VIEW_MODELS]Author_Choice,
	model_count: int,
	model: int,
	source, node: we.Small,
	head: wh.Author_Head,
	proposal: wh.Author_Draft,
	problem: string, // fixed text, never process output
}

@(private)
Author :: struct {
	hub: ^appmodel.Hub, // lifetime: hub outlives source_close
	home: string, // lifetime: app owner outlives the hub and its worker
	a: mem.Allocator,
	view: Author_View,
	available: Author_Providers,
	session: wh.Author_Session,
	drafter: wh.Drafter,
	}

@(private)
author_wipe :: proc(a: ^Author, value: ^string) {
	if len(value^) > 0 {
		mem.zero_explicit(raw_data(value^), len(value^))
		delete(value^, a.a)
	}
	value^ = ""
}

@(private)
author_reset_draft :: proc(a: ^Author) {
	wh.author_discard(&a.session)
	wh.author_detach_drafter(&a.session)
	if a.drafter.user != nil {da.draft_agent_close(&a.drafter)}
	a.view.proposal, a.view.document_inspected = {}, false
}

@(private)
author_reset :: proc(a: ^Author) {
	wh.author_close(&a.session)
	if a.drafter.user != nil {da.draft_agent_close(&a.drafter)}
	author_wipe(a, &a.view.project)
	author_wipe(a, &a.view.description)
	stamp := a.view.stamp
	a.view = {stamp = stamp, model = -1}
	a.available = {}
}

@(private)
author_bump :: proc(a: ^Author) -> bool {
	if a.view.stamp >= fence.MAX_STAMP {
		author_reset(a)
		return false
	}
	a.view.stamp += 1
	return true
}

@(private)
author_problem :: proc(s: we.Status) -> string {
	switch s {
	case .Ok, .Accepted: return ""
	case .Conflict: return "The target or its revision changed. Inspect it again."
	case .Missing: return "The source or editable copy is missing."
	case .Denied: return "The current profile, project or provider approval is required."
	case .Unsupported: return "This workflow or choice cannot be edited here."
	case .Invalid, .Too_Large: return "The input is invalid or exceeds its limit."
	case .Uncertain: return "Publication is visible but its durability is unknown. Inspect it before continuing."
	case .Corrupt: return "The project or copy could not be verified."
	case .No_Agent: return "No approved drafting executable is available."
	case .Unavailable: return "The authoring operation is unavailable."
	}
	return "The authoring operation failed."
}

@(private)
author_publish_providers :: proc(a: ^Author, available: Author_Providers) {
	a.available = available
	a.view.instance = available.route.instance
	a.view.executable = string(a.available.route.executable[:a.available.route.executable_n])
	a.view.providers, a.view.model_count = available.choices, available.count
	a.view.model, a.view.approved = -1, false
}

@(private)
author_permitted :: proc(user: rawptr) -> bool {
	a := (^Author)(user)
	if !a.view.open || !a.view.approved || a.view.model < 0 || a.view.model >= a.view.model_count {return false}
	current, selected := author_profile(a.home, a.a)
	if !selected || current != a.view.profile {return false}
	available, known := author_providers(a.home, &current, a.a)
	if !known || available != a.available {return false}
	return true
}

@(private)
author_tick :: proc(a: ^Author, poll := true) -> bool {
	if !a.view.open {return false}
	current, selected := author_profile(a.home, a.a)
	if !selected || current != a.view.profile ||
	   (a.view.project != "" && wh.author_check(&a.session) != .Ok) {
		author_reset(a)
		a.view.problem = "The profile or project changed. Open Author again."
		return author_bump(a)
	}
	available, _ := author_providers(a.home, &current, a.a)
	if available != a.available {
		if !a.view.proposal.uncertain && !a.view.copy_uncertain {author_reset_draft(a)}
		author_publish_providers(a, available)
		a.view.problem = "The drafting configuration changed. Review the available selection."
		return author_bump(a)
	}
	if !poll || a.view.proposal.state != .Running {return false}
	now := wh.author_poll(&a.session)
	if now.state == .Running {return false}
	a.view.proposal = now
	a.view.problem = "The drafting turn failed or its target changed." if now.state == .Failed else ""
	return author_bump(a)
}

@(private)
author_text :: proc(a: ^Author, dest: ^string, text: string, limit: int) -> we.Status {
	if len(text) == 0 || len(text) > limit || !we.document_text_ok(text) {return .Invalid}
	owned, err := strings.clone(text, a.a)
	if err != nil {return .Unavailable}
	author_reset_draft(a)
	author_wipe(a, dest)
	dest^ = owned
	return .Ok
}

@(private)
author_project :: proc(a: ^Author, path: string) -> we.Status {
	if len(path) == 0 || len(path) >= posix.PATH_MAX || path[0] != '/' || !we.document_text_ok(path) {return .Invalid}
	owned, err := strings.clone(path, a.a)
	if err != nil {return .Unavailable}
	session, status := wh.author_open({root = owned}, we.text(&a.view.profile.name), a.view.profile.generation, a.a)
	if status != .Ok {
		delete(owned, a.a)
		return status
	}
	author_reset_draft(a)
	wh.author_close(&a.session)
	author_wipe(a, &a.view.project)
	a.session, a.view.project = session, owned
	a.view.writable, a.view.loaded, a.view.copy_missing, a.view.approved = false, false, false, false
	a.view.head = {}
	return .Ok
}

@(private)
author_generate :: proc(a: ^Author) -> we.Status {
	v := &a.view
	if !v.writable || !author_permitted(a) {return .Denied}
	if !we.draft_source_ok(we.text(&v.source)) || v.description == "" {return .Invalid}
	if v.revise && (!v.loaded || v.copy_missing) {return .Conflict}
	if v.proposal.state != .None {return .Conflict}
	route := &a.available.route
	model := pv.text_of(&v.providers[v.model].model)
	if a.drafter.user == nil {
		drafter, _, exit := da.open(route.agent, route.route, .Read_Only,
			string(route.executable[:route.executable_n]), a.home, a.home, model,
			route.deadline, a.a, true, route.identity)
		if exit != 0 {return .No_Agent}
		a.drafter = drafter
		// lifetime: a is embedded in Source_State and is released after editor_close.
		if !wh.author_drafter(&a.session, drafter, {a, author_permitted}) {
			da.draft_agent_close(&a.drafter)
			return .Unavailable
		}
	}
	status := wh.author_start(&a.session, we.text(&v.source), v.description, model, v.head if v.revise else wh.Author_Head{})
	v.proposal = wh.author_view(&a.session)
	return status
}

@(private)
author_operate :: proc(a: ^Author, op: Author_Op, index: int, text: string) -> we.Status {
	v := &a.view
	if op == .Open {
		if v.open {return .Conflict}
		profile, selected := author_profile(a.home, a.a)
		if !selected {return .Unavailable}
		v.profile, v.open = profile, true
		available, _ := author_providers(a.home, &profile, a.a)
		author_publish_providers(a, available)
		return .Ok
	}
	if !v.open {return .Denied}
	if op == .Close {
		author_reset(a)
		return .Ok
	}
	if op == .Inspect {
		if v.copy_uncertain {
			status := wh.author_reopen_copy(&a.session)
			v.copy_inspected = status == .Ok
			return status
		}
		status := wh.author_reopen(&a.session)
		v.document_inspected = status == .Ok
		return status
	}
	if v.proposal.uncertain || v.copy_uncertain {return .Uncertain}
	switch op {
	case .Project: return author_project(a, text)
	case .Grant:
		status := wh.author_grant_write(&a.session)
		v.writable = status == .Ok
		return status
	case .New, .Revise, .Source, .Node:
		if op == .Source && !we.draft_source_ok(text) {return .Invalid}
		if op == .Node && !we.public_id(text) {return .Invalid}
		author_reset_draft(a)
		v.head, v.loaded, v.copy_missing = {}, false, false
		#partial switch op {
		case .New, .Revise: v.revise = op == .Revise
		case .Source: v.source = we.small(text)
		case .Node: v.node = we.small(text)
		}
	case .Load:
		if !v.revise || v.node.n == 0 {return .Invalid}
		author_reset_draft(a)
		head, status := wh.author_head(&a.session, we.text(&v.source), we.text(&v.node))
		v.head, v.loaded = head, status == .Ok
		v.copy_missing = status == .Missing && head.source_revision != {}
		return .Ok if v.copy_missing else status
	case .Copy:
		if !v.writable {return .Denied}
		target := v.head.source_revision
		if !v.copy_missing || !v.revise {
			if v.revise || v.proposal.state != .Saved || !v.document_inspected {return .Conflict}
			target = v.proposal.revision
		}
		status := wh.author_copy(&a.session, we.text(&v.source), target)
		v.copy_uncertain, v.copy_inspected = status == .Uncertain, false
		if status == .Ok && v.revise {
			head, loaded := wh.author_head(&a.session, we.text(&v.source), we.text(&v.node))
			v.head, v.loaded, v.copy_missing = head, loaded == .Ok, false
			return loaded
		}
		return status
	case .Describe: return author_text(a, &v.description, text, we.DESCRIPTION_MAX)
	case .Model, .Previous_Model:
		if index >= v.model_count {return .Conflict}
		author_reset_draft(a)
		v.model, v.approved = index, false
	case .Approve:
		if v.model < 0 || v.model >= v.model_count || !v.writable {return .Denied}
		v.approved = true
		if !author_permitted(a) {
			v.approved = false
			return .Denied
		}
	case .Generate: return author_generate(a)
	case .Document, .Choice:
		if !author_permitted(a) {return .Denied}
		if (op == .Choice) != v.revise {return .Unsupported}
		status := wh.author_edit(&a.session, v.proposal.revision, text, index)
		v.proposal = wh.author_view(&a.session)
		return status
	case .Save:
		status := wh.author_save(&a.session, v.proposal.revision, v.head if v.revise else wh.Author_Head{})
		v.proposal = wh.author_view(&a.session)
		v.document_inspected = false
		return status
	case .Discard: author_reset_draft(a)
	case .Open, .Close, .Inspect: return .Invalid
	}
	return .Ok
}

@(private)
author_act :: proc(a: ^Author, action: appmodel.Action) -> u8 {
	if a.hub == nil {return appmodel.CODE_UNSUPPORTED}
	moved := appmodel.hub_take_authoring(a.hub, action)
	defer appmodel.hub_release_authoring(a.hub, moved)
	if author_tick(a, false) {return u8(we.Status.Conflict)}
	i, accepted := fence.key_open(action.key, a.view.stamp, (int(Author_Op.Close) + 1) * AUTHOR_CHOICES)
	if !accepted {return u8(we.Status.Conflict)}
	op, index := Author_Op(i / AUTHOR_CHOICES), i % AUTHOR_CHOICES
	if (op == .Project || op == .Source || op == .Node || op == .Describe || op == .Document) != (len(moved) > 0) {
		return u8(we.Status.Invalid)
	}
	if !author_bump(a) {return u8(we.Status.Unavailable)}
	status := author_operate(a, op, index, string(moved))
	a.view.problem = author_problem(status)
	return u8(status)
}

@(private)
author_snapshot :: proc(a: ^Author, allocator: mem.Allocator) -> (out: Author_View, ok: bool) {
	v := a.view
	v.project = keep(v.project, allocator) or_return
	v.executable = keep(v.executable, allocator) or_return
	v.description = keep(v.description, allocator) or_return
	v.proposal.document = keep(v.proposal.document, allocator) or_return
	return v, true
}
