// The public `noko board` forms over the default local board: parsing, static
// refusals and the stable text and JSON shapes. Pure and portable. The
// explicit store forms stay in board.odin.
package workcli

import wb "../workboard"
import wp "../workplan"
import wv "../workview"

@(private)
Public_Flag :: enum u8 {
	Title,
	Topic,
	Parent,
	Kind,
	Status,
	Output,
	Root,
	Expected_Revision,
	Body,
	Reply_To,
}

@(private, rodata)
PUBLIC_FLAGS := [Public_Flag]string {
	.Title             = "--title",
	.Topic             = "--topic",
	.Parent            = "--parent",
	.Kind              = "--kind",
	.Status            = "--status",
	.Output            = "--output",
	.Root              = "--root",
	.Expected_Revision = "--expected-revision",
	.Body              = "--body",
	.Reply_To          = "--reply-to",
}

@(private)
Public_Flags :: bit_set[Public_Flag;u16]

@(private, rodata)
PUBLIC_NAMES := [wp.Public_Action]string {
	.Create   = "create",
	.Move     = "move",
	.Locate   = "locate",
	.Unlocate = "unlocate",
	.Status   = "status",
	.Comment  = "comment",
	.Promote  = "promote",
	.List     = "list",
	.Show     = "show",
	.View     = "view",
}

@(private)
public_allowed :: proc(a: wp.Public_Action) -> Public_Flags {
	switch a {
	case .Create: return {.Title, .Parent, .Topic, .Kind, .Status}
	case .Move: return {.Parent, .Root}
	case .Locate, .Unlocate: return {.Parent}
	case .Status: return {.Expected_Revision}
	case .Comment: return {.Body, .Reply_To}
	case .Promote: return {}
	case .List: return {.Parent, .Topic, .Status, .Output}
	case .Show, .View: return {.Output}
	}
	return {}
}

@(private)
public_arity :: proc(a: wp.Public_Action) -> int {
	switch a {
	case .Create, .List: return 0
	case .Status: return 2
	case .Move, .Locate, .Unlocate, .Comment, .Promote, .Show, .View: return 1
	}
	return 0
}

public_action :: proc(name: string) -> (wp.Public_Action, bool) {
	for n, a in PUBLIC_NAMES {
		if n == name {return a, true}
	}
	return .Create, false
}

// Any store or authority option selects the explicit forms, so partial
// explicit arguments never fall back to the default board.
@(private)
explicit_form :: proc(rest: []string) -> bool {
	for arg in rest {
		switch arg {
		case "--store", "--scope", "--profile", "--target", "--operation", "--write", "--expected": return true
		}
	}
	return false
}

// A u64 as the historical parser accepted it, with an optional plus sign.
@(private)
revision_of :: proc(text: string) -> (v: u64, ok: bool) {
	digits := text
	if len(digits) > 1 && digits[0] == '+' {digits = digits[1:]}
	if len(digits) == 0 {return 0, false}
	for c in transmute([]u8)digits {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

// Flags may surround the ordered positionals. Every malformed form is refused
// before any IO and no argument is echoed.
@(private)
parse_public :: proc(action: wp.Public_Action, rest: []string) -> (p: Parsed, why: Usage) {
	p.board, p.local = true, true
	allowed := public_allowed(action)
	seen: Public_Flags
	values: [Public_Flag]string
	operands: [2]string
	count := 0
	i := 0
	for i < len(rest) {
		arg := rest[i]
		i += 1
		if len(arg) < 2 || arg[0] != '-' {
			if count < len(operands) {operands[count] = arg}
			count += 1
			continue
		}
		if arg == "--help" || arg == "-h" {return {}, .Help_Not_Alone}
		flag: Public_Flag
		known := false
		for name, f in PUBLIC_FLAGS {
			if name == arg {flag, known = f, true}
		}
		if !known || flag not_in allowed {return {}, .Unknown_Option}
		if flag in seen {return {}, .Repeated_Option}
		seen += {flag}
		if flag == .Root {continue}
		if i >= len(rest) || (len(rest[i]) > 0 && rest[i][0] == '-') {return {}, .Missing_Value}
		values[flag] = rest[i]
		i += 1
	}
	if count != public_arity(action) {return {}, .Wrong_Arguments}

	req := wp.Public_Request{action = action, kind = .Task}
	req.text = action == .Comment ? values[.Body] : values[.Title]
	req.id = operands[0]
	req.parent, req.has_parent = values[.Parent], .Parent in seen
	req.topic, req.has_topic = values[.Topic], .Topic in seen
	req.reply, req.has_reply = values[.Reply_To], .Reply_To in seen
	req.root = .Root in seen

	switch action {
	case .Create:
		if .Title not_in seen {return {}, .Wrong_Arguments}
		if req.has_parent == req.has_topic {return {}, .Wrong_Arguments}
	case .Move:
		if req.has_parent == req.root {return {}, .Wrong_Arguments}
	case .Locate, .Unlocate:
		if !req.has_parent {return {}, .Wrong_Arguments}
	case .Status:
		if .Expected_Revision not_in seen {return {}, .Wrong_Arguments}
		revision, ok := revision_of(values[.Expected_Revision])
		if !ok {return {}, .Invalid_Number}
		req.expected = revision
		status, known := status_filter(operands[1])
		if !known {return {}, .Invalid_Status}
		req.status = status
	case .Comment:
		if .Body not_in seen {return {}, .Wrong_Arguments}
	case .List:
		if req.has_parent && req.has_topic {return {}, .Wrong_Arguments}
	case .Promote, .Show, .View:
	}
	if .Kind in seen {
		switch values[.Kind] {
		case "task": req.kind = .Task
		case "folder": req.kind = .Folder
		case "project": req.kind = .Project
		case: return {}, .Invalid_Kind
		}
	}
	if .Status in seen {
		status, known := status_filter(values[.Status])
		if !known {return {}, .Invalid_Status}
		req.status = status
	}
	if .Output in seen {
		switch values[.Output] {
		case "text":
		case "json": p.json = true
		case: return {}, .Invalid_Output
		}
	}
	p.public = req
	return
}

@(private)
PUBLIC_KINDS := [wb.Kind]string {
	.Topic   = "Topic",
	.Folder  = "Folder",
	.Project = "Project",
	.Task    = "Task",
}

@(private)
public_line :: proc(b: ^Buffer, item: wv.Public_Item) {
	id := item.public
	put(b, wb.public_text(&id))
	put_byte(b, ' ')
	put(b, item.row.title)
	put_byte(b, ' ')
	put(b, wb.status_names[item.row.status])
	put(b, " revision ")
	put_u64(b, item.row.revision)
	put_byte(b, '\n')
}

@(private)
public_strings :: proc(b: ^Buffer, values: []string) {
	put_byte(b, '[')
	for v, i in values {
		if i > 0 {put_byte(b, ',')}
		put_quoted(b, v, true)
	}
	put_byte(b, ']')
}

@(private)
public_json :: proc(b: ^Buffer, state: ^wb.State, item: wv.Public_Item) {
	id := item.public
	drones := wv.public_links(state, item.row.id, .Drone, context.temp_allocator)
	notes := wv.public_links(state, item.row.id, .Note, context.temp_allocator)
	created, updated: [wv.PUBLIC_TIME_BYTES]u8
	put(b, `{"created_at":"`)
	put(b, wv.public_time(item.created, &created))
	put(b, `","drone_links":`)
	public_strings(b, drones)
	put(b, `,"id":"`)
	put(b, wb.public_text(&id))
	put(b, `","kind":"`)
	put(b, PUBLIC_KINDS[item.row.kind])
	put(b, `","note_links":`)
	public_strings(b, notes)
	put(b, `,"revision":`)
	put_u64(b, item.row.revision)
	put(b, `,"status":"`)
	put(b, wb.status_names[item.row.status])
	put(b, `","title":`)
	put_quoted(b, item.row.title, true)
	put(b, `,"updated_at":"`)
	put(b, wv.public_time(item.updated, &updated))
	put(b, `"}`)
}

// The one output shape of each read, and of the item an edit prints.
@(private)
render_public :: proc(b: ^Buffer, state: ^wb.State, action: wp.Public_Action, json: bool, items: []wv.Public_Item) {
	if action == .View {
		if json {put(b, `{"lanes":[`)}
		for lane in wb.Status {
			if json {
				if lane != .Proposed {put_byte(b, ',')}
				put(b, `{"items":[`)
			} else {
				put(b, wb.status_names[lane])
				put(b, ": ")
			}
			first := true
			for item in items {
				if item.row.status != lane {continue}
				if !first {put(b, json ? "," : ", ")}
				first = false
				if json {
					public_json(b, state, item)
				} else {
					id := item.public
					put(b, wb.public_text(&id))
					put_byte(b, ' ')
					put(b, item.row.title)
				}
			}
			if json {
				put(b, `],"status":"`)
				put(b, wb.status_names[lane])
				put(b, `"}`)
			} else {
				put_byte(b, '\n')
			}
		}
		if json {put(b, "]}\n")}
		return
	}
	if !json {
		for item in items {public_line(b, item)}
		return
	}
	if action == .List {put(b, `{"items":[`)}
	for item, i in items {
		if i > 0 {put_byte(b, ',')}
		public_json(b, state, item)
	}
	if action == .List {put(b, "]}")}
	put_byte(b, '\n')
}
