#+test
package x

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../auth"
import sa "../socialauth"
import "../secret"
import soc "../soceffects"
import "spec"
import tr "../../taskreconcile"

@(private)
Collect_Fixture_Page :: struct {
	payload: string,
	query, start, end, cursor: string,
	category: soc.Category,
}

@(private)
Collect_Fixture :: struct {
	t: ^testing.T,
	now: tr.Instant,
	subject, handle: string,
	ids: []string,
	pages: []Collect_Fixture_Page,
	reads, admit_calls, commits, waits, usage, author: int,
	wait_result: soc.Category,
	cache_status: Collect_Cache_Status,
	intent: soc.Intent_ID,
	requested_cache: spec.Collect_Input_Mode,
	allowed: bool,
}

@(private)
collect_fixture_admit :: proc(user: rawptr, command: ^Command, needs: Collect_Needs, out: []u8, a: mem.Allocator) -> (Collect_Binding, soc.Outcome) {
	f := cast(^Collect_Fixture)user
	f.admit_calls += 1
	testing.expect_value(f.t, command.account, "xr")
	testing.expect_value(f.t, needs.rights.primary, spec.operation_right(.collect))
	testing.expect(f.t, needs.input_digest != {})
	f.requested_cache.user_cache, f.requested_cache.usage_cache = needs.author_cache, needs.usage_cache
	if !f.allowed {return {}, {category = .Denied}}
	if command.verb == .Plan {
		testing.expect(f.t, needs.author_cache || needs.usage_cache)
		n := copy(out, "fixture approval")
		return {}, {category = .Complete, written = n}
	}
	if needs.max_reads == 0 {return {}, {category = .Complete}}
	f.intent = command.approval.id
	generation: soc.Digest
	generation[0] = 1
	return {subject = f.subject, generation = generation}, {category = .Complete, intent = f.intent}
}

@(private)
collect_fixture_read :: proc(user: rawptr, binding: Collect_Binding, request: Collect_Read_Request, a: mem.Allocator) -> (Collect_Read_Report, soc.Category) {
	f := cast(^Collect_Fixture)user
	f.reads += 1
	testing.expect_value(f.t, binding.subject, f.subject)
	if f.reads == 1 {
		testing.expect_value(f.t, request.kind, spec.ID.account_me)
		return {account_id = f.subject, handle = f.handle, attempts = 1, usage_observation = "self"}, .Complete
	}
	i := f.reads-2
	if !testing.expect(f.t, i < len(f.pages)) {return {}, .Invalid}
	page := f.pages[i]
	if f.ids != nil {
		testing.expect_value(f.t, request.kind, spec.ID.posts)
		testing.expect(f.t, slice.equal(request.ids, f.ids))
	} else {
		testing.expect_value(f.t, request.kind, spec.ID.search_posts)
		testing.expect_value(f.t, request.query, page.query)
		testing.expect_value(f.t, request.start_time, page.start)
		testing.expect_value(f.t, request.end_time, page.end)
		testing.expect_value(f.t, request.next_token, page.cursor)
	}
	report := Collect_Read_Report{attempts = 1, usage_observation = "page", author_delta = "delta"}
	if page.category != .Complete {report.http_status = 503; return report, page.category}
	root, status := soc.decode_json(page.payload, soc.json_bounds(COLLECT_OUTPUT_LIMIT), a)
	if !testing.expect_value(f.t, status, soc.JSON_Result.Valid) {return {}, .Invalid}
	rows, present := member_kind(root, "posts", .Array)
	if !testing.expect(f.t, present) {return {}, .Invalid}
	report.posts = rows.items
	report.next_token = collect_str(root, "cursor")
	return report, .Complete
}

@(private)
collect_fixture_commit :: proc(user: rawptr, binding: Collect_Binding, batch: Collect_Cache_Batch, a: mem.Allocator) -> Collect_Cache_Result {
	f := cast(^Collect_Fixture)user
	f.commits += 1
	if f.requested_cache.usage_cache {testing.expect_value(f.t, batch.scope, "offline")}
	last := 0
	for record in batch.records {
		testing.expect(f.t, record.ordinal > last)
		last = record.ordinal
		if record.author != "" {f.author += 1}
		if record.usage != "" {f.usage += int(record.attempts)}
	}
	out := Collect_Cache_Result{author = batch.author, usage = batch.usage}
	if f.author > 0 {out.author = f.cache_status}
	if f.usage > 0 {out.usage = f.cache_status}
	out.receipt = {category = .Unknown if f.cache_status == .Uncertain else .Complete,
		durable = f.cache_status == .Persisted, intent = f.intent}
	return out
}

@(private)
collect_fixture_now :: proc(user: rawptr) -> tr.Instant {return (cast(^Collect_Fixture)user).now}

@(private)
collect_fixture_wait :: proc(user: rawptr, until: tr.Instant) -> soc.Category {
	f := cast(^Collect_Fixture)user
	f.waits += 1
	f.now = until
	return f.wait_result
}

@(private)
collect_fixture_run :: proc(f: ^Collect_Fixture, raw: string, argv: []string, a: mem.Allocator,
                            read := collect_fixture_read) -> (soc.JSON_Node, soc.Outcome) {
	cmd, ok := parse_input(argv, transmute([]u8)raw, a)
	if !testing.expect(f.t, ok) {return {}, {category = .Invalid}}
	adapter := Collect_Adapter{user = f, admit = collect_fixture_admit, read = read,
		commit = collect_fixture_commit, now = collect_fixture_now, wait = collect_fixture_wait}
	out: [16*1024]u8
	_, result := collect_run(cmd, raw, &adapter, out[:], a)
	length := result.written
	if length == 0 || cmd.verb == .Plan {return {}, result}
	owned, err := make([]u8, length, a)
	if !testing.expect(f.t, err == nil) {return {}, result}
	copy(owned, out[:length])
	body, valid := soc.decode_json(string(owned), soc.json_bounds(len(out)), a)
	if !testing.expect_value(f.t, valid, soc.JSON_Result.Valid) {return {}, result}
	payload, _ := soc.json_member(body, "data")
	return payload, result
}

@(private)
COLLECT_LOOKUP_ARGS := []string{"collect", "--account", "xr", "--grant", "collect", "--select", "payload",
	"--related-grant", "account_me@xr", "--related-grant", "posts@xr"}

@(private)
COLLECT_AUTHOR_ARGS := []string{"collect", "--account", "xr", "--grant", "collect", "--select", "payload",
	"--related-grant", "account_me@xr", "--related-grant", "search_posts@xr"}

@(private)
collect_fixture_reset :: proc(f: ^Collect_Fixture, pages: []Collect_Fixture_Page) {
	f.reads, f.admit_calls, f.commits, f.waits, f.usage, f.author = 0, 0, 0, 0, 0, 0
	f.pages = pages
}

@(private)
collect_fixture_id :: proc(t: ^testing.T, payload: soc.JSON_Node, list: string, at: int, want: string) {
	node, found := member_kind(payload, list, .Array)
	if !testing.expect(t, found && len(node.items) > at) {return}
	value := node.items[at]
	text := collect_str(value, "id") if value.kind == .Object else value.text
	testing.expect_value(t, text, want)
}

@(test)
x_collect_lookup_order_defer_and_atomic_refusal :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true, ids = {"42", "43"}}
	raw :: `{"context":{"n":1},"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":["42","43","44"],"maxPosts":2}}`
	collect_fixture_reset(&f, {{payload = `{"posts":[{"id":"43","text":"second","createdAt":"2026-01-02T01:00:00Z","unselected":"secret"},{"id":"42","text":"first","createdAt":"2026-01-02T02:00:00Z"}]}`, category = .Complete}})
	payload, outcome := collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS, a)
	testing.expect_value(t, outcome.category, soc.Category.Complete)
	testing.expect_value(t, f.reads, 2)
	collect_fixture_id(t, payload, "posts", 0, "43")
	collect_fixture_id(t, payload, "returnedIds", 0, "42")
	collect_fixture_id(t, payload, "deferredIds", 0, "44")
	collect_fixture_id(t, payload, "pendingIds", 0, "44")
	post_rows, _ := member_kind(payload, "posts", .Array)
	if len(post_rows.items) != 0 {
		post := post_rows.items[0]
		testing.expect_value(t, collect_str(post, "_account_id"), "9")
		_, leaked := soc.json_member(post, "unselected")
		testing.expect(t, !leaked)
	}
	collect_fixture_reset(&f, {{payload = `{"posts":[{"id":"42","text":"good","createdAt":"2026-01-02T02:00:00Z"},{"id":"44","text":"foreign","createdAt":"2026-01-02T02:00:00Z"}]}`, category = .Complete}})
	bad, rejected := collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS, a)
	testing.expect_value(t, rejected.category, soc.Category.Complete)
	rows, _ := member_kind(bad, "posts", .Array)
	testing.expect_value(t, len(rows.items), 0)
	collect_fixture_id(t, bad, "pendingIds", 0, "42")
	failures, _ := member_kind(bad, "failures", .Array)
	if testing.expect_value(t, len(failures.items), 1) {testing.expect_value(t, collect_str(failures.items[0], "code"), "lookup-unavailable")}
	f.handle = "Other"
	collect_fixture_reset(&f, nil)
	_, mismatch := collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS, a)
	testing.expect_value(t, f.reads, 1)
	testing.expect_value(t, mismatch.category, soc.Category.Denied)
}

@(test)
x_collect_empty_and_duplicate_inputs_gate_before_reads :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	f := Collect_Fixture{t = t, allowed = true}
	raw :: `{"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":[]}}`
	payload, result := collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS[:7], a)
	complete, _ := member_kind(payload, "complete", .Bool)
	testing.expect(t, complete.flag)
	testing.expect_value(t, result.category, soc.Category.Complete)
	testing.expect_value(t, f.admit_calls, 1)
	testing.expect_value(t, f.reads, 0)
	testing.expect_value(t, f.commits, 0)
	f.allowed = false
	_, denied := collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS[:7], a)
	testing.expect_value(t, denied.category, soc.Category.Denied)
	testing.expect_value(t, f.reads, 0)
	f.allowed = true
	collect_fixture_reset(&f, nil)
	duplicate :: `{"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":["42","42"]}}`
	_, invalid := collect_fixture_run(&f, duplicate, COLLECT_LOOKUP_ARGS, a)
	testing.expect_value(t, invalid.category, soc.Category.Invalid)
	testing.expect_value(t, f.admit_calls, 0)
}

@(private)
collect_author_fixture_input :: proc(start, end: string, previous: soc.JSON_Node, extra: string, a: mem.Allocator) -> string {
	b := buffer_start(COLLECT_OUTPUT_LIMIT, a)
	put(&b, `{"options":{"expectedHandle":"owner","authorHandles":["a","b"],"earliest":"2026-01-01T00:00:00Z",`)
	collect_string_member(&b, "start", start)
	put(&b, ",")
	collect_string_member(&b, "end", end)
	put(&b, `,"previous":`)
	write_node(&b, previous)
	put(&b, extra)
	put(&b, "}}")
	return buffer_text(&b)
}

@(private = "file")
Collect_Group_Allocator :: struct {
	backing: mem.Allocator,
	live: [8]struct {ptr: rawptr, size: int},
	count, calls, fail_at, wrong_sizes: int,
}

@(private = "file")
collect_group_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                   old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Collect_Group_Allocator)(data)
	slot := state.count
	if old != nil {
		for entry, i in state.live[:state.count] {
			if entry.ptr == old {slot = i; break}
		}
		if slot == state.count {
			state.wrong_sizes += 1
			return nil, .Invalid_Argument
		}
		if state.live[slot].size != old_size {state.wrong_sizes += 1}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail_at || slot == len(state.live) {return nil, .Out_Of_Memory}
	case .Free:
		if old != nil {
			size_at_allocation := state.live[slot].size
			bytes, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, size_at_allocation, loc)
			if err == nil {
				state.count -= 1
				state.live[slot] = state.live[state.count]
			}
			return bytes, err
		}
	}
	bytes, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if err == nil && len(bytes) > 0 {
			state.live[slot] = {raw_data(bytes), size}
			if slot == state.count {state.count += 1}
		}
	}
	return bytes, err
}

@(test)
x_collect_groups_own_exact_allocations_and_refuse_partial_results :: proc(t: ^testing.T) {
	full_handle: [COLLECT_QUERY_LIMIT-len("from:")]u8
	for &c in full_handle {c = 'a'}
	handles := []string{string(full_handle[:]), "b"}
	for fail_at in 0..=3 {
		state := Collect_Group_Allocator{backing = context.allocator, fail_at = fail_at}
		a := mem.Allocator{collect_group_test_allocate, &state}
		groups, ok := collect_groups(handles, a)
		if ok {
			defer delete(groups, a)
			defer for group in groups {delete(group.query, a)}
			if testing.expect_value(t, len(groups), 2) {
				testing.expect_value(t, len(groups[0].query), COLLECT_QUERY_LIMIT)
				testing.expect_value(t, groups[0].query[:len("from:")], "from:")
				testing.expect_value(t, groups[0].query[len("from:"):], handles[0])
				testing.expect(t, slice.equal(groups[0].handles, handles[:1]))
				testing.expect_value(t, groups[1].query, "from:b")
				testing.expect(t, slice.equal(groups[1].handles, handles[1:]))
			}
		}
		testing.expect_value(t, ok, fail_at == 0)
		if fail_at != 0 {testing.expect(t, groups == nil)}
		testing.expect_value(t, state.calls, 3 if fail_at == 0 else fail_at)
		testing.expect_value(t, state.wrong_sizes, 0)
		testing.expect_value(t, state.count, 0)
	}

	oversized: [COLLECT_QUERY_LIMIT]u8
	state := Collect_Group_Allocator{backing = context.allocator}
	a := mem.Allocator{collect_group_test_allocate, &state}
	empty, empty_ok := collect_groups(nil, a)
	testing.expect(t, empty_ok && empty == nil)
	stalled, stalled_ok := collect_groups({"a", string(oversized[:])}, a)
	testing.expect(t, !stalled_ok && stalled == nil)
	testing.expect_value(t, state.calls, 0)
}

@(test)
x_collect_author_queries_keep_order_across_exact_query_limit :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true}
	start :: "2026-01-02T00:00:00Z"
	end :: "2026-01-03T00:00:00Z"
	raw :: `{"options":{"expectedHandle":"owner","start":"2026-01-02T00:00:00Z",
		"end":"2026-01-03T00:00:00Z","earliest":"2026-01-01T00:00:00Z","authorHandles":[
		"author_handle01","author_handle02","author_handle03","author_handle04","author_handle05",
		"author_handle06","author_handle07","author_handle08","author_handle09","author_handle10",
		"author_handle11","author_handle12","author_handle13","author_handle14","author_handle15",
		"author_handle16","author_handle17","author_handle18","author_handle19","author_handle20",
		"author_handle21","abc","last"]}}`
	first :: "from:author_handle01 OR from:author_handle02 OR from:author_handle03 OR from:author_handle04" +
		" OR from:author_handle05 OR from:author_handle06 OR from:author_handle07 OR from:author_handle08" +
		" OR from:author_handle09 OR from:author_handle10 OR from:author_handle11 OR from:author_handle12" +
		" OR from:author_handle13 OR from:author_handle14 OR from:author_handle15 OR from:author_handle16" +
		" OR from:author_handle17 OR from:author_handle18 OR from:author_handle19 OR from:author_handle20" +
		" OR from:author_handle21 OR from:abc"
	testing.expect_value(t, len(first), COLLECT_QUERY_LIMIT)
	collect_fixture_reset(&f, {
		{payload = `{"posts":[]}`, category = .Complete, query = first, start = start, end = end},
		{payload = `{"posts":[]}`, category = .Complete, query = "from:last", start = start, end = end},
	})
	_, result := collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a)
	testing.expect_value(t, result.category, soc.Category.Complete)
	testing.expect_value(t, f.admit_calls, 1)
	testing.expect_value(t, f.reads, 3)
	testing.expect_value(t, f.commits, 0)
}

@(test)
x_collect_author_resumes_suffix_prefix_and_rejects_cycles :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true}
	first :: "2026-01-02T00:00:00Z"
	last :: "2026-01-03T00:00:00Z"
	early :: "2026-01-01T00:00:00Z"
	late :: "2026-01-04T00:00:00Z"
	query :: "from:a OR from:b"
	raw := collect_author_fixture_input(first, last, {kind = .Object}, "", a)
	collect_fixture_reset(&f, {{payload = `{"posts":[{"id":"42","text":"old","createdAt":"2026-01-02T02:00:00Z"}]}`,
		category = .Complete, query = query, start = first, end = last}})
	payload, got := collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a)
	testing.expect_value(t, got.category, soc.Category.Complete)
	checkpoint, _ := soc.json_member(payload, "checkpoint")
	testing.expect_value(t, collect_str(checkpoint, "since_id"), "42")
	collect_fixture_reset(&f, {{payload = `{"posts":[{"id":"43","text":"suffix","createdAt":"2026-01-03T02:00:00Z"}],"cursor":"cursor-A"}`,
		category = .Complete, query = query, start = last, end = late}})
	growth := collect_author_fixture_input(early, late, checkpoint, "", a)
	payload, _ = collect_fixture_run(&f, growth, COLLECT_AUTHOR_ARGS, a)
	checkpoint, _ = soc.json_member(payload, "checkpoint")
	pending, _ := soc.json_member(checkpoint, "pending_scan")
	testing.expect_value(t, collect_str(checkpoint, "since_id"), "42")
	testing.expect_value(t, collect_str(pending, "segment"), "suffix")
	testing.expect_value(t, collect_str(pending, "next_token"), "cursor-A")
	collect_fixture_reset(&f, {{payload = `{"posts":[{"id":"44","text":"cycle","createdAt":"2026-01-03T03:00:00Z"}],"cursor":"cursor-A"}`,
		category = .Complete, query = query, start = last, end = late, cursor = "cursor-A"}})
	resumed := collect_author_fixture_input(early, late, checkpoint, "", a)
	payload, _ = collect_fixture_run(&f, resumed, COLLECT_AUTHOR_ARGS, a)
	checkpoint, _ = soc.json_member(payload, "checkpoint")
	pending, _ = soc.json_member(checkpoint, "pending_scan")
	testing.expect_value(t, collect_str(pending, "max_id"), "43")
	testing.expect_value(t, collect_str(pending, "next_token"), "cursor-A")
	testing.expect_value(t, collect_str(checkpoint, "scan_stop_reason"), "gateway-failure")
	collect_fixture_reset(&f, {
		{payload = `{"posts":[{"id":"43","text":"duplicate","createdAt":"2026-01-03T02:00:00Z"}]}`, category = .Complete, query = query, start = last, end = late, cursor = "cursor-A"},
		{payload = `{"posts":[{"id":"8","text":"prefix","createdAt":"2026-01-01T02:00:00Z"}]}`, category = .Complete, query = query, start = early, end = first},
	})
	resumed = collect_author_fixture_input(early, late, checkpoint, `,"maxPages":2`, a)
	payload, _ = collect_fixture_run(&f, resumed, COLLECT_AUTHOR_ARGS, a)
	checkpoint, _ = soc.json_member(payload, "checkpoint")
	testing.expect_value(t, collect_str(checkpoint, "since_id"), "43")
	complete, _ := member_kind(payload, "complete", .Bool)
	testing.expect(t, complete.flag)
	collect_fixture_id(t, payload, "posts", 0, "8")
	testing.expect_value(t, f.reads, 3)
}

@(test)
x_collect_author_sampling_and_lag_use_frozen_bounds :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-03T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true, wait_result = .Unsent}
	begin :: "2026-01-02T00:00:00Z"
	end :: "2026-01-03T00:00:00Z"
	raw := collect_author_fixture_input(begin, end, {kind = .Object}, `,"authorSampling":{"a":1,"b":0},"timezone":"GMT-04:00"`, a)
	payload, result := collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a)
	testing.expect_value(t, result.category, soc.Category.Complete)
	testing.expect_value(t, f.waits, 1)
	testing.expect_value(t, f.reads, 1)
	complete, _ := member_kind(payload, "complete", .Bool)
	testing.expect(t, complete.flag)
	f.wait_result = .Complete
	collect_fixture_reset(&f, {{payload = `{"posts":[{"id":"42","text":"sample","createdAt":"2026-01-02T02:00:00Z","author":{"username":"a"}}],"cursor":"sample-more"}`,
		category = .Complete, query = "from:a", start = begin, end = end}})
	payload, _ = collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a)
	checkpoint, _ := soc.json_member(payload, "checkpoint")
	testing.expect_value(t, collect_str(checkpoint, "since_id"), "")
	sampling, _ := soc.json_member(payload, "sampling")
	testing.expect_value(t, collect_str(sampling, "day"), "2026-01-02")
	entries, _ := member_kind(sampling, "handles", .Array)
	if testing.expect_value(t, len(entries.items), 2) {
		testing.expect_value(t, collect_str(entries.items[0], "status"), "drawn")
		testing.expect_value(t, collect_str(entries.items[1], "status"), "skipped")
	}
	amber, ok := collect_draw("FIXTURE_AMBER", "2026-10-21T20:00:00-05:00", a)
	testing.expect(t, ok)
	testing.expect_value(t, amber, f64(u64(0x02fd2f7e16a9528a))/18446744073709551616.0)
	cobalt, _ := collect_draw("fixture_cobalt", "2026-10-22T01:00:00Z", a)
	testing.expect_value(t, cobalt, f64(u64(0xa4aa1513daae5337))/18446744073709551616.0)
}

@(test)
x_collect_cache_masks_failed_pages_and_reports_uncertain_sync :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true,
		ids = {"42"}, cache_status = .Persisted}
	cache_args := []string{"--related-grant", "cache.author.read@xr", "--related-grant", "cache.author.write@xr",
		"--related-grant", "cache.usage.read@xr", "--related-grant", "cache.usage.write@xr"}
	path_args := []string{"--read-grant", "/fixture/author.json", "--read-grant", "/fixture/usage.json",
		"--create-grant", "/fixture/author.json", "--create-grant", "/fixture/usage.json"}
	base: [dynamic]string
	base.allocator = a
	if _, e := append(&base, ..COLLECT_LOOKUP_ARGS); e != nil {testing.fail(t); return}
	if _, e := append(&base, ..cache_args); e != nil {testing.fail(t); return}
	raw :: `{"userCache":true,"usageCache":true,"usageScope":"offline","options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":["42"]}}`
	missing_paths := slice.concatenate([][]string{base[:], {"--plan"}}, a)
	_, accepted := parse_input(missing_paths, transmute([]u8)string(raw), a)
	testing.expect(t, !accepted)
	// This adapter simulates storage after admission. The native plan below
	// exercises custody separately with a real private cache directory.
	if _, e := append(&base, ..path_args); e != nil {testing.fail(t); return}
	plan_args := slice.concatenate([][]string{base[:], {"--plan"}}, a)
	_, planned := collect_fixture_run(&f, raw, plan_args, a)
	testing.expect_value(t, planned.category, soc.Category.Complete)
	testing.expect_value(t, f.reads, 0)
	testing.expect_value(t, f.commits, 0)
	apply_args := slice.concatenate([][]string{base[:], {"--apply", "01010101010101010101010101010101", "--confirm",
		"0202020202020202020202020202020202020202020202020202020202020202"}}, a)
	collect_fixture_reset(&f, {{category = .Rejected}})
	body, outcome := collect_fixture_run(&f, raw, apply_args, a)
	testing.expect_value(t, outcome.category, soc.Category.Complete)
	testing.expect_value(t, f.reads, 2)
	testing.expect_value(t, f.commits, 1)
	testing.expect_value(t, f.author, 0)
	testing.expect_value(t, f.usage, 2)
	cache, _ := soc.json_member(body, "cacheStatus")
	testing.expect_value(t, collect_str(cache, "usage"), "persisted")
	f.cache_status = .Uncertain
	collect_fixture_reset(&f, {{category = .Complete, payload = `{"posts":[{"id":"42","createdAt":"2026-01-02T02:00:00Z","text":"ok"}]}`}})
	body, outcome = collect_fixture_run(&f, raw, apply_args, a)
	testing.expect_value(t, outcome.category, soc.Category.Unknown)
	testing.expect_value(t, f.reads, 2)
	testing.expect_value(t, f.author, 1)
	testing.expect_value(t, f.commits, 1)
	cache, _ = soc.json_member(body, "cacheStatus")
	testing.expect_value(t, collect_str(cache, "author"), "uncertain")
}

@(test)
x_collect_author_cache_plan_requires_exact_private_binding :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	digest_test_dir(t, mem.dynamic_arena_allocator(&arena), proc(t: ^testing.T, a: mem.Allocator, root: File_Root) {
		name, allocated := strings.clone_to_cstring(root.path, a)
		if !testing.expect(t, allocated == nil) {return}
		resolved: [posix.PATH_MAX]u8
		canonical := posix.realpath(name, raw_data(resolved[:]))
		if !testing.expect(t, canonical != nil) {return}
		private_mode := posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
		if !testing.expect(t, posix.mkdirat(root.root, "cache", private_mode) == .OK) {return}
		dir := posix.openat(root.root, "cache", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, dir >= 0) {return}
		defer testing.expect(t, posix.close(dir) == .OK)
		if !testing.expect(t, posix.fchmod(dir, private_mode) == .OK) {return}
		cache_root, cache_err := strings.concatenate({string(canonical), "/cache"}, a)
		path, path_err := strings.concatenate({cache_root, "/author.json"}, a)
		other_path, other_err := strings.concatenate({cache_root, "/other.json"}, a)
		store_path, store_err := strings.concatenate({string(canonical), "/credentials"}, a)
		if !testing.expect(t, cache_err == nil && path_err == nil && other_err == nil && store_err == nil) {return}

		raw :: `{"userCache":true,"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":["42"]}}`
		argv := []string{"collect", "--account", "xr", "--grant", "collect", "--select", "payload",
			"--related-grant", "account_me@xr", "--related-grant", "posts@xr", "--related-grant", "cache.author.read@xr",
			"--related-grant", "cache.author.write@xr", "--plan", "--read-grant", path, "--create-grant", path}
		cmd, parsed := parse_input(argv, transmute([]u8)string(raw), a)
		if !testing.expect(t, parsed) {return}
		argv[len(argv)-1] = other_path
		_, mismatched := parse_input(argv, transmute([]u8)string(raw), a)
		testing.expect(t, !mismatched)
		argv[len(argv)-3] = other_path
		unbound, parsed_unbound := parse_input(argv, transmute([]u8)string(raw), a)
		if !testing.expect(t, parsed_unbound) {return}

		store, opened := auth.open(store_path, true)
		if !testing.expect(t, opened == .Ok) {return}
		defer auth.close(&store)
		live :: proc(_: rawptr) -> bool {return true}
		now :: proc(_: rawptr) -> i64 {return 1000}
		deadline := time.tick_add(time.tick_now(), 30*time.Second)
		calls := 0
		accounts := sa.Env{store = &store, owner = "local", catalog = catalog, scopes_allow = scopes_allow,
			now = now, gate = {live = live, active = live, deadline = deadline},
			provider = {ctx = &calls, verify = proc(ctx: rawptr, identity: sa.Identity, kind: sa.Credential_Kind,
			                          access: secret.Secret, expires: i64) -> bool {
				(cast(^int)ctx)^ += 1
				return identity.issuer == "https://api.x.com" && identity.subject == "9" &&
				       identity.client == "fixture" && kind == .Bearer &&
				       secret.expose(access) == "synthetic-x-cache-fixture" && expires == 2000
			}}}
		token, made := secret.make_secret("synthetic-x-cache-fixture")
		if !testing.expect(t, made) {return}
		defer secret.destroy(&token)
		collect_target, collect_ok := collection_policy_target({"42"}, nil, a)
		posts := collection_read_command(cmd, {kind = .posts, ids = {"42"}})
		post_target, posts_ok := target_selector(posts, a)
		cache_target, cache_ok := collection_cache_target(path, "author", a)
		if !testing.expect(t, collect_ok && posts_ok && cache_ok) {return}
		targets := []string{"", collect_target, post_target, cache_target}
		slice.sort(targets)
		scopes :: "tweet.read users.read"
		policy := sa.Policy{version = 1, profile = .X_Reader, origin = .X, credential = .Bearer,
			account = "xr", owner = "local", issuer = "https://api.x.com", subject = "9", client = "fixture",
			scopes = scopes, rights = {right_of(.account_me), {79, "cache.author.read"}, {80, "cache.author.write"},
				right_of(.collect), right_of(.posts)}, targets = targets, roots = {"", cache_root},
			limits = {request_bytes = COLLECT_AUTHOR_CACHE_BYTES, response_bytes = spec.MAX_JSON_BYTES,
				file_bytes = COLLECT_AUTHOR_CACHE_BYTES, requests = 2, seconds = 30}}
		_, logged := sa.login(&accounts, policy, {subject = "9", scopes = scopes, client_id = "fixture",
			access = token, expires_at = 2000}, {})
		if !testing.expect(t, logged == .Ok && calls == 1) {return}

		key := soc.Digest{0 = 1}
		env := Environment{account = &accounts, origin = .X, credential = .Bearer,
			effects = {dir = root.root, key = &key, deadline = deadline, live = live, wall_seconds = now}}
		out: [4096]u8
		wrong_credential := cmd
		wrong_credential.credential = .OAuth1
		for refused in ([2]Command{unbound, wrong_credential}) {
			code, result := execute(&env, refused, out[:], a)
			testing.expect(t, code == 2 && result.category == .Denied && result.written == 0 && result.intent == {})
		}
		if !testing.expect(t, posix.fchmod(dir, private_mode + {.IROTH}) == .OK) {return}
		code, denied := execute(&env, cmd, out[:], a)
		testing.expect(t, code == 2 && denied.category == .Denied && denied.written == 0 && denied.intent == {})
		if !testing.expect(t, posix.fchmod(dir, private_mode) == .OK) {return}
		plan_code, plan := execute(&env, cmd, out[:], a)
		testing.expect(t, plan_code == 0 && plan.category == .Complete && plan.durable && plan.intent != {} && plan.written > 0)
		info: posix.stat_t
		testing.expect(t, posix.fstatat(dir, "author.json", &info, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT)
		env.effects.deadline = time.tick_now()
		expired_code, expired := execute(&env, cmd, out[:], a)
		testing.expect(t, expired_code == 2 && expired.category == .Denied && expired.written == 0 && expired.intent == {})
		testing.expect_value(t, calls, 1)
	})
}

@(test)
x_collect_fresh_head_receipt_reuses_without_moving_history :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true}
	start :: "2026-01-02T00:00:00Z"
	old_end :: "2026-01-03T00:00:00Z"
	new_end :: "2026-01-04T00:00:00Z"
	query :: "from:a OR from:b"
	flags :: `,"freshPage":true`
	raw := collect_author_fixture_input(start, old_end, {kind = .Object}, flags, a)
	collect_fixture_reset(&f, {{payload = `{"posts":[{"id":"42","text":"history","createdAt":"2026-01-02T02:00:00Z"}],"cursor":"cursor-A"}`,
		category = .Complete, query = query, start = start, end = old_end}})
	payload, _ := collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a)
	checkpoint, _ := soc.json_member(payload, "checkpoint")
	raw = collect_author_fixture_input(start, new_end, checkpoint, flags, a)
	collect_fixture_reset(&f, {
		{payload = `{"posts":[{"id":"88","text":"head","createdAt":"2026-01-03T04:00:00Z"}]}`, category = .Complete, query = query, start = old_end, end = new_end},
		{payload = `{"posts":[],"cursor":"cursor-B"}`, category = .Complete, query = query, start = start, end = old_end, cursor = "cursor-A"},
	})
	payload, _ = collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a)
	checkpoint, _ = soc.json_member(payload, "checkpoint")
	head, _ := soc.json_member(checkpoint, "fresh_head")
	testing.expect_value(t, collect_str(head, "status"), "complete")
	pending, _ := soc.json_member(checkpoint, "pending_scan")
	testing.expect_value(t, collect_str(pending, "max_id"), "42")
	testing.expect_value(t, collect_str(pending, "next_token"), "cursor-B")
	collect_fixture_id(t, payload, "posts", 0, "88")
	raw = collect_author_fixture_input(start, new_end, checkpoint, flags, a)
	collect_fixture_reset(&f, {{payload = `{"posts":[]}`, category = .Complete, query = query, start = start, end = old_end, cursor = "cursor-B"}})
	payload, _ = collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a)
	checkpoint, _ = soc.json_member(payload, "checkpoint")
	head, _ = soc.json_member(checkpoint, "fresh_head")
	reused, _ := soc.json_member(head, "reused")
	testing.expect(t, reused.flag)
	testing.expect_value(t, f.reads, 2)
	testing.expect_value(t, collect_str(checkpoint, "since_id"), "42")
	testing.expect_value(t, collect_str(checkpoint, "scan_stop_reason"), "window-growth")
}

@(test)
x_collect_lookup_admits_full_id_capacity :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	b := buffer_start(COLLECT_OUTPUT_LIMIT, a)
	put(&b, `{"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":[`)
	for i in 1..=5001 {
		if i != 1 {put(&b, ",")}
		put(&b, "\"")
		write_value(&b, u64(i))
		put(&b, "\"")
		if i >= 5000 {
			closed := buffer_start(COLLECT_OUTPUT_LIMIT, a)
			put(&closed, buffer_text(&b))
			put(&closed, "]}}")
			input, ok := collect_input(buffer_text(&closed), a)
			testing.expect_value(t, ok, i == 5000)
			if ok {testing.expect_value(t, len(input.ids), 5000)}
		}
	}
}

@(test)
x_collect_fresh_head_signature_matches_historical_bytes :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	raw :: `{"options":{"expectedHandle":"Fictional","authorHandles":["fixture_amber","fixture_cobalt"],
	  "start":"2026-10-22T00:00:00Z","end":"2026-10-23T00:00:00Z","earliest":"2026-10-21T00:00:00Z",
	  "signatureContext":{"settings":{"a11":false,"a2":1.0,"A":1e-6,"max_posts":20,
	    "large":1.1045419098831014e+66,"midpoint":-847472097840887.25,
	    "small":-5.1836364059066974e-05,"url":"https://status.example.test/path"},
	   "fields":{"posts":{"id":true,"text":true}},"ignored":"outside the signature pair"}}}`
	input, ok := collect_input(raw, a)
	if !testing.expect(t, ok) {return}
	probe, parsed := collect_date("2026-10-22T00:18:00Z")
	if !testing.expect(t, parsed) {return}
	turn := Collect_Turn{input = &input, binding = {subject = "601"}, a = a}
	window := Collect_Window{end = probe, since = "902"}
	actual, hashed := collect_head_signature(&turn, &window)
	testing.expect(t, hashed)
	testing.expect_value(t, actual, "962efb0eaa566f9830e1d368502fddaaa42330561a33b8f8e3ca5495082b3684")
}

@(private)
collect_fixture_status :: proc(user: rawptr, command: ^Command, out: []u8, a: mem.Allocator) -> soc.Outcome {
	f := cast(^Collect_Fixture)user
	testing.expect_value(f.t, command.approval.id, f.intent)
	return {category = .Unknown, intent = f.intent, written = copy(out, "fixture uncertain")}
}

@(test)
x_collect_status_reopens_without_collection :: proc(t: ^testing.T) {
	f := Collect_Fixture{t = t, intent = {0 = 1}}
	adapter := Collect_Adapter{user = &f, status = collect_fixture_status}
	cmd := Command{id = .collect, verb = .Status, account = "xr", primary = spec.operation_right(.collect),
		approval = {id = f.intent}}
	out: [128]u8
	_, status := collect_run(cmd, "", &adapter, out[:], context.allocator)
	testing.expect_value(t, status.category, soc.Category.Unknown)
	testing.expect_value(t, status.intent, f.intent)
	testing.expect_value(t, f.reads, 0)
	testing.expect_value(t, f.commits, 0)
	_, forged := collect_run(cmd, "{}", &adapter, out[:], context.allocator)
	testing.expect_value(t, forged.category, soc.Category.Denied)
}

@(test)
x_collect_lookup_budget_keeps_oversized_row_pending :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	padding, err := make([]u8, COLLECT_POST_LIMIT, a)
	if !testing.expect(t, err == nil) {return}
	for &c in padding {c = 'x'}
	b := buffer_start(COLLECT_OUTPUT_LIMIT, a)
	put(&b, `{"posts":[{"id":"42","text":"`)
	put(&b, string(padding))
	put(&b, `","createdAt":"2026-01-02T02:00:00Z"},{"id":"43","text":"fits","createdAt":"2026-01-02T02:00:00Z"}]}`)
	if !testing.expect(t, !b.failed) {return}
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true, ids = {"42", "43"},
		pages = {{category = .Complete, payload = buffer_text(&b)}}}
	raw :: `{"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":["42","43"]}}`
	payload, result := collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS, a)
	testing.expect_value(t, result.category, soc.Category.Complete)
	collect_fixture_id(t, payload, "posts", 0, "43")
	collect_fixture_id(t, payload, "pendingIds", 0, "42")
	failures, _ := member_kind(payload, "failures", .Array)
	if testing.expect_value(t, len(failures.items), 1) {
		testing.expect_value(t, collect_str(failures.items[0], "code"), "lookup-body-budget")
	}
}

@(private = "file")
collect_provider_fixture_read :: proc(user: rawptr, binding: Collect_Binding, request: Collect_Read_Request,
                                      a: mem.Allocator) -> (Collect_Read_Report, soc.Category) {
	f := cast(^Collect_Fixture)user
	f.reads += 1
	testing.expect_value(f.t, binding.subject, f.subject)
	cmd := collection_read_command({}, request)
	if f.reads == 1 {
		testing.expect_value(f.t, request.kind, spec.ID.account_me)
		report, status := reader_decode_report(&cmd.operands, f.subject,
			`{"data":{"id":"9","username":"Owner"}}`, a)
		return collection_read_report(request.kind, &report, status, a, {})
	}
	i := f.reads - 2
	if !testing.expect(f.t, i < len(f.pages)) {return {}, .Invalid}
	page := f.pages[i]
	if f.ids != nil {
		testing.expect_value(f.t, request.kind, spec.ID.posts)
		testing.expect(f.t, slice.equal(request.ids, f.ids))
	} else {
		testing.expect_value(f.t, request.kind, spec.ID.search_posts)
		testing.expect_value(f.t, request.query, page.query)
		testing.expect_value(f.t, request.start_time, page.start)
		testing.expect_value(f.t, request.end_time, page.end)
		testing.expect_value(f.t, request.next_token, page.cursor)
	}
	report, status := reader_decode_report(&cmd.operands, f.subject, page.payload, a, soc.MAX_CONTINUATION, page.cursor)
	report.usage = {1, u64(len(page.payload))}
	if page.category == .Unsent {
		// Fail the second row's key allocation after the first row was staged.
		fault := Collect_Group_Allocator{backing = a, fail_at = 4}
		result, category := collection_read_report(request.kind, &report, status, {collect_group_test_allocate, &fault}, {})
		testing.expect_value(f.t, category, soc.Category.Unsent)
		return result, category
	}
	return collection_read_report(request.kind, &report, status, a, {})
}

@(private = "file")
COLLECT_PROVIDER_BAD_ROWS :: [?]string{
	`{"id":"43","text":"missing"}`,
	`{"id":"43","text":"number","created_at":1767355200}`,
	`{"id":"43","text":"bad date","created_at":"2026-02-30T12:01:00Z"}`,
	`{"id":"43","text":"camel only","createdAt":"2026-01-02T12:01:00Z"}`,
	`{"id":"43","text":"alias","created_at":"2026-01-02T12:01:00Z","createdAt":"2026-01-02T12:01:00Z"}`,
	`{"id":"43","text":"duplicate","created_at":"2026-01-02T12:01:00Z","created_at":"2026-01-02T12:01:00Z"}`,
	`{"id":"43","text":"ambiguous","created_at":"2026-01-02T12:01:00Z","author_id":"2","author":{"username":"b"}}`,
}

@(private = "file")
collect_provider_expect_failure :: proc(t: ^testing.T, payload: soc.JSON_Node, code: string) {
	failures, _ := member_kind(payload, "failures", .Array)
	if !testing.expect_value(t, len(failures.items), 1) {return}
	testing.expect_value(t, collect_str(failures.items[0], "code"), code)
	diagnostics, _ := member_kind(failures.items[0], "diagnostics", .Object)
	attempts, _ := member_kind(diagnostics, "requestAttempts", .Number)
	testing.expect_value(t, attempts.text, "1")
}

@(test)
x_collect_provider_author_rows_keep_accepted_page_on_failure :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true}
	begin :: "2026-01-02T00:00:00Z"
	end :: "2026-01-03T00:00:00Z"
	query :: "from:a OR from:b"
	stamp :: "2026-01-02T12:00:00.123400000Z"
	first :: `{"data":[{"id":"42","text":"keep","created_at":"` + stamp + `","author_id":"1"},
		{"id":"40","text":"end exclusive","created_at":"2026-01-03T00:00:00Z"}],
		"includes":{"users":[{"id":"1","username":"a"}]},"meta":{"result_count":2,"next_token":"page+/="}}`
	raw := collect_author_fixture_input(begin, end, {kind = .Object}, `,"maxPages":2`, a)
	bad_rows := COLLECT_PROVIDER_BAD_ROWS
	for i in 0..=len(bad_rows) {
		bad := `{"id":"43","text":"valid","created_at":"2026-01-02T12:01:00Z"}`
		if i < len(bad_rows) {bad = bad_rows[i]}
		second, err := strings.concatenate({`{"data":[{"id":"44","text":"discard","created_at":"2026-01-02T12:02:00Z"},`,
			bad, `],"includes":{"users":[{"id":"2","username":"b"}]},"meta":{"result_count":2,"next_token":"discard"}}`}, a)
		if !testing.expect(t, err == nil) {return}
		collect_fixture_reset(&f, {
			{payload = first, query = query, start = begin, end = end},
			{payload = second, query = query, start = begin, end = end, cursor = "page+/=",
				category = .Unsent if i == len(bad_rows) else .Complete},
		})
		payload, outcome := collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a, collect_provider_fixture_read)
		testing.expect_value(t, outcome.category, soc.Category.Complete)
		testing.expect_value(t, f.reads, 3)
		posts, _ := member_kind(payload, "posts", .Array)
		if !testing.expect_value(t, len(posts.items), 1) {return}
		post := posts.items[0]
		testing.expect_value(t, collect_str(post, "id"), "42")
		testing.expect_value(t, collect_str(post, "createdAt"), stamp)
		_, snake := soc.json_member(post, "created_at")
		testing.expect(t, !snake)
		author, _ := member_kind(post, "author", .Object)
		testing.expect_value(t, collect_str(author, "username"), "a")
		checkpoint, _ := member_kind(payload, "checkpoint", .Object)
		pages, _ := member_kind(checkpoint, "page_count", .Number)
		testing.expect_value(t, pages.text, "1")
		testing.expect_value(t, collect_str(checkpoint, "scan_stop_reason"), "gateway-failure")
		testing.expect_value(t, collect_str(checkpoint, "since_id"), "")
		pending, _ := member_kind(checkpoint, "pending_scan", .Object)
		testing.expect_value(t, collect_str(pending, "next_token"), "page+/=")
		testing.expect_value(t, collect_str(pending, "max_id"), "42")
		recent, _ := member_kind(pending, "recent_ids", .Array)
		if testing.expect_value(t, len(recent.items), 2) {
			testing.expect_value(t, recent.items[0].text, "42")
			testing.expect_value(t, recent.items[1].text, "40")
		}
		coverage, _ := member_kind(checkpoint, "coverage", .Object)
		complete, found := member_kind(coverage, "complete", .Bool)
		testing.expect(t, found && !complete.flag)
		collect_provider_expect_failure(t, payload, "page-unavailable")
	}
}

@(test)
x_collect_provider_lookup_rows_keep_order_and_refuse_whole_batch :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true, ids = {"42", "43", "44"}}
	raw :: `{"options":{"mode":"lookup","expectedHandle":"owner","expectedAccount":"9","ids":["42","43","44","45"],
		"maxPosts":3,"start":"2026-01-02T00:00:00Z","end":"2026-01-03T00:00:00Z"}}`
	collect_fixture_reset(&f, {{payload = `{"data":[{"id":"43","text":"first","created_at":"2026-01-02T12:01:00Z"},
		{"id":"42","text":"second","created_at":"2026-01-02T00:00:00Z"}],"errors":[{}]}`}})
	payload, outcome := collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS, a, collect_provider_fixture_read)
	testing.expect_value(t, outcome.category, soc.Category.Complete)
	testing.expect_value(t, f.reads, 2)
	collect_fixture_id(t, payload, "posts", 0, "43")
	collect_fixture_id(t, payload, "posts", 1, "42")
	collect_fixture_id(t, payload, "returnedIds", 0, "42")
	collect_fixture_id(t, payload, "returnedIds", 1, "43")
	collect_fixture_id(t, payload, "pendingIds", 0, "44")
	collect_fixture_id(t, payload, "deferredIds", 0, "45")
	posts, _ := member_kind(payload, "posts", .Array)
	if !testing.expect_value(t, len(posts.items), 2) {return}
	testing.expect_value(t, collect_str(posts.items[1], "createdAt"), "2026-01-02T00:00:00Z")
	testing.expect_value(t, collect_str(posts.items[1], "_account_id"), "9")
	testing.expect_value(t, collect_str(posts.items[1], "_fetched_at"), "2026-01-08T00:00:00Z")
	failures, _ := member_kind(payload, "failures", .Array)
	testing.expect_value(t, len(failures.items), 0)

	bad_rows := COLLECT_PROVIDER_BAD_ROWS
	for i in 0..=len(bad_rows)+1 {
		bad := `{"id":"43","text":"end exclusive","created_at":"2026-01-03T00:00:00Z"}`
		if i < len(bad_rows) {bad = bad_rows[i]}
		fail_alloc := i == len(bad_rows)+1
		if fail_alloc {bad = `{"id":"43","text":"valid","created_at":"2026-01-02T12:01:00Z"}`}
		body, err := strings.concatenate({`{"data":[{"id":"42","text":"discard","created_at":"2026-01-02T12:00:00Z"},`,
			bad, `],"includes":{"users":[{"id":"2","username":"b"}]},"errors":[{}]}`}, a)
		if !testing.expect(t, err == nil) {return}
		collect_fixture_reset(&f, {{payload = body, category = .Unsent if fail_alloc else .Complete}})
		payload, outcome = collect_fixture_run(&f, raw, COLLECT_LOOKUP_ARGS, a, collect_provider_fixture_read)
		testing.expect_value(t, outcome.category, soc.Category.Complete)
		testing.expect_value(t, f.reads, 2)
		posts, _ = member_kind(payload, "posts", .Array)
		returned, _ := member_kind(payload, "returnedIds", .Array)
		pending, _ := member_kind(payload, "pendingIds", .Array)
		testing.expect_value(t, len(posts.items), 0)
		testing.expect_value(t, len(returned.items), 0)
		if testing.expect_value(t, len(pending.items), 4) {
			for id, j in ([?]string{"42", "43", "44", "45"}) {
				testing.expect_value(t, pending.items[j].text, id)
			}
		}
		collect_provider_expect_failure(t, payload, "lookup-unavailable")
	}
}

@(test)
x_collect_provider_staging_preserves_reader_rows_and_usage_on_failure :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now :: "2026-01-02T12:00:00.000Z"
	body :: `{"data":[{"id":"42","created_at":"` + now + `","author_id":"1","nested":{"created_at":"nested"}},
		{"id":"43","created_at":"` + now + `"}],"includes":{"users":[{"id":"1","username":"a"}]},
		"meta":{"result_count":2,"next_token":"next"}}`
	cmd := collection_read_command({}, {kind = .search_posts, query = "from:a", page_size = 25})
	report, status := reader_decode_report(&cmd.operands, "9", body, a)
	if !testing.expect_value(t, status, soc.Category.Complete) {return}
	report.usage = {1, 321}
	for fail_at in ([?]int{0, 3, 4, 5, 6, 7}) {
		fault := Collect_Group_Allocator{backing = a, fail_at = fail_at}
		out, category := collection_read_report(.search_posts, &report, status, {collect_group_test_allocate, &fault}, {true, true})
		testing.expect_value(t, out.attempts, u32(1))
		testing.expect_value(t, out.usage_observation, "321")
		reader_post := report.rows[0]
		testing.expect_value(t, collect_str(reader_post, "created_at"), now)
		_, renamed := soc.json_member(reader_post, "createdAt")
		_, joined := soc.json_member(reader_post, "author")
		testing.expect(t, !renamed && !joined)
		if fail_at != 0 {
			testing.expect_value(t, category, soc.Category.Unsent)
			testing.expect(t, out.posts == nil && out.next_token == "" && out.author_delta == "")
			continue
		}
		testing.expect_value(t, category, soc.Category.Complete)
		testing.expect_value(t, out.next_token, "next")
		testing.expect_value(t, out.author_delta, `[{"id":"1","username":"a"}]`)
		if !testing.expect_value(t, len(out.posts), 2) {return}
		post := out.posts[0]
		testing.expect(t, raw_data(out.posts) != raw_data(report.rows) &&
			raw_data(post.keys) != raw_data(reader_post.keys) && raw_data(post.items) != raw_data(reader_post.items))
		testing.expect_value(t, collect_str(post, "createdAt"), now)
		nested, _ := member_kind(post, "nested", .Object)
		testing.expect_value(t, collect_str(nested, "created_at"), "nested")
	}
	ambiguous, decoded := reader_decode_report(&cmd.operands, "9",
		`{"data":[{"id":"42","created_at":"2026-01-02T12:00:00Z","author_id":"1"}],
		 "includes":{"users":[{"id":"1","username":"a"},{"id":"1","username":"b"}]},"meta":{"next_token":"next"}}`, a)
	if !testing.expect_value(t, decoded, soc.Category.Complete) {return}
	ambiguous.usage = report.usage
	out, category := collection_read_report(.search_posts, &ambiguous, decoded, a, {true, true})
	testing.expect_value(t, category, soc.Category.Partial)
	testing.expect_value(t, out.attempts, u32(1))
	testing.expect_value(t, out.usage_observation, "321")
	testing.expect(t, out.posts == nil && out.next_token == "" && out.author_delta == "")
}

@(test)
x_collect_provider_sample_counts_only_admitted_rows :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	now, _ := tr.parse_rfc3339("2026-01-08T00:00:00Z")
	f := Collect_Fixture{t = t, now = now, subject = "9", handle = "Owner", allowed = true}
	begin :: "2026-01-02T00:00:00Z"
	end :: "2026-01-03T00:00:00Z"
	raw := collect_author_fixture_input(begin, end, {kind = .Object}, `,"authorSampling":{"a":1,"b":0}`, a)
	valid :: `{"id":"42","text":"sample","created_at":"2026-01-02T12:00:00Z","author_id":"1"}`
	for bad in ([?]bool{false, true}) {
		body, err := strings.concatenate({`{"data":[`, valid,
			`,{"id":"43","text":"invalid second row"}` if bad else "",
			`],"includes":{"users":[{"id":"1","username":"a"}]},"meta":{"next_token":"more"}}`}, a)
		if !testing.expect(t, err == nil) {return}
		collect_fixture_reset(&f, {{payload = body, query = "from:a", start = begin, end = end}})
		payload, outcome := collect_fixture_run(&f, raw, COLLECT_AUTHOR_ARGS, a, collect_provider_fixture_read)
		testing.expect_value(t, outcome.category, soc.Category.Complete)
		testing.expect_value(t, f.reads, 2)
		sampling, _ := member_kind(payload, "sampling", .Object)
		handles, _ := member_kind(sampling, "handles", .Array)
		if !testing.expect_value(t, len(handles.items), 2) {return}
		author := handles.items[0]
		testing.expect_value(t, collect_str(author, "handle"), "a")
		count, _ := member_kind(author, "fetchedCount", .Number)
		testing.expect_value(t, count.text, "0" if bad else "1")
		truncated, found := member_kind(author, "truncated", .Bool)
		testing.expect(t, found && truncated.flag == !bad)
		posts, _ := member_kind(payload, "posts", .Array)
		testing.expect_value(t, len(posts.items), 0 if bad else 1)
		if bad {collect_provider_expect_failure(t, payload, "page-unavailable")}
	}
}
