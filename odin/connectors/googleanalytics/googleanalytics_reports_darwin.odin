package googleanalytics

import "core:mem"
import "core:strconv"
import strict "../../authusers/strictjson"
import effects "../soceffects"
import secret "../secret"
import social "../socialauth"
import spec "spec"

@(private)
REPORT_PAGES :: 100

@(private)
Report :: struct {
	enabled, seen, token_mode: bool,
	initial, cursor: string,
	remaining: u64,
	offset, limit, count: u64,
	request, first: strict.Node,
	rows: [dynamic]strict.Node,
	pages: [REPORT_PAGES]effects.Digest,
	page_count: int,
}

@(private)
supports_offset :: proc(row: spec.Row) -> bool {
	switch row.field {
	case "gaRunReport", "gaQueryAudienceExport", "gaQueryAudienceList", "gaQueryReportTask",
	     "gaRunAccountAccessReport", "gaRunPropertyAccessReport": return true
	}
	return false
}

@(private)
natural :: proc(node: strict.Node) -> (u64, bool) {
	if node.kind != .Number && node.kind != .String do return 0, false
	if node.text == "" do return 0, false
	for c in node.text {
		if c < '0' || c > '9' do return 0, false
	}
	return strconv.parse_u64(node.text)
}

@(private)
setup_report :: proc(w: ^Work) -> bool {
	token_mode := w.row.field == "gaSearchChangeHistoryEvents"
	if !supports_offset(w.row) && !token_mode do return true
	request, valid := effects.decode_json(string(w.wire.body), effects.json_bounds(spec.MAX_DOCUMENT), w.scratch)
	if valid != .Valid || request.kind != .Object do return false
	report := &w.report
		report.enabled, report.token_mode, report.remaining, report.request = true, token_mode, spec.MAX_REPLY, request
	if token_mode {
		if initial, present := strict.member(request, "pageToken"); present && initial.kind != .Null {
			if initial.kind != .String || !spec.safe_text(initial.text, effects.MAX_CURSOR) do return false
			report.initial = initial.text
		}
		if page_size, present := strict.member(request, "pageSize"); present && page_size.kind != .Null {
			n, parsed := natural(page_size)
			if !parsed || n == 0 || n > 200 do return false
		}
	}
	if offset, found := strict.member(request, "offset"); found && offset.kind != .Null {
		value, parsed := natural(offset)
		if !parsed do return false
		report.offset = value
	}
	if limit, found := strict.member(request, "limit"); found && limit.kind != .Null {
		value, parsed := natural(limit)
		if !parsed || value == 0 do return false
		report.limit = value
	}
	rows, err := make([dynamic]strict.Node, 0, 0, w.scratch)
	if err != nil do return false
	report.rows = rows
	return true
}

@(private)
report_wire :: proc(w: ^Work, cursor: string, a: mem.Allocator) -> (effects.Wire, bool) {
	report := &w.report
	if !report.seen do return w.wire, cursor == report.initial
	if cursor == "" do return {}, false
	offset: u64
	if report.token_mode {
		if cursor != report.cursor do return {}, false
	} else {
		parsed: bool
		offset, parsed = strconv.parse_u64(cursor)
		if !parsed || offset != report.offset do return {}, false
	}
	// Allocate in the request arena because authorization checks borrow the
	// exact current wire until the page is published.
	_ = a
	keys, key_error := make([]string, len(report.request.keys)+1, w.scratch)
	items, items_error := make([]strict.Node, len(keys), w.scratch)
	raw, raw_error := make([]u8, spec.MAX_DOCUMENT, w.scratch)
	number, number_error := make([]u8, 20, w.scratch)
	if key_error != nil || items_error != nil || raw_error != nil || number_error != nil do return {}, false
	n := copy(keys, report.request.keys)
	copy(items, report.request.items)
	position := n
	page_key := "pageToken" if report.token_mode else "offset"
	for key, i in keys[:n] {
		if key == page_key do position = i
	}
	if position == n do n += 1
	keys[position] = page_key
	if report.token_mode {
		items[position] = {kind = .String, text = report.cursor}
	} else {
		items[position] = {kind = .Number, text = strconv.write_uint(number, offset, 10)}
	}
	json := strict.Node{kind = .Object, keys = keys[:n], items = items[:n]}
	writer := Writer{bytes = raw}
	if !json_value(&writer, json, w.scratch) do return {}, false
	w.wire.body = raw[:writer.n]
	w.wire.limits.body = report.remaining
	return w.wire, true
}

@(private)
report_page :: proc(w: ^Work, reply: ^effects.Response, a: mem.Allocator) -> (effects.Page, bool) {
	r := &w.report
	if u64(len(reply.body)) > r.remaining do return {}, false
	r.remaining -= u64(len(reply.body))
	// Numeric nodes borrow their spelling from the input. Keep the bounded
	// body and tree in the report arena because transport releases each page
	// before the merged report is rendered.
	body, body_error := make([]u8, len(reply.body), w.scratch)
	if body_error != nil do return {}, false
	copy(body, reply.body)
	page := effects.Response{body = body}
	root, valid := response_node(&page, w.scratch)
	if !valid || !redact_node(&root, secret.expose(social.lease_secret(&w.lease)), w.scratch) do return {}, false
	if r.token_mode do return change_history_page(w, root, a)
	total, has_count := strict.member(root, "rowCount")
	rows, has_rows := strict.member(root, "rows")
	if !has_count && !has_rows && !r.seen {
		return render_page(w, root, a)
	}
	count, number := natural(total)
	if !has_count || !number || (has_rows && rows.kind != .Array) || (r.seen && count != r.count) do return {}, false
	n := u64(len(rows.items))
	if (n > 0 && r.offset >= count) || (r.offset < count && (n == 0 || n > count-r.offset)) ||
	   (r.limit != 0 && n > r.limit) || r.page_count >= len(r.pages) {
		return {}, false
	}
	fingerprint_buffer, allocated := make([]u8, spec.MAX_REPLY, a)
	if allocated != nil do return {}, false
	fingerprint := Writer{bytes = fingerprint_buffer}
	if has_rows && !json_value(&fingerprint, rows, a) do return {}, false
	id := digest({string(fingerprint_buffer[:fingerprint.n])})
	for prior in r.pages[:r.page_count] {
		if prior == id do return {}, false
	}
	r.pages[r.page_count] = id
	r.page_count += 1
	if !r.seen {
		r.first, r.count, r.seen = root, count, true
	}
	if appended, err := append(&r.rows, ..rows.items); err != nil || appended != len(rows.items) do return {}, false
	r.offset += n
	if r.offset >= r.count {
		for key, i in r.first.keys {
			if key == "rows" do r.first.items[i] = {kind = .Array, items = r.rows[:]}
		}
		return render_page(w, r.first, a)
	}
	buffer, err := make([]u8, 20, a)
	if err != nil do return {}, false
	return {next = strconv.write_uint(buffer, r.offset, 10), items = n}, true
}

@(private)
read_work :: proc(w: ^Work, allocator: mem.Allocator) -> effects.Outcome {
	pages := 1
	if w.report.enabled do pages = REPORT_PAGES
	result, _ := effects.read_pages(&w.ctx, w.access, w.report.initial, {pages, spec.MAX_REPLY, 0, effects.MAX_CURSOR},
		read_wire, decode_page, allocator)
	return result
}

@(private)
change_history_page :: proc(w: ^Work, page: strict.Node, a: mem.Allocator) -> (effects.Page, bool) {
	r := &w.report
	items, has_items := strict.member(page, "changeHistoryEvents")
	token, has_token := strict.member(page, "nextPageToken")
	if has_items && items.kind != .Array do return {}, false
	if has_token && token.kind != .Null && token.kind != .String do return {}, false
	if token.text != "" && (!spec.safe_text(token.text, effects.MAX_CURSOR) || len(items.items) == 0) do return {}, false
	if !r.seen {
		r.first, r.seen = page, true
	}
	r.cursor = token.text
	if n, err := append(&r.rows, ..items.items); err != nil || n != len(items.items) do return {}, false
	if r.cursor != "" do return {next = r.cursor, items = u64(len(items.items))}, true
	for key, i in r.first.keys {
		switch key {
		case "changeHistoryEvents": r.first.items[i] = {kind = .Array, items = r.rows[:]}
		case "nextPageToken": r.first.items[i] = {}
		}
	}
	return render_page(w, r.first, a)
}
