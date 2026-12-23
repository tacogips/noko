// Pure typed planning of local work operations. No OS, store, environment or
// host imports: a terminal or the CLI host can reuse it. A decision is a typed
// rejection, a read query or exactly one workboard command with the expected
// store version. Strings inside a decision are borrowed from the request.
package workplan

import wb "../workboard"

OP_PREFIX :: "noko.work."

Operation :: enum u8 {
	Register,
	Create,
	Retitle,
	Move,
	Locate,
	Unlocate,
	Status,
	Link,
	Comment,
	Promote,
	List,
	Lanes,
	Show,
	// Signed handover actions and the read of their signing inputs. Appended
	// so the earlier ordinals keep their values.
	Assign,
	Deliver,
	Reject,
	Retry,
	Supersede,
	Accept,
	Reopen,
	Handover_Show,
	// Hierarchy and prerequisites. Appended after every earlier ordinal.
	Tree,
	Dependencies,
	Unlink,
	Depend,
	Undepend,
	Unblock,
}

@(rodata)
OP_NAMES := [Operation]string {
	.Register = "register",
	.Create   = "create",
	.Retitle  = "retitle",
	.Move     = "move",
	.Locate   = "locate",
	.Unlocate = "unlocate",
	.Status   = "status",
	.Link     = "link",
	.Comment  = "comment",
	.Promote  = "promote",
	.List     = "list",
	.Lanes    = "lanes",
	.Show     = "show",
	.Assign   = "assign",
	.Deliver  = "deliver",
	.Reject   = "reject",
	.Retry    = "retry",
	.Supersede = "supersede",
	.Accept   = "accept",
	.Reopen   = "reopen",
	.Handover_Show = "handover-show",
	.Tree     = "tree",
	.Dependencies = "dependencies",
	.Unlink   = "unlink",
	.Depend   = "depend",
	.Undepend = "undepend",
	.Unblock  = "unblock",
}

op_name :: proc "contextless" (op: Operation) -> string {
	return OP_NAMES[op]
}

// Exact action name; prefixes, case variants and the empty key miss.
op_parse :: proc "contextless" (name: string) -> (Operation, bool) {
	for op in Operation {
		if OP_NAMES[op] == name {return op, true}
	}
	return .Register, false
}

// Exact qualified ID "noko.work.ACTION".
op_parse_id :: proc "contextless" (id: string) -> (Operation, bool) {
	if len(id) <= len(OP_PREFIX) || id[:len(OP_PREFIX)] != OP_PREFIX {return .Register, false}
	return op_parse(id[len(OP_PREFIX):])
}

// Edits change the board; reads never do.
is_edit :: proc "contextless" (op: Operation) -> bool {
	switch op {
	case .Register, .Create, .Retitle, .Move, .Locate, .Unlocate, .Status, .Link, .Comment, .Promote: return true
	case .Assign, .Deliver, .Reject, .Retry, .Supersede, .Accept, .Reopen: return true
	case .Unlink, .Depend, .Undepend, .Unblock: return true
	case .List, .Lanes, .Show, .Handover_Show, .Tree, .Dependencies: return false
	}
	return false
}

Register_Req :: struct {
	topic: wb.Topic_ID,
}
Create_Req :: struct {
	topic:  wb.Topic_ID,
	kind:   wb.Kind,
	title:  string,
	parent: wb.Task_ID, // zero: under the anchor
}
Retitle_Req :: struct {
	topic: wb.Topic_ID,
	task:  wb.Task_ID,
	title: string,
}
Move_Req :: struct {
	topic:  wb.Topic_ID,
	task:   wb.Task_ID,
	parent: wb.Task_ID, // zero: remove the primary placement
}
Locate_Req :: struct {
	topic:  wb.Topic_ID,
	task:   wb.Task_ID,
	parent: wb.Task_ID,
}
Unlocate_Req :: struct {
	topic:  wb.Topic_ID,
	task:   wb.Task_ID,
	parent: wb.Task_ID,
}
Status_Req :: struct {
	topic:    wb.Topic_ID,
	task:     wb.Task_ID,
	status:   wb.Status,
	revision: u64,
}
Link_Req :: struct {
	topic: wb.Topic_ID,
	from:  wb.Task_ID,
	to:    wb.Task_ID,
}
Comment_Req :: struct {
	topic: wb.Topic_ID,
	task:  wb.Task_ID,
	body:  string,
	reply: wb.Comment_ID,
}
Promote_Req :: struct {
	topic:   wb.Topic_ID,
	task:    wb.Task_ID,
	comment: wb.Comment_ID,
}
List_Req :: struct {
	topic: wb.Topic_ID,
}
Lanes_Req :: struct {
	topic: wb.Topic_ID,
}
Show_Req :: struct {
	topic: wb.Topic_ID,
	task:  wb.Task_ID,
}

Tree_Req :: struct {
	topic: wb.Topic_ID,
	root:  wb.Task_ID,
	depth: int, // 0 through MAX_ROWS - 1
}
Dependencies_Req :: struct {
	topic: wb.Topic_ID,
	task:  wb.Task_ID,
}
Unlink_Req :: struct {
	topic: wb.Topic_ID,
	from:  wb.Task_ID,
	to:    wb.Task_ID,
}
Depend_Req :: struct {
	topic:    wb.Topic_ID,
	task:     wb.Task_ID,
	required: wb.Task_ID,
}
Undepend_Req :: struct {
	topic:    wb.Topic_ID,
	task:     wb.Task_ID,
	required: wb.Task_ID,
}
Unblock_Req :: struct {
	topic:    wb.Topic_ID,
	task:     wb.Task_ID,
	revision: u64,
}

Request :: union {
	Register_Req,
	Create_Req,
	Retitle_Req,
	Move_Req,
	Locate_Req,
	Unlocate_Req,
	Status_Req,
	Link_Req,
	Comment_Req,
	Promote_Req,
	List_Req,
	Lanes_Req,
	Show_Req,
	Handover_Req,
	Handover_Show_Req,
	Select_Req,
	External_Link_Req,
	Tree_Req,
	Dependencies_Req,
	Unlink_Req,
	Depend_Req,
	Undepend_Req,
	Unblock_Req,
}

// A list narrowed by placement or current status. A nonzero parent selects its
// direct children. children with no parent selects the topic anchor's.
Select_Req :: struct {
	topic:    wb.Topic_ID,
	parent:   wb.Task_ID,
	children: bool,
	status:   Maybe(wb.Status),
}
// One external reference under the link grant. It is not a task edge.
External_Link_Req :: struct {
	topic:  wb.Topic_ID,
	task:   wb.Task_ID,
	kind:   wb.Target_Kind,
	target: string,
}

// The operation is derived from the tag alone, never from a grant.
operation_of :: proc(req: Request) -> (Operation, bool) {
	switch r in req {
	case Register_Req: return .Register, true
	case Create_Req: return .Create, true
	case Retitle_Req: return .Retitle, true
	case Move_Req: return .Move, true
	case Locate_Req: return .Locate, true
	case Unlocate_Req: return .Unlocate, true
	case Status_Req: return .Status, true
	case Link_Req: return .Link, true
	case Comment_Req: return .Comment, true
	case Promote_Req: return .Promote, true
	case List_Req: return .List, true
	case Lanes_Req: return .Lanes, true
	case Show_Req: return .Show, true
	case Handover_Req: return action_operation(r.signed.action)
	case Handover_Show_Req: return .Handover_Show, true
	case Select_Req: return .List, true
	case External_Link_Req: return .Link, true
	case Tree_Req: return .Tree, true
	case Dependencies_Req: return .Dependencies, true
	case Unlink_Req: return .Unlink, true
	case Depend_Req: return .Depend, true
	case Undepend_Req: return .Undepend, true
	case Unblock_Req: return .Unblock, true
	}
	return .Register, false
}

topic_of :: proc(req: Request) -> (wb.Topic_ID, bool) {
	switch r in req {
	case Register_Req: return r.topic, true
	case Create_Req: return r.topic, true
	case Retitle_Req: return r.topic, true
	case Move_Req: return r.topic, true
	case Locate_Req: return r.topic, true
	case Unlocate_Req: return r.topic, true
	case Status_Req: return r.topic, true
	case Link_Req: return r.topic, true
	case Comment_Req: return r.topic, true
	case Promote_Req: return r.topic, true
	case List_Req: return r.topic, true
	case Lanes_Req: return r.topic, true
	case Show_Req: return r.topic, true
	case Handover_Req: return r.signed.topic, true
	case Handover_Show_Req: return r.topic, true
	case Select_Req: return r.topic, true
	case External_Link_Req: return r.topic, true
	case Tree_Req: return r.topic, true
	case Dependencies_Req: return r.topic, true
	case Unlink_Req: return r.topic, true
	case Depend_Req: return r.topic, true
	case Undepend_Req: return r.topic, true
	case Unblock_Req: return r.topic, true
	}
	return {}, false
}

Binding :: enum u8 {
	Absent,
	Local,
	Other,
}

Op_Grant :: enum u8 {
	Absent,
	Unknown, // named, but not a work operation
	Named,
}

// What the invocation carried. It is built from explicit flags only; the
// store is selected when the host bound a private descriptor for this run.
Capability :: struct {
	store:        bool,
	profile:      Binding,
	target:       Binding,
	write:        bool,
	op_grant:     Op_Grant,
	op:           Operation,
	topic:        wb.Topic_ID, // topic the grant binds
	has_expected: bool,
	expected:     u64,
}

Refusal :: enum u8 {
	None,
	Denied_Store,
	Denied_Profile,
	Denied_Target,
	Denied_Write,
	Denied_Operation,
	Denied_Topic,
	Denied_Version,
	Write_On_Read,
	Stale_Store,
	Missing_Topic,
	Missing_Task,
	Missing_Comment,
	Scope_Mismatch,
	Already_Promoted,
}

Ref :: enum u8 {
	None, // identifier zero: not referenced
	Absent,
	Foreign, // exists in another topic or under another task
	Local,
}

Comment_Ref :: enum u8 {
	None,
	Absent,
	Foreign,
	Open,
	Promoted,
}

// Snapshot-dependent facts for exactly one request. a and b are the first
// and second referenced tasks in request order; see facts_of.
Facts :: struct {
	version:    u64,
	registered: bool,
	lookup:     wb.Topic_Lookup,
	a, b:       Ref,
	comment:    Comment_Ref, // promote target comment
	reply:      Comment_Ref, // comment reply parent
}

Reject :: struct {
	op:  Operation,
	why: Refusal,
}
Query :: struct {
	op:    Operation,
	topic: wb.Topic_ID,
	task:  wb.Task_ID,
	depth: int, // Tree only
}
Dispatch :: struct {
	op:       Operation,
	command:  wb.Command,
	expected: u64,
}
Decision :: union {
	Reject,
	Query,
	Dispatch,
	Signed_Dispatch,
}

// Static admission, evaluated before any store is opened.
admit :: proc(req: Request, cap: Capability) -> Refusal {
	op, ok := operation_of(req)
	topic, tok := topic_of(req)
	if !ok || !tok {return .Denied_Operation}
	if !cap.store {return .Denied_Store}
	if !is_edit(op) {
		if cap.write || cap.profile != .Absent || cap.target != .Absent || cap.op_grant != .Absent || cap.has_expected {return .Write_On_Read}
		return .None
	}
	if cap.profile != .Local {return .Denied_Profile}
	if cap.target != .Local {return .Denied_Target}
	if !cap.write {return .Denied_Write}
	if cap.op_grant != .Named || cap.op != op {return .Denied_Operation}
	if cap.topic != topic {return .Denied_Topic}
	if !cap.has_expected {return .Denied_Version}
	return .None
}

@(private)
ref_refusal :: proc(r: Ref) -> Refusal {
	switch r {
	case .Absent: return .Missing_Task
	case .Foreign: return .Scope_Mismatch
	case .None, .Local: return .None
	}
	return .None
}

// One decision. Reads return a query once admitted. Edits additionally pass
// the store version check before any object lookup, then topic and object
// scope, and only then yield exactly one command carrying the original
// expected version.
decide :: proc(req: Request, cap: Capability, facts: Facts) -> Decision {
	op, _ := operation_of(req)
	if why := admit(req, cap); why != .None {return Reject{op, why}}
	topic, _ := topic_of(req)
	if !is_edit(op) {
		q := Query{op = op, topic = topic}
		if s, ok := req.(Show_Req); ok {q.task = s.task}
		if s, ok := req.(Tree_Req); ok {
			if s.depth < 0 || s.depth >= wb.MAX_ROWS {return Reject{op, .Denied_Operation}}
			q.task, q.depth = s.root, s.depth
		}
		if s, ok := req.(Dependencies_Req); ok {q.task = s.task}
		if s, ok := req.(Handover_Show_Req); ok {
			if why := handover_show_refusal(facts); why != .None {return Reject{op, why}}
			q.task = s.task
		}
		return q
	}
	if is_stale(facts, cap) {return Reject{op, .Stale_Store}}
	if op != .Register && op != .Create && !facts.registered {return Reject{op, .Missing_Topic}}
	if why := ref_refusal(facts.a); why != .None {return Reject{op, why}}
	if why := ref_refusal(facts.b); why != .None {return Reject{op, why}}
	cmd: wb.Command
	switch r in req {
	case Register_Req: cmd = wb.Register_Topic{r.topic}
	case Create_Req: cmd = wb.Create{topic = r.topic, kind = r.kind, title = r.title, parent = r.parent}
	case Retitle_Req: cmd = retitle_command(r)
	case Move_Req: cmd = wb.Move{id = r.task, parent = r.parent}
	case Locate_Req: cmd = wb.Locate{id = r.task, parent = r.parent}
	case Unlocate_Req: cmd = wb.Unlocate{id = r.task, parent = r.parent}
	case Status_Req: cmd = wb.Set_Status{id = r.task, status = r.status, expected_revision = r.revision}
	case Link_Req: cmd = wb.Add_Link{topic = r.topic, from = r.from, to = r.to}
	case Comment_Req:
		switch facts.reply {
		case .Absent: return Reject{op, .Missing_Comment}
		case .Foreign: return Reject{op, .Scope_Mismatch}
		case .None, .Open, .Promoted:
		}
		cmd = wb.Add_Comment{task = r.task, body = r.body, reply = r.reply}
	case Promote_Req:
		switch facts.comment {
		case .Absent, .None: return Reject{op, .Missing_Comment}
		case .Foreign: return Reject{op, .Scope_Mismatch}
		case .Promoted: return Reject{op, .Already_Promoted}
		case .Open:
		}
		cmd = wb.Promote{topic = r.topic, task = r.task, comment = r.comment}
	case Unlink_Req: cmd = wb.Remove_Link{topic = r.topic, from = r.from, to = r.to}
	case Depend_Req: cmd = wb.Add_Dependency{topic = r.topic, task = r.task, required = r.required}
	case Undepend_Req: cmd = wb.Remove_Dependency{topic = r.topic, task = r.task, required = r.required}
	case Unblock_Req: cmd = wb.Unblock{id = r.task, expected_revision = r.revision}
	case Handover_Req: return Signed_Dispatch{op = op, req = r.signed, sig = r.sig, expected = cap.expected}
	case External_Link_Req: cmd = wb.Add_External{topic = r.topic, task = r.task, kind = r.kind, target = r.target}
	case List_Req, Lanes_Req, Show_Req, Handover_Show_Req, Select_Req, Tree_Req, Dependencies_Req: return Reject{op, .Denied_Operation}
	}
	return Dispatch{op = op, command = cmd, expected = cap.expected}
}

// Derive the facts a request needs from one immutable image. Pure and
// read-only; foreign means a different topic or a different owning task.
facts_of :: proc(s: ^wb.State, req: Request) -> Facts {
	f := Facts{version = s.version}
	topic, _ := topic_of(req)
	f.registered = wb.topic_registered(s, topic)
	f.lookup, _ = wb.topic_lookup(s, topic)
	switch r in req {
	case Register_Req:
	case Create_Req: f.b = task_ref(s, topic, r.parent)
	case Retitle_Req: f.a = task_ref(s, topic, r.task)
	case Move_Req: f.a, f.b = task_ref(s, topic, r.task), task_ref(s, topic, r.parent)
	case Locate_Req: f.a, f.b = task_ref(s, topic, r.task), task_ref(s, topic, r.parent)
	case Unlocate_Req: f.a, f.b = task_ref(s, topic, r.task), task_ref(s, topic, r.parent)
	case Status_Req: f.a = task_ref(s, topic, r.task)
	case Link_Req: f.a, f.b = task_ref(s, topic, r.from), task_ref(s, topic, r.to)
	case Comment_Req:
		f.a = task_ref(s, topic, r.task)
		f.reply = comment_ref(s, r.task, r.reply)
	case Promote_Req:
		f.a = task_ref(s, topic, r.task)
		f.comment = comment_ref(s, r.task, r.comment)
	case List_Req:
	case Lanes_Req:
	case Show_Req: f.a = task_ref(s, topic, r.task)
	case Handover_Req: f.a = task_ref(s, topic, r.signed.task)
	case Handover_Show_Req: f.a = task_ref(s, topic, r.task)
	case Select_Req: f.a = task_ref(s, topic, r.parent)
	case External_Link_Req: f.a = task_ref(s, topic, r.task)
	case Tree_Req: f.a = task_ref(s, topic, r.root)
	case Dependencies_Req: f.a = task_ref(s, topic, r.task)
	case Unlink_Req: f.a, f.b = task_ref(s, topic, r.from), task_ref(s, topic, r.to)
	case Depend_Req: f.a, f.b = task_ref(s, topic, r.task), task_ref(s, topic, r.required)
	case Undepend_Req: f.a, f.b = task_ref(s, topic, r.task), task_ref(s, topic, r.required)
	case Unblock_Req: f.a = task_ref(s, topic, r.task)
	}
	return f
}

@(private)
task_ref :: proc(s: ^wb.State, topic: wb.Topic_ID, id: wb.Task_ID) -> Ref {
	if id == 0 {return .None}
	i := wb.find_task(s, id)
	if i < 0 {return .Absent}
	if s.tasks[i].topic != topic {return .Foreign}
	return .Local
}

@(private)
comment_ref :: proc(s: ^wb.State, owner: wb.Task_ID, id: wb.Comment_ID) -> Comment_Ref {
	if id == 0 {return .None}
	i := wb.find_comment(s, id)
	if i < 0 {return .Absent}
	if s.comments[i].task != owner {return .Foreign}
	if s.comments[i].promoted != 0 {return .Promoted}
	return .Open
}
