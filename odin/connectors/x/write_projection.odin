package x

import "core:strconv"
import "core:strings"
import soc "../soceffects"
import "spec"

@(private)
write_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 || strings.has_prefix(name, "__") {return false}
	for c, i in transmute([]u8)name {
		if c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' {continue}
		if i == 0 || c < '0' || c > '9' {return false}
	}
	return true
}

@(private)
write_response_key :: proc(node: spec.Projection_Field) -> string {
	return node.alias if node.alias != "" else node.field
}


// Produces the equivalent flat shape for pure typed checks and policy. The
// caller must keep and commit the original tree for matching and rendering.
write_flat :: proc(input: spec.Operands) -> (spec.Operands, bool) {
	o := input
	p := o.projection
	if p.fields == nil && p.root_alias == "" {return o, true}
	if o.select_fields != {} || !spec.projection_valid(o.id, p) {return {}, false}
	for field in p.fields {
		if field.parent == 0 {
			o.select_fields.fields[o.select_fields.count] = field.field
			o.select_fields.count += 1
		}
	}
	o.projection = {}
	return o, true
}

@(private)
write_graph_reply_start :: proc(out: ^Buffer, o: ^spec.Operands) {
	put(out, "{")
	if o.projection.fields == nil {return}
	quoted(out, o.projection.root_alias)
	put(out, ":{")
}

@(private)
write_graph_reply_end :: proc(out: ^Buffer, o: ^spec.Operands) {
	if o.projection.fields != nil {put(out, "}")}
	put(out, "}")
}

@(private)
write_rule_selected :: proc(out: ^Buffer, root: soc.JSON_Node, name: string,
                            p: spec.Projection, parent: u16) -> bool {
	meta, _ := soc.json_member(root, "meta")
	rows, _ := soc.json_member(root, "data")
	switch name {
	case "rules", "errors":
		items := rows.items
		if name == "errors" {
			errors, _ := soc.json_member(root, "errors")
			items = errors.items
			if len(items) == 0 {put(out, "null"); return !out.failed}
		}
		put(out, "[")
		for item, i in items {
			if i != 0 {put(out, ",")}
			write_rule_children(out, item, name, len(rows.items), p, parent)
		}
		put(out, "]")
	case "summary":
		summary, _ := soc.json_member(meta, "summary")
		write_rule_children(out, summary, name, len(rows.items), p, parent)
	case "pageInfo":
		write_rule_children(out, meta, name, len(rows.items), p, parent)
	case "sent":
		return rule_projection(out, root, name)
	case: return false
	}
	return !out.failed
}

@(private)
write_rule_children :: proc(out: ^Buffer, node: soc.JSON_Node, group: string, count: int,
                            p: spec.Projection, parent: u16) {
	put(out, "{")
	comma := false
	for field in p.fields {
		if field.parent != parent {continue}
		if comma {put(out, ",")}
		comma = true
		quoted(out, write_response_key(field))
		put(out, ":")
		key := field.field
		switch group {
		case "pageInfo":
			switch key {
			case "resultCount":
				n, has := member_kind(node, "result_count", .Number)
				parsed, ok := strconv.parse_u64(n.text, 10)
				write_value(out, parsed if has && ok && spec.digits(n.text, 20) else u64(count))
				continue
			case "nextToken": key = "next_token"
			case "previousToken": key = "previous_token"
			case "newestId": key = "newest_id"
			case "oldestId": key = "oldest_id"
			}
		case "summary":
			if key == "notCreated" {key = "not_created"}
			if key == "notDeleted" {key = "not_deleted"}
		case "errors":
			// Free-form diagnostics may echo operands and private rule text.
			if key != "status" {put(out, "null"); continue}
		}
		value, _ := soc.json_member(node, key)
		if (group == "errors" || group == "summary") && value.kind != .Number ||
		   (group == "rules" || group == "pageInfo") && value.kind != .String {value = {}}
		write_node(out, value)
	}
	put(out, "}")
}

@(private)
Write_Pick :: struct {field, key: string, index: u16}

@(private)
write_picks :: proc(o: ^spec.Operands) -> (picks: [spec.MAX_PROJECTION_FIELDS]Write_Pick, count: int) {
	if o.projection.fields == nil {
		for field, i in o.select_fields.fields[:o.select_fields.count] {picks[i] = {field, field, 0}}
		return picks, int(o.select_fields.count)
	}
	for field, i in o.projection.fields {
		if field.parent != 0 {continue}
		picks[count] = {field.field, write_response_key(field), u16(i+1)}
		count += 1
	}
	return
}

// Exposes the need for independently bound private output without granting it.
write_private_output :: proc(input: spec.Operands) -> bool {
	o, ok := normalize_write(input)
	if !ok {return false}
	flat, _ := write_flat(o)
	for field in flat.select_fields.fields[:flat.select_fields.count] {
		if field == "payload" {return true}
	}
	return false
}

// Admission gate used before binding, preview or send. The matcher checks
// output again and the caller must revalidate its binding before publishing.
write_output_admitted :: proc(input: spec.Operands, private_output: bool) -> bool {
	o, valid := normalize_write(input)
	if !valid {return false}
	return !write_private_output(o) || private_output
}
