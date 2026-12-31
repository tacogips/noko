#+build darwin
package flows_screen

import "core:fmt"
import "core:mem"
import appshell "../../appshell"
import fence "../fence"
import pv "../../providers"
import we "../../webeditor"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
KIND_AUTHOR :: u8(7)
@(private)
KIND_AUTHOR_VIEW :: u8(8)

@(private)
author_key :: proc(stamp: u64, op: Author_Op, index := 0) -> u64 {
	return fence.key_make(stamp, int(op) * AUTHOR_CHOICES + index)
}

@(private)
author_button :: proc(f: ^appshell.Frame, v: ^appshell.View, data: ^Author_View,
	x, y, width: f32, title: string, op: Author_Op, index := 0, enabled := true) {
	r := ui.Rect{v.area.left + x, v.area.top + y, width, 30}
	if enabled {
		button(f, r, {KIND_AUTHOR, author_key(data.stamp, op, index)}, title, v.theme.subtle, v.theme.ink)
	} else {
		appshell.frame_label(f, title, .Small, r.left + 8, r.top + 20, r.width - 16, v.theme.ink_secondary)
	}
}

@(private)
author_label :: proc(f: ^appshell.Frame, v: ^appshell.View, y: f32, title: string) {
	appshell.frame_label(f, title, .Body, v.area.left + 24, v.area.top + y, v.area.width - 48, v.theme.ink)
}

@(private)
author_selection_text :: proc(d: ^Author_View, a: mem.Allocator) -> string {
	if d.model < 0 || d.model >= d.model_count {return "Choose a configured provider/model."}
	opt := &d.providers[d.model]
	return fmt.aprintf("%s  /  %s  /  %s", pv.text_of(&d.instance), pv.text_of(&opt.vendor), pv.text_of(&opt.model), allocator = a)
}

@(private)
author_build :: proc(v: ^appshell.View, f: ^appshell.Frame, d: ^Author_View) {
	author_label(f, v, 72, d.problem)
	if !d.open {
		author_button(f, v, d, 24, 86, 142, "Open Author", .Open)
		if d.problem == "" {author_label(f, v, 145, "Use the active local profile to open a private editor project.")}
		return
	}
	author_label(f, v, 108, fmt.aprintf("Active profile  %s", we.text(&d.profile.name), allocator = f.allocator))
	can_change := !d.proposal.uncertain && !d.copy_uncertain
	author_button(f, v, d, 24, 122, 146, "Choose project", .Project, enabled = can_change)
	author_button(f, v, d, 178, 122, 182, "Allow project writes", .Grant, enabled = can_change && d.project != "" && !d.writable)
	author_button(f, v, d, 368, 122, 148, "Close Author", .Close)
	author_label(f, v, 180, d.project)
	if d.project == "" {return}
	author_label(f, v, 210, "Session write access granted" if d.writable else "Project is read-only until you approve writes")
	author_button(f, v, d, 24, 222, 140, "New source", .New, enabled = can_change && d.revise)
	author_button(f, v, d, 172, 222, 148, "Revise existing", .Revise, enabled = can_change && !d.revise)
	author_button(f, v, d, 328, 222, 138, "Source ID", .Source, enabled = can_change)
	if d.revise {
		author_button(f, v, d, 474, 222, 138, "Branch node ID", .Node, enabled = can_change)
		author_button(f, v, d, 620, 222, 130, "Load copy", .Load, enabled = can_change && d.source.n > 0 && d.node.n > 0)
	}
	mode := "Revise existing" if d.revise else "New source"
	author_label(f, v, 282, fmt.aprintf("%s  ·  Source %s  %s", mode, we.text(&d.source), we.text(&d.node), allocator = f.allocator))
	if d.loaded {
		author_label(f, v, 313, fmt.aprintf("Allowed choices  %s  /  %s    Current  %s", we.text(&d.head.choices[0]),
			we.text(&d.head.choices[1]), we.text(&d.head.choices[d.head.current]), allocator = f.allocator))
	}
	if d.copy_missing {
		author_button(f, v, d, 24, 292, 200, "Create editable copy", .Copy, enabled = can_change && d.writable)
	}
	next := (d.model + 1) % d.model_count if d.model_count > 0 else 0
	// With two models both directions select the same index. Keep the frame targets distinct.
	prev := (d.model + d.model_count - 1) % d.model_count if d.model_count > 1 && d.model >= 0 else 0
	author_button(f, v, d, 24, 339, 118, "Previous model", .Previous_Model, prev, can_change && d.model_count > 1 && d.model >= 0)
	author_button(f, v, d, 150, 339, 110, "Next model", .Model, next, can_change && d.model_count > 0)
	author_button(f, v, d, 268, 339, 178, "Approve executable", .Approve, enabled = can_change && d.writable && d.model >= 0 && !d.approved)
	author_label(f, v, 396, author_selection_text(d, f.allocator) if d.model_count > 0 else "Configure a permitted local drafting executable and model.")
	if d.approved {author_label(f, v, 421, "Executable approved for read-only use in this session")}
	author_button(f, v, d, 24, 433, 148, "Description", .Describe, enabled = can_change)
	author_button(f, v, d, 180, 433, 148, "Generate", .Generate, enabled = can_change && d.approved &&
		d.source.n > 0 && d.description != "" && d.proposal.state == .None && (!d.revise || d.loaded))
	if d.copy_uncertain {
		author_button(f, v, d, 24, 536, 176, "Inspect publication", .Inspect)
		if d.copy_inspected {author_label(f, v, 601, "The copy reopened at the expected initial revision. Durability is unknown.")}
		return
	}
	p := &d.proposal
	if p.state == .None {return}
	author_label(f, v, 498, we.draft_state_text(p.state))
	if p.issue.n > 0 {author_label(f, v, 525, string(p.issue.buf[:p.issue.n]))}
	if p.state == .Ready || p.state == .Rejected {
		if !d.revise {
			author_button(f, v, d, 24, 536, 176, "Edit document", .Document)
		} else {
			for &choice, i in d.head.choices {
				author_button(f, v, d, f32(24 + 160 * i), 536, 152, we.text(&choice), .Choice, i, d.head.current != i && p.choice != i)
			}
			if p.choice >= 0 {
				author_label(f, v, 601, fmt.aprintf("%s → %s", we.text(&d.head.choices[d.head.current]), we.text(&d.head.choices[p.choice]), allocator = f.allocator))
			}
		}
		author_button(f, v, d, 350, 536, 152, "Save revision" if d.revise else "Save source", .Save, enabled = p.state == .Ready)
	}
	if p.state == .Saved {
		author_button(f, v, d, 24, 536, 176, "Inspect publication", .Inspect)
		author_button(f, v, d, 208, 536, 180, "Create editable copy", .Copy, enabled = can_change && !d.revise && d.document_inspected && p.editable)
		if d.document_inspected {
			author_label(f, v, 601, "The exact document reopened. Durability is unknown." if p.uncertain else "The document reopened with the expected identity and exact bytes.")
		}
	}
	if p.document != "" {
		button(f, {v.area.left + 24, v.area.top + 616, 168, 30}, {KIND_AUTHOR_VIEW, d.stamp}, "View document", v.theme.subtle, v.theme.ink)
	}
	author_button(f, v, d, 510, 536, 148, "Discard", .Discard, enabled = can_change)
}

@(private)
author_dialog :: proc(v: ^appshell.View, d: ^Author_View, op: Author_Op) -> (string, bool) {
	a := context.temp_allocator
	switch op {
	case .Project:
		return appshell.view_author_folder(v, a)
	case .Source:
		return appshell.view_author_panel(v, {"Source ID", "Enter the source ID.", "Use source", we.text(&d.source), we.ID_MAX, true}, a)
	case .Node:
		return appshell.view_author_panel(v, {"Branch node ID", "Enter the literal node ID in the editable copy.", "Use node", we.text(&d.node), we.ID_MAX, true}, a)
	case .Grant:
		message := fmt.aprintf("Allow writes for profile %s in the editor project at\n%s", we.text(&d.profile.name), d.project, allocator = a)
		if message == "" {return "", false}
		return appshell.view_author_panel(v, {title = "Approve project", message = message, accept = "Allow writes"}, a)
	case .Describe:
		return appshell.view_author_panel(v, {"Description", "Describe the workflow or the requested change.", "Use description", d.description, we.DESCRIPTION_MAX, true}, a)
	case .Document:
		return appshell.view_author_panel(v, {"Edit document", "The document will be checked again before it can be saved.", "Check edit", d.proposal.document, we.DRAFT_MAX, true}, a)
	case .Approve:
		message := fmt.aprintf("Allow read-only drafting with %s\n%s", author_selection_text(d, a), d.executable, allocator = a)
		if message == "" {return "", false}
		return appshell.view_author_panel(v, {title = "Approve local executable", message = message, accept = "Approve"}, a)
	case .Generate:
		selection := author_selection_text(d, a)
		if selection == "" {return "", false}
		message := fmt.aprintf("%s\nSource: %s\nProfile: %s", selection, we.text(&d.source), we.text(&d.profile.name), allocator = a)
		if message == "" {return "", false}
		if d.revise {
			message = fmt.aprintf("%s\nPermitted choices: %s or %s", message, we.text(&d.head.choices[0]), we.text(&d.head.choices[1]), allocator = a)
			if message == "" {return "", false}
		}
		return appshell.view_author_panel(v, {"Send description", message, "Generate", d.description, we.DESCRIPTION_MAX, false}, a)
	case .Save:
		accept := "Save revision" if d.revise else "Save source"
		message := fmt.aprintf("Save %s in %s for profile %s?", we.text(&d.source), d.project, we.text(&d.profile.name), allocator = a)
		if message == "" {return "", false}
		return appshell.view_author_panel(v, {accept, message, accept, d.proposal.document, we.DRAFT_MAX, false}, a)
	case .Copy:
		return appshell.view_author_panel(v, {title = "Create editable copy", message = "Create the editable copy for this source revision?", accept = "Create copy"}, a)
	case .Open, .New, .Revise, .Load, .Model, .Previous_Model, .Choice, .Inspect, .Discard, .Close:
		return "", true
	}
	return "", false
}

@(private)
author_click :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	data, present := data_of(v)
	if !present || !appshell.view_presented(v) || appshell.view_problem(v) != "" ||
	   s.author_pending != 0 || s.author_modal {return false}
	d := &data.author
	s.author_modal = true
	defer s.author_modal = false
	if e.target.kind == KIND_AUTHOR_VIEW {
		if e.target.key != d.stamp || d.proposal.document == "" {return false}
		_, _ = appshell.view_author_panel(v, {"Checked document", "", "Close", d.proposal.document, we.DRAFT_MAX, false}, context.temp_allocator)
		return false
	}
	if e.target.kind != KIND_AUTHOR {return false}
	key := e.target.key
	i, valid := fence.key_open(key, d.stamp, (int(Author_Op.Close) + 1) * AUTHOR_CHOICES)
	if !valid {return false}
	revision := appshell.view_revision(v, ID)
	text, accepted := author_dialog(v, d, Author_Op(i / AUTHOR_CHOICES))
	defer if len(text) > 0 {
		mem.zero_explicit(raw_data(text), len(text))
		delete(text, context.temp_allocator)
	}
	if !accepted || revision != appshell.view_revision(v, ID) || !appshell.view_presented(v) {return false}
	ticket: u64
	posted: bool
	if text != "" {ticket, posted = appshell.view_post_authoring(v, VERB_AUTHOR, key, text)}
	else {ticket, posted = appshell.view_post(v, VERB_AUTHOR, key)}
	if posted {s.author_pending = ticket}
	s.full = !posted
	return true
}
