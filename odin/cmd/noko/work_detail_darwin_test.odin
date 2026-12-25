#+test
#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import rs "../../runtimesession"
import wb "../../workboard"
import wd "../../workdetail"
import wv "../../workview"
import gql "../../../vendor/odin-graphql/graphql"

DT_ROOT_SENTINEL :: "/CANARY-DETAIL-ROOT/store"
DT_BODY_SENTINEL :: "CANARY-COMMENT-BODY"

// Synthetic store read. It counts calls at the resolver boundary, records the
// typed arguments and launch operands the host passed, and projects a synthetic
// view with the production consumers, so the response shape is the real one.
Fake_Detail_Read :: struct {
	calls:      int,
	args_seen:  Detail_Args,
	task_seen:  wb.Task_ID,
	topic_seen: wb.Topic_ID,
	ok:         bool,
	size:       int, // comments for show, rows for lanes
	version:    u64,
	sibling_row: bool, // inject a sibling row
}

dt_topic :: proc() -> wb.Topic_ID {
	topic, _ := wb.topic_make("topic:ops")
	return topic
}

dt_other_topic :: proc() -> wb.Topic_ID {
	topic, _ := wb.topic_make("topic:other")
	return topic
}

@(private = "file")
dt_row :: proc(id: u64, kind: wb.Kind, status: wb.Status, topic: wb.Topic_ID) -> wb.Row {
	return wb.Row{id = wb.Task_ID(id), topic = topic, kind = kind, status = status, revision = id + 10, depth = int(id % 3), position = id + 100, title = "synthetic title"}
}

@(private = "file")
dt_show_view :: proc(task: wb.Task_ID, topic: wb.Topic_ID, comments: int, version: u64) -> wv.View {
	list := make([]wb.Comment, comments, context.temp_allocator)
	for i in 0 ..< comments {
		list[i] = wb.Comment{id = wb.Comment_ID(i + 1), task = task, body = DT_BODY_SENTINEL}
	}
	places := make([]wv.Placement, 2, context.temp_allocator)
	places[0] = wv.Placement{parent = 0, position = 7, primary = true}
	places[1] = wv.Placement{parent = 3, position = 9, primary = false}
	return wv.View{kind = .Detail, status = .Ok, version = version, detail = wv.Detail{row = dt_row(u64(task), .Task, .Todo, topic), placements = places, comments = list}}
}

@(private = "file")
dt_lanes_view :: proc(rows: int, topic: wb.Topic_ID, version: u64) -> wv.View {
	list := make([]wb.Row, rows, context.temp_allocator)
	view := wv.View{kind = .Lanes, status = .Ok, version = version}
	for i in 0 ..< rows {
		status := wb.Status(i % wb.LANE_COUNT)
		list[i] = dt_row(u64(i + 2), .Task, status, topic)
		view.counts[status] += 1
	}
	view.rows = list
	view.items = rows
	return view
}

fake_detail_read :: proc(ctx: rawptr, server: ^Detail_Server, args: Detail_Args, arena: mem.Allocator) -> (gql.Value, bool) {
	fake := cast(^Fake_Detail_Read)ctx
	fake.calls += 1
	fake.args_seen, fake.task_seen, fake.topic_seen = args, server.task, server.topic
	if !fake.ok { return {}, false }
	copy_to := Detail_Copy{arena = arena, profile = server.profile, topic = server.topic, task = server.task, args = args}
	topic := dt_other_topic() if fake.sibling_row else server.topic
	switch server.profile {
	case .Show:
		view := dt_show_view(server.task, topic, fake.size, fake.version)
		if !detail_copy_show(&copy_to, &view, fake.version) { return {}, false }
	case .Lanes:
		view := dt_lanes_view(fake.size, topic, fake.version)
		if !detail_copy_lanes(&copy_to, &view, fake.version) { return {}, false }
	}
	return copy_to.out, true
}

@(private = "file")
dt_server :: proc(t: ^testing.T, server: ^Detail_Server, fake: ^Fake_Detail_Read, profile: wd.Profile) {
	task := wb.Task_ID(5) if profile == .Show else wb.Task_ID(0)
	testing.expect(t, detail_server_init(server, profile, DT_ROOT_SENTINEL, dt_topic(), task, fake_detail_read, fake))
	testing.expect(t, detail_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
}

@(private = "file")
dt_body :: proc(document: string, variables := "") -> []byte {
	text: string
	if len(variables) > 0 {
		text = strings.concatenate({`{"query":"`, document, `","variables":`, variables, `}`}, context.temp_allocator)
	} else {
		text = strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	}
	return transmute([]byte)text
}

@(private = "file")
dt_run :: proc(server: ^Detail_Server, body: []byte, principal: rawptr = nil) -> (text: string, outcome: gql.Outcome) {
	who := principal if principal != nil else detail_principal(server)
	response, err := detail_server_execute_proc(rawptr(server), who, body, work_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

DT_SHOW :: `{ workShow(offset: 0, limit: 2) { storeVersion totalComments truncated row { id kind title status revision position depth } placements { parent position primary } comments { id body } } }`
DT_LANES :: `{ workLanes(offset: 0, limit: 6) { storeVersion totalRows truncated counts { status count } rows { id kind title status revision position depth } } }`

@(test)
detail_parse_accepts_only_the_two_exact_forms :: proc(t: ^testing.T) {
	opts, help, ok := work_detail_parse([]string{"--profile", "show", "--store", "/private/board", "--topic", "topic:ops", "--task", "5", "--once"})
	testing.expect(t, ok && !help && opts.profile == .Show && opts.task == 5 && opts.topic == dt_topic())
	testing.expect_value(t, opts.root, "/private/board")
	opts, help, ok = work_detail_parse([]string{"--profile", "lanes", "--store", "/private/board", "--topic", "topic:ops", "--once"})
	testing.expect(t, ok && !help && opts.profile == .Lanes && opts.task == 0)
	for name in ([]string{"show", "lanes"}) {
		_, help, ok = work_detail_parse([]string{"--profile", name, "--help"})
		testing.expect(t, ok && help)
	}
	invalid := [?][]string {
		{}, {"--profile"}, {"--profile", "show"}, {"--profile", "list", "--help"}, {"--profile", "Show", "--help"},
		{"--profile", "show", "--help", "--once"},
		{"--profile", "show", "--store", "/r", "--topic", "topic:ops", "--once"},
		{"--profile", "show", "--store", "/r", "--topic", "topic:ops", "--task", "0", "--once"},
		{"--profile", "show", "--store", "/r", "--topic", "topic:ops", "--task", "05", "--once"},
		{"--profile", "show", "--store", "/r", "--topic", "topic:ops", "--task", "-1", "--once"},
		{"--profile", "show", "--store", "/r", "--topic", "topic:ops", "--task", "18446744073709551616", "--once"},
		{"--profile", "show", "--store", "/r", "--task", "5", "--topic", "topic:ops", "--once"},
		{"--profile", "show", "--store", "/r", "--topic", "topic:ops", "--task", "5", "--once", "--once"},
		{"--profile", "show", "--store", "/r", "--topic", "topic:ops", "--task", "5", "--once", "--write"},
		{"--profile", "show", "--profile", "lanes", "--store", "/r", "--topic", "topic:ops", "--once"},
		{"--profile", "lanes", "--store", "/r", "--topic", "topic:ops", "--task", "5", "--once"},
		{"--profile", "lanes", "--store", "/r", "--topic", "topic:ops", "--once", "--json"},
		{"--profile", "lanes", "--store", "/r", "--topic", "topic:ops", "--store", "/s"},
		{"--profile", "lanes", "--store", "/r", "--topic", "ops", "--once"},
		{"--profile", "lanes", "--store", "relative", "--topic", "topic:ops", "--once"},
		{"--profile", "lanes", "--store", "/r/../s", "--topic", "topic:ops", "--once"},
		{"--profile", "lanes", "--topic", "topic:ops", "--store", "/r", "--once"},
		{"--store", "/r", "--topic", "topic:ops", "--once"},
	}
	for form in invalid {
		_, _, valid := work_detail_parse(form)
		testing.expectf(t, !valid, "%v parsed", form)
	}
	// The original list parser keeps rejecting profile forms.
	_, _, list_ok := work_serve_parse([]string{"--profile", "lanes", "--store", "/r", "--topic", "topic:ops", "--once"})
	testing.expect(t, !list_ok)
	testing.expect(t, work_detail_selected([]string{"--profile", "x"}) && !work_detail_selected([]string{"--store", "/r"}) && !work_detail_selected({}))
}

@(test)
detail_help_names_the_profile_and_stays_offline :: proc(t: ^testing.T) {
	testing.expect(t, strings.has_prefix(WORK_SHOW_HELP, WORK_SHOW_USAGE) && strings.has_prefix(WORK_LANES_HELP, WORK_LANES_USAGE))
	testing.expect(t, strings.contains(WORK_SHOW_HELP, "workShow(") && !strings.contains(WORK_SHOW_HELP, "workLanes"))
	testing.expect(t, strings.contains(WORK_LANES_HELP, "workLanes(") && !strings.contains(WORK_LANES_HELP, "workShow"))
	testing.expect_value(t, work_detail_usage([]string{"--profile", "lanes", "--bad"}), WORK_LANES_USAGE)
	testing.expect_value(t, work_detail_usage([]string{"--profile", "show", "--bad"}), WORK_SHOW_USAGE)
	testing.expect(t, WORK_SHOW_USAGE != WORK_SERVE_USAGE && WORK_LANES_USAGE != WORK_SERVE_USAGE)
}

@(test)
show_reads_once_with_the_launch_operands :: proc(t: ^testing.T) {
	fake := Fake_Detail_Read{ok = true, size = 5, version = 41}
	server: Detail_Server
	dt_server(t, &server, &fake, .Show)
	text, outcome := dt_run(&server, dt_body(DT_SHOW))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"storeVersion":"41"`) && strings.contains(text, `"totalComments":5`) && strings.contains(text, `"truncated":true`), text)
	testing.expect(t, strings.contains(text, `"id":"5"`) && strings.contains(text, `"kind":"task"`) && strings.contains(text, `"status":"todo"`), text)
	testing.expect(t, strings.contains(text, `"parent":"0"`) && strings.contains(text, `"primary":true`) && strings.contains(text, `"parent":"3"`), text)
	testing.expect_value(t, strings.count(text, DT_BODY_SENTINEL), 2)
	testing.expect(t, !strings.contains(text, "errors"), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.task_seen, wb.Task_ID(5))
	testing.expect_value(t, fake.topic_seen, dt_topic())
	testing.expect_value(t, fake.args_seen.limit, i64(2))
	testing.expect(t, !fake.args_seen.guard.present)
	testing.expect_value(t, server.reads, 1)
}

@(test)
lanes_reads_once_and_counts_every_status :: proc(t: ^testing.T) {
	fake := Fake_Detail_Read{ok = true, size = 13, version = 9}
	server: Detail_Server
	dt_server(t, &server, &fake, .Lanes)
	text, outcome := dt_run(&server, dt_body(DT_LANES))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"totalRows":13`) && strings.contains(text, `"truncated":true`) && strings.contains(text, `"storeVersion":"9"`), text)
	for status in wb.Status {
		testing.expectf(t, strings.contains(text, wb.status_names[status]), "%v missing from counts", status)
	}
	testing.expect_value(t, strings.count(text, `"count":`), wb.LANE_COUNT)
	testing.expect_value(t, strings.count(text, `"title":`), 6)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
continuation_pages_follow_the_guard_and_reassemble :: proc(t: ^testing.T) {
	// A positive offset with the version continues. Without it nothing is read.
	fake := Fake_Detail_Read{ok = true, size = 14, version = 77}
	server: Detail_Server
	dt_server(t, &server, &fake, .Lanes)
	next := `{ workLanes(offset: 12, limit: 6, version: \"77\") { totalRows truncated rows { id } } }`
	text, outcome := dt_run(&server, dt_body(next))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"totalRows":14`) && strings.contains(text, `"truncated":false`), text)
	testing.expect_value(t, strings.count(text, `"id":`), 2)
	testing.expect(t, fake.args_seen.guard.present && fake.args_seen.guard.version == 77 && fake.args_seen.offset == 12)

	// A stale guard reaches the consumer and fails it as a resolver error.
	stale_fake := Fake_Detail_Read{ok = true, size = 14, version = 78}
	stale: Detail_Server
	dt_server(t, &stale, &stale_fake, .Lanes)
	text, outcome = dt_run(&stale, dt_body(next))
	testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
	testing.expect_value(t, stale_fake.calls, 1)
	testing.expect(t, outcome != gql.Outcome.Data)

	// A page past the end is empty and succeeds.
	past_fake := Fake_Detail_Read{ok = true, size = 3, version = 5}
	past: Detail_Server
	dt_server(t, &past, &past_fake, .Lanes)
	text, outcome = dt_run(&past, dt_body(`{ workLanes(offset: 100, limit: 6, version: \"5\") { totalRows truncated rows { id } } }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"rows":[]`) && strings.contains(text, `"truncated":false`) && strings.contains(text, `"totalRows":3`), text)
}

@(test)
variables_and_aliases_and_fragments_are_engine_checked :: proc(t: ^testing.T) {
	fake := Fake_Detail_Read{ok = true, size = 4, version = 3}
	server: Detail_Server
	dt_server(t, &server, &fake, .Show)
	document := `query Q($o: Int!, $l: Int!, $v: String) { shown: workShow(offset: $o, limit: $l, version: $v) { ...F row { ident: id } } } fragment F on WorkShow { totalComments }`
	text, outcome := dt_run(&server, dt_body(document, `{"o":2,"l":2,"v":"3"}`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"shown"`) && strings.contains(text, `"ident":"5"`) && strings.contains(text, `"totalComments":4`), text)
	testing.expect(t, !strings.contains(text, "storeVersion") && !strings.contains(text, DT_BODY_SENTINEL), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.args_seen.offset, i64(2))
}

@(test)
denied_requests_perform_no_read :: proc(t: ^testing.T) {
	bodies := [?]string {
		`{ workLanes(offset: 0, limit: 6) { totalRows } }`, // another profile's root
		`{ workList { totalRows } }`,
		`{ workShow(offset: 0, limit: 7) { totalComments } }`,
		`{ workShow(offset: 0, limit: 0) { totalComments } }`,
		`{ workShow(offset: -1, limit: 2) { totalComments } }`,
		`{ workShow(offset: 1, limit: 2) { totalComments } }`,
		`{ workShow(limit: 2) { totalComments } }`,
		`{ workShow(offset: 0) { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, version: null) { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, version: \"01\") { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, version: \"-1\") { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, version: \"18446744073709551616\") { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, version: 3) { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, task: 9) { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, topic: \"topic:other\") { totalComments } }`,
		`{ workShow(offset: 0, limit: 2, store: \"/x\") { totalComments } }`,
		`{ workShow(offset: 0, limit: 2) { totalComments } workShow(offset: 0, limit: 2) { truncated } }`,
		`{ a: workShow(offset: 0, limit: 2) { totalComments } b: workShow(offset: 0, limit: 2) { truncated } }`,
		`{ workShow(offset: 0, limit: 2) { totalComments } workLanes(offset: 0, limit: 2) { totalRows } }`,
		`{ workShow(offset: 0, limit: 2) { ...M } } fragment M on WorkShow { totalComments related }`,
		`{ workShow(offset: 0, limit: 2) { row { ancestors } } }`,
		`{ workShow(offset: 0, limit: 2) { links { id } } }`,
		`{ workShow(offset: 0, limit: 2) { comments { reply promoted } } }`,
		`mutation { workShow(offset: 0, limit: 2) { totalComments } }`,
		`{ workShow(offset: 0, limit: 2 { totalComments } }`,
		``,
	}
	for document in bodies {
		fake := Fake_Detail_Read{ok = true, size = 3, version = 1}
		server: Detail_Server
		dt_server(t, &server, &fake, .Show)
		text, _ := dt_run(&server, dt_body(document))
		testing.expectf(t, fake.calls == 0, "%s read", document)
		testing.expectf(t, !strings.contains(text, DT_BODY_SENTINEL) && !strings.contains(text, DT_ROOT_SENTINEL), "%s leaked", document)
	}
	lane_bodies := [?]string {
		`{ workShow(offset: 0, limit: 2) { totalComments } }`,
		`{ workLanes(offset: 0, limit: 6) { totalRows comments { id } } }`,
		`{ workLanes(offset: 0, limit: 6) { rows { id placements { parent } } } }`,
		`{ workLanes(offset: 7, limit: 6) { totalRows } }`,
		`{ workLanes(offset: 3, limit: 6, version: null) { totalRows } }`,
	}
	for document in lane_bodies {
		fake := Fake_Detail_Read{ok = true, size = 3, version = 1}
		server: Detail_Server
		dt_server(t, &server, &fake, .Lanes)
		_, _ = dt_run(&server, dt_body(document))
		testing.expectf(t, fake.calls == 0, "%s read", document)
	}
	// A foreign principal and a missing one never parse or read.
	fake := Fake_Detail_Read{ok = true, size = 3, version = 1}
	server: Detail_Server
	dt_server(t, &server, &fake, .Show)
	other: u8
	text, _ := dt_run(&server, dt_body(DT_SHOW), rawptr(&other))
	testing.expect(t, strings.contains(text, "UNAUTHENTICATED") && !strings.contains(text, DT_BODY_SENTINEL), text)
	_, _ = dt_run(&server, dt_body(DT_SHOW), rawptr(uintptr(1)))
	testing.expect_value(t, fake.calls, 0)
}

@(test)
unavailable_or_foreign_reads_are_resolver_errors_with_null_data :: proc(t: ^testing.T) {
	failing := Fake_Detail_Read{ok = false}
	server: Detail_Server
	dt_server(t, &server, &failing, .Show)
	text, outcome := dt_run(&server, dt_body(DT_SHOW))
	testing.expect(t, outcome != gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"data":null`) && strings.contains(text, "RESOLVER"), text)
	testing.expect(t, !strings.contains(text, DT_ROOT_SENTINEL) && !strings.contains(text, "topic:ops"), text)
	testing.expect_value(t, failing.calls, 1)

	// A sibling row injected into the callback is refused as a whole.
	for profile in ([]wd.Profile{.Show, .Lanes}) {
		sibling := Fake_Detail_Read{ok = true, size = 3, version = 4, sibling_row = true}
		injected: Detail_Server
		dt_server(t, &injected, &sibling, profile)
		document := DT_SHOW if profile == .Show else DT_LANES
		text, outcome = dt_run(&injected, dt_body(document))
		testing.expect(t, outcome != gql.Outcome.Data)
		testing.expect(t, strings.contains(text, `"data":null`) && !strings.contains(text, DT_BODY_SENTINEL), text)
	}
}

@(test)
at_most_one_detail_read_per_session :: proc(t: ^testing.T) {
	fake := Fake_Detail_Read{ok = true, size = 3, version = 1}
	server: Detail_Server
	dt_server(t, &server, &fake, .Lanes)
	_, _ = dt_run(&server, dt_body(DT_LANES))
	testing.expect_value(t, fake.calls, 1)
	_, _ = dt_run(&server, dt_body(DT_LANES))
	_, _ = dt_run(&server, dt_body(DT_LANES))
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.reads, 1)
}

@(test)
page_copies_are_exact_and_fail_closed_on_allocation :: proc(t: ^testing.T) {
	cases := [?]struct {
		comments:  int,
		offset:    i64,
		limit:     i64,
		shown:     int,
		truncated: bool,
	}{{0, 0, 6, 0, false}, {6, 0, 6, 6, false}, {7, 0, 6, 6, true}, {7, 6, 6, 1, false}, {7, 7, 6, 0, false}, {3, 99, 2, 0, false}}
	for c in cases {
		view := dt_show_view(5, dt_topic(), c.comments, 8)
		copy_to := Detail_Copy{arena = context.temp_allocator, topic = dt_topic(), task = 5, args = Detail_Args{offset = c.offset, limit = c.limit}}
		testing.expect(t, detail_copy_show(&copy_to, &view, 8))
		list, _ := gql.value_get(copy_to.out, "comments")
		total, _ := gql.value_get(copy_to.out, "totalComments")
		truncated, _ := gql.value_get(copy_to.out, "truncated")
		testing.expect_value(t, len(list.items), c.shown)
		testing.expect_value(t, int(total.i), c.comments)
		testing.expect_value(t, truncated.b, c.truncated)
	}
	// Wrong row, wrong topic, wrong version, stale guard and an anchor never pass.
	view := dt_show_view(5, dt_topic(), 1, 8)
	args := Detail_Args{offset = 0, limit = 2}
	copy_to := Detail_Copy{arena = context.temp_allocator, topic = dt_topic(), task = 6, args = args}
	testing.expect(t, !detail_copy_show(&copy_to, &view, 8))
	copy_to = Detail_Copy{arena = context.temp_allocator, topic = dt_other_topic(), task = 5, args = args}
	testing.expect(t, !detail_copy_show(&copy_to, &view, 8))
	copy_to = Detail_Copy{arena = context.temp_allocator, topic = dt_topic(), task = 5, args = args}
	testing.expect(t, !detail_copy_show(&copy_to, &view, 9))
	copy_to.args.guard = {present = true, version = 7}
	testing.expect(t, !detail_copy_show(&copy_to, &view, 8))
	view.detail.row.kind = .Topic
	copy_to.args.guard = {}
	testing.expect(t, !detail_copy_show(&copy_to, &view, 8))
	// Lanes: an anchor or a sibling row, or counts that do not add up.
	lanes := dt_lanes_view(4, dt_topic(), 8)
	lane_copy := Detail_Copy{arena = context.temp_allocator, topic = dt_topic(), args = args}
	testing.expect(t, detail_copy_lanes(&lane_copy, &lanes, 8))
	lanes.rows[1].kind = .Topic
	testing.expect(t, !detail_copy_lanes(&lane_copy, &lanes, 8))
	lanes.rows[1].kind = .Task
	lanes.rows[2].topic = dt_other_topic()
	testing.expect(t, !detail_copy_lanes(&lane_copy, &lanes, 8))
	lanes.rows[2].topic = dt_topic()
	lanes.counts[wb.Status.Done] += 1
	testing.expect(t, !detail_copy_lanes(&lane_copy, &lanes, 8))

	// Every single allocation failure fails the whole copy.
	big := dt_show_view(5, dt_topic(), 7, 5)
	counter := Nth_Failer{backing = context.temp_allocator, fail_at = -1}
	counted := Detail_Copy{arena = mem.Allocator{procedure = nth_failer_proc, data = &counter}, topic = dt_topic(), task = 5, args = Detail_Args{offset = 0, limit = 6}}
	testing.expect(t, detail_copy_show(&counted, &big, 5))
	total := counter.seen
	testing.expect(t, total > 6)
	for fail_at in 0 ..< total {
		failer := Nth_Failer{backing = context.temp_allocator, fail_at = fail_at}
		attempt := Detail_Copy{arena = mem.Allocator{procedure = nth_failer_proc, data = &failer}, topic = dt_topic(), task = 5, args = Detail_Args{offset = 0, limit = 6}}
		testing.expectf(t, !detail_copy_show(&attempt, &big, 5), "show allocation %d of %d failed but the copy succeeded", fail_at, total)
	}
	many := dt_lanes_view(9, dt_topic(), 5)
	counter = Nth_Failer{backing = context.temp_allocator, fail_at = -1}
	counted = Detail_Copy{arena = mem.Allocator{procedure = nth_failer_proc, data = &counter}, topic = dt_topic(), args = Detail_Args{offset = 0, limit = 6}}
	testing.expect(t, detail_copy_lanes(&counted, &many, 5))
	total = counter.seen
	for fail_at in 0 ..< total {
		failer := Nth_Failer{backing = context.temp_allocator, fail_at = fail_at}
		attempt := Detail_Copy{arena = mem.Allocator{procedure = nth_failer_proc, data = &failer}, topic = dt_topic(), args = Detail_Args{offset = 0, limit = 6}}
		testing.expectf(t, !detail_copy_lanes(&attempt, &many, 5), "lanes allocation %d of %d failed but the copy succeeded", fail_at, total)
	}
}

@(test)
oversized_escaped_comments_fail_the_whole_response :: proc(t: ^testing.T) {
	// Six bodies of control bytes escape to far more than 64 KiB. The engine must
	// fail the response whole and never slice it.
	body := strings.repeat("\x01", wb.MAX_TEXT, context.temp_allocator)
	comments := make([]wb.Comment, 6, context.temp_allocator)
	for i in 0 ..< 6 { comments[i] = wb.Comment{id = wb.Comment_ID(i + 1), task = 5, body = body} }
	view := dt_show_view(5, dt_topic(), 0, 2)
	view.detail.comments = comments
	copy_to := Detail_Copy{arena = context.temp_allocator, topic = dt_topic(), task = 5, args = Detail_Args{offset = 0, limit = 6}}
	testing.expect(t, detail_copy_show(&copy_to, &view, 2))

	server: Detail_Server
	fake := Fake_Detail_Read{ok = true}
	dt_server(t, &server, &fake, .Show)
	override := Oversize_Read{value = copy_to.out}
	server.read, server.read_ctx = oversize_read, &override
	text, outcome := dt_run(&server, dt_body(`{ workShow(offset: 0, limit: 6) { comments { id body } } }`))
	testing.expect(t, outcome != gql.Outcome.Data, text)
	testing.expect(t, !strings.contains(text, "\\u0001"), text)
	testing.expect_value(t, fake.calls, 0)
}

// Reads run at request time. The fake changes its committed version between the
// bind (server setup) and the request, as a writer committing after launch would.
// The answer must carry the version current at the read and the read happens once.
@(test)
commit_after_bind_before_request_is_visible :: proc(t: ^testing.T) {
	for profile in ([]wd.Profile{.Show, .Lanes}) {
		fake := Fake_Detail_Read{ok = true, size = 3, version = 10}
		server: Detail_Server
		dt_server(t, &server, &fake, profile)
		testing.expect_value(t, fake.calls, 0) // bind and identify read nothing
		fake.version, fake.size = 11, 4 // the commit lands after bind, before the request
		document := DT_SHOW if profile == .Show else DT_LANES
		text, outcome := dt_run(&server, dt_body(document))
		testing.expect_value(t, outcome, gql.Outcome.Data)
		testing.expect(t, strings.contains(text, `"storeVersion":"11"`) && !strings.contains(text, `"storeVersion":"10"`), text)
		count := `"totalComments":4` if profile == .Show else `"totalRows":4`
		testing.expect(t, strings.contains(text, count), text)
		testing.expect_value(t, fake.calls, 1)
	}
}

// Sibling order is the view order, not ID order. Rows of one status with
// descending IDs must come out in exactly that order and across page bounds.
@(test)
lanes_keep_non_id_sibling_order :: proc(t: ^testing.T) {
	ids := [?]u64{9, 4, 7, 2, 8}
	view := dt_lanes_view(len(ids), dt_topic(), 6)
	for id, i in ids {
		view.rows[i] = dt_row(id, .Task, .Todo, dt_topic())
	}
	view.counts = {}
	view.counts[wb.Status.Todo] = len(ids)
	for page_start in ([]i64{0, 2, 4}) {
		copy_to := Detail_Copy{arena = context.temp_allocator, topic = dt_topic(), args = Detail_Args{offset = page_start, limit = 2}}
		testing.expect(t, detail_copy_lanes(&copy_to, &view, 6))
		rows, found := gql.value_get(copy_to.out, "rows")
		testing.expect(t, found)
		for row, i in rows.items {
			id, _ := gql.value_get(row, "id")
			want := ids[int(page_start) + i]
			testing.expectf(t, id.s == fmt.tprintf("%d", want), "page %d row %d: got %s want %d", page_start, i, id.s, want)
		}
	}
}

// Conflicting aliases and cost overflow are refused by the engine before a
// resolver runs. Zero reads, no data member, and never an Outcome of Data.
@(test)
conflicting_aliases_and_cost_overflow_refuse_with_zero_reads :: proc(t: ^testing.T) {
	flood := strings.builder_make(context.temp_allocator)
	strings.write_string(&flood, `{ workShow(offset: 0, limit: 6) { `)
	// 40 aliases exceed the alias budget of 32 and stay far below the document limit.
	for i in 0 ..< 40 {
		strings.write_string(&flood, "c")
		strings.write_int(&flood, i)
		strings.write_string(&flood, `: comments { id } `)
	}
	strings.write_string(&flood, `} }`)
	testing.expect(t, strings.builder_len(flood) < work_limits().document_bytes / 4)
	documents := [?]string {
		`{ a: workShow(offset: 0, limit: 2) { totalComments } a: workShow(offset: 0, limit: 3) { totalComments } }`,
		`{ workShow(offset: 0, limit: 2) { x: totalComments x: truncated } }`,
		`{ workShow(offset: 0, limit: 2) { x: totalComments ...F } } fragment F on WorkShow { x: truncated }`,
		strings.to_string(flood),
	}
	for document, index in documents {
		fake := Fake_Detail_Read{ok = true, size = 3, version = 1}
		server: Detail_Server
		dt_server(t, &server, &fake, .Show)
		text, outcome := dt_run(&server, dt_body(document))
		compact, _ := strings.remove_all(text, " ", context.temp_allocator)
		testing.expectf(t, outcome != gql.Outcome.Data, "document %d was answered with data", index)
		testing.expectf(t, !strings.contains(compact, `"data":{`), "document %d returned data: %s", index, text)
		testing.expectf(t, !strings.contains(text, "RESOLVER") && !strings.contains(text, DT_BODY_SENTINEL), "document %d reached a resolver or leaked: %s", index, text)
		testing.expectf(t, fake.calls == 0 && server.reads == 0, "document %d read %d times", index, fake.calls)
	}
	// Control: the same fields without the conflict are answered, so the refusal is not a dead route.
	fake := Fake_Detail_Read{ok = true, size = 3, version = 1}
	server: Detail_Server
	dt_server(t, &server, &fake, .Show)
	text, outcome := dt_run(&server, dt_body(`{ a: workShow(offset: 0, limit: 2) { x: totalComments y: truncated } }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"x":3`), text)
	testing.expect_value(t, fake.calls, 1)
}

// A store replaced during the read is detected by the owning image check, which
// fails the read. The host must answer HTTP-level success with null data and the
// fixed RESOLVER code, count exactly one read and leak nothing of either store.
@(test)
replacement_during_read_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	for profile in ([]wd.Profile{.Show, .Lanes}) {
		fake := Fake_Detail_Read{ok = false, size = 3, version = 2}
		server: Detail_Server
		dt_server(t, &server, &fake, profile)
		document := DT_SHOW if profile == .Show else DT_LANES
		text, outcome := dt_run(&server, dt_body(document))
		testing.expect(t, outcome != gql.Outcome.Data, text)
		testing.expect(t, strings.contains(text, `"data":null`) && strings.contains(text, "RESOLVER"), text)
		testing.expect(t, !strings.contains(text, DT_ROOT_SENTINEL) && !strings.contains(text, DT_BODY_SENTINEL) && !strings.contains(text, "storeVersion\":\""), text)
		testing.expect_value(t, fake.calls, 1)
		testing.expect_value(t, server.reads, 1)
		// The failed read is settled once. A second request never reads again.
		_, _ = dt_run(&server, dt_body(document))
		testing.expect_value(t, fake.calls, 1)
	}
}

Oversize_Read :: struct {
	value: gql.Value,
}

oversize_read :: proc(ctx: rawptr, server: ^Detail_Server, args: Detail_Args, arena: mem.Allocator) -> (gql.Value, bool) {
	return (cast(^Oversize_Read)ctx).value, true
}
