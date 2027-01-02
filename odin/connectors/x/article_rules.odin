package x

import "core:mem"
import "core:strconv"
import soc "../soceffects"
import "spec"

@(private)
member_kind :: proc(node: soc.JSON_Node, key: string, kind: type_of(soc.JSON_Node{}.kind)) -> (soc.JSON_Node, bool) {
	value, found := soc.json_member(node, key)
	return value, found && value.kind == kind
}

@(private)
validate_ranges :: proc(array: soc.JSON_Node, length, entities: u64, entity: bool) -> bool {
	for entry in array.items {
		if entry.kind != .Object {return false}
		offset, offset_ok := member_kind(entry, "offset", .Number)
		size, size_ok := member_kind(entry, "length", .Number)
		at, at_ok := article_range_number(offset.text)
		n, n_ok := article_range_number(size.text)
		if !offset_ok || !size_ok || !at_ok || !n_ok || n == 0 || at > length || n > length - at {return false}
		if entity {
			key, exists := member_kind(entry, "key", .Number)
			index, numeric := article_range_number(key.text)
			if !exists || !numeric || index >= entities {return false}
		} else {
			style, exists := member_kind(entry, "style", .String)
			if !exists || !spec.clean(style.text, 128) {return false}
		}
	}
	return true
}

@(private)
article_range_number :: proc(text: string) -> (u64, bool) {
	if !spec.digits(text, 20) {return 0, false}
	return strconv.parse_u64(text, 10)
}

@(private)
rich_article :: proc(out: ^Buffer, raw: string, allocator: mem.Allocator) -> bool {
	state, valid := decode_input_json(raw, allocator)
	if !valid || state.kind != .Object {return false}
	blocks, has_blocks := member_kind(state, "blocks", .Array)
	entities, has_entities := soc.json_member(state, "entities")
	if !has_blocks || len(blocks.items) == 0 || (has_entities && entities.kind != .Array) {return false}
	for item in entities.items {if item.kind != .Object {return false}}
	for block, i in blocks.items {
		key, has_key := member_kind(block, "key", .String)
		text, has_text := member_kind(block, "text", .String)
		kind, has_type := member_kind(block, "type", .String)
		_, has_data := member_kind(block, "data", .Object)
		style_ranges, has_styles := member_kind(block, "inline_style_ranges", .Array)
		entity_ranges, has_ranges := member_kind(block, "entity_ranges", .Array)
		if block.kind != .Object || !has_key || !has_text || !has_type || !has_data || !has_styles ||
		   !has_ranges || !spec.clean(key.text, 128) || !spec.clean(kind.text, 128) {return false}
		for earlier in blocks.items[:i] {
			prior, _ := soc.json_member(earlier, "key")
			if prior.text == key.text {return false}
		}
		length: u64
		for scalar in text.text {
			length += 1
			if scalar > 0xffff {length += 1}
		}
		if !validate_ranges(style_ranges, length, 0, false) ||
		   !validate_ranges(entity_ranges, length, u64(len(entities.items)), true) {return false}
	}
	put(out, "{")
	for key, i in state.keys {
		if i != 0 {put(out, ",")}
		quoted(out, key)
		put(out, ":")
		write_node(out, state.items[i])
	}
	if !has_entities {put(out, ",\"entities\":[]")}
	put(out, "}")
	return !out.failed
}

@(private)
article_body :: proc(out: ^Buffer, operands: ^spec.Operands, allocator: mem.Allocator) -> bool {
	put(out, "{\"title\":")
	quoted(out, param_text(operands, "title"))
	put(out, ",\"content_state\":")
	if raw, rich := spec.value(operands, "contentStateJSON").(spec.Raw_JSON); rich {
		if !rich_article(out, string(raw), allocator) {return false}
	} else {
		put(out, "{\"blocks\":[{\"key\":\"xgw0\",\"text\":")
		quoted(out, param_text(operands, "text"))
		put(out, ",\"type\":\"unstyled\",\"inline_style_ranges\":[],\"entity_ranges\":[],\"data\":{}}],\"entities\":[]}")
	}
	put(out, "}")
	return !out.failed
}

@(private)
rules_body :: proc(out, target: ^Buffer, operands: ^spec.Operands, allocator: mem.Allocator) -> bool {
	put(out, "{")
	for element in ([?][2]string{{"addJSON", "add"}, {"deleteJSON", "delete"}}) {
		raw, supplied := spec.value(operands, element[0]).(spec.Raw_JSON)
		if !supplied {continue}
		node, valid := decode_input_json(string(raw), allocator)
		if !valid || (node.kind != .Object && node.kind != .Array) {return false}
		if buffer_text(out) != "{" {put(out, ",")}
		quoted(out, element[1])
		put(out, ":")
		write_node(out, node)
	}
	put(out, "}")
	sep := "?"
	for control in ([?][2]string{{"dryRun", "dry_run"}, {"deleteAll", "delete_all"}}) {
		flag, supplied := spec.value(operands, control[0]).(bool)
		if supplied {query_pair(target, &sep, control[1], "true" if flag else "false")}
	}
	return !out.failed && !target.failed
}
