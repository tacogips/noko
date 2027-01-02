// Result model and renderers for `noko work`. Human text and JSON are two
// renderings of one Report. Stored text is always escaped (C0, DEL, C1, bidi
// and separators, quote and backslash); paths, raw arguments and OS errors
// never enter a Report. Output is bounded by MAX_OUTPUT with checked appends.
package workcli

import wb "../workboard"
import wp "../workplan"
import wv "../workview"
import "core:unicode/utf8"

MAX_OUTPUT :: 16 * 1024 * 1024
MAX_INDENT :: 64

Buffer :: struct {
	data:     [dynamic]u8,
	overflow: bool,
}

buffer_release :: proc(b: ^Buffer) {
	delete(b.data)
	b^ = {}
}

put :: proc(b: ^Buffer, s: string) {
	if b.overflow {return}
	if len(b.data) + len(s) > MAX_OUTPUT {
		b.overflow = true
		return
	}
	if _, err := append(&b.data, ..transmute([]u8)s); err != .None {b.overflow = true}
}

put_byte :: proc(b: ^Buffer, c: u8) {
	if b.overflow {return}
	if len(b.data) + 1 > MAX_OUTPUT {
		b.overflow = true
		return
	}
	if _, err := append(&b.data, c); err != .None {b.overflow = true}
}

put_u64 :: proc(b: ^Buffer, v: u64) {
	digits: [20]u8
	k := len(digits)
	x := v
	for {
		k -= 1
		digits[k] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	put(b, string(digits[k:]))
}

put_int :: proc(b: ^Buffer, v: int) {
	if v < 0 {
		put_byte(b, '-')
		put_u64(b, u64(-(v + 1)) + 1)
		return
	}
	put_u64(b, u64(v))
}

@(private)
HEX := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

@(private)
put_hex :: proc(b: ^Buffer, v: u32, digits: int) {
	for k := digits - 1; k >= 0; k -= 1 {
		put_byte(b, HEX[(v >> uint(4 * k)) & 0xf])
	}
}

// Escaped text without surrounding quotes. JSON uses \uXXXX for every
// dangerous rune; human text uses \u{XXXX} and \xNN for invalid bytes.
put_escaped :: proc(b: ^Buffer, s: string, json: bool) {
	i := 0
	for i < len(s) {
		r, w := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && w <= 1 {
			if json {
				put(b, "\\ufffd")
			} else {
				put(b, "\\x")
				put_hex(b, u32(s[i]), 2)
			}
			i += 1
			continue
		}
		switch {
		case r == '"': put(b, "\\\"")
		case r == '\\': put(b, "\\\\")
		case r == '\n': put(b, "\\n")
		case r == '\r': put(b, "\\r")
		case r == '\t': put(b, "\\t")
		case is_unsafe_rune(r) || r == 0:
			if json {
				put(b, "\\u")
				put_hex(b, u32(r), 4)
			} else {
				put(b, "\\u{")
				put_hex(b, u32(r), 4)
				put(b, "}")
			}
		case: put(b, s[i:i + w])
		}
		i += w
	}
}

@(private)
put_quoted :: proc(b: ^Buffer, s: string, json: bool) {
	put_byte(b, '"')
	put_escaped(b, s, json)
	put_byte(b, '"')
}

Outcome :: enum u8 {
	Ok,
	Unchanged,
	Empty,
	Missing_Topic,
	No_Anchor,
	Missing_Task,
	Denied,
	Unsupported,
	Stale_Store,
	Stale_Task,
	Busy,
	Unsafe,
	Corrupt,
	Rejected,
	Io,
	Indeterminate,
}

@(rodata)
OUTCOME_NAMES := [Outcome]string {
	.Ok            = "ok",
	.Unchanged     = "unchanged",
	.Empty         = "empty",
	.Missing_Topic = "missing_topic",
	.No_Anchor     = "no_anchor",
	.Missing_Task  = "missing_task",
	.Denied        = "denied",
	.Unsupported   = "unsupported",
	.Stale_Store   = "stale_store",
	.Stale_Task    = "stale_task",
	.Busy          = "busy",
	.Unsafe        = "unsafe",
	.Corrupt       = "corrupt",
	.Rejected      = "rejected",
	.Io            = "io",
	.Indeterminate = "indeterminate",
}

outcome_name :: proc(o: Outcome) -> string {
	return OUTCOME_NAMES[o]
}

// Success, including an empty read and a no-op, exits 0; everything else 1.
exit_code :: proc(o: Outcome) -> int {
	switch o {
	case .Ok, .Unchanged, .Empty: return 0
	case .Missing_Topic, .No_Anchor, .Missing_Task, .Denied, .Unsupported, .Stale_Store, .Stale_Task, .Busy, .Unsafe, .Corrupt, .Rejected, .Io, .Indeterminate: return 1
	}
	return 1
}

@(rodata)
REASON_SLUGS := [wb.Reason]string {
	.None               = "",
	.Stale_Version      = "stale_version",
	.Stale_Revision     = "stale_revision",
	.Invalid_Topic      = "invalid_topic",
	.Invalid_Text       = "invalid_text",
	.Invalid_Kind       = "invalid_kind",
	.Invalid_ID         = "invalid_id",
	.Invalid_Status     = "invalid_status",
	.Missing_Topic      = "missing_topic",
	.No_Anchor          = "no_anchor",
	.Missing_Task       = "missing_task",
	.Missing_Comment    = "missing_comment",
	.Invalid_Parent     = "invalid_parent",
	.Cycle              = "cycle",
	.Location_Cap       = "location_cap",
	.Not_Located        = "not_located",
	.Illegal_Transition = "illegal_transition",
	.Self_Link          = "self_link",
	.Duplicate_Link     = "duplicate_link",
	.Link_Cycle         = "link_cycle",
	.Scope_Mismatch     = "scope_mismatch",
	.Already_Promoted   = "already_promoted",
	.Table_Full         = "table_full",
	.Overflow           = "overflow",
	.Corrupt_Graph      = "corrupt_graph",
	.Out_Of_Memory      = "out_of_memory",
	.Invalid            = "invalid",
	.IO                 = "io",
	.Corrupt            = "corrupt",
	.Unsupported        = "unsupported",
	.Busy               = "busy",
	.Unsafe_Path        = "unsafe_store",
	.Indeterminate      = "indeterminate",
	.Stale_Generation   = "stale_generation",
	.Stale_Attempt      = "stale_attempt",
	.Stale_History      = "stale_history",
	.Not_Authorized     = "not_authorized",
	.Bad_Signature      = "bad_signature",
	.Bad_Evidence       = "bad_evidence",
	.Foreign_Store      = "foreign_store",
	.Managed_Task       = "managed_task",
	.Stale_Lease        = "stale_lease",
	.Lease_Expired      = "lease_expired",
	.Not_Interrupted    = "not_interrupted",
	.Name_Busy          = "name_busy",
	.Stale_Policy       = "stale_policy",
	.Inactive_Policy    = "inactive_policy",
	.Bad_Predecessor    = "bad_predecessor",
	.Clock_Regressed    = "clock_regressed",
	.Conflict           = "conflict",
	.Unsatisfied_Dependency = "unsatisfied_dependency",
	.Self_Dependency    = "self_dependency",
	.Duplicate_Dependency = "duplicate_dependency",
	.Dependency_Cycle   = "dependency_cycle",
	.Not_Linked         = "not_linked",
	.Not_Dependent      = "not_dependent",
}

@(rodata)
REFUSAL_SLUGS := [wp.Refusal]string {
	.None             = "",
	.Denied_Store     = "denied_store",
	.Denied_Profile   = "denied_profile",
	.Denied_Target    = "denied_target",
	.Denied_Write     = "denied_write",
	.Denied_Operation = "denied_operation",
	.Denied_Topic     = "denied_topic",
	.Denied_Version   = "denied_version",
	.Write_On_Read    = "write_on_read",
	.Stale_Store      = "stale_version",
	.Missing_Topic    = "missing_topic",
	.Missing_Task     = "missing_task",
	.Missing_Comment  = "missing_comment",
	.Scope_Mismatch   = "scope_mismatch",
	.Already_Promoted = "already_promoted",
}

// Board reasons grouped into the reported outcome classes.
outcome_of_reason :: proc(r: wb.Reason) -> Outcome {
	switch r {
	case .None: return .Ok
	case .Stale_Version: return .Stale_Store
	case .Stale_Revision, .Stale_Generation, .Stale_Attempt, .Stale_History, .Stale_Lease: return .Stale_Task
	case .Not_Authorized, .Bad_Signature, .Bad_Evidence, .Foreign_Store, .Managed_Task, .Stale_Policy, .Inactive_Policy: return .Denied
	case .Missing_Topic: return .Missing_Topic
	case .No_Anchor: return .No_Anchor
	case .Missing_Task: return .Missing_Task
	case .Busy: return .Busy
	case .Unsafe_Path: return .Unsafe
	case .Corrupt, .Corrupt_Graph: return .Corrupt
	case .IO, .Out_Of_Memory, .Overflow: return .Io
	case .Unsupported: return .Unsupported
	case .Indeterminate: return .Indeterminate
	case .Invalid_Topic, .Invalid_Text, .Invalid_Kind, .Invalid_ID, .Invalid_Status, .Missing_Comment, .Invalid_Parent, .Cycle, .Location_Cap, .Not_Located, .Illegal_Transition, .Self_Link, .Duplicate_Link, .Link_Cycle, .Scope_Mismatch, .Already_Promoted, .Table_Full, .Invalid, .Lease_Expired, .Not_Interrupted, .Name_Busy, .Bad_Predecessor, .Clock_Regressed, .Conflict: return .Rejected
	case .Unsatisfied_Dependency, .Self_Dependency, .Duplicate_Dependency, .Dependency_Cycle, .Not_Linked, .Not_Dependent: return .Rejected
	}
	return .Rejected
}

outcome_of_refusal :: proc(r: wp.Refusal) -> Outcome {
	switch r {
	case .None: return .Ok
	case .Denied_Store, .Denied_Profile, .Denied_Target, .Denied_Write, .Denied_Operation, .Denied_Topic, .Denied_Version, .Write_On_Read: return .Denied
	case .Stale_Store: return .Stale_Store
	case .Missing_Topic: return .Missing_Topic
	case .Missing_Task: return .Missing_Task
	case .Missing_Comment, .Scope_Mismatch, .Already_Promoted: return .Rejected
	}
	return .Rejected
}

// One result. Every field is a stable ID, count or enum name; the view, when
// present, borrows text from a state the caller keeps alive while rendering.
Report :: struct {
	op:          wp.Operation,
	outcome:     Outcome,
	reason:      string,
	topic:       wb.Topic_ID,
	has_version: bool,
	version:     u64,
	changed:     bool,
	has_task:    bool,
	task:        u64,
	has_comment: bool,
	comment:     u64,
	has_link:    bool,
	link:        u64,
	has_rev:     bool,
	revision:    u64,
	view:        ^wv.View,
	has_fence:   bool,
	fence:       Fence, // committed fences of a handover edit
	handover:    ^Handover_View, // signing inputs of handover-show
	board:       bool, // the board spelling
}

@(rodata)
KIND_NAMES := [wb.Kind]string {
	.Topic   = "topic",
	.Folder  = "folder",
	.Project = "project",
	.Task    = "task",
}

@(rodata)
ANOMALY_NAMES := [wb.Anomaly]string {
	.Missing_Parent    = "missing-parent",
	.Foreign_Parent    = "foreign-parent",
	.Cycle             = "cycle",
	.Dangling_Location = "dangling-location",
	.Depth_Bound       = "depth-bound",
}

@(private)
put_op :: proc(b: ^Buffer, op: wp.Operation) {
	put(b, wp.OP_PREFIX)
	put(b, wp.op_name(op))
}

@(private)
put_anomalies :: proc(b: ^Buffer, an: wb.Anomalies, json: bool) {
	first := true
	for a in wb.Anomaly {
		if a not_in an {continue}
		if json {
			if !first {put_byte(b, ',')}
			put_quoted(b, ANOMALY_NAMES[a], true)
		} else {
			if !first {put_byte(b, ',')}
			put(b, ANOMALY_NAMES[a])
		}
		first = false
	}
}

// Dispatch on the format. A topic is shown only when it was valid input.
render :: proc(r: ^Report, json: bool, b: ^Buffer) {
	if r.board {
		render_board(r, json, b)
	} else if json {
		render_json(r, b)
	} else {
		render_human(r, b)
	}
}

@(private)
topic_text :: proc(r: ^Report) -> string {
	return wb.topic_string(&r.topic)
}

@(private)
line_u64 :: proc(b: ^Buffer, name: string, v: u64) {
	put(b, name)
	put(b, ": ")
	put_u64(b, v)
	put_byte(b, '\n')
}

@(private)
render_human :: proc(r: ^Report, b: ^Buffer) {
	put_op(b, r.op)
	put(b, ": ")
	put(b, outcome_name(r.outcome))
	if len(r.reason) > 0 {
		put(b, " (")
		put(b, r.reason)
		put_byte(b, ')')
	}
	put_byte(b, '\n')
	put(b, "topic: ")
	put_escaped(b, topic_text(r), false)
	put_byte(b, '\n')
	if r.has_version {line_u64(b, "store-version", r.version)}
	if wp.is_edit(r.op) && (r.outcome == .Ok || r.outcome == .Unchanged) {
		put(b, "changed: ")
		put(b, r.changed ? "yes\n" : "no\n")
	}
	if r.has_task {line_u64(b, "task", r.task)}
	if r.has_rev {line_u64(b, "revision", r.revision)}
	if r.has_comment {line_u64(b, "comment", r.comment)}
	if r.has_link {line_u64(b, "link", r.link)}
	if r.has_fence {human_fence(&r.fence, b)}
	switch r.outcome {
	case .No_Anchor: put(b, "next: noko work create adds the first item and the anchor\n")
	case .Missing_Topic: put(b, "next: noko work register or noko work create adds the topic\n")
	case .Indeterminate: put(b, "next: reopen the store and read it before retrying; the edit may or may not be durable\n")
	case .Stale_Store: put(b, "next: read the store and retry with the current version\n")
	case .Ok, .Unchanged, .Empty, .Missing_Task, .Denied, .Unsupported, .Stale_Task, .Busy, .Unsafe, .Corrupt, .Rejected, .Io:
	}
	if r.view != nil {human_view(r.view, b)}
	if r.handover != nil {human_handover(r.handover, b)}
}

@(private)
human_row :: proc(b: ^Buffer, row: wb.Row, indent: bool) {
	if indent {
		n := min(wb.indent_width(row.depth), MAX_INDENT)
		for _ in 0 ..< n {put_byte(b, ' ')}
	}
	put(b, "item ")
	put_u64(b, u64(row.id))
	put_byte(b, ' ')
	put(b, KIND_NAMES[row.kind])
	put_byte(b, ' ')
	put(b, wb.status_names[row.status])
	put(b, " rev=")
	put_u64(b, row.revision)
	put(b, " pos=")
	put_u64(b, row.position)
	put(b, " depth=")
	put_int(b, row.depth)
	if row.kind == .Topic {put(b, " anchor")}
	if row.anomalies != {} {
		put(b, " anomalies=")
		put_anomalies(b, row.anomalies, false)
	}
	put_byte(b, ' ')
	put_quoted(b, row.title, false)
	put_byte(b, '\n')
}

@(private)
human_view :: proc(v: ^wv.View, b: ^Buffer) {
	if v.status != .Ok {return}
	switch v.kind {
	case .List, .Lanes:
		line_u64(b, "anchor", u64(v.anchor))
		put(b, "items: ")
		put_int(b, v.items)
		put_byte(b, '\n')
		put(b, "lanes:")
		for s in wb.Status {
			put_byte(b, ' ')
			put(b, wb.status_names[s])
			put_byte(b, '=')
			put_int(b, v.counts[s])
		}
		put_byte(b, '\n')
		for row, i in v.rows {
			human_row(b, row, v.kind == .Lanes)
			human_targets(b, wv.row_externals(v, i))
		}
	case .Detail:
		d := &v.detail
		human_row(b, d.row, false)
		human_targets(b, wv.row_externals(v, 0))
		for p in d.placements {
			put(b, "placement: parent=")
			put_u64(b, u64(p.parent))
			put(b, " position=")
			put_u64(b, p.position)
			put(b, p.primary ? " primary\n" : " secondary\n")
		}
		put(b, "ancestors:")
		for a in d.ancestors {
			put_byte(b, ' ')
			put_u64(b, u64(a))
		}
		put_byte(b, '\n')
		for c in d.comments {
			put(b, "comment: ")
			put_u64(b, u64(c.id))
			if c.reply != 0 {
				put(b, " reply=")
				put_u64(b, u64(c.reply))
			}
			if c.promoted != 0 {
				put(b, " promoted=")
				put_u64(b, u64(c.promoted))
			}
			put_byte(b, ' ')
			put_quoted(b, c.body, false)
			put_byte(b, '\n')
		}
		for l in d.incoming {
			put(b, "link-in: ")
			put_u64(b, u64(l.id))
			put(b, " from=")
			put_u64(b, u64(l.from))
			put_byte(b, '\n')
		}
		for l in d.outgoing {
			put(b, "link-out: ")
			put_u64(b, u64(l.id))
			put(b, " to=")
			put_u64(b, u64(l.to))
			put_byte(b, '\n')
		}
		put(b, "suppressed: ")
		put_int(b, d.suppressed)
		put_byte(b, '\n')
	case .Tree:
		line_u64(b, "root", u64(v.tree.root))
		put(b, "depth: ")
		put_int(b, v.tree.depth)
		put_byte(b, '\n')
		put(b, v.tree.truncated ? "truncated: yes\n" : "truncated: no\n")
		put(b, "nodes: ")
		put_int(b, len(v.tree.nodes))
		put_byte(b, '\n')
		for row in v.tree.nodes {human_row(b, row, true)}
		for e in v.tree.edges {
			put(b, "edge: parent=")
			put_u64(b, u64(e.parent))
			put(b, " child=")
			put_u64(b, u64(e.child))
			put(b, " position=")
			put_u64(b, e.position)
			put(b, e.primary ? " primary\n" : " secondary\n")
		}
	case .Dependencies:
		line_u64(b, "task", u64(v.deps.task))
		put(b, v.deps.ready ? "ready: yes\n" : "ready: no\n")
		put(b, "direct:")
		for id in v.deps.direct {
			put_byte(b, ' ')
			put_u64(b, u64(id))
		}
		put_byte(b, '\n')
		put(b, "blockers:")
		for id in v.deps.blockers {
			put_byte(b, ' ')
			put_u64(b, u64(id))
		}
		put_byte(b, '\n')
	}
}

@(private)
j_id :: proc(b: ^Buffer, v: u64) {
	put_byte(b, '"')
	put_u64(b, v)
	put_byte(b, '"')
}

@(private)
j_opt :: proc(b: ^Buffer, name: string, present: bool, v: u64) {
	put_byte(b, ',')
	put_quoted(b, name, true)
	put_byte(b, ':')
	if present {j_id(b, v)} else {put(b, "null")}
}

@(private)
render_json :: proc(r: ^Report, b: ^Buffer) {
	put(b, `{"schema":"noko.work.v1","operation":"`)
	put_op(b, r.op)
	put(b, `","outcome":"`)
	put(b, outcome_name(r.outcome))
	put(b, `","reason":`)
	if len(r.reason) > 0 {put_quoted(b, r.reason, true)} else {put(b, "null")}
	put(b, `,"topic":`)
	put_quoted(b, topic_text(r), true)
	j_opt(b, "store_version", r.has_version, r.version)
	put(b, `,"changed":`)
	put(b, r.changed ? "true" : "false")
	j_opt(b, "task", r.has_task, r.task)
	j_opt(b, "revision", r.has_rev, r.revision)
	j_opt(b, "comment", r.has_comment, r.comment)
	j_opt(b, "link", r.has_link, r.link)
	put(b, `,"view":`)
	if r.view != nil && r.view.status == .Ok {json_view(r.view, b)} else {put(b, "null")}
	// Handover keys appear only for handover results, so every earlier
	// result keeps its exact bytes.
	if r.has_fence {
		put(b, `,"fence":`)
		json_fence(&r.fence, b)
	}
	if r.handover != nil {
		put(b, `,"handover":`)
		json_handover(r.handover, b)
	}
	put(b, "}\n")
}

// One line per reference, drone targets first.
@(private)
human_targets :: proc(b: ^Buffer, targets: []wb.External) {
	for e in targets {
		put(b, e.kind == .Drone ? "  drone " : "  note ")
		put_quoted(b, e.target, false)
		put_byte(b, '\n')
	}
}

// Both arrays are always present. The table order is the sorted order.
@(private)
json_targets :: proc(b: ^Buffer, targets: []wb.External) {
	for kind in wb.Target_Kind {
		put(b, kind == .Drone ? `,"drone_links":[` : `,"note_links":[`)
		first := true
		for e in targets {
			if e.kind != kind {continue}
			if !first {put_byte(b, ',')}
			put_quoted(b, e.target, true)
			first = false
		}
		put_byte(b, ']')
	}
}

@(private)
json_row :: proc(b: ^Buffer, row: wb.Row, targets: []wb.External) {
	put(b, `{"id":`)
	j_id(b, u64(row.id))
	put(b, `,"kind":"`)
	put(b, KIND_NAMES[row.kind])
	put(b, `","anchor":`)
	put(b, row.kind == .Topic ? "true" : "false")
	put(b, `,"status":"`)
	put(b, wb.status_names[row.status])
	put(b, `","revision":`)
	j_id(b, row.revision)
	put(b, `,"position":`)
	j_id(b, row.position)
	put(b, `,"depth":`)
	put_int(b, row.depth)
	put(b, `,"anomalies":[`)
	put_anomalies(b, row.anomalies, true)
	put(b, `],"title":`)
	put_quoted(b, row.title, true)
	json_targets(b, targets)
	put_byte(b, '}')
}

@(private)
json_view :: proc(v: ^wv.View, b: ^Buffer) {
	switch v.kind {
	case .List, .Lanes:
		put(b, v.kind == .List ? `{"kind":"list","anchor":` : `{"kind":"lanes","anchor":`)
		j_id(b, u64(v.anchor))
		put(b, `,"items":`)
		put_int(b, v.items)
		put(b, `,"counts":{`)
		for s in wb.Status {
			if s != .Proposed {put_byte(b, ',')}
			put_quoted(b, wb.status_names[s], true)
			put_byte(b, ':')
			put_int(b, v.counts[s])
		}
		put(b, `},"rows":[`)
		for row, i in v.rows {
			if i > 0 {put_byte(b, ',')}
			json_row(b, row, wv.row_externals(v, i))
		}
		put(b, "]}")
	case .Detail:
		d := &v.detail
		put(b, `{"kind":"detail","row":`)
		json_row(b, d.row, wv.row_externals(v, 0))
		put(b, `,"placements":[`)
		for p, i in d.placements {
			if i > 0 {put_byte(b, ',')}
			put(b, `{"parent":`)
			j_id(b, u64(p.parent))
			put(b, `,"position":`)
			j_id(b, p.position)
			put(b, `,"primary":`)
			put(b, p.primary ? "true}" : "false}")
		}
		put(b, `],"ancestors":[`)
		for a, i in d.ancestors {
			if i > 0 {put_byte(b, ',')}
			j_id(b, u64(a))
		}
		put(b, `],"comments":[`)
		for c, i in d.comments {
			if i > 0 {put_byte(b, ',')}
			put(b, `{"id":`)
			j_id(b, u64(c.id))
			put(b, `,"reply":`)
			if c.reply != 0 {j_id(b, u64(c.reply))} else {put(b, "null")}
			put(b, `,"promoted":`)
			if c.promoted != 0 {j_id(b, u64(c.promoted))} else {put(b, "null")}
			put(b, `,"body":`)
			put_quoted(b, c.body, true)
			put_byte(b, '}')
		}
		put(b, `],"incoming":[`)
		for l, i in d.incoming {
			if i > 0 {put_byte(b, ',')}
			put(b, `{"id":`)
			j_id(b, u64(l.id))
			put(b, `,"from":`)
			j_id(b, u64(l.from))
			put_byte(b, '}')
		}
		put(b, `],"outgoing":[`)
		for l, i in d.outgoing {
			if i > 0 {put_byte(b, ',')}
			put(b, `{"id":`)
			j_id(b, u64(l.id))
			put(b, `,"to":`)
			j_id(b, u64(l.to))
			put_byte(b, '}')
		}
		put(b, `],"suppressed":`)
		put_int(b, d.suppressed)
		put_byte(b, '}')
	case .Tree:
		put(b, `{"kind":"tree","root":`)
		j_id(b, u64(v.tree.root))
		put(b, `,"depth":`)
		put_int(b, v.tree.depth)
		put(b, `,"truncated":`)
		put(b, v.tree.truncated ? "true" : "false")
		put(b, `,"nodes":[`)
		for row, i in v.tree.nodes {
			if i > 0 {put_byte(b, ',')}
			json_row(b, row, wv.row_externals(v, i))
		}
		put(b, `],"edges":[`)
		for e, i in v.tree.edges {
			if i > 0 {put_byte(b, ',')}
			put(b, `{"parent":`)
			j_id(b, u64(e.parent))
			put(b, `,"child":`)
			j_id(b, u64(e.child))
			put(b, `,"position":`)
			j_id(b, e.position)
			put(b, `,"primary":`)
			put(b, e.primary ? "true}" : "false}")
		}
		put(b, "]}")
	case .Dependencies:
		put(b, `{"kind":"dependencies","task":`)
		j_id(b, u64(v.deps.task))
		put(b, `,"ready":`)
		put(b, v.deps.ready ? "true" : "false")
		put(b, `,"direct":[`)
		for id, i in v.deps.direct {
			if i > 0 {put_byte(b, ',')}
			j_id(b, u64(id))
		}
		put(b, `],"blockers":[`)
		for id, i in v.deps.blockers {
			if i > 0 {put_byte(b, ',')}
			j_id(b, u64(id))
		}
		put(b, "]}")
	}
}
