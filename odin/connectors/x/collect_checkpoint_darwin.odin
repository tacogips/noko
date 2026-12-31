package x

import "core:mem"
import "core:slice"
import "core:strconv"
import cf "core:sys/darwin/CoreFoundation"
import soc "../soceffects"
import tr "../../taskreconcile"

@(private)
collect_signature_quote :: proc(out: ^Buffer, text: string) {
	put(out, "\"")
	for c in transmute([]u8)text {
		switch c {
		case 8: put(out, "\\b")
		case 9: put(out, "\\t")
		case 10: put(out, "\\n")
		case 12: put(out, "\\f")
		case 13: put(out, "\\r")
		case '"', '\\': byte(out, '\\'); byte(out, c)
		case:
			if c < 32 {
				hex := "0123456789abcdef"
				put(out, "\\u00")
				byte(out, hex[c >> 4])
				byte(out, hex[c & 15])
			} else {
				byte(out, c)
			}
		}
	}
	put(out, "\"")
}

@(private)
collect_sorted_node :: proc(out: ^Buffer, node: soc.JSON_Node, a: mem.Allocator) {
	if out.failed {return}
	switch node.kind {
	case .Object:
		Pair :: struct {key: string, value: soc.JSON_Node}
		pairs, err := make([]Pair, len(node.keys), a)
		if err != nil {out.failed = true; return}
		for key, i in node.keys {pairs[i] = {key, node.items[i]}}
		slice.sort_by(pairs, proc(a, b: Pair) -> bool {return a.key < b.key})
		put(out, "{")
		for pair, i in pairs {
			if i != 0 {put(out, ",")}
			collect_signature_quote(out, pair.key)
			put(out, ":")
			collect_sorted_node(out, pair.value, a)
		}
		put(out, "}")
	case .Array:
		put(out, "[")
		for item, i in node.items {
			if i != 0 {put(out, ",")}
			collect_sorted_node(out, item, a)
		}
		put(out, "]")
	case .Number:
		if integer, ok := strconv.parse_i64(node.text, 10); ok {
			buf: [32]u8
			put(out, strconv.write_int(buf[:], integer, 10))
		} else if real, parsed := strconv.parse_f64(node.text); parsed {
			if real >= -9223372036854775808.0 && real < 9223372036854775808.0 && f64(i64(real)) == real {
				buf: [32]u8
				put(out, strconv.write_int(buf[:], i64(real), 10))
			} else {
				format := u8('f')
				if abs(real) < 0.0001 || abs(real) >= 1e16 {format = 'e'}
				buf: [64]u8
				number, formatted := strconv.write_float(buf[:], real, format, -1, 64, nil)
				if !formatted {out.failed = true; return}
				put(out, number)
			}
		} else {out.failed = true}
	case .String: collect_signature_quote(out, node.text)
	case .Bool, .Null: write_node(out, node)
	}
}

@(private)
collect_selection_signature :: proc(out: ^Buffer, input: ^Collect_Input, a: mem.Allocator) {
	if input.selection.kind == .Object {collect_sorted_node(out, input.selection, a); return}
	collect_signature_fields(out, input, 0)
}

@(private)
collect_signature_fields :: proc(out: ^Buffer, input: ^Collect_Input, parent: u16) {
	Child :: struct {name: string, index: u16}
	children: [64]Child
	count := 0
	for field, i in input.projection.fields {
		if field.parent != parent {continue}
		if count == len(children) {out.failed = true; return}
		children[count] = {field.field, u16(i+1)}
		count += 1
	}
	if count == 0 {put(out, "true"); return}
	slice.sort_by(children[:count], proc(a, b: Child) -> bool {return a.name < b.name})
	put(out, "{")
	for field, i in children[:count] {
		if i != 0 {put(out, ",")}
		quoted(out, field.name)
		put(out, ":")
		collect_signature_fields(out, input, field.index)
	}
	put(out, "}")
}

@(private)
collect_head_settings :: proc(out: ^Buffer, settings: soc.JSON_Node, w: ^Collect_Window, a: mem.Allocator) {
	if settings.kind != .Object || len(w.handles) == 0 {collect_sorted_node(out, settings, a); return}
	keys, key_error := make([]string, len(settings.keys)+2, a)
	items, item_error := make([]soc.JSON_Node, len(settings.items)+2, a)
	authors, author_error := make([]soc.JSON_Node, len(w.handles), a)
	if key_error != nil || item_error != nil || author_error != nil {out.failed = true; return}
	for handle, i in w.handles {authors[i] = {kind = .String, text = handle}}
	count := 0
	for key, i in settings.keys {
		if key == "author_handles" || key == "max_posts" && w.regular_shards > 1 {continue}
		keys[count], items[count] = key, settings.items[i]
		count += 1
	}
	keys[count], items[count] = "author_handles", {kind = .Array, items = authors}
	count += 1
	number: [32]u8
	if w.regular_shards > 1 {
		keys[count] = "max_posts"
		items[count] = {kind = .Number, text = strconv.write_int(number[:], i64(w.cap), 10)}
		count += 1
	}
	collect_sorted_node(out, {kind = .Object, keys = keys[:count], items = items[:count]}, a)
}

@(private)
collect_head_signature :: proc(turn: ^Collect_Turn, w: ^Collect_Window) -> (string, bool) {
	p := turn.input
	account := turn.binding.subject
	b := buffer_start(COLLECT_OUTPUT_LIMIT, turn.a)
	// The historical Foundation signature sorts keys at every object.
	put(&b, "{")
	collect_string_member(&b, "account_id", account)
	put(&b, ",")
	expected, expected_ok := collect_lower(p.expected, turn.a)
	if !expected_ok {return "", false}
	collect_string_member(&b, "expected_handle", expected)
	settings, has_settings := soc.json_member(p.signature_context, "settings")
	fields, has_fields := soc.json_member(p.signature_context, "fields")
	put(&b, `,"fields":`)
	if has_settings && has_fields {collect_sorted_node(&b, fields, turn.a)}
	else {collect_selection_signature(&b, p, turn.a)}
	put(&b, ",")
	collect_string_member(&b, "floor", p.earliest.raw)
	put(&b, ",")
	collect_string_member(&b, "probe_start", w.end.raw)
	put(&b, ",")
	collect_string_member(&b, "requested_end", p.end.raw)
	put(&b, ",")
	collect_string_member(&b, "requested_start", p.requested.raw)
	put(&b, `,"settings":`)
	if has_settings && has_fields {collect_head_settings(&b, settings, w, turn.a)}
	else {collect_sorted_node(&b, p.signature_context, turn.a)}
	put(&b, ",")
	collect_string_member(&b, "since_id", w.since, true)
	put(&b, ",")
	collect_string_member(&b, "timezone", p.zone)
	put(&b, "}")
	if b.failed {return "", false}
	return collect_hash_text(buffer_text(&b), turn.a)
}

@(private)
collect_fresh_head :: proc(turn: ^Collect_Turn, w: ^Collect_Window, result: ^Collect_Author_Output,
                           shard: int, backing: mem.Allocator) -> bool {
	sig := collect_head_signature(turn, w) or_return
	p := turn.input
	zone := collect_zone(p.zone)
	if zone == nil {return false}
	defer cf.Release(cf.TypeRef(zone))
	now := turn.adapter.now(turn.adapter.user)
	closed := collect_day(p.end.instant, zone) < collect_day(now, zone)
	if closed {
		receipt, _ := soc.json_member(w.prior, "fresh_head_receipt")
		status := collect_str(receipt, "status")
		version, valid_version := collect_integer(receipt, "version", 0, 1, 1)
		count, valid_count := collect_integer(receipt, "returned_count", -1, 0, 100)
		if valid_version && version == 1 && valid_count && count >= 0 && (status == "complete" || status == "partial") &&
		   collect_str(receipt, "signature") == sig {
			w.fresh_status, w.fresh_signature, w.fresh_prior_count = status, sig, count
			w.fresh_reused, w.fresh_receipt = true, true
			return true
		}
	}
	head := Collect_Window{query = w.query, handles = w.handles, start = w.end, end = p.end, ready = true,
		size = p.page_size, cap = p.page_size, since = w.since, maximum = w.since}
	head.visited.allocator, head.recent.allocator, head.seen.allocator = turn.a, turn.a, turn.a
	rows: [dynamic]Collect_Sample_Row
	rows.allocator = turn.a
	if !collect_author_page(turn, &head, result, &rows, shard, "head", backing) {return false}
	w.fresh_status = "failed" if head.failed else ("partial" if head.ready else "complete")
	w.fresh_signature, w.fresh_pages, w.fresh_count = sig, head.pages, len(rows)
	w.fresh_receipt = closed && !head.failed
	return true
}

@(private)
collect_coverage :: proc(out: ^Buffer, account, handle, start, end: string, complete: bool) {
	put(out, `{"version":1,`)
	collect_string_member(out, "account_id", account)
	put(out, ",")
	collect_string_member(out, "expected_handle", handle)
	put(out, ",")
	collect_string_member(out, "start", start)
	put(out, ",")
	collect_string_member(out, "end", end)
	put(out, `,"complete":`)
	put(out, "true}" if complete else "false}")
}

@(private)
collect_window_output :: proc(turn: ^Collect_Turn, out: ^Buffer, w: ^Collect_Window, config, stamp, handle: string) -> bool {
	p := turn.input
	account := turn.binding.subject
	growth := tr.before(w.end.instant, p.end.instant)
	complete := !w.failed && !w.ready && !growth
	put(out, "{")
	collect_string_member(out, "author_query", w.query)
	put(out, ",")
	collect_string_member(out, "collection_config", config)
	if w.legacy_config.kind != .Null {
		put(out, `,"config_key":`)
		write_node(out, w.legacy_config)
	}
	put(out, ",")
	collect_string_member(out, "account_id", account)
	put(out, ",")
	collect_string_member(out, "expected_handle", p.expected)
	put(out, ",")
	collect_string_member(out, "checked_at", stamp)
	put(out, ",")
	collect_string_member(out, "window_start", w.start.raw)
	put(out, ",")
	collect_string_member(out, "window_end", w.end.raw)
	put(out, ",")
	collect_number_member(out, "page_count", w.pages)
	put(out, ",")
	collect_number_member(out, "scan_page_count", len(w.visited))
	if p.depth != 2 {
		put(out, ",")
		collect_number_member(out, "reference_depth", p.depth)
	}
	put(out, ",")
	collect_string_member(out, "since_id", w.since if w.ready || w.failed else w.maximum, true)
	put(out, `,"catchup_pending":`)
	put(out, "true" if growth || w.failed && w.pages == 0 else "false")
	put(out, `,"coverage":`)
	collect_coverage(out, account, handle, w.start.raw, w.end.raw, complete)
	if w.ready {
		put(out, `,"pending_scan":`)
		if !collect_window_pending(out, w, turn.a) {return false}
		put(out, ",")
		collect_string_member(out, "scan_stop_reason", "gateway-failure" if w.failed else "page-budget")
	} else if growth {
		put(out, ",")
		collect_string_member(out, "scan_stop_reason", "window-growth")
	}
	if w.fresh_status != "" {
		put(out, `,"fresh_head":{`)
		collect_string_member(out, "status", w.fresh_status)
		put(out, ",")
		collect_number_member(out, "page_count", w.fresh_pages)
		put(out, ",")
		collect_number_member(out, "accepted_count", w.fresh_count)
		if w.fresh_reused {
			put(out, `,"reused":true,`)
			collect_number_member(out, "prior_accepted_count", w.fresh_prior_count)
		}
		put(out, "}")
	}
	if w.fresh_receipt {
		put(out, `,"fresh_head_receipt":{"version":1,`)
		collect_string_member(out, "signature", w.fresh_signature)
		put(out, ",")
		collect_string_member(out, "status", w.fresh_status)
		put(out, ",")
		collect_number_member(out, "returned_count", w.fresh_prior_count if w.fresh_reused else w.fresh_count)
		put(out, "}")
	}
	return !out.failed
}

@(private)
collect_authors_output :: proc(turn: ^Collect_Turn, plan: ^Collect_Author_Plan, result: ^Collect_Author_Output, out: ^Buffer) -> bool {
	p := turn.input
	regular := plan.windows[:len(plan.regular)]
	if len(result.posts) > p.maximum + p.page_size*len(plan.sampled) {return false}
	now := turn.adapter.now(turn.adapter.user)
	stamp := collect_time_text({seconds = now.seconds}, turn.a) or_return
	handle := collect_lower(p.expected, turn.a) or_return
	put(out, `{"posts":[`)
	for row, i in result.posts {
		if i != 0 {put(out, ",")}
		put(out, row)
	}
	put(out, `],"checkpoint":`)
	complete := true
	start, end := p.start, p.end
	pages, scan_pages := 0, 0
	if len(regular) > 0 {
		start, end = regular[0].start, regular[0].end
		for window in regular {
			if tr.before(start.instant, window.start.instant) {start = window.start}
			if tr.before(window.end.instant, end.instant) {end = window.end}
			complete = complete && !window.failed && !window.ready && !tr.before(window.end.instant, p.end.instant)
			pages += window.pages
			scan_pages += len(window.visited)
		}
		complete = complete && tr.before(start.instant, end.instant)
	}
	if len(regular) == 1 {
		if !collect_window_output(turn, out, &regular[0], plan.config, stamp, handle) {return false}
	} else {
		put(out, "{")
		collect_string_member(out, "account_id", turn.binding.subject)
		put(out, ",")
		collect_string_member(out, "expected_handle", p.expected)
		put(out, ",")
		collect_string_member(out, "checked_at", stamp)
		put(out, `,"coverage":`)
		collect_coverage(out, turn.binding.subject, handle, start.raw, end.raw, complete)
		put(out, ",")
		if len(regular) == 0 {
			collect_string_member(out, "author_query", "")
		} else {
			collect_string_member(out, "author_scope", plan.scope)
			put(out, ",")
			collect_number_member(out, "page_count", pages)
			put(out, ",")
			collect_number_member(out, "scan_page_count", scan_pages)
			if !complete {put(out, `,"pending_scan":{"author_shards":true},"scan_stop_reason":"author-shard-pending"`)}
			put(out, `,"author_shards":{`)
			for &window, i in regular {
				if i != 0 {put(out, ",")}
				put(out, "\"")
				write_value(out, u64(i))
				put(out, "\":")
				if !collect_window_output(turn, out, &window, plan.config, stamp, handle) {return false}
				put(out, "}")
			}
			put(out, "}")
		}
	}
	if p.threshold != 0 {
		put(out, `,"author_sampling":`)
		if !collect_sampling_checkpoint(out, &plan.sampling, p.zone, turn.a) {return false}
	}
	put(out, `},"complete":`)
	put(out, "true" if complete else "false")
	put(out, `,"failures":[`)
	for failure, i in result.failures {
		if i != 0 {put(out, ",")}
		put(out, "{")
		collect_number_member(out, "shard", failure.shard)
		put(out, ",")
		collect_string_member(out, "stage", failure.stage)
		put(out, ",")
		collect_string_member(out, "code", failure.code)
		if failure.attempts != 0 {
			put(out, `,"diagnostics":{`)
			collect_diagnostics(out, failure.http_status, failure.attempts, failure.retries, failure.backoff_ms)
			put(out, "}")
		}
		put(out, "}")
	}
	put(out, "]")
	if plan.sampling.authors != nil {
		put(out, `,"sampling":`)
		collect_sampling_output(out, &plan.sampling, p.threshold, turn.a)
	}
	return !out.failed
}
