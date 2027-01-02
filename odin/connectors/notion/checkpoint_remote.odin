package connector_notion

import "core:crypto/sha2"
import "core:mem"
import transport "../transport"

@(private)
checkpoint_color :: proc(raw: string) -> (string, bool) {
	if raw == "" {return `"default"`, true}
	for color in ([]string{`"default"`, `"gray"`, `"brown"`, `"orange"`, `"yellow"`, `"green"`, `"blue"`, `"purple"`, `"pink"`, `"red"`,
		`"gray_background"`, `"brown_background"`, `"orange_background"`, `"yellow_background"`, `"green_background"`,
		`"blue_background"`, `"purple_background"`, `"pink_background"`, `"red_background"`}) {
		if raw == color {return color, true}
	}
	return "", false
}

@(private)
checkpoint_rich :: proc(hash: ^sha2.Context_256, raw: string, response: bool, allocator: mem.Allocator) -> Status {
	if raw != "" && raw[0] != '[' {return .Bad_Response}
	at := 1
	attrs: Checkpoint_Digest
	content: sha2.Context_256
	group := false
	for {
		run, more := elements_next(raw, &at)
		if !more {break}
		fields, ok := checkpoint_fields(run, {"type", "text", "annotations", "plain_text", "href"})
		if !ok || (fields[0] != "" && fields[0] != `"text"`) || (!response && (fields[3] != "" || fields[4] != "")) {return .Bad_Response}
		text, text_ok := checkpoint_fields(fields[1], {"content", "link"})
		if !text_ok {return .Bad_Response}
		value, f := string_of(text[0], "content", allocator)
		if f.status != .Ok {return f.status == .Memory ? .Memory : .Bad_Response}
		link := ""
		if text[1] != "" && text[1] != "null" {
			obj, link_ok := checkpoint_fields(text[1], {"url"})
			if !link_ok {return .Bad_Response}
			link, f = string_of(obj[0], "url", allocator)
			if f.status != .Ok || link == "" {return f.status == .Memory ? .Memory : .Bad_Response}
		}
		annotation := fields[2]
		if annotation == "" {annotation = "{}"}
		format, format_ok := checkpoint_fields(annotation, {"bold", "italic", "strikethrough", "underline", "code", "color"})
		if !format_ok {return .Bad_Response}
		flags: u8
		for flag, i in format[:5] {
			switch flag {
			case "", "false":
			case "true": flags |= 1 << uint(i)
			case: return .Bad_Response
			}
		}
		color, color_ok := checkpoint_color(format[5])
		if !color_ok {return .Bad_Response}
		next := checkpoint_hash("text-attributes", string([]u8{flags}), color, link)
		if !group || next != attrs {
			if group {
				digest := checkpoint_final(&content)
				sha2.update(hash, attrs[:])
				sha2.update(hash, digest[:])
			}
			attrs = next
			sha2.init_256(&content)
			group = true
		}
		sha2.update(&content, transmute([]u8)value)
	}
	if group {
		digest := checkpoint_final(&content)
		sha2.update(hash, attrs[:])
		sha2.update(hash, digest[:])
	}
	return .Ok
}

// Borrows the explicit type or the body key of locally supplied shorthand.
@(private)
checkpoint_kind :: proc(raw: string, response: bool) -> string {
	if typ, present := member(raw, "type"); present {
		if len(typ) >= 2 && typ[0] == '"' {return typ[1:len(typ)-1]}
		return ""
	}
	if response {return ""}
	at := 1
	for {
		key, _, more := members_next(raw, &at)
		if !more {return ""}
		if key != "object" {return key}
	}
}

// A positive schema for bodies whose stable content can be compared. All
// metadata admitted on responses is separate from the body and its digest.
@(private)
checkpoint_block :: proc(raw: string, response: bool, allocator: mem.Allocator) -> (Checkpoint_Digest, Status) {
	if len(raw) < 2 || raw[0] != '{' {return {}, .Bad_Response}
	kind := checkpoint_kind(raw, response)
	switch kind {
	case "paragraph", "heading_1", "heading_2", "heading_3", "bulleted_list_item", "numbered_list_item", "quote", "toggle", "to_do", "code":
	case "child_page":
		if !response {return {}, .Bad_Response}
	case:
		return {}, .Bad_Response
	}
	allowed := [?]string{kind, "type", "object", "id", "parent", "archived", "in_trash", "has_children",
		"created_time", "last_edited_time", "created_by", "last_edited_by"}
	outer, ok := checkpoint_fields(raw, allowed[:response ? len(allowed) : 3])
	if !ok || (outer[2] != "" && outer[2] != `"block"`) ||
	   (response && outer[2] == "") {return {}, .Bad_Response}
	if kind == "child_page" {
		fields, child_ok := checkpoint_fields(outer[0], {"title"})
		if !child_ok {return {}, .Bad_Response}
		title, f := string_of(fields[0], "title", allocator)
		if f.status != .Ok {return {}, f.status == .Memory ? .Memory : .Bad_Response}
		return checkpoint_hash(kind, title), .Ok
	}

	fields, body_ok := checkpoint_fields(outer[0], {"rich_text", "color", "checked", "language", "is_toggleable", "caption"})
	if !body_ok {return {}, .Bad_Response}
	if kind != "to_do" && fields[2] != "" || kind != "code" && (fields[3] != "" || fields[5] != "") ||
	   kind == "code" && fields[1] != "" ||
	   kind != "heading_1" && kind != "heading_2" && kind != "heading_3" && fields[4] != "" {return {}, .Bad_Response}
	for raw_bool in ([]string{fields[2], fields[4]}) {
		if raw_bool != "" && raw_bool != "true" && raw_bool != "false" {return {}, .Bad_Response}
	}
	language := ""
	if fields[3] != "" {
		f: Fault
		language, f = string_of(fields[3], "language", allocator)
		if f.status != .Ok || len(language) < 1 || len(language) > 80 {return {}, f.status == .Memory ? .Memory : .Bad_Response}
	}
	color, color_ok := checkpoint_color(fields[1])
	if !color_ok {return {}, .Bad_Response}
	// Separate rich text and caption hashes so the boundary cannot be moved.
	h: sha2.Context_256
	sha2.init_256(&h)
	if st := checkpoint_rich(&h, fields[0], response, allocator); st != .Ok {return {}, st}
	body := checkpoint_final(&h)
	sha2.init_256(&h)
	if st := checkpoint_rich(&h, fields[5], response, allocator); st != .Ok {return {}, st}
	caption := checkpoint_final(&h)
	return checkpoint_hash("block/1", kind, color, fields[2] == "true" ? "1" : "0", language,
		fields[4] == "true" ? "1" : "0", string(body[:]), string(caption[:])), .Ok
}

@(private)
Checkpoint_Row :: struct {
	id: u128,
	body: Checkpoint_Digest,
}

@(private)
checkpoint_read_row :: proc(raw: string, target: u128, flat: bool, allocator: mem.Allocator) -> (Checkpoint_Row, Status) {
	body, st := checkpoint_block(raw, true, allocator)
	if st != .Ok {return {}, st}
	id, _ := member(raw, "id")
	text, f := id_of(id, "id")
	if f.status != .Ok {return {}, .Bad_Response}
	for name in ([]string{"archived", "in_trash", "has_children"}) {
		if second, present := member(raw, name); present {
			if second != "false" && !(name == "has_children" && second == "true" && !flat) {return {}, .Bad_Response}
		}
	}
	if flat {
		children, _ := member(raw, "has_children")
		if children != "false" {return {}, .Bad_Response}
	}
	if parent, present := member(raw, "parent"); present {
		fields, ok := checkpoint_fields(parent, {"type", "page_id", "block_id"})
		if !ok || fields[1] != "" && fields[2] != "" {return {}, .Bad_Response}
		want := fields[1] != "" ? `"page_id"` : `"block_id"`
		if fields[0] != want {return {}, .Bad_Response}
		parent_id, pf := id_of(fields[1] != "" ? fields[1] : fields[2], "parent")
		if pf.status != .Ok || checkpoint_uuid(parent_id) != target {return {}, .Bad_Response}
	}
	if !flat {
		has_children, _ := member(raw, "has_children")
		body = checkpoint_hash("baseline/1", string(body[:]), has_children == "true" ? "1" : "0")
	}
	return {checkpoint_uuid(text), body}, .Ok
}

@(private)
checkpoint_listing :: proc(resp: []u8, allocator: mem.Allocator) -> (results, next: string, st: Status) {
	out: Sink
	out.b.buf.allocator = allocator
	if !compact(&out, string(resp)) {return "", "", .Bad_Response}
	if out.failed {return "", "", .Memory}
	fields, ok := checkpoint_fields(sink_text(&out), {"object", "results", "has_more", "next_cursor", "type", "block", "request_id"})
	if !ok || fields[0] != `"list"` || len(fields[1]) < 2 || fields[1][0] != '[' ||
	   fields[4] != "" && fields[4] != `"block"` || fields[5] != "" && fields[5] != "{}" {return "", "", .Bad_Response}
	if fields[2] == "false" && fields[3] == "null" {return fields[1], "", .Ok}
	if fields[2] != "true" {return "", "", .Bad_Response}
	cursor, f := string_of(fields[3], "next_cursor", allocator)
	if f.status != .Ok {return "", "", f.status == .Memory ? .Memory : .Bad_Response}
	if len(cursor) < 1 || len(cursor) > MAX_CURSOR {return "", "", .Bad_Response}
	return fields[1], cursor, .Ok
}

// On start, fill the full ordered baseline. Otherwise compare positions
// against the baseline and the proven (or just returned) receipts.
@(private)
checkpoint_scan :: proc(s: ^Session, c: ^Checkpoint, starting: bool) -> Fault {
	pager: transport.Pager
	transport.pager_open(&pager, MAX_PAGES, u64(MAX_PAGES) * MAX_BODY)
	defer transport.pager_close(&pager)
	cursor: string
	defer delete(cursor)
	at := 0
	for _ in 0 ..< MAX_PAGES {
		path: Sink
		defer sink_destroy(&path)
		put_children_path(&path, id_text(&c.page), cursor)
		if path.failed {return fault_of(.Memory)}
		resp, f := call(s, {http = .Get, path = sink_text(&path)})
		defer transport.response_destroy(&resp)
		if f.status != .Ok {return f}

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		allocator := mem.dynamic_arena_allocator(&arena)
		items, next, st := checkpoint_listing(resp.body, allocator)
		if st != .Ok {return fault_of(st)}
		index := 1
		count := 0
		for {
			raw, more := elements_next(items, &index)
			if !more {break}
			count += 1
			if count > MAX_RESULTS || at >= len(c.rows) {return fault_of(.Bad_Response)}
			row, row_status := checkpoint_read_row(raw, c.target, !starting && at >= c.initial, allocator)
			if row_status != .Ok {return fault_of(row_status)}
			if starting {
				if at >= len(c.rows) - len(c.blocks) {return fault_of(.Scan_Limit)}
				if bound := bind_checkpoint(&c.bound, row.id); bound != .Ok {return fault_of(bound)}
				c.rows[at] = row
			} else if at >= c.receipts || row != c.rows[at] {
				return fault_of(.Bad_Response)
			}
			at += 1
		}
		if next == "" {
			if starting {
				c.initial, c.receipts = at, at
			} else if at != c.receipts {
				return fault_of(.Bad_Response)
			}
			return fault_of(.Ok)
		}
		if count == 0 {return fault_of(.Bad_Response)}
		if advance := listing_advance(&pager, next, len(resp.body)); advance.status != .Ok {return advance}
		// Use the shared cursor validator and make an owned copy before the
		// page arena is destroyed.
		copied, copied_status := followed_cursor_text(next)
		if copied_status != .Ok {return fault_of(copied_status)}
		delete(cursor)
		cursor = copied
	}
	return fault_of(.Scan_Limit)
}

@(private)
checkpoint_receipt :: proc(c: ^Checkpoint, response: []u8, start, end: int) -> Status {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	items, next, st := checkpoint_listing(response, allocator)
	if st != .Ok {return st}
	if next != "" {return .Bad_Response}
	index := 1
	for i in start ..< end {
		raw, more := elements_next(items, &index)
		if !more {return .Bad_Response}
		row, row_status := checkpoint_read_row(raw, c.target, true, allocator)
		if row_status != .Ok {return row_status}
		if row.body != c.bodies[i] {return .Bad_Response}
		item, parse_status := parse_answer(transmute([]u8)raw, allocator)
		if parse_status != .Ok {return parse_status}
		if id_status := take_id(item, &c.blocks[i], true, &c.bound); id_status != .Ok {return id_status}
		c.rows[c.initial + i] = row
	}
	if _, more := elements_next(items, &index); more {return .Bad_Response}
	c.receipts = c.initial + end
	return .Ok
}
