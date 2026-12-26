#+test
#+build darwin
package recordworkflow

import records "../.."
import client ".."
import "core:encoding/json"
import "core:strings"
import "core:testing"

// Every test uses synthetic data and a local socket pair. A scripted peer
// answers by queued reply frames, so no owner, file, network or provider is
// involved. The calls go through the real client dispatch.

@(private = "file")
ALL :: client.Permissions{.Get, .List, .Query, .Set, .Delete, .Page}

@(private = "file")
shared_p1 := [1]string{"p1"}

@(private = "file")
Rig :: struct {
	c:       ^client.Client,
	peer:    client.Link,
	next_id: u32,
}

@(private = "file")
make_rig :: proc(t: ^testing.T, allowed := ALL) -> Rig {
	fa, fb, st := client.pair()
	testing.expect_value(t, st, client.Status.None)
	b := client.Binding {
		workflow = "wf-a",
		shared   = shared_p1[:],
		allowed  = allowed,
	}
	c, cst := client.open(fa, b, 300)
	testing.expect_value(t, cst, client.Status.None)
	if c == nil {
		testing.fail_now(t, "client did not open")
	}
	peer, pst := client.link_open(fb)
	testing.expect_value(t, pst, client.Status.None)
	return Rig{c = c, peer = peer, next_id = 1}
}

@(private = "file")
drop_rig :: proc(r: ^Rig) {
	client.close(r.c)
	client.link_close(&r.peer)
}

// Queue the reply for the next request id.
@(private = "file")
queue :: proc(t: ^testing.T, r: ^Rig, res: client.Result, st := client.Status.None) {
	frame, fail := client.reply_frame(r.next_id, st, res, context.temp_allocator)
	testing.expect_value(t, fail, client.Status.None)
	testing.expect_value(t, client.link_write(&r.peer, frame, 300), client.Status.None)
	r.next_id += 1
}

@(private = "file")
seen :: proc(t: ^testing.T, r: ^Rig) -> client.Request {
	f, st := client.read_frame(&r.peer, {.Request}, 300, allocator = context.temp_allocator)
	testing.expect_value(t, st, client.Status.None)
	req, dst := client.decode_request(f.body)
	testing.expect_value(t, dst, client.Status.None)
	return req
}

@(private = "file")
entry :: proc(key, value: string, revision: u64) -> client.Entry {
	return client.Entry{key = key, value = value, created = "t1", updated = "t2", revision = revision}
}

@(private = "file")
live :: proc(e: client.Entry) -> client.Result {
	return client.Result{exists = true, live = true, revision = e.revision, entry = e}
}

@(private = "file")
run :: proc(r: ^Rig, node, input, config: string, expected: u64 = 0) -> (out: string, rev: u64, st: client.Status) {
	return execute(r.c, "wf-a", "wf-a", node, "", input, config, expected, nil, context.temp_allocator)
}

@(test)
admission_refuses_before_any_send :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	long_scope := strings.repeat("s", 513, context.temp_allocator)
	big := strings.concatenate({`{"a":"`, strings.repeat("x", 999992, context.temp_allocator), `"}`}, context.temp_allocator)
	cases := []struct {
		bound, requested, node, version, input, config: string,
		want:                                           client.Status,
	} {
		{"", "", NODE_GET, "", `{"key":"k"}`, "", .Denied},
		{"wf-a", "wf-b", NODE_GET, "", `{"key":"k"}`, "", .Denied},
		{"wf-b", "wf-b", NODE_GET, "", `{"key":"k"}`, "", .Denied},
		{"wf-a", "wf-a", "noko/kv-other", "", `{"key":"k"}`, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "2", `{"key":"k"}`, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `[]`, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", ``, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k"}x`, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"a","key":"b"}`, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k"}`, `{"a":1,"a":2}`, .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k"}`, `[]`, .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"\ud800"}`, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", "{\"key\":\"\xff\"}", "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k","scope":7}`, "", .Invalid},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k","kvRoot":"/x"}`, "", .Denied},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k"}`, `{"storeId":"x"}`, .Denied},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k","owner":"o"}`, `{"scope":"p1"}`, .Denied},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k","scope":"other"}`, `{"scope":"p1"}`, .Denied},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k"}`, `{"scope":"other"}`, .Denied},
		{"wf-a", "wf-a", NODE_GET, "", `{"key":"k"}`, `{"scope":""}`, .Bad_Scope},
		{"wf-a", "wf-a", NODE_DELETE, "", `{"key":"k"}`, strings.concatenate({`{"scope":"`, long_scope, `"}`}, context.temp_allocator), .Bad_Scope},
		{"wf-a", "wf-a", NODE_GET, "", big, "", .Bad_Key},
		{"wf-a", "wf-a", NODE_GET, "", strings.concatenate({big[:len(big) - 2], `x"}`}, context.temp_allocator), "", .Too_Large},
		{"wf-a", "wf-a", NODE_GET, "", `{}`, big, .Bad_Key},
	}
	for tc, i in cases {
		out, rev, st := execute(r.c, tc.bound, tc.requested, tc.node, tc.version, tc.input, tc.config, 0, nil, context.temp_allocator)
		testing.expectf(t, st == tc.want, "case %d got %v want %v", i, st, tc.want)
		testing.expect_value(t, out, "")
		testing.expect_value(t, rev, u64(0))
	}
	testing.expect(t, !client.link_peer_ready(&r.peer))
	testing.expect(t, !client.broken(r.c))
	_, _, st := execute(nil, "wf-a", "wf-a", NODE_GET, "", `{"key":"k"}`, "", 0)
	testing.expect_value(t, st, client.Status.Closed)
}

@(test)
reserved_and_malformed_names_are_refused :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	cases := []struct {
		node, input, config: string,
		want:                client.Status,
	} {
		{NODE_DELETE, `{"key":"noko/page-state/61"}`, "", .Reserved_Key},
		{NODE_GET, `{"key":"noko/gateway/x"}`, "", .Reserved_Key},
		{NODE_SET, `{"key":"noko/gateway/x","value":1}`, "", .Reserved_Key},
		{NODE_CHECKPOINT, `{}`, `{"action":"load","key":"noko/page-state/61"}`, .Reserved_Key},
		{NODE_CHECKPOINT, `{}`, `{"action":"load","key":"noko/gateway/c"}`, .Reserved_Key},
		{NODE_GET, `{"key":" \t"}`, "", .Bad_Key},
		{NODE_GET, `{"key":7}`, "", .Bad_Key},
		{NODE_GET, `{}`, "", .Bad_Key},
		{NODE_SET, `{"key":"k"}`, "", .Bad_Value},
		{NODE_SET, `{"key":"k"}`, `{"valueTemplate":"{{ missing }}"}`, .Bad_Value},
		{NODE_SET, `{"key":"k"}`, `{"valueTemplate":"a {{ input }}"}`, .Bad_Value},
		{NODE_SET, `{"key":"k","a":1}`, `{"valueTemplate":"{{ input..a }}"}`, .Bad_Value},
		{NODE_SET, `{"key":"k","a":1}`, `{"valueTemplate":"{{ a"}`, .Bad_Value},
		{NODE_LIST, `{"limit":0}`, "", .Bad_Page},
		{NODE_LIST, `{"limit":101}`, "", .Bad_Page},
		{NODE_LIST, `{"offset":100001}`, "", .Bad_Page},
		{NODE_LIST, `{"offset":-1}`, "", .Bad_Page},
		{NODE_LIST, `{"limit":1.5}`, "", .Bad_Page},
		{NODE_LIST, `{"keyPrefix":3}`, "", .Bad_Key},
		{NODE_PAGE, `{}`, `{"action":"update","pageId":"a","state":{}}`, .Bad_Page},
		{NODE_PAGE, `{}`, `{"action":"update","pageId":"a","expectedRevision":0,"state":[]}`, .Bad_Value},
		{NODE_PAGE, `{}`, `{"action":"drop","pageId":"a"}`, .Invalid},
		{NODE_PAGE, `{}`, `{"action":"load","pageId":""}`, .Invalid},
		{NODE_CHECKPOINT, `{}`, `{"action":"record","key":"k","expectedRevision":0,"items":[{"id":"a"}]}`, .Bad_Value},
	}
	for tc, i in cases {
		_, _, st := run(&r, tc.node, tc.input, tc.config)
		testing.expectf(t, st == tc.want, "case %d got %v want %v", i, st, tc.want)
	}
	testing.expect(t, !client.link_peer_ready(&r.peer))
}

@(test)
page_state_size_and_depth_edges :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	large := strings.concatenate({`{"action":"update","pageId":"a","expectedRevision":1,"state":{"large":"`, strings.repeat("x", 65536, context.temp_allocator), `"}}`}, context.temp_allocator)
	_, _, st := run(&r, NODE_PAGE, `{}`, large)
	testing.expect_value(t, st, client.Status.Too_Large)
	deep := strings.concatenate({strings.repeat("[", 65, context.temp_allocator), "1", strings.repeat("]", 65, context.temp_allocator)}, context.temp_allocator)
	cfg := strings.concatenate({`{"valueTemplate":`, deep, `}`}, context.temp_allocator)
	_, _, st = run(&r, NODE_SET, `{"key":"k"}`, cfg)
	testing.expect_value(t, st, client.Status.Bad_Value)
	testing.expect(t, !client.link_peer_ready(&r.peer))
	_, perr := parse_document(strings.concatenate({strings.repeat("[", 129, context.temp_allocator), strings.repeat("]", 129, context.temp_allocator)}, context.temp_allocator), context.temp_allocator)
	testing.expect_value(t, perr, Parse_Error.Invalid)
	_, perr = parse_document(strings.concatenate({strings.repeat("[", 128, context.temp_allocator), strings.repeat("]", 128, context.temp_allocator)}, context.temp_allocator), context.temp_allocator)
	testing.expect_value(t, perr, Parse_Error.None)
}

@(test)
template_depth_sixty_four_is_accepted :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	deep := strings.concatenate({strings.repeat("[", 64, context.temp_allocator), "1", strings.repeat("]", 64, context.temp_allocator)}, context.temp_allocator)
	queue(t, &r, client.Result{})
	queue(t, &r, client.Result{exists = true, live = true, revision = 1, applied = true, created = true})
	queue(t, &r, live(entry("k", deep, 1)))
	cfg := strings.concatenate({`{"valueTemplate":`, deep, `}`}, context.temp_allocator)
	_, rev, st := run(&r, NODE_SET, `{"key":"k"}`, cfg)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(1))
	_ = seen(t, &r)
	set := seen(t, &r)
	testing.expect_value(t, set.value, deep)
}

@(test)
get_projects_the_exact_legacy_shape :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	queue(t, &r, live(entry("k", `{"n":1}`, 3)))
	out, rev, st := run(&r, NODE_GET, `{"key":"k"}`, "")
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(3))
	want := `{"status":"ok","operation":"get","scope":"wf-a","found":true,"key":"k","value":{"n":1},"entry":{"scope":"wf-a","key":"k","value":{"n":1},"createdAt":"t1","updatedAt":"t2"}}`
	testing.expect_value(t, out, want)
	req := seen(t, &r)
	testing.expect_value(t, req, client.Request{op = .Get, key = "k"})

	// A stored null is a hit. A miss takes the default, and null without one.
	queue(t, &r, live(entry("k", `null`, 4)))
	out, _, st = run(&r, NODE_GET, `{"key":"k"}`, `{"default":5}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect(t, strings.contains(out, `"found":true,"key":"k","value":null,"entry"`))
	queue(t, &r, client.Result{})
	out, rev, st = run(&r, NODE_GET, `{"key":"k","default":{"d":[1,2.5,"é\n"]}}`, `{"scope":"p1"}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(0))
	testing.expect_value(t, out, `{"status":"ok","operation":"get","scope":"p1","found":false,"key":"k","value":{"d":[1,2.5,"é\n"]}}`)
	queue(t, &r, client.Result{})
	out, _, _ = run(&r, NODE_GET, `{"key":"k"}`, "")
	testing.expect_value(t, out, `{"status":"ok","operation":"get","scope":"wf-a","found":false,"key":"k","value":null}`)
	// A deleted stream is a miss that still reports its fence.
	queue(t, &r, client.Result{exists = true, revision = 5})
	out, rev, st = run(&r, NODE_GET, `{"key":"k"}`, "")
	testing.expect_value(t, rev, u64(5))
	testing.expect(t, strings.contains(out, `"found":false`))
}

@(test)
set_observes_once_pins_the_revision_and_reads_back :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	queue(t, &r, client.Result{exists = true, revision = 4})
	queue(t, &r, client.Result{exists = true, live = true, revision = 5, applied = true, created = true})
	queue(t, &r, live(entry("k", `{"c":{"a":[1,2.5]},"n":"x"}`, 5)))
	out, rev, st := run(&r, NODE_SET, `{"cursor":{"a":[1,2.5]},"name":"x","key":"k"}`, `{"valueTemplate":{"c":"{{ input.cursor }}","n":"{{ name }}"}}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(5))
	want := `{"status":"ok","operation":"set","scope":"wf-a","saved":true,"key":"k","value":{"c":{"a":[1,2.5]},"n":"x"},"entry":{"scope":"wf-a","key":"k","value":{"c":{"a":[1,2.5]},"n":"x"},"createdAt":"t1","updatedAt":"t2"}}`
	testing.expect_value(t, out, want)
	head := seen(t, &r)
	testing.expect_value(t, head, client.Request{op = .Head, key = "k"})
	set := seen(t, &r)
	testing.expect_value(t, set, client.Request{op = .Set, key = "k", value = `{"c":{"a":[1,2.5]},"n":"x"}`, expected = 4})
	get := seen(t, &r)
	testing.expect_value(t, get, client.Request{op = .Get, key = "k"})
	testing.expect(t, !client.link_peer_ready(&r.peer))

	// A pinned revision skips the observation. A plain value is used as given.
	queue(t, &r, client.Result{exists = true, live = true, revision = 8, applied = true})
	queue(t, &r, live(entry("k", `7`, 8)))
	_, rev, st = run(&r, NODE_SET, `{"key":"k","value":7}`, "", 7)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(8))
	pinned_set := seen(t, &r)
	testing.expect_value(t, pinned_set, client.Request{op = .Set, key = "k", value = `7`, expected = 7})
	// An owner conflict is the status and carries the head.
	_ = seen(t, &r)
	queue(t, &r, client.Result{exists = true, live = true, revision = 9}, .Conflict)
	_, rev, st = run(&r, NODE_SET, `{"key":"k","value":7}`, "", 7)
	testing.expect_value(t, st, client.Status.Conflict)
	testing.expect_value(t, rev, u64(9))
}

@(test)
delete_reports_true_for_a_live_row_and_false_for_a_miss :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	queue(t, &r, client.Result{exists = true, live = true, revision = 2})
	queue(t, &r, client.Result{exists = true, revision = 3, applied = true})
	out, rev, st := run(&r, NODE_DELETE, `{"key":"k"}`, "")
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(3))
	testing.expect_value(t, out, `{"status":"ok","operation":"delete","scope":"wf-a","deleted":true,"key":"k"}`)
	_ = seen(t, &r)
	del := seen(t, &r)
	testing.expect_value(t, del, client.Request{op = .Delete, key = "k", expected = 2})
	queue(t, &r, client.Result{})
	queue(t, &r, client.Result{})
	out, rev, st = run(&r, NODE_DELETE, `{"key":"k"}`, `{"scope":"p1"}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(0))
	testing.expect_value(t, out, `{"status":"ok","operation":"delete","scope":"p1","deleted":false,"key":"k"}`)
}

@(test)
list_keeps_entries_keys_count_and_paging :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	rows := []client.Entry{entry("a%2", `{"x":1}`, 2), entry("a%3", `"é"`, 1)}
	queue(t, &r, client.Result{entries = rows})
	out, rev, st := run(&r, NODE_LIST, `{"keyPrefix":"a%","limit":3,"offset":1}`, "")
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(0))
	want := `{"status":"ok","operation":"list","scope":"wf-a","count":2,"entries":[` +
		`{"scope":"wf-a","key":"a%2","value":{"x":1},"createdAt":"t1","updatedAt":"t2"},` +
		`{"scope":"wf-a","key":"a%3","value":"é","createdAt":"t1","updatedAt":"t2"}],` +
		`"keys":["a%2","a%3"],"limit":3,"offset":1}`
	testing.expect_value(t, out, want)
	req := seen(t, &r)
	testing.expect_value(t, req, client.Request{op = .List, prefix = "a%", limit = 3, offset = 1})
	queue(t, &r, client.Result{})
	out, _, st = run(&r, NODE_LIST, `{}`, "")
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, out, `{"status":"ok","operation":"list","scope":"wf-a","count":0,"entries":[],"keys":[],"limit":100,"offset":0}`)
	req = seen(t, &r)
	testing.expect_value(t, req.limit, 100)
}

@(test)
page_state_loads_updates_and_keeps_pages_apart :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	queue(t, &r, client.Result{})
	out, rev, st := run(&r, NODE_PAGE, `{}`, `{"action":"load","pageId":"a"}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(0))
	testing.expect_value(t, out, `{"payload":{"pageId":"a","revision":0,"state":{}}}`)
	load := seen(t, &r)
	testing.expect_value(t, load, client.Request{op = .Get, kind = .Internal, key = "noko/page-state/61"})

	queue(t, &r, client.Result{exists = true, live = true, revision = 1, applied = true, created = true})
	out, rev, st = run(&r, NODE_PAGE, `{"value":{"count":1}}`, `{"action":"update","pageId":"a","expectedRevision":0,"state":"{{ input.value }}"}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(1))
	testing.expect_value(t, out, `{"payload":{"pageId":"a","revision":1,"state":{"count":1}}}`)
	update := seen(t, &r)
	testing.expect_value(t, update, client.Request{op = .Set, kind = .Internal, key = "noko/page-state/61", value = `{"count":1}`})

	// A stale update is a conflict that carries the head.
	queue(t, &r, client.Result{exists = true, live = true, revision = 1}, .Conflict)
	_, rev, st = run(&r, NODE_PAGE, `{}`, `{"action":"update","pageId":"a","expectedRevision":0,"state":{"count":2}}`)
	testing.expect_value(t, st, client.Status.Conflict)
	testing.expect_value(t, rev, u64(1))
	_ = seen(t, &r)

	queue(t, &r, live(entry("noko/page-state/62", `{"count":1}`, 1)))
	out, _, st = run(&r, NODE_PAGE, `{"action":"load"}`, `{"pageId":"b"}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, out, `{"payload":{"pageId":"b","revision":1,"state":{"count":1}}}`)
	other := seen(t, &r)
	testing.expect_value(t, other.key, "noko/page-state/62")

	// The page identifier is bounded by the hex expansion of the key.
	long_id := strings.repeat("a", MAX_PAGE_ID + 1, context.temp_allocator)
	_, _, st = run(&r, NODE_PAGE, `{}`, strings.concatenate({`{"action":"load","pageId":"`, long_id, `"}`}, context.temp_allocator))
	testing.expect_value(t, st, client.Status.Bad_Key)
	testing.expect(t, !client.link_peer_ready(&r.peer))
}

@(test)
checkpoint_records_acknowledges_and_replays :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	item := `[{"id":"a","version":"1"}]`
	record := strings.concatenate({`{"action":"record","key":"k","expectedRevision":0,"items":`, item, `,"cursor":"{{ input.cursor }}"}`}, context.temp_allocator)
	queue(t, &r, client.Result{})
	queue(t, &r, client.Result{exists = true, live = true, revision = 1, applied = true, created = true})
	out, rev, st := run(&r, NODE_CHECKPOINT, `{"cursor":{}}`, record)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(1))
	testing.expect_value(t, out, `{"payload":{"key":"k","revision":1,"cursor":{},"pendingCount":1},"when":{"acquire":true}}`)
	load := seen(t, &r)
	testing.expect_value(t, load, client.Request{op = .Get, kind = .Internal, key = "noko/page-state/checkpoint/6b"})
	saved := seen(t, &r)
	pending_row := `{"cursor":{},"items":[{"id":"a","version":"1","pending":true}]}`
	testing.expect_value(t, saved, client.Request{op = .Set, kind = .Internal, key = "noko/page-state/checkpoint/6b", value = pending_row})

	// A stale expectation is refused before any write.
	queue(t, &r, live(entry("noko/page-state/checkpoint/6b", pending_row, 1)))
	_, _, st = run(&r, NODE_CHECKPOINT, `{}`, `{"action":"record","key":"k","expectedRevision":0,"items":[],"cursor":null}`)
	testing.expect_value(t, st, client.Status.Conflict)
	_ = seen(t, &r)
	testing.expect(t, !client.link_peer_ready(&r.peer))

	queue(t, &r, live(entry("noko/page-state/checkpoint/6b", pending_row, 1)))
	queue(t, &r, client.Result{exists = true, live = true, revision = 2, applied = true})
	out, rev, st = run(&r, NODE_CHECKPOINT, `{}`, strings.concatenate({`{"action":"acknowledge","key":"k","expectedRevision":1,"items":`, item, `}`}, context.temp_allocator))
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, rev, u64(2))
	testing.expect_value(t, out, `{"payload":{"key":"k","revision":2,"cursor":{},"pendingCount":0},"when":{"acquire":false}}`)
	_ = seen(t, &r)
	acked := seen(t, &r)
	acked_row := `{"cursor":{},"items":[{"id":"a","version":"1","pending":false}]}`
	testing.expect_value(t, acked.value, acked_row)
	testing.expect_value(t, acked.expected, u64(1))

	// The acknowledged version is not offered again. A new version is.
	queue(t, &r, live(entry("noko/page-state/checkpoint/6b", acked_row, 2)))
	queue(t, &r, client.Result{exists = true, live = true, revision = 3, applied = true})
	out, _, st = run(&r, NODE_CHECKPOINT, `{}`, strings.concatenate({`{"action":"record","key":"k","expectedRevision":2,"items":`, item, `,"cursor":null}`}, context.temp_allocator))
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, out, `{"payload":{"key":"k","revision":3,"cursor":null,"pendingCount":0},"when":{"acquire":false}}`)
	_ = seen(t, &r)
	_ = seen(t, &r)
	queue(t, &r, live(entry("noko/page-state/checkpoint/6b", acked_row, 2)))
	queue(t, &r, client.Result{exists = true, live = true, revision = 3, applied = true})
	out, _, st = run(&r, NODE_CHECKPOINT, `{}`, `{"action":"record","key":"k","expectedRevision":2,"items":[{"id":"a","version":"2"}]}`)
	testing.expect_value(t, st, client.Status.None)
	testing.expect(t, strings.contains(out, `"pendingCount":1},"when":{"acquire":true}`))

	// A stored row that does not decode is corrupt and never rewritten.
	_ = seen(t, &r)
	_ = seen(t, &r)
	queue(t, &r, live(entry("noko/page-state/checkpoint/6b", `{"cursor":1}`, 3)))
	_, _, st = run(&r, NODE_CHECKPOINT, `{}`, `{"action":"load","key":"k"}`)
	testing.expect_value(t, st, client.Status.Corrupt)
	_ = seen(t, &r)
	testing.expect(t, !client.link_peer_ready(&r.peer))
}

@(test)
grants_are_checked_by_the_real_dispatch :: proc(t: ^testing.T) {
	r := make_rig(t, {})
	defer drop_rig(&r)
	_, _, st := run(&r, NODE_PAGE, `{}`, `{"action":"load","pageId":"a"}`)
	testing.expect_value(t, st, client.Status.Denied)
	_, _, st = run(&r, NODE_LIST, `{}`, "")
	testing.expect_value(t, st, client.Status.Denied)
	_, _, st = run(&r, NODE_SET, `{"key":"k","value":1}`, "")
	testing.expect_value(t, st, client.Status.Denied)
	testing.expect(t, !client.link_peer_ready(&r.peer))
}

@(test)
output_budget_has_exact_edges :: proc(t: ^testing.T) {
	o := out_make(5, context.temp_allocator)
	put(&o, "abcde")
	testing.expect_value(t, o.fail, client.Status.None)
	testing.expect_value(t, string(o.buf[:]), "abcde")
	put(&o, "f")
	testing.expect_value(t, o.fail, client.Status.Too_Large)
	testing.expect_value(t, string(o.buf[:]), "abcde")
	n, st := compact_size(json.Value(json.String("é\x01")), 10)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, n, 10)
	_, st = compact_size(json.Value(json.String("é\x01")), 9)
	testing.expect_value(t, st, client.Status.Too_Large)
	testing.expect_value(t, int(records.MAX_OUTPUT), 4000000)
}

@(test)
reader_is_strict :: proc(t: ^testing.T) {
	good := []string{`{}`, ` [1, -0, 2.5e3, "é😀\u0000"] `, `{"a":{"b":[null,true,false]}}`, `"x"`}
	for s in good {
		_, err := parse_document(s, context.temp_allocator)
		testing.expectf(t, err == .None, "%s", s)
	}
	bad := []string{
		``, `{`, `{"a":1,}`, `[1,]`, `{"a":1,"a":1}`, `01`, `1.`, `.5`, `+1`, `1e`, `"\ud800"`, `"\udc00"`, `"\ud800A"`, `"\x"`,
		"\"a\tb\"", `tru`, `nul`, `{"a" 1}`, `[1 2]`, `99999999999999999999`, `1e999`, `{} {}`, "\"\xc3\"",
	}
	for s in bad {
		_, err := parse_document(s, context.temp_allocator)
		testing.expectf(t, err == .Invalid, "%s", s)
	}
	v, _ := parse_document(`[1,2.0,"é\n"]`, context.temp_allocator)
	text, st := compact_text(v, 100, context.temp_allocator)
	testing.expect_value(t, st, client.Status.None)
	testing.expect_value(t, text, "[1,2.0,\"é\\n\"]")
}

// A row also counts its two timestamps, so a set that could not be read back is
// refused before anything is sent. Key "k" plus a quoted value of 999,960 bytes
// is one over the bound.
@(test)
a_set_without_room_for_its_timestamps_is_not_sent :: proc(t: ^testing.T) {
	r := make_rig(t)
	defer drop_rig(&r)
	filler := strings.repeat("x", 999_958, context.temp_allocator)
	input := strings.concatenate({`{"key":"k","value":"`, filler, `"}`}, context.temp_allocator)
	_, rev, st := run(&r, NODE_SET, input, "")
	testing.expect_value(t, st, client.Status.Too_Large)
	testing.expect_value(t, rev, u64(0))
	testing.expect(t, !client.link_peer_ready(&r.peer))
}
