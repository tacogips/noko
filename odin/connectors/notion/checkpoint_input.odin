package connector_notion

import "core:mem"
import "core:strings"

@(private)
Checkpoint_Input :: struct {
	key: Checkpoint_Digest,
	present, resume: bool,
}

// compact has already decoded printable ASCII escapes, including every
// accepted member name. Keep presence independently of JSON null handling.
@(private)
checkpoint_input :: proc(p: ^Write_Plan, arguments: string, allocator: mem.Allocator) -> Fault {
	at := 1
	for {
		name, _, more := members_next(arguments, &at)
		if !more {return fault_of(.Ok)}
		if name == "requestId" || name == "resume" {break}
	}

	args, ok := checkpoint_fields(arguments, {"requestId", "resume", "pageId", "children"})
	if !ok {return bad_argument("argument")}
	id := args[0]
	if len(id) != 34 || id[0] != '"' || id[33] != '"' {return bad_argument("requestId")}
	for c in transmute([]u8)id[1:33] {
		if strings.index_byte(HEX_LOWER, c) < 0 {return bad_argument("requestId")}
	}
	if args[1] != "" && args[1] != "true" {return bad_argument("resume")}
	page, f := id_of(args[2], "pageId")
	if f.status != .Ok {return f}
	if len(args[3]) <= 2 || args[3][0] != '[' {return bad_argument("children")}
	normalized: Sink
	normalized.b.buf.allocator = allocator
	put(&normalized, "[")
	at = 1
	for {
		block, more := elements_next(args[3], &at)
		if !more {break}
		if _, st := checkpoint_block(block, false, allocator); st != .Ok {
			if st == .Memory {return fault_of(st)}
			return refused_children("checkpointing requires flat text blocks")
		}
		if len(normalized.b.buf) > 1 {put(&normalized, ",")}
		_, typed := member(block, "type")
		_, object := member(block, "object")
		if !typed && object {
			put(&normalized, block[:len(block)-1], `,"type":"`, checkpoint_kind(block, false), `"}`)
		} else {
			put(&normalized, block)
		}
		if normalized.failed {return fault_of(.Memory)}
	}
	put(&normalized, "]")
	if normalized.failed {return fault_of(.Memory)}
	p.page, p.children = page, args[3]
	p.checkpoint = {checkpoint_hash("noko.notion.request/1", id[1:33]), true, args[1] == "true"}
	f = tree_build(&p.tree, sink_text(&normalized), true, allocator)
	if f.status != .Ok {return f}
	if len(p.tree.attachments) != 0 || len(p.tree.jobs) != 1 || p.tree.jobs[0].parent != nil {
		return bad_argument("children")
	}
	for block in p.tree.jobs[0].list {
		if len(block.children) != 0 {return bad_argument("children")}
	}
	return fault_of(.Ok)
}

@(private)
checkpoint_validate_options :: proc(r: ^Request, p: ^Write_Plan) -> Fault {
	if p.checkpoint.present && r.dirs_n != 0 {return bad_argument("--allow-files")}
	return fault_of(.Ok)
}

// Returns borrowed raw values. An empty slot means the key was absent.
@(private)
checkpoint_fields :: proc(object: string, allowed: []string) -> (fields: [16]string, ok: bool) {
	if len(object) < 2 || object[0] != '{' || len(allowed) > len(fields) {return {}, false}
	at := 1
	for {
		key, raw, more := members_next(object, &at)
		if !more {return fields, true}
		slot := -1
		for name, i in allowed {
			if key == name {slot = i; break}
		}
		if slot < 0 || fields[slot] != "" {return {}, false}
		fields[slot] = raw
	}
}
