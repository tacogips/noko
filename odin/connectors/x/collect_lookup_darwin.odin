package x

import "core:mem"
import soc "../soceffects"
import tr "../../taskreconcile"

@(private)
Collect_Lookup_Result :: struct {
	posts: [100]string,
	kept: [100]bool,
	count, skipped: int,
	http_status: u16,
	attempts, retries: u32,
	backoff_ms: u64,
}

@(private)
collect_id_list :: proc(out: ^Buffer, ids: []string, keep: []bool = nil, selected: bool = true) {
	put(out, "[")
	first := true
	for id, i in ids {
		if i < len(keep) && keep[i] != selected {continue}
		if i >= len(keep) && keep != nil && selected {continue}
		if !first {put(out, ",")}
		first = false
		quoted(out, id)
	}
	put(out, "]")
}

@(private)
collect_lookup_payload :: proc(out: ^Buffer, input: ^Collect_Input, value: Collect_Lookup_Result, failure: string) {
	result := value
	count := min(len(input.ids), input.maximum)
	requested := input.ids[:count]
	put(out, `{"posts":[`)
	for post, i in result.posts[:result.count] {
		if i != 0 {put(out, ",")}
		put(out, post)
	}
	put(out, `],"requestedIds":`)
	collect_id_list(out, requested)
	put(out, `,"returnedIds":`)
	collect_id_list(out, requested, result.kept[:count])
	put(out, `,"deferredIds":`)
	collect_id_list(out, input.ids[count:])
	put(out, `,"pendingIds":`)
	collect_id_list(out, input.ids, result.kept[:count], false)
	put(out, `,"accountId":`)
	quoted(out, input.account)
	put(out, `,"complete":`)
	put(out, "true" if result.count == len(input.ids) else "false")
	put(out, `,"failures":[`)
	if failure != "" || result.skipped > 0 {
		put(out, `{"stage":"lookup","code":`)
		quoted(out, failure if failure != "" else "lookup-body-budget")
		if result.skipped > 0 {
			put(out, `,"count":`)
			write_value(out, u64(result.skipped))
		}
		if result.attempts != 0 {
			put(out, `,"diagnostics":{`)
			collect_diagnostics(out, result.http_status, result.attempts, result.retries, result.backoff_ms)
			put(out, "}")
		}
		put(out, "}")
	}
	put(out, "]")
}

@(private)
collect_diagnostics :: proc(out: ^Buffer, status: u16, attempts, retries: u32, backoff: u64) {
	put(out, `"requestAttempts":`)
	write_value(out, u64(attempts))
	put(out, `,"retryAttempts":`)
	write_value(out, u64(retries))
	put(out, `,"backoffMs":`)
	write_value(out, backoff)
	if status != 0 {
		put(out, `,"httpStatus":`)
		write_value(out, u64(status))
	}
}

@(private)
collect_lookup :: proc(turn: ^Collect_Turn, out: ^Buffer, backing: mem.Allocator) -> soc.Category {
	p := turn.input
	if p.mode.empty_lookup {
		collect_lookup_payload(out, p, {}, "")
		return .Complete
	}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, backing, backing)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	requested := p.ids[:min(len(p.ids), p.maximum)]
	report, category := collect_read(turn, {kind = .posts, ids = requested, projection = p.projection}, a)
	result := Collect_Lookup_Result{http_status = report.http_status, attempts = report.attempts,
		retries = report.retry_attempts, backoff_ms = report.backoff_ms}
	failure := "lookup-unavailable"
	if category == .Complete {
		now := turn.adapter.now(turn.adapter.user)
		now.nanos = 0
		timestamp, ok := collect_time_text(now, a)
		if ok {
			checked, valid := collect_lookup_rows(p, requested, report.posts, timestamp, a)
			if valid {result, failure = checked, ""}
		}
	}
	collect_record(turn, .posts, &report, category, failure == "" && result.count > 0)
	collect_lookup_payload(out, p, result, failure)
	return .Complete
}

@(private)
collect_lookup_rows :: proc(p: ^Collect_Input, requested: []string, rows: []soc.JSON_Node, stamp: string, a: mem.Allocator) -> (Collect_Lookup_Result, bool) {
	if len(rows) > len(requested) {return {}, false}
	seen: [100]bool
	positions: [100]int
	for row, i in rows {
		id := collect_str(row, "id")
		position := -1
		for candidate, j in requested {if candidate == id {position = j; break}}
		created, created_ok := collect_bound(row, "createdAt")
		if !created_ok {return {}, false}
		_, has_text := member_kind(row, "text", .String)
		if position < 0 || seen[position] || !has_text || created.raw == "" ||
		   p.start.raw != "" && tr.before(created.instant, p.start.instant) ||
		   p.end.raw != "" && !tr.before(created.instant, p.end.instant) {return {}, false}
		seen[position] = true
		positions[i] = position
	}
	result: Collect_Lookup_Result
	left := p.budget - 2
	for row, i in rows {
		// Provider rows are separately bounded by Reader. A full-size encoding
		// distinguishes malformed projection from a valid row that cannot fit.
		record := buffer_start(8*1024*1024+4096, a)
		collect_post(&record, row, p.projection, "", stamp, p.account)
		if record.failed {return {}, false}
		text := buffer_text(&record)
		if len(text)+1 > left {result.skipped += 1; continue}
		left -= len(text)+1
		result.kept[positions[i]] = true
		result.posts[result.count] = text
		result.count += 1
	}
	return result, true
}
