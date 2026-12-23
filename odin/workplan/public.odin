// The public board requests. Identifiers, owner, topic scope and the current
// version are all resolved from one snapshot, then exactly one typed command
// is applied to that candidate. Pure: the host supplies the snapshot, whether
// the requested topic is configured and the stamp for new rows.
package workplan

import wb "../workboard"

Public_Action :: enum u8 {
	Create,
	Move,
	Locate,
	Unlocate,
	Status,
	Comment,
	Promote,
	List,
	Show,
	View,
}

public_is_edit :: proc "contextless" (a: Public_Action) -> bool {
	switch a {
	case .Create, .Move, .Locate, .Unlocate, .Status, .Comment, .Promote: return true
	case .List, .Show, .View: return false
	}
	return false
}

// Strings are borrowed from the arguments and may be malformed identifiers.
Public_Request :: struct {
	action:     Public_Action,
	kind:       wb.Kind,
	status:     Maybe(wb.Status),
	text:       string, // title or comment body
	id:         string, // item, or comment for promote
	parent:     string,
	topic:      string,
	reply:      string,
	has_parent: bool,
	has_topic:  bool,
	has_reply:  bool,
	root:       bool,
	expected:   u64,
}

Public_Refusal :: enum u8 {
	None,
	Not_Found,
	Invalid_Topic,
	No_Anchor,
	Cycle,
	Location_Cap,
	Topic_Child,
	Already_Promoted,
	Stale_Revision,
	Reply_Unrelated,
	Foreign_Parent,
	Empty_Title,
	Empty_Body,
	Illegal_Transition,
	Unsatisfied_Dependency,
	Managed,
	Full,
	Failed,
}

@(rodata)
PUBLIC_MESSAGES := [Public_Refusal]string {
	.None                   = "",
	.Not_Found              = "item not found",
	.Invalid_Topic          = "invalid topic id",
	.No_Anchor              = "invalid input: topic has no board anchor yet; create it with board create --topic",
	.Cycle                  = "cycle detected",
	.Location_Cap           = "location limit exceeded",
	.Topic_Child            = "topic cannot be a child",
	.Already_Promoted       = "comment already promoted",
	.Stale_Revision         = "revision mismatch",
	.Reply_Unrelated        = "invalid input: parent comment belongs to another item or is absent",
	.Foreign_Parent         = "invalid input: parent belongs to another topic",
	.Empty_Title            = "invalid input: title must be 1 to 4096 bytes of text",
	.Empty_Body             = "invalid input: body must be 1 to 4096 bytes of text",
	.Illegal_Transition     = "invalid input: an ordinary request cannot record approval",
	.Unsatisfied_Dependency = "invalid input: item has unsatisfied dependencies",
	.Managed                = "invalid input: item is managed and requires a fenced transition",
	.Full                   = "invalid input: the board is full",
	.Failed                 = "board store data is invalid",
}

PUBLIC_TOPIC_PREFIX :: "topic:"

// Bare and prefixed slugs name the same topic.
public_topic :: proc(text: string) -> (wb.Topic_ID, bool) {
	slug := public_slug(text)
	buf: [len(PUBLIC_TOPIC_PREFIX) + wb.MAX_TOPIC_SLUG]u8
	if len(slug) > wb.MAX_TOPIC_SLUG {return {}, false}
	n := copy(buf[:], PUBLIC_TOPIC_PREFIX)
	n += copy(buf[n:], slug)
	return wb.topic_make(string(buf[:n]))
}

public_slug :: proc(text: string) -> string {
	if len(text) >= len(PUBLIC_TOPIC_PREFIX) && text[:len(PUBLIC_TOPIC_PREFIX)] == PUBLIC_TOPIC_PREFIX {
		return text[len(PUBLIC_TOPIC_PREFIX):]
	}
	return text
}

// The topic a request selects by name, if any. view accepts topic:SLUG where
// the other actions take --topic.
public_named_topic :: proc(req: Public_Request) -> (string, bool) {
	if req.has_topic {return req.topic, true}
	if req.action == .View && public_slug(req.id) != req.id {return req.id, true}
	return "", false
}

@(private)
resolve_item :: proc(reg: ^wb.Registry, text: string) -> (wb.Task_ID, bool) {
	id, ok := wb.public_parse(text)
	if !ok {return 0, false}
	return wb.public_task(reg, id)
}

@(private)
refusal_of_reason :: proc(why: wb.Reason) -> Public_Refusal {
	#partial switch why {
	case .None: return .None
	case .Missing_Task, .Missing_Comment: return .Not_Found
	case .Cycle: return .Cycle
	case .Location_Cap: return .Location_Cap
	case .Invalid_Kind: return .Topic_Child
	case .Already_Promoted: return .Already_Promoted
	case .Stale_Revision: return .Stale_Revision
	case .Scope_Mismatch: return .Reply_Unrelated
	case .Illegal_Transition: return .Illegal_Transition
	case .Unsatisfied_Dependency: return .Unsatisfied_Dependency
	case .Managed_Task: return .Managed
	case .Table_Full, .Overflow: return .Full
	}
	return .Failed
}

// The parent of a move or locate: it must exist in the same topic.
@(private)
resolve_parent :: proc(s: ^wb.State, reg: ^wb.Registry, child: wb.Task_ID, text: string) -> (wb.Task_ID, Public_Refusal) {
	parent, ok := resolve_item(reg, text)
	if !ok {return 0, .Not_Found}
	if parent == child {return 0, .Cycle}
	p, c := wb.find_task(s, parent), wb.find_task(s, child)
	if p < 0 || c < 0 {return 0, .Not_Found}
	if s.tasks[p].topic != s.tasks[c].topic {return 0, .Foreign_Parent}
	return parent, .None
}

// One command for an edit, decided entirely from the snapshot.
public_plan :: proc(s: ^wb.State, reg: ^wb.Registry, req: Public_Request, configured: bool) -> (cmd: wb.Public_Command, why: Public_Refusal) {
	switch req.action {
	case .Create:
		c := wb.Public_Create{kind = req.kind, title = req.text, status = req.status.? or_else .Backlog}
		if req.has_topic {
			topic, ok := public_topic(req.topic)
			if !ok {return nil, .Invalid_Topic}
			if !configured {return nil, .Not_Found}
			c.topic, c.anchor_title = topic, public_slug(req.topic)
		} else {
			parent, ok := resolve_item(reg, req.parent)
			at := wb.find_task(s, parent)
			if !ok || at < 0 {return nil, .Not_Found}
			c.topic, c.parent = s.tasks[at].topic, parent
		}
		if !wb.text_valid(req.text) {return nil, .Empty_Title}
		return c, .None
	case .Move, .Locate, .Unlocate, .Status, .Comment:
		id, ok := resolve_item(reg, req.id)
		if !ok {return nil, .Not_Found}
		#partial switch req.action {
		case .Move:
			if req.root {return wb.Public_Move{id, 0}, .None}
			parent := resolve_parent(s, reg, id, req.parent) or_return
			return wb.Public_Move{id, parent}, .None
		case .Locate:
			parent := resolve_parent(s, reg, id, req.parent) or_return
			return wb.Public_Locate{id, parent}, .None
		case .Unlocate:
			// A well formed unknown parent names an absent edge.
			public, well_formed := wb.public_parse(req.parent)
			if !well_formed {return nil, .Not_Found}
			parent, _ := wb.public_task(reg, public)
			return wb.Public_Unlocate{id, parent}, .None
		case .Status:
			status, has := req.status.?
			if !has {return nil, .Failed}
			return wb.Public_Status{id, status, req.expected}, .None
		case .Comment:
			if !wb.text_valid(req.text) {return nil, .Empty_Body}
			reply: wb.Comment_ID
			if req.has_reply {
				public, well_formed := wb.public_parse(req.reply)
				if !well_formed {return nil, .Not_Found}
				found, known := wb.public_comment(reg, public)
				if !known {return nil, .Reply_Unrelated}
				reply = found
			}
			return wb.Add_Comment{task = id, body = req.text, reply = reply}, .None
		}
	case .Promote:
		public, well_formed := wb.public_parse(req.id)
		if !well_formed {return nil, .Not_Found}
		comment, known := wb.public_comment(reg, public)
		if !known {return nil, .Not_Found}
		ci := wb.find_comment(s, comment)
		if ci < 0 {return nil, .Not_Found}
		if s.comments[ci].promoted != 0 {return nil, .Already_Promoted}
		owner := wb.find_task(s, s.comments[ci].task)
		if owner < 0 {return nil, .Not_Found}
		return wb.Promote{topic = s.tasks[owner].topic, task = s.tasks[owner].id, comment = comment}, .None
	case .List, .Show, .View:
	}
	return nil, .Failed
}

Public_Result :: struct {
	why:     Public_Refusal,
	changed: bool,
	task:    wb.Task_ID, // the item to print
	comment: wb.Comment_ID,
}

// Plan and apply one edit to the in-memory candidate and bind its new rows.
// The caller publishes the candidate only when changed is true and why is
// None. Any refusal leaves the candidate unusable for publication.
public_run :: proc(s: ^wb.State, reg: ^wb.Registry, req: Public_Request, configured: bool, stamp: wb.Stamp) -> (out: Public_Result) {
	cmd, why := public_plan(s, reg, req, configured)
	if why != .None {
		out.why = why
		return
	}
	res := wb.public_apply(s, cmd)
	if res.reason != .None {
		out.why = refusal_of_reason(res.reason)
		return
	}
	out.changed = res.changed
	#partial switch req.action {
	case .Create, .Status, .Promote: out.task = res.task
	}
	if req.action == .Comment {out.comment = res.comment}
	if !res.changed {return}
	if !wb.registry_bind(s, reg, stamp) {
		out.why = .Failed
		return
	}
	if req.action == .Status {
		at := wb.item_record(reg, res.task)
		if at < 0 {
			out.why = .Failed
			return
		}
		reg.items[at].updated = stamp.now
	}
	return
}

// The selection a read names. exists reports whether the board has storage.
public_query :: proc(s: ^wb.State, reg: ^wb.Registry, req: Public_Request, configured: bool) -> (sel: wb.Public_Selection, why: Public_Refusal) {
	sel.filter = req.status
	if name, named := public_named_topic(req); named {
		topic, ok := public_topic(name)
		if !ok {return {}, .Invalid_Topic}
		anchor := wb.anchor_of(s, topic)
		if anchor < 0 {return {}, configured ? Public_Refusal.No_Anchor : Public_Refusal.Not_Found}
		sel.parent = s.tasks[anchor].id
		return sel, .None
	}
	text: string
	switch req.action {
	case .List:
		if !req.has_parent {
			sel.all = true
			return sel, .None
		}
		text = req.parent
	case .Show, .View: text = req.id
	case .Create, .Move, .Locate, .Unlocate, .Status, .Comment, .Promote: return {}, .Failed
	}
	id, ok := resolve_item(reg, text)
	if !ok {return {}, .Not_Found}
	if req.action == .Show {sel.one = id} else {sel.parent = id}
	return sel, .None
}
