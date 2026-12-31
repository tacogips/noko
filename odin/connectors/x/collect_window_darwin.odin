package x

import "core:mem"
import "core:slice"
import "core:strconv"
import "spec"
import soc "../soceffects"
import tr "../../taskreconcile"

@(private)
Collect_Segment :: enum u8 {Whole, Suffix, Prefix, Done}

@(private)
Collect_Window :: struct {
	query: string,
	handles: []string,
	start, end, skip_start, skip_end: Collect_Date,
	segment: Collect_Segment,
	since, maximum, cursor: string,
	visited, recent, seen: [dynamic]string,
	size, pages, fetched, cap: int,
	regular_shards: int,
	ready, failed, had_pending: bool,
	prior, legacy_config: soc.JSON_Node,
	fresh_status, fresh_signature: string,
	fresh_pages, fresh_count, fresh_prior_count: int,
	fresh_reused, fresh_receipt: bool,
}

@(private)
collect_wire_time :: proc(t: Collect_Date, upper: bool, a: mem.Allocator) -> (string, bool) {
	return collect_time_text({seconds = t.instant.seconds + i64(upper && t.instant.nanos != 0)}, a)
}

@(private)
collect_search_start :: proc(since: string, lo, hi: Collect_Date, a: mem.Allocator) -> (string, bool) {
	id, ok := strconv.parse_u64(since, 10)
	if ok {
		epoch := i64(((id >> 22) + 1_288_834_974_657) / 1000)
		if epoch >= lo.instant.seconds && epoch < hi.instant.seconds+i64(hi.instant.nanos != 0) {
			return collect_time_text({seconds = epoch}, a)
		}
	}
	return collect_wire_time(lo, false, a)
}

@(private)
collect_decimal :: proc(raw: string) -> string {
	i := 0
	for i+1 < len(raw) && raw[i] == '0' {i += 1}
	return raw[i:]
}

@(private)
collect_greater :: proc(left, right: string) -> bool {
	l, r := collect_decimal(left), collect_decimal(right)
	return len(l) > len(r) || len(l) == len(r) && l > r
}

@(private)
collect_cursor_valid :: proc(raw: string) -> bool {
	if len(raw) > COLLECT_CURSOR_LIMIT {return false}
	for c in transmute([]u8)raw {if c < 32 || c == 127 {return false}}
	return true
}

@(private)
collect_hex_valid :: proc(raw: string, width: int) -> bool {
	if len(raw) != width {return false}
	for c in transmute([]u8)raw {if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {return false}}
	return true
}

@(private)
collect_optional :: proc(node: soc.JSON_Node, key: string, limit: int, id: bool) -> (string, bool) {
	value, _ := soc.json_member(node, key)
	if value.kind == .Null {return "", true}
	if value.kind != .String || len(value.text) == 0 || len(value.text) > limit {return "", false}
	return value.text, (spec.digits(value.text, 19) if id else collect_cursor_valid(value.text))
}

@(private)
collect_window_new :: proc(p: ^Collect_Input, group: Collect_Group, cap: int, previous: soc.JSON_Node,
                           account, config: string, billing: Collect_Date, a: mem.Allocator) -> (Collect_Window, bool) {
	w := Collect_Window{
		query = group.query, handles = group.handles, start = p.start, end = p.end,
		size = min(p.page_size, cap), cap = cap, ready = true,
	}
	w.visited.allocator, w.recent.allocator, w.seen.allocator = a, a, a
	match := collect_str(previous, "account_id") == account &&
	         collect_str(previous, "author_query") == group.query &&
	         collect_equal_handle(collect_str(previous, "expected_handle"), p.expected)
	old_depth, old_depth_ok := collect_integer(previous, "reference_depth", 2, 0, 1)
	if !old_depth_ok {return {}, false}
	old_config := collect_str(previous, "collection_config")
	if !match || old_depth != p.depth || old_config != config {return w, true}
	w.prior = previous
	w_since, w_since_ok := collect_optional(previous, "since_id", 19, true)
	if !w_since_ok {return {}, false}
	w.since = w_since
	w.maximum = w.since
	if pending, has_pending := soc.json_member(previous, "pending_scan"); has_pending {
		return collect_window_resume(w, p, pending, a)
	}
	coverage, _ := soc.json_member(previous, "coverage")
	version, version_ok := collect_integer(coverage, "version", 0, 1, 1)
	if !version_ok {return {}, false}
	complete, complete_ok := collect_boolean(coverage, "complete", false)
	if !complete_ok {return {}, false}
	if billing.raw == "" || !complete || version != 1 || collect_str(coverage, "account_id") != account ||
	   !collect_equal_handle(collect_str(coverage, "expected_handle"), p.expected) {return w, true}
	start, start_ok := collect_bound(coverage, "start")
	if !start_ok {return {}, false}
	end, end_ok := collect_bound(coverage, "end")
	if !end_ok {return {}, false}
	if start.raw == "" || end.raw == "" || !tr.before(start.instant, end.instant) {return {}, false}
	if tr.before(start.instant, w.start.instant) {start = w.start}
	if tr.before(w.end.instant, end.instant) {end = w.end}
	if tr.before(billing.instant, end.instant) {end = billing}
	if !tr.before(start.instant, end.instant) {return w, true}
	w.skip_start, w.skip_end = start, end
	if tr.before(end.instant, w.end.instant) {w.segment = .Suffix}
	else if tr.before(w.start.instant, start.instant) {w.segment = .Prefix}
	else {w.segment, w.ready = .Done, false}
	return w, true
}

@(private)
collect_window_resume :: proc(initial: Collect_Window, p: ^Collect_Input, node: soc.JSON_Node, a: mem.Allocator) -> (Collect_Window, bool) {
	if node.kind != .Object {return {}, false}
	for key in node.keys {
		switch key {
		case "start", "end", "since_id", "max_id", "next_token", "page_size", "page_count", "visited_tokens",
		     "recent_ids", "wire_start", "wire_end", "search_start", "skip", "segment":
		case: return {}, false
		}
	}
	for key in ([9]string{"start","end","since_id","max_id","next_token","page_size","page_count","visited_tokens","recent_ids"}) {
		if _, present := soc.json_member(node, key); !present {return {}, false}
	}
	w := initial
	w.had_pending = true
	w_start, w_start_ok := collect_bound(node, "start")
	if !w_start_ok {return {}, false}
	w.start = w_start
	w_end, w_end_ok := collect_bound(node, "end")
	if !w_end_ok {return {}, false}
	w.end = w_end
	collect_millisecond(&w.start)
	collect_millisecond(&w.end)
	if w.start.raw == "" || w.end.raw == "" || !tr.before(w.start.instant, w.end.instant) ||
	   tr.before(w.start.instant, p.earliest.instant) || tr.before(p.end.instant, w.end.instant) ||
	   p.bounded && w.start.instant != p.start.instant {return {}, false}
	since, since_ok := collect_optional(node, "since_id", 19, true)
	if !since_ok {return {}, false}
	w_maximum, w_maximum_ok := collect_optional(node, "max_id", 19, true)
	if !w_maximum_ok {return {}, false}
	w.maximum = w_maximum
	if since != w.since || since != "" && collect_greater(since, w.maximum) {return {}, false}
	w_cursor, w_cursor_ok := collect_optional(node, "next_token", COLLECT_CURSOR_LIMIT, false)
	if !w_cursor_ok {return {}, false}
	w.cursor = w_cursor
	w_size, w_size_ok := collect_integer(node, "page_size", 0, 5, min(100, w.cap))
	if !w_size_ok {return {}, false}
	w.size = w_size
	pages, pages_ok := collect_integer(node, "page_count", 0, 0, 10000)
	if !pages_ok {return {}, false}
	if (pages != 0) != (w.cursor != "") || pages == 0 && w.maximum != w.since {return {}, false}
	visited, has_visited := member_kind(node, "visited_tokens", .Array)
	recent, has_recent := member_kind(node, "recent_ids", .Array)
	if !has_visited || !has_recent || len(visited.items) != pages || len(recent.items) > 100 {return {}, false}
	cursor_hash, cursor_hash_ok := collect_hash_text(w.cursor, a)
	if !cursor_hash_ok {return {}, false}
	for item in visited.items {
		if item.kind != .String || !collect_hex_valid(item.text, 64) ||
		   item.text == cursor_hash && pages > 0 {return {}, false}
		if _, failure := append(&w.visited, item.text); failure != nil {return {}, false}
	}
	sorted, mem_error := make([]string, len(w.visited), a)
	if mem_error != nil {return {}, false}
	copy(sorted, w.visited[:])
	slice.sort(sorted)
	for i in 1..<len(sorted) {if sorted[i-1] == sorted[i] {return {}, false}}
	for item in recent.items {
		if item.kind != .String || !spec.digits(item.text, 19) {return {}, false}
		id := collect_decimal(item.text)
		if slice.contains(w.recent[:], id) {return {}, false}
		if _, failure := append(&w.recent, id); failure != nil {return {}, false}
	}
	wire_start, has_start := soc.json_member(node, "wire_start")
	wire_end, has_end := soc.json_member(node, "wire_end")
	if has_start != has_end {return {}, false}
	if has_start {
		first, first_ok := collect_wire_time(w.start, false, a)
		if !first_ok {return {}, false}
		last, last_ok := collect_wire_time(w.end, true, a)
		if !last_ok {return {}, false}
		if wire_start.kind != .String || wire_end.kind != .String || wire_start.text != first || wire_end.text != last {return {}, false}
	}
	if skip, segmented := soc.json_member(node, "skip"); segmented {
		if !has_start || skip.kind != .Object || len(skip.keys) != 2 {return {}, false}
		w_skip_start, w_skip_start_ok := collect_bound(skip, "start")
		if !w_skip_start_ok {return {}, false}
		w.skip_start = w_skip_start
		w_skip_end, w_skip_end_ok := collect_bound(skip, "end")
		if !w_skip_end_ok {return {}, false}
		w.skip_end = w_skip_end
		collect_millisecond(&w.skip_start)
		collect_millisecond(&w.skip_end)
		if w.skip_start.raw == "" || w.skip_end.raw == "" ||
		   !tr.before(w.skip_start.instant, w.skip_end.instant) ||
		   tr.before(w.skip_start.instant, w.start.instant) || tr.before(w.end.instant, w.skip_end.instant) {return {}, false}
		switch collect_str(node, "segment") {
		case "suffix":
			if !tr.before(w.skip_end.instant, w.end.instant) {return {}, false}
			w.segment = .Suffix
		case "prefix":
			if !tr.before(w.start.instant, w.skip_start.instant) {return {}, false}
			w.segment = .Prefix
		case: return {}, false
		}
	} else if _, has_segment := soc.json_member(node, "segment"); has_segment {
		return {}, false
	}
	if search, has_search := soc.json_member(node, "search_start"); has_search {
		if !has_start || w.segment == .Prefix || w.segment == .Whole && w.since == "" {return {}, false}
		lower := w.skip_end if w.segment == .Suffix else w.start
		expected, expected_ok := collect_search_start(w.since, lower, w.end, a)
		if !expected_ok {return {}, false}
		if search.kind != .String || search.text != expected {return {}, false}
	} else if w.segment == .Suffix {
		return {}, false
	}
	return w, true
}

@(private)
collect_active :: proc(w: ^Collect_Window) -> (Collect_Date, Collect_Date) {
	return (w.skip_end if w.segment == .Suffix else w.start),
	       (w.skip_start if w.segment == .Prefix else w.end)
}

@(private)
collect_search_request :: proc(w: ^Collect_Window, projection: spec.Projection, a: mem.Allocator) -> (Collect_Read_Request, bool) {
	if !w.ready || len(w.visited) >= 10000 {return {}, false}
	lo, hi := collect_active(w)
	request := Collect_Read_Request{kind = .search_posts, query = w.query, page_size = max(10, w.size),
		next_token = w.cursor, projection = projection}
	request_end_time, request_end_time_ok := collect_wire_time(hi, true, a)
	if !request_end_time_ok {return {}, false}
	request.end_time = request_end_time
	if w.segment == .Suffix || w.since != "" && w.segment != .Prefix {
		// Older pending scans without a derived start used sinceId.
		pending, _ := soc.json_member(w.prior, "pending_scan")
		_, has_start := soc.json_member(pending, "search_start")
		if w.had_pending && !has_start && w.segment == .Whole {
			request.since_id = w.since
		} else {
			request_start_time, request_start_time_ok := collect_search_start(w.since, lo, hi, a)
			if !request_start_time_ok {return {}, false}
			request.start_time = request_start_time
		}
	} else {
		request_start_time, request_start_time_ok := collect_wire_time(lo, false, a)
		if !request_start_time_ok {return {}, false}
		request.start_time = request_start_time
	}
	return request, true
}

@(private)
collect_string_member :: proc(out: ^Buffer, key, value: string, nullable: bool = false) {
	quoted(out, key)
	put(out, ":")
	if nullable && value == "" {put(out, "null")} else {quoted(out, value)}
}

@(private)
collect_number_member :: proc(out: ^Buffer, key: string, value: int) {
	quoted(out, key)
	put(out, ":")
	write_value(out, u64(value))
}

@(private)
collect_window_pending :: proc(out: ^Buffer, w: ^Collect_Window, a: mem.Allocator) -> bool {
	put(out, "{")
	collect_string_member(out, "start", w.start.raw)
	put(out, ",")
	collect_string_member(out, "end", w.end.raw)
	put(out, ",")
	collect_string_member(out, "since_id", w.since, true)
	put(out, ",")
	collect_string_member(out, "max_id", w.maximum, true)
	put(out, ",")
	collect_string_member(out, "next_token", w.cursor, true)
	put(out, ",")
	collect_number_member(out, "page_size", w.size)
	put(out, ",")
	collect_number_member(out, "page_count", len(w.visited))
	put(out, `,"visited_tokens":`)
	collect_id_list(out, w.visited[:])
	put(out, `,"recent_ids":`)
	collect_id_list(out, w.recent[:])
	start := collect_wire_time(w.start, false, a) or_return
	end := collect_wire_time(w.end, true, a) or_return
	put(out, ",")
	collect_string_member(out, "wire_start", start)
	put(out, ",")
	collect_string_member(out, "wire_end", end)
	if w.segment == .Suffix || w.segment == .Whole && w.since != "" {
		lo, hi := collect_active(w)
		search := collect_search_start(w.since, lo, hi, a) or_return
		put(out, ",")
		collect_string_member(out, "search_start", search)
	}
	if w.segment == .Suffix || w.segment == .Prefix {
		put(out, `,"skip":{`)
		collect_string_member(out, "start", w.skip_start.raw)
		put(out, ",")
		collect_string_member(out, "end", w.skip_end.raw)
		put(out, "},")
		collect_string_member(out, "segment", "suffix" if w.segment == .Suffix else "prefix")
	}
	put(out, "}")
	return !out.failed
}
