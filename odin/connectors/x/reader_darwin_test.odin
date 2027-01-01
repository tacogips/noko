#+test
package x

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import store "../intentstore"
import soc "../soceffects"
import "spec"

@(test)
x_reader_query_and_sdk_inputs :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	o, ok := lower_read(`query Fixture { result: searchPosts(query:"a b", nextToken:"a+/=") {
		rows: posts { id author { handle: username } }
		pageInfo { nextToken }
	} }`, a)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, o.projection.root_alias, "result")
	testing.expect_value(t, o.projection.fields[3].alias, "handle")
	wire, built := reader_build_wire(o, spec.ORIGIN, a)
	testing.expect(t, built)
	testing.expect_value(t, wire.target, "/2/tweets/search/recent?query=a%20b&max_results=10&next_token=a%2B%2F%3D&tweet.fields=id%2Cauthor_id&expansions=author_id&user.fields=id%2Cusername%2Cname")
	testing.expect_value(t, wire.limits.body, u64(8*1024*1024))
	testing.expect_value(t, wire.limits.error_body, u64(16*1024))

	for invalid in ([?]string{
		`mutation { accountMe { id } }`,
		`query Q($x: String) { searchPosts(query:$x) { posts { id } } }`,
		`{ accountMe { id } posts(ids:["42"]) { posts { id } } }`,
		`{ a: accountMe { name: id name } }`,
		`{ posts(ids:["42","42"]) { posts { id } } }`,
		`{ posts(ids:["42"]) { posts { quote { quote { quote { id } } } } } }`,
		`{ list { id } }`,
	}) {
		if _, passed := lower_read(invalid, a); passed {testing.expect(t, false, invalid)}
	}
	for invalid in ([?]string{
		`{"version":1,"operation":"accountMe"}`,
		`{"operation":"posts","arguments":{"ids":["42"]},"selection":["posts","posts.id"]}`,
		`{"operation":"posts","arguments":{"ids":["42"]},"selection":["posts.id","posts"]}`,
		`{"operation":"accountMe","selection":["id","id"]}`,
		`{"operation":"accountMe","select":{"id":true},"selection":["id"]}`,
		`{"operation":"accountMe","queryTemplate":"{accountMe{id}}"}`,
		`{"operation":"accountMe","nowVariables":{}}`,
		`{"operation":"accountMe","op\u0065ration":"accountMe"}`,
	}) {
		if _, _, passed := lower_sdk_read(invalid, a); passed {testing.expect(t, false, invalid)}
	}
	for structured in ([?]string{
		`{"version":"1","operation":"accountMe","select":{"id":true,"username":true}}`,
		`{"operation":"accountMe","selection":["id","username"]}`,
		`{"queryTemplate":"{ accountMe { id username } }"}`,
	}) {
		input, mode, decoded := lower_sdk_read(structured, a)
		if !testing.expect(t, decoded) {return}
		testing.expect_value(t, mode, Reader_Failure_Mode.Fail)
		testing.expect_value(t, len(input.projection.fields), 2)
		testing.expect_value(t, input.projection.fields[1].field, "username")
	}
	read, admitted := reader_parse({"sdk-query", "--account", "xr", "--grant", "account_me", "--timeout-ms", "600000", "--retry", "0"},
		transmute([]u8)string(`{"operation":"accountMe","providerFailure":"output"}`), a)
	testing.expect(t, admitted)
	testing.expect_value(t, read.command.operands.timeout_ms, u32(30000))
	testing.expect_value(t, read.failure_mode, Reader_Failure_Mode.Output)
	_, wrong := reader_parse({"graphql", "query", "{accountMe{id}}", "--account", "xr", "--grant", "posts"}, nil, a)
	testing.expect(t, !wrong)
}

@(test)
x_reader_checked_projection_and_partial_lookup :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	o, ok := lower_read(`{ lookup: posts(ids:["42","43"]) {
		posts { id metrics { likeCount replyCount }
			author { username } quote { id } mediaAvailability { mediaKey status } }
		lookupAvailability { postId status }
		pageInfo { resultCount }
	} }`, a)
	if !testing.expect(t, ok) {return}
	r, category := reader_decode_report(&o, "9", `{
		"data":[{"id":"42","author_id":"9","public_metrics":{"like_count":0},
			"attachments":{"media_keys":["m1"]},"referenced_tweets":[{"id":"44","type":"quoted"}]}],
		"includes":{"users":[{"id":"9","username":"fixture","hidden":"private"}],
			"tweets":[{"id":"44","text":"unselected"}]},
		"errors":[{"resource_id":"43","type":"https://api.x.com/2/problems/resource-not-found"}]
	}`, a)
	testing.expect_value(t, category, soc.Category.Partial)
	out := buffer_start(4096, a)
	includes := Reader_Includes{raw = r.includes}
	if !testing.expect(t, reader_project_tree(&out, &o, r.data, r.meta, r.rows, r.errors, &includes, len(r.rows))) {return}
	testing.expect_value(t, buffer_text(&out), `{"data":{"lookup":{"posts":[{"id":"42","metrics":{"likeCount":0,"replyCount":null},"author":{"username":"fixture"},"quote":{"id":"44"},"mediaAvailability":[{"mediaKey":"m1","status":"unavailable"}]}],"lookupAvailability":[{"postId":"42","status":"available"},{"postId":"43","status":"missing"}],"pageInfo":{"resultCount":1}}}}`)
	unmatched, refused := reader_decode_report(&o, "9", `{"data":[{"id":"99"}]}`, a)
	testing.expect_value(t, refused, soc.Category.Partial)
	testing.expect(t, unmatched.rows == nil && !unmatched.partial)
}

@(test)
x_reader_stream_reconnect_streaks :: proc(t: ^testing.T) {
	state: Reader_Stream_Retry
	if _, again := reader_stream_retry(&state, .Unopened); again {testing.expect(t, false, "initial failure retried")}
	delay, again := reader_stream_retry(&state, .Ended)
	testing.expect(t, again)
	testing.expect_value(t, delay, time.Second)
	for n in 1 ..= 4 {
		next, retry := reader_stream_retry(&state, .Unopened)
		testing.expect(t, retry)
		testing.expect_value(t, next, time.Duration(1 << u32(n))*time.Second)
	}
	_, stopped := reader_stream_retry(&state, .Unopened)
	testing.expect(t, !stopped)
	// Successful headers followed by EOF reset the streak even with zero frames.
	state.failures = 4
	next, retry := reader_stream_retry(&state, .Dropped)
	testing.expect(t, retry)
	testing.expect_value(t, next, time.Second)
	testing.expect_value(t, state.failures, 0)
	for terminal in ([?]soc.Frame_Status{.Invalid, .Refused, .Cancelled, .Exhausted}) {
		_, retry_terminal := reader_stream_retry(&state, terminal)
		testing.expect(t, !retry_terminal)
	}
}

@(private = "file")
Reader_Test_Gate :: struct {
	enabled: bool,
	owner: soc.Digest,
	dir: posix.FD,
}

@(private = "file")
reader_test_gate :: proc(user: rawptr, cap: Local_Capability, owner: soc.Digest,
                         root: File_Root, leaf: string, bytes: u64) -> bool {
	g := cast(^Reader_Test_Gate)user
	if !g.enabled || g.owner != owner || g.dir != root.root || cap.root != root.path {return false}
	file, ok := cap.target.(State_File)
	if !ok || file.path != leaf {return false}
	limit := max(cap.limits.request_bytes, cap.limits.response_bytes)
	return bytes <= limit
}

@(private = "file")
reader_test_directory :: proc(t: ^testing.T, path: ^[posix.PATH_MAX+1]u8) -> posix.FD {
	parent := posix.realpath(".raven", raw_data(path[:]))
	if parent == nil {testing.fail_now(t, "fixture root missing")}
	n := len(string(parent))
	n += copy(path[n:], "/xreader.XXXXXX")
	path[n] = 0
	if posix.mkdtemp(raw_data(path[:])) == nil {testing.fail_now(t, "fixture directory")}
	dir := posix.open(cstring(raw_data(path[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {testing.fail_now(t, "open fixture directory")}
	return dir
}

@(private = "file")
reader_test_access :: proc(g: ^Reader_Test_Gate, leaf: string, kind: Reader_Cache_Kind) -> Reader_Cache_Access {
	_, _, read, write := reader_cache_parameters(kind)
	r := Local_Capability{right = spec.secondary_right(read), account = "xr", root = "fixture",
		target = State_File{leaf}, limits = {response_bytes = 16*1024*1024}, max_files = 1, generation = {0 = 1}}
	w := r
	w.right = spec.secondary_right(write)
	w.limits = {request_bytes = 16*1024*1024}
	return {file = {root = {path = "fixture", root = g.dir}, leaf = leaf, owner = g.owner},
		read = r, write = w, kind = kind, scope = "scope", gate = {g, reader_test_gate}}
}

@(test)
x_reader_cache_real_storage_and_stale_commit :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	path: [posix.PATH_MAX+1]u8
	dir := reader_test_directory(t, &path)
	defer testing.expect(t, posix.rmdir(cstring(&path[0])) == .OK)
	defer testing.expect(t, posix.close(dir) == .OK)
	defer {
		for leaf in ([?]cstring{"authors", "usage", ".x-cache-lock-authors", ".x-cache-lock-usage"}) {
			e := posix.unlinkat(dir, leaf, {})
			testing.expect(t, e == .OK || posix.errno() == .ENOENT)
		}
	}
	g := Reader_Test_Gate{true, {0 = 8}, dir}
	author := reader_test_access(&g, "authors", .Author)
	usage := reader_test_access(&g, "usage", .Usage)
	now: i64 = 4_000_000
	prior_a, opened_a := reader_cache_open(author, now, a)
	prior_u, opened_u := reader_cache_open(usage, now, a)
	testing.expect_value(t, opened_a, soc.Category.Complete)
	testing.expect_value(t, opened_u, soc.Category.Complete)
	rows, parsed := soc.decode_json(`[{"id":"9","username":"reader","hidden":"must not persist"},
		{"id":"11","username":"other"}]`, soc.json_bounds(4096), a)
	if !testing.expect_value(t, parsed, soc.JSON_Result.Valid) {return}
	reports := [?]Read_Report{
		{author_delta = rows.items[:1], usage = {1, 80}},
		{author_delta = rows.items[1:], usage = {1, 0}, provider_failure = true},
	}
	committed := commit_cache(&author, &usage, prior_a, prior_u, reports[:], {0}, now, a)
	testing.expect_value(t, committed, Reader_Cache_Commit{.Complete, .Complete})
	opened, status := reader_cache_open(author, now, a)
	if !testing.expect_value(t, status, soc.Category.Complete) ||
	   !testing.expect_value(t, len(opened.rows), 1) {return}
	user, _ := soc.json_member(opened.rows[0], "author")
	id, _ := soc.json_member(user, "id")
	_, has_hidden := soc.json_member(user, "hidden")
	testing.expect_value(t, id.text, "9")
	testing.expect(t, !has_hidden)
	record, u_status := reader_cache_open(usage, now, a)
	testing.expect_value(t, u_status, soc.Category.Complete)
	testing.expect_value(t, len(record.rows), 2)
	stale := commit_cache(&author, &usage, prior_a, prior_u, reports[:], {0}, now, a)
	testing.expect_value(t, stale, Reader_Cache_Commit{.Denied, .Denied})
	author.probe.at = proc(_: rawptr, step: Reader_Replace_Fault) -> bool {return step != .Before_Replace}
	cut := commit_cache(&author, &usage, opened, record, reports[:1], {0}, now+1, a)
	testing.expect_value(t, cut, Reader_Cache_Commit{.Unsent, .Complete})
	still, again := reader_cache_open(author, now+1, a)
	testing.expect_value(t, again, soc.Category.Complete)
	testing.expect_value(t, still.version, opened.version)
	author.probe.at = proc(_: rawptr, step: Reader_Replace_Fault) -> bool {return step != .After_Replace}
	uncertain := commit_cache(&author, nil, still, {}, reports[:1], {0}, now+2, a)
	testing.expect_value(t, uncertain.author, soc.Category.Unknown)
	current, fresh := reader_cache_open(author, now+2, a)
	testing.expect_value(t, fresh, soc.Category.Complete)
	testing.expect(t, current.version != still.version)
	blocked := commit_cache(&author, nil, still, {}, reports[:1], {0}, now+2, a)
	testing.expect_value(t, blocked.author, soc.Category.Denied)
	other := author
	other.scope = "foreign"
	_, bad_scope := reader_cache_open(other, now, a)
	testing.expect_value(t, bad_scope, soc.Category.Denied)
	g.enabled = false
	_, revoked := reader_cache_open(author, now, a)
	testing.expect_value(t, revoked, soc.Category.Denied)
}

@(test)
x_reader_private_memory_and_saved_fence :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	path: [posix.PATH_MAX+1]u8
	dir := reader_test_directory(t, &path)
	defer testing.expect(t, posix.rmdir(cstring(&path[0])) == .OK)
	defer testing.expect(t, posix.close(dir) == .OK)
	defer {
		for leaf in ([?]cstring{"memory", "x-stream-0100000000000000000000000000000000000000000000000000000000000000"}) {
			e := posix.unlinkat(dir, leaf, {})
			testing.expect(t, e == .OK || posix.errno() == .ENOENT)
		}
	}
	g := Reader_Test_Gate{true, {0 = 9}, dir}
	raw := `[{"id":"42","note":"synthetic"}]`
	written := store.create_once(dir, "memory", transmute([]u8)raw)
	if !testing.expect_value(t, written, store.Publication.Durable) {return}
	file := Reader_Local_File{{"fixture", dir}, "memory", g.owner}
	cap := Local_Capability{right = spec.secondary_right(.Memory_Read), account = "xr", root = "fixture",
		target = State_File{"memory"}, limits = {response_bytes = 80000}, max_files = 1, generation = {0 = 1}}
	result, status := reader_memory({file}, {cap}, {&g, reader_test_gate}, a)
	testing.expect_value(t, status, soc.Category.Complete)
	testing.expect_value(t, len(result.rows), 1)
	testing.expect_value(t, result.bytes, len(raw))
	cap.target = State_File{"another"}
	_, refused := reader_memory({file}, {cap}, {&g, reader_test_gate}, a)
	testing.expect_value(t, refused, soc.Category.Denied)
	testing.expect(t, reader_stream_fence(dir, {0 = 1}))
	testing.expect(t, !reader_stream_fence(dir, {0 = 1}))
}

@(test)
x_reader_denies_unbound_execution_and_stream_flags :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	q, ok := reader_parse({"graphql", "query", "{ accountMe { id } }", "--account", "xr", "--grant", "account_me"}, nil, a)
	if !testing.expect(t, ok) {return}
	output: [512]u8
	code, outcome := reader_execute(nil, q.command, .Output, output[:], a)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, outcome.category, soc.Category.Denied)
	testing.expect_value(t, outcome.written, 0)
	s, parsed := reader_parse({"stream", "sample", "--account", "xr", "--grant", "stream.sample",
		"--max-events", "1000", "--duration", "86400s"}, nil, a)
	if !testing.expect(t, parsed) {return}
	testing.expect_value(t, stream_duration(s.command), u32(86400))
	_, invalid := reader_parse({"stream", "sample", "--account", "xr", "--grant", "stream.sample",
		"--max-events", "1001"}, nil, a)
	testing.expect(t, !invalid)
	testing.expect(t, strings.contains(READER_HELP, "sdk-query"))
}

@(private = "file")
Reader_Test_Allocator :: struct {backing: mem.Allocator, calls, fail_at: int}

@(private = "file")
reader_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                              old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	fault := cast(^Reader_Test_Allocator)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fault.calls += 1
		if fault.calls == fault.fail_at {return nil, .Out_Of_Memory}
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
x_reader_empty_result_on_lowering_allocation_failure :: proc(t: ^testing.T) {
	source := "{ posts(ids:[\"42\",\"43\"]) { posts { id } } }"
	allocations := 0
	for at := 0; at <= allocations; at += 1 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		fault := Reader_Test_Allocator{backing = mem.dynamic_arena_allocator(&arena), fail_at = at}
		o, valid := lower_read(source, {reader_test_allocate, &fault})
		if at == 0 {
			if !testing.expect(t, valid) {return}
			allocations = fault.calls
		} else {
			testing.expect(t, !valid && o.id == .Invalid && o.projection.fields == nil)
		}
	}
}
