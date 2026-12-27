package webeditor

Op :: enum u8 {
	None,
	Definition,
	Editable_Copy,
	Node_Settings,
	Launch_Start,
	Launch_Status,
	Run_Evidence,
	Step_Evidence,
	Draft_Start,
	Draft_Status,
	Draft_Edit,
	Draft_Save,
	Draft_Discard,
	Recorded_Start,
	Receipt_Read,
}

Route :: struct {
	op:   Op,
	a, b: Small, // path identifiers
}

op_is_post :: proc(op: Op) -> bool {
	#partial switch op {
	case .Definition, .Editable_Copy, .Node_Settings, .Launch_Start, .Recorded_Start: return true
	case .Draft_Start, .Draft_Edit, .Draft_Save, .Draft_Discard: return true
	}
	return false
}

@(private)
strip :: proc(s, prefix: string) -> (rest: string, ok: bool) {
	if len(s) < len(prefix) || s[:len(prefix)] != prefix {return "", false}
	return s[len(prefix):], true
}

// The raw request target must match exactly, so queries, encoded aliases,
// extra segments and other verbs never match.
match :: proc(method, target: string) -> (route: Route) {
	rest, ok := strip(target, "/api/v1/")
	if !ok {return}
	if tail, drafts := strip(rest, "workflow-editor/drafts"); drafts {return match_draft(method, tail)}
	if id, found := strip(rest, "workflow-editor/recorded-launches/"); found {
		if method == "POST" && receipt_label(id) {route.op, route.a = .Recorded_Start, small(id)}
		return
	}
	if id, found := strip(rest, "workflow-editor/receipts/"); found {
		if method == "GET" && receipt_label(id) {route.op, route.a = .Receipt_Read, small(id)}
		return
	}
	if method == "POST" {
		switch rest {
		case "workflow-editor/definition": route.op = .Definition
		case "workflow-editor/node-settings": route.op = .Node_Settings
		case "workflow-editor/launches": route.op = .Launch_Start
		case:
			tail := strip(rest, "workflows/sources/") or_else ""
			SUFFIX :: "/editable-copy"
			if len(tail) > len(SUFFIX) && tail[len(tail) - len(SUFFIX):] == SUFFIX {
				id := tail[:len(tail) - len(SUFFIX)]
				if public_id(id) {route.op, route.a = .Editable_Copy, small(id)}
			}
		}
		return
	}
	if method != "GET" {return}
	if id, found := strip(rest, "workflow-editor/launches/"); found {
		if public_id(id) {route.op, route.a = .Launch_Status, small(id)}
		return
	}
	tail, found := strip(rest, "workflow-editor/runs/")
	if !found {return}
	cut := 0
	for cut < len(tail) && tail[cut] != '/' {cut += 1}
	if !public_id(tail[:cut]) {return}
	if cut == len(tail) {
		route.op, route.a = .Run_Evidence, small(tail)
		return
	}
	step, is_step := strip(tail[cut:], "/steps/")
	if is_step && public_id(step) {
		route.op, route.a, route.b = .Step_Evidence, small(tail[:cut]), small(step)
	}
	return
}

// tail follows workflow-editor/drafts.
@(private)
match_draft :: proc(method, tail: string) -> (route: Route) {
	if tail == "" {
		if method == "POST" {route.op = .Draft_Start}
		return
	}
	id, ok := strip(tail, "/")
	if !ok {return}
	op := Op.Draft_Status
	if method == "POST" {
		cut := 0
		for cut < len(id) && id[cut] != '/' {cut += 1}
		switch id[cut:] {
		case "/edit": op = .Draft_Edit
		case "/save": op = .Draft_Save
		case "/discard": op = .Draft_Discard
		case: return
		}
		id = id[:cut]
	} else if method != "GET" {
		return
	}
	if public_id(id) {route.op, route.a = op, small(id)}
	return
}

op_is_draft :: proc(op: Op) -> bool {
	#partial switch op {
	case .Draft_Start, .Draft_Status, .Draft_Edit, .Draft_Save, .Draft_Discard: return true
	}
	return false
}
