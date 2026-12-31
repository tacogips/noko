package x

import "core:mem"
import "core:slice"
import "core:strings"
import soc "../soceffects"
import "spec"
import tr "../../taskreconcile"

@(private)
Collect_Group :: struct {query: string, handles: []string}

@(private)
Collect_Author_Plan :: struct {
	regular, sampled: []Collect_Group,
	windows: []Collect_Window,
	scope, config: string,
	billing: Collect_Date,
	sampling: Collect_Sampling,
}

@(private)
COLLECT_AUTHOR_PREFIX :: "from:"

@(private)
COLLECT_AUTHOR_SEPARATOR :: " OR "

@(private)
collect_group_size :: proc(handles: []string) -> (count, bytes: int) {
	for handle, i in handles {
		overhead := len(COLLECT_AUTHOR_PREFIX)
		if i != 0 {overhead += len(COLLECT_AUTHOR_SEPARATOR)}
		if len(handle) > COLLECT_QUERY_LIMIT-bytes-overhead {break}
		count += 1
		bytes += overhead+len(handle)
	}
	return
}

// The result owns the group slice and each query. Group handles borrow the input.
@(private)
collect_groups :: proc(handles: []string, a: mem.Allocator) -> ([]Collect_Group, bool) {
	if len(handles) == 0 {return nil, true}
	group_count := 0
	for first := 0; first < len(handles); {
		count, _ := collect_group_size(handles[first:])
		if count == 0 {return nil, false}
		first += count
		group_count += 1
	}
	groups, err := make([]Collect_Group, group_count, a)
	if err != nil {return nil, false}
	built := 0
	defer if built != len(groups) {
		for group in groups[:built] {delete(group.query, a)}
		delete(groups, a)
	}
	first := 0
	for &group in groups {
		count, bytes := collect_group_size(handles[first:])
		shard := handles[first:first+count]
		query, query_err := make([]u8, bytes, a)
		if query_err != nil {return nil, false}
		offset := 0
		for handle, i in shard {
			if i != 0 {offset += copy(query[offset:], COLLECT_AUTHOR_SEPARATOR)}
			offset += copy(query[offset:], COLLECT_AUTHOR_PREFIX)
			offset += copy(query[offset:], handle)
		}
		group = {string(query), shard}
		first += count
		built += 1
	}
	return groups, true
}

@(private)
collect_plan_authors :: proc(p: ^Collect_Input, now: tr.Instant, a: mem.Allocator) -> (Collect_Author_Plan, bool) {
	plan: Collect_Author_Plan
	plan_sampling, plan_sampling_ok := collect_sampling(p, a)
	if !plan_sampling_ok {return {}, false}
	plan.sampling = plan_sampling
	regular, sampled: [dynamic]string
	regular.allocator, sampled.allocator = a, a
	for handle, i in p.handles {
		if plan.sampling.authors != nil && (plan.sampling.authors[i].auto || plan.sampling.authors[i].explicit) {
			if plan.sampling.authors[i].drawn {
				if _, err := append(&sampled, handle); err != nil {return {}, false}
			}
		} else if _, err := append(&regular, handle); err != nil {return {}, false}
	}
	plan_regular, plan_regular_ok := collect_groups(regular[:], a)
	if !plan_regular_ok {return {}, false}
	plan.regular = plan_regular
	plan_sampled, plan_sampled_ok := collect_groups(sampled[:], a)
	if !plan_sampled_ok {return {}, false}
	plan.sampled = plan_sampled
	if len(plan.regular) > 0 {
		cap := p.maximum/len(plan.regular)
		if cap < 5 || p.fresh && cap < 2*p.page_size {return {}, false}
	}
	scope := buffer_start(1608, a)
	put(&scope, "authors:")
	for handle, i in regular {
		if i != 0 {put(&scope, ",")}
		lower, lower_ok := collect_lower(handle, a)
		if !lower_ok {return {}, false}
		put(&scope, lower)
	}
	if scope.failed {return {}, false}
	plan_scope, plan_scope_ok := collect_hash_text(buffer_text(&scope), a, 24)
	if !plan_scope_ok {return {}, false}
	plan.scope = plan_scope
	config := buffer_start(COLLECT_OUTPUT_LIMIT, a)
	put(&config, "{")
	expected, expected_ok := collect_lower(p.expected, a)
	if !expected_ok {return {}, false}
	collect_string_member(&config, "expected", expected)
	put(&config, ",")
	collect_string_member(&config, "floor", p.earliest.raw)
	put(&config, ",")
	collect_string_member(&config, "zone", p.zone)
	put(&config, ",")
	collect_number_member(&config, "depth", p.depth)
	put(&config, `,"bounded":`)
	put(&config, "true" if p.bounded else "false")
	put(&config, `,"select":`)
	collect_selection_signature(&config, p, a)
	put(&config, `,"signatureContext":`)
	collect_sorted_node(&config, p.signature_context, a)
	put(&config, "}")
	if config.failed {return {}, false}
	plan_config, plan_config_ok := collect_hash_text(buffer_text(&config), a, 24)
	if !plan_config_ok {return {}, false}
	plan.config = plan_config
	billing := now.seconds / 86400
	if now.seconds % 86400 < 0 {billing -= 1}
	plan.billing.instant.seconds = billing*86400
	plan_billing_raw, plan_billing_raw_ok := collect_time_text(plan.billing.instant, a)
	if !plan_billing_raw_ok {return {}, false}
	plan.billing.raw = plan_billing_raw
	return plan, true
}

@(private)
collect_prepare_windows :: proc(turn: ^Collect_Turn, plan: ^Collect_Author_Plan) -> bool {
	p := turn.input
	// Imported sampling data is scoped to the authenticated account and handle.
	if collect_str(p.previous, "account_id") != turn.binding.subject ||
	   !collect_equal_handle(collect_str(p.previous, "expected_handle"), p.expected) {
		p.previous = {kind = .Object}
		replanned := collect_plan_authors(p, turn.adapter.now(turn.adapter.user), turn.a) or_return
		plan^ = replanned
	}
	windows, err := make([]Collect_Window, len(plan.regular)+len(plan.sampled), turn.a)
	if err != nil {return false}
	for group, i in plan.regular {
		previous := p.previous
		if len(plan.regular) > 1 {
			previous = {}
			if collect_str(p.previous, "author_scope") == plan.scope {
				shards, _ := soc.json_member(p.previous, "author_shards")
				key := buffer_start(4, turn.a)
				write_value(&key, u64(i))
				if key.failed {return false}
				previous, _ = soc.json_member(shards, buffer_text(&key))
			}
		}
		windows[i] = collect_window_new(p, group, p.maximum/len(plan.regular), previous,
			turn.binding.subject, plan.config, plan.billing, turn.a) or_return
		windows[i].regular_shards = len(plan.regular)
		if p.fresh && windows[i].had_pending && tr.before(windows[i].end.instant, p.end.instant) &&
		   windows[i].cap < windows[i].size+p.page_size {return false}
	}
	for group, i in plan.sampled {
		windows[len(plan.regular)+i] = collect_window_new(p, group, p.page_size, {},
			turn.binding.subject, plan.config, {}, turn.a) or_return
	}
	plan.windows = windows
	return true
}

@(private)
Collect_Author_Output :: struct {
	posts, ids: [dynamic]string,
	failures: [dynamic]Collect_Author_Failure,
	bytes: int,
}

@(private)
Collect_Author_Failure :: struct {
	shard: int,
	stage, code: string,
	http_status: u16,
	attempts, retries: u32,
	backoff_ms: u64,
}

@(private)
Collect_Page_Row :: struct {id, post, handle: string, created: tr.Instant}

@(private)
collect_admit_page :: proc(turn: ^Collect_Turn, w: ^Collect_Window, result: ^Collect_Author_Output,
                           samples: ^[dynamic]Collect_Sample_Row, report: ^Collect_Read_Report, a: mem.Allocator) -> bool {
	if len(report.posts) > w.size || len(w.visited) >= 10000 || !collect_cursor_valid(report.next_token) {return false}
	hash := collect_hash_text(w.cursor, turn.a) or_return
	if slice.contains(w.visited[:], hash) {return false}
	if report.next_token != "" {
		next_hash := collect_hash_text(report.next_token, a) or_return
		if next_hash == hash || slice.contains(w.visited[:], next_hash) {return false}
	}
	lo, hi := collect_active(w)
	now := turn.adapter.now(turn.adapter.user)
	stamp := collect_time_text({seconds = now.seconds}, a) or_return
	staged: [100]Collect_Page_Row
	recent: [200]string
	recent_count := copy(recent[:], w.recent[:])
	count, budget := 0, result.bytes
	for row in report.posts {
		id := collect_str(row, "id")
		created := collect_bound(row, "createdAt") or_return
		_, has_text := member_kind(row, "text", .String)
		if !spec.digits(id, 19) || created.raw == "" || !has_text {return false}
		id = collect_decimal(id)
		if slice.contains(recent[:recent_count], id) {continue}
		recent[recent_count] = id
		recent_count += 1
		if slice.contains(w.seen[:], id) {continue}
		if tr.before(created.instant, lo.instant) || !tr.before(created.instant, hi.instant) ||
		   w.segment != .Prefix && w.since != "" && !collect_greater(id, w.since) {continue}
		author, _ := soc.json_member(row, "author")
		handle := collect_str(author, "username")
		if !collect_handle(handle) {handle = ""}
		post_text := ""
		if !slice.contains(result.ids[:], id) {
			encoded := buffer_start(COLLECT_POST_LIMIT, a)
			collect_post(&encoded, row, turn.input.projection, id, stamp, turn.binding.subject)
			if encoded.failed {return false}
			post_text = buffer_text(&encoded)
			if len(post_text)+512 > min(COLLECT_POST_LIMIT, turn.input.budget)-budget {return false}
			budget += len(post_text)+512
		}
		staged[count] = {id, post_text, handle, created.instant}
		count += 1
	}
	// Reserve and copy every publication input before mutating the scan.
	if reserve(&result.posts, len(result.posts)+count) != nil ||
	   reserve(&result.ids, len(result.ids)+count) != nil ||
	   reserve(samples, len(samples^)+count) != nil || reserve(&w.seen, len(w.seen)+count) != nil ||
	   reserve(&w.recent, 100) != nil || reserve(&w.visited, len(w.visited)+1) != nil {return false}
	cursor, err := strings.clone(report.next_token, turn.a)
	if err != nil {return false}
	owned_recent: [100]string
	recent_tail := recent[max(0,recent_count-100):recent_count]
	for id, i in recent_tail {
		value, failure := strings.clone(id, turn.a)
		if failure != nil {return false}
		owned_recent[i] = value
	}
	for &row in staged[:count] {
		id, id_err := strings.clone(row.id, turn.a)
		post, post_err := strings.clone(row.post, turn.a)
		handle, handle_err := strings.clone(row.handle, turn.a)
		if id_err != nil || post_err != nil || handle_err != nil {return false}
		row.id, row.post, row.handle = id, post, handle
	}
	for row in staged[:count] {
		if row.post != "" {
			append(&result.posts, row.post) // safety: capacity reserved above
			append(&result.ids, row.id) // safety: capacity reserved above
		}
		append(&w.seen, row.id) // safety: capacity reserved above
		append(samples, Collect_Sample_Row{row.handle, row.created}) // safety: capacity reserved above
		if w.maximum == "" || collect_greater(row.id, w.maximum) {w.maximum = row.id}
	}
	clear(&w.recent)
	append(&w.recent, ..owned_recent[:len(recent_tail)]) // safety: capacity reserved above
	append(&w.visited, hash) // safety: capacity reserved above
	w.cursor, w.pages, w.fetched, result.bytes = cursor, w.pages+1, w.fetched+len(report.posts), budget
	if w.cursor == "" {
		if w.segment == .Suffix && tr.before(w.start.instant, w.skip_start.instant) {
			w.segment = .Prefix
			clear(&w.visited)
		} else {w.segment, w.ready = .Done, false}
	}
	return true
}

@(private)
collect_author_page :: proc(turn: ^Collect_Turn, w: ^Collect_Window, result: ^Collect_Author_Output,
                            rows: ^[dynamic]Collect_Sample_Row, shard: int, stage: string, backing: mem.Allocator) -> bool {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, backing, backing)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	request, ok := collect_search_request(w, turn.input.projection, a)
	failure := Collect_Author_Failure{shard = shard, stage = stage, code = "page-unavailable"}
	if ok {
		wire_end, valid := collect_date(request.end_time)
		if !valid {return false}
		now := turn.adapter.now(turn.adapter.user)
		if tr.before({now.seconds+1, now.nanos}, wire_end.instant) {
			ok = false
		} else {
			until := tr.Instant{wire_end.instant.seconds+11, wire_end.instant.nanos}
			if tr.before(now, until) {ok = turn.adapter.wait != nil && turn.adapter.wait(turn.adapter.user, until) == .Complete}
		}
	}
	if ok && !collect_stopped(turn) {
		report, category := collect_read(turn, request, a)
		accepted := category == .Complete && collect_admit_page(turn, w, result, rows, &report, a)
		collect_record(turn, .search_posts, &report, category, accepted)
		if accepted {return true}
		failure.http_status, failure.attempts, failure.retries, failure.backoff_ms =
			report.http_status, report.attempts, report.retry_attempts, report.backoff_ms
	}
	w.failed = true
	_, err := append(&result.failures, failure)
	return err == nil
}

@(private)
collect_authors :: proc(turn: ^Collect_Turn, plan: ^Collect_Author_Plan, out: ^Buffer, backing: mem.Allocator) -> soc.Category {
	result: Collect_Author_Output
	result.posts.allocator, result.ids.allocator, result.failures.allocator = turn.a, turn.a, turn.a
	for &window, i in plan.windows {
		if collect_stopped(turn) {return .Unsent}
		sampled := i >= len(plan.regular)
		shard := i-len(plan.regular) if sampled else i
		rows: [dynamic]Collect_Sample_Row
		rows.allocator = turn.a
		if !sampled && turn.input.fresh && window.had_pending && tr.before(window.end.instant, turn.input.end.instant) {
			if !collect_fresh_head(turn, &window, &result, shard, backing) {return .Invalid}
		}
		limit := 1 if sampled else turn.input.max_pages
		for window.ready && !window.failed && window.pages < limit && window.cap-window.fetched >= window.size {
			if !collect_author_page(turn, &window, &result, &rows, shard, "sampled" if sampled else "page", backing) {return .Invalid}
			if collect_stopped(turn) {return .Unsent}
		}
		if !collect_sample_update(&plan.sampling, turn.input, &window, rows[:], sampled, turn.a) {return .Invalid}
	}
	return .Complete if collect_authors_output(turn, plan, &result, out) else .Invalid
}
