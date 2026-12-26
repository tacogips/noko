#+test
package gmail

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// JSON_U is a literal backslash (byte 92) followed by "u", the start of a JSON
// unicode escape. It is built here so the source never holds a decoded escape.
@(private)
JSON_U :: "\\" + "u"

@(private)
as_bytes ::proc(s: string) -> []u8 {
	return transmute([]u8)s
}

@(private)
fresh :: proc() -> strings.Builder {
	return strings.builder_make(context.temp_allocator)
}

// check_refused requires the typed refusal and that a refused projection wrote
// nothing, so a failed read can never leave half of an answer behind. The
// builder is reset for the next case.
@(private)
check_refused :: proc(t: ^testing.T, label: string, got, want: Status, out: ^strings.Builder) {
	testing.expectf(t, got == want, "%s: got %v, want %v", label, got, want)
	testing.expectf(t, strings.builder_len(out^) == 0, "%s: a refusal wrote %d bytes", label, strings.builder_len(out^))
	strings.builder_reset(out)
}

@(private = "file")
labels_body :: proc(n: int) -> string {
	b := fresh()
	strings.write_string(&b, `{"labels":[`)
	for i in 0 ..< n {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, `{"id":"l`)
		strings.write_int(&b, i)
		strings.write_string(&b, `","name":"n"}`)
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(private = "file")
thread_body :: proc(n: int) -> string {
	b := fresh()
	strings.write_string(&b, `{"id":"t1","messages":[`)
	for i in 0 ..< n {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, `{"id":"m`)
		strings.write_int(&b, i)
		strings.write_string(&b, `","threadId":"t1"}`)
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(test)
route_targets_are_exact_masked_and_validated :: proc(t: ^testing.T) {
	testing.expect_value(t, PROFILE_TARGET, "/gmail/v1/users/me/profile?fields=emailAddress%2CmessagesTotal%2CthreadsTotal%2ChistoryId")
	testing.expect_value(t, LABELS_TARGET, "/gmail/v1/users/me/labels?fields=labels%28id%2Cname%2Ctype%2CmessageListVisibility%2ClabelListVisibility%2Ccolor%28textColor%2CbackgroundColor%29%29")
	thread, thread_st := thread_target("thread-1", context.temp_allocator)
	testing.expect_value(t, thread_st, Status.Ok)
	testing.expect_value(t, thread, "/gmail/v1/users/me/threads/thread-1?format=minimal&fields=id%2ChistoryId%2Csnippet%2Cmessages%28id%2CthreadId%2Csnippet%29")
	plain, plain_st := threads_target(25, "", "", false, context.temp_allocator)
	testing.expect_value(t, plain_st, Status.Ok)
	testing.expect_value(t, plain, "/gmail/v1/users/me/threads?maxResults=25&fields=threads%28id%2Csnippet%2ChistoryId%29%2CnextPageToken%2CresultSizeEstimate")
	paged, paged_st := threads_target(2, "tok en", "a&b", true, context.temp_allocator)
	testing.expect_value(t, paged_st, Status.Ok)
	testing.expect_value(t, paged, "/gmail/v1/users/me/threads?maxResults=2&pageToken=tok%20en&q=a%26b&fields=threads%28id%2Csnippet%2ChistoryId%29%2CnextPageToken%2CresultSizeEstimate")
	attachment, attachment_st := attachment_target("m1", "a-1", context.temp_allocator)
	testing.expect_value(t, attachment_st, Status.Ok)
	testing.expect_value(t, attachment, "/gmail/v1/users/me/messages/m1/attachments/a-1?fields=size%2Cdata")
	// Nothing outside the id alphabet or the page bounds is ever encoded.
	for bad in ([]string{"", "../x", "a?b", "a/b", "a b", "a%2Fb"}) {
		_, st_thread := thread_target(bad, context.temp_allocator)
		testing.expectf(t, st_thread == .Invalid, "thread id %q", bad)
		_, st_message := attachment_target(bad, "a1", context.temp_allocator)
		testing.expectf(t, st_message == .Invalid, "attachment message %q", bad)
		_, st_id := attachment_target("m1", bad, context.temp_allocator)
		testing.expectf(t, st_id == .Invalid, "attachment id %q", bad)
	}
	_, zero := threads_target(0, "", "", false, context.temp_allocator)
	testing.expect_value(t, zero, Status.Invalid)
	_, over := threads_target(MAX_FIRST + 1, "", "", false, context.temp_allocator)
	testing.expect_value(t, over, Status.Invalid)
	_, exact := threads_target(MAX_FIRST, "", "", false, context.temp_allocator)
	testing.expect_value(t, exact, Status.Ok)
	long := strings.repeat("a", MAX_TEXT + 1, context.temp_allocator)
	_, long_after := threads_target(1, long, "", false, context.temp_allocator)
	testing.expect_value(t, long_after, Status.Invalid)
	_, long_query := threads_target(1, "", long, true, context.temp_allocator)
	testing.expect_value(t, long_query, Status.Invalid)
	_, exact_after := threads_target(1, strings.repeat("a", MAX_TEXT, context.temp_allocator), "", false, context.temp_allocator)
	testing.expect_value(t, exact_after, Status.Ok)
	// Without memory there is no target, never a shortened one.
	f := Flaky{backing = context.temp_allocator, fail_at = 1}
	none, nst := threads_target(2, "tok en", "a&b", true, flaky_allocator(&f))
	testing.expect_value(t, nst, Status.Storage)
	testing.expect_value(t, none, "")
	// A target that names an id is one allocation of its exact size, so it is
	// refused whole at the longest ids too.
	long_id := strings.repeat("i", MAX_ID, context.temp_allocator)
	long_attachment := strings.repeat("a", MAX_ATTACHMENT_ID, context.temp_allocator)
	for site in 0 ..< 3 {
		refusing := Flaky{backing = context.temp_allocator, fail_at = 1}
		made := Flaky{backing = context.temp_allocator}
		lost, whole: string
		lost_st, whole_st: Status
		want: string
		switch site {
		case 0:
			lost, lost_st = message_target(long_id, flaky_allocator(&refusing))
			whole, whole_st = message_target(long_id, flaky_allocator(&made))
			want = strings.concatenate({"/gmail/v1/users/me/messages/", long_id, "?format=metadata&fields=id%2CthreadId%2Csnippet"}, context.temp_allocator)
		case 1:
			lost, lost_st = thread_target(long_id, flaky_allocator(&refusing))
			whole, whole_st = thread_target(long_id, flaky_allocator(&made))
			want = strings.concatenate({"/gmail/v1/users/me/threads/", long_id, "?format=minimal&fields=id%2ChistoryId%2Csnippet%2Cmessages%28id%2CthreadId%2Csnippet%29"}, context.temp_allocator)
		case 2:
			lost, lost_st = attachment_target(long_id, long_attachment, flaky_allocator(&refusing))
			whole, whole_st = attachment_target(long_id, long_attachment, flaky_allocator(&made))
			want = strings.concatenate({"/gmail/v1/users/me/messages/", long_id, "/attachments/", long_attachment, "?fields=size%2Cdata"}, context.temp_allocator)
		}
		testing.expectf(t, lost == "" && lost_st == .Storage && refusing.calls == 1, "site %d: %v %q", site, lost_st, lost)
		testing.expect_value(t, refusing.refused, len(want))
		testing.expect_value(t, whole_st, Status.Ok)
		testing.expect_value(t, whole, want)
		testing.expect_value(t, made.calls, 1)
	}
}

@(test)
duplicate_keys_escapes_and_depth_are_refused_before_decoding :: proc(t: ^testing.T) {
	accepted := [?]string {
		`{}`,
		`{"a":1,"b":2}`,
		`{"a":{"a":1},"b":{"a":2}}`,
		`[{"a":1},{"a":2}]`,
		`{"a":[{"k":1},{"k":2}],"b":1}`,
		`{"a":"x,\"b\":1","b":"{\"a\":1,\"a\":2}"}`,
	}
	for body in accepted {
		testing.expectf(t, keys_unique(as_bytes(body)), "accepted %s", body)
	}
	rejected := [?]string {
		`{"a":1,"a":2}`,
		`{"a":{"b":1,"b":2}}`,
		`{"a":[{"k":1,"k":2}]}`,
		`{"x":1,"a":{"y":1},"a":3}`,
		// A key written with an escape could name an earlier key.
		`{"a":1,"` + JSON_U + `0061":2}`,
		`{"` + JSON_U + `0061":1,"a":2}`,
		// Unterminated or unbalanced bodies.
		`{"a":1`,
		`{"a`,
		`}`,
		`{"a":1}}`,
	}
	for body in rejected {
		testing.expectf(t, !keys_unique(as_bytes(body)), "rejected %s", body)
	}
	exact := strings.concatenate({strings.repeat("[", MAX_JSON_DEPTH, context.temp_allocator), strings.repeat("]", MAX_JSON_DEPTH, context.temp_allocator)}, context.temp_allocator)
	testing.expect(t, keys_unique(as_bytes(exact)))
	deep := strings.concatenate({strings.repeat("[", MAX_JSON_DEPTH + 1, context.temp_allocator), strings.repeat("]", MAX_JSON_DEPTH + 1, context.temp_allocator)}, context.temp_allocator)
	testing.expect(t, !keys_unique(as_bytes(deep)))
	// The shared parser applies the preflight before the decoder runs.
	_, _, parsed := parse_object(as_bytes(`{"a":1,"a":2}`), 100, context.temp_allocator)
	testing.expect(t, !parsed)
	_, _, parsed = parse_object(as_bytes(`{"a":1,"b":2}`), 100, context.temp_allocator)
	testing.expect(t, parsed)
	_, _, parsed = parse_object(as_bytes(`{"a":1,"b":2}`), 5, context.temp_allocator)
	testing.expect(t, !parsed)
	one_checked_preflight(t)
}

// The one pass of parse_object: the depth limit, the delimiters, escapes and
// keys, and a refusal when a key cannot be recorded.
@(private = "file")
one_checked_preflight :: proc(t: ^testing.T) {
	nested :: proc(arrays: int) -> string {
		return strings.concatenate({`{"a":`, strings.repeat("[", arrays, context.temp_allocator), strings.repeat("]", arrays, context.temp_allocator), `}`}, context.temp_allocator)
	}
	Row :: struct {
		body: string,
		ok:   bool,
	}
	rows := [?]Row {
		{nested(MAX_JSON_DEPTH - 1), true},
		{nested(MAX_JSON_DEPTH), false},
		{`{"a":"\"}]","b":1}`, true},
		{`{"a":"x\"","a":1}`, false},
		{`{"a":{"k":1},"b":{"k":2}}`, true},
		{`{"a":"\x"}`, false},
		{`{"a":"b\"}`, false},
		{`{"a":[1}]`, false},
		{`{"a":{]}}`, false},
		{`[{"a":1}]`, false}, // the top value is an object
	}
	for row in rows {
		before := preflights
		_, _, ok := parse_object(as_bytes(row.body), 4096, context.temp_allocator)
		testing.expectf(t, ok == row.ok, "%s: %v", row.body, ok)
		testing.expectf(t, preflights - before == 1, "%s: %d preflights", row.body, preflights - before)
	}
	for body in ([]string{`{"a":[1}]`, `{"a":{]}}`}) {
		testing.expectf(t, !keys_unique(as_bytes(body)), "preflight accepted %s", body)
	}

	// Enough keys that the key map grows several times, and the same with a
	// repeat of the first key at the end. Each allocation of the preflight is
	// refused in turn.
	keys := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 60 {fmt.sbprintf(&keys, `%s"k%02d":1`, "," if i > 0 else "", i)}
	unique := strings.concatenate({"{", strings.to_string(keys), "}"}, context.temp_allocator)
	late := strings.concatenate({"{", strings.to_string(keys), `,"k00":2}`}, context.temp_allocator)
	for body, which in ([]string{unique, late}) {
		refused := 0
		for at in 0 ..< 64 {
			arena: mem.Dynamic_Arena
			mem.dynamic_arena_init(&arena)
			defer mem.dynamic_arena_destroy(&arena)
			refusal := Refused_At{backing = mem.dynamic_arena_allocator(&arena), at = at}
			decoding := Refused_At{backing = mem.dynamic_arena_allocator(&arena), at = -1}
			scratch := context.temp_allocator
			context.temp_allocator = refused_at(&refusal)
			_, _, ok := parse_object(as_bytes(body), 4096, refused_at(&decoding))
			context.temp_allocator = scratch
			if refusal.hit {
				refused += 1
				testing.expectf(t, !ok, "body %d accepted without allocation %d", which, at)
				testing.expectf(t, decoding.seen == 0, "body %d was decoded without allocation %d", which, at)
				continue
			}
			testing.expect_value(t, ok, which == 0)
			break
		}
		testing.expectf(t, refused >= 2, "body %d: %d refusals, no growth was refused", which, refused)
	}
}

// Refuses one growth of an id set: the at-th request that add_id makes through
// this allocator. Everything else is served.
@(private = "file")
Set_Refusal :: struct {
	backing:  mem.Allocator,
	at, seen: int,
}

@(private = "file")
set_refusal_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Set_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if loc.procedure == "add_id" {
			f.seen += 1
			if f.seen - 1 == f.at {return nil, .Out_Of_Memory}
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
Id_Set :: enum {
	Labels,
	Thread,
	Threads,
}

// 20 entries, so that each set grows more than once, and then the first again.
@(private = "file")
id_body :: proc(route: Id_Set, repeat: bool) -> []u8 {
	b := fresh()
	switch route {
	case .Labels:  strings.write_string(&b, `{"labels":[`)
	case .Thread:  strings.write_string(&b, `{"id":"t1","messages":[`)
	case .Threads: strings.write_string(&b, `{"threads":[`)
	}
	for i in 0 ..< (21 if repeat else 20) {
		if i > 0 {strings.write_byte(&b, ',')}
		n := i % 20
		switch route {
		case .Labels:  fmt.sbprintf(&b, `{{"id":"i%d","name":"x"}}`, n)
		case .Thread:  fmt.sbprintf(&b, `{{"id":"i%d","threadId":"t1"}}`, n)
		case .Threads: fmt.sbprintf(&b, `{{"id":"i%d"}}`, n)
		}
	}
	strings.write_string(&b, "]}")
	return as_bytes(strings.to_string(b))
}

// A set that cannot grow is Storage with nothing written, so an id is never
// forgotten and a repeat never passes.
@(private = "file")
check_id_sets :: proc(t: ^testing.T) {
	for route in Id_Set {
		for repeat in ([]bool{false, true}) {
			body := id_body(route, repeat)
			refused := 0
			for at in 0 ..< 16 {
				out := fresh()
				f := Set_Refusal{backing = context.temp_allocator, at = at}
				st: Status
				{
					context.temp_allocator = {set_refusal_proc, &f}
					switch route {
					case .Labels:  st = project_labels(body, &out)
					case .Thread:  st = project_thread(body, "t1", &out)
					case .Threads: st = project_threads(body, 25, &out)
					}
				}
				if f.seen <= at {
					testing.expectf(t, st == (.Bad_Response if repeat else .Ok), "%v %v: %v", route, repeat, st)
					break
				}
				refused += 1
				testing.expectf(t, st == .Storage && strings.builder_len(out) == 0, "%v %v growth %d: %v", route, repeat, at, st)
			}
			testing.expectf(t, refused >= 2, "%v %v: %d growths were refused", route, repeat, refused)
		}
	}
}

@(test)
profile_projection_keeps_the_four_selected_fields :: proc(t: ^testing.T) {
	out := fresh()
	good := `{"messagesTotal":10,"threadsTotal":4,"emailAddress":"person@example.invalid","historyId":"9","other":1}`
	testing.expect_value(t, project_profile(as_bytes(good), &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"emailAddress":"person@example.invalid","messagesTotal":10,"threadsTotal":4,"historyId":"9"}`)
	strings.builder_reset(&out)
	edge := `{"messagesTotal":2147483647,"threadsTotal":0}`
	testing.expect_value(t, project_profile(as_bytes(edge), &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"messagesTotal":2147483647,"threadsTotal":0}`)
	strings.builder_reset(&out)
	cases := [?]struct {
		label: string,
		body:  string,
	} {
		{"above the count ceiling", `{"messagesTotal":2147483648,"threadsTotal":0}`},
		{"negative", `{"messagesTotal":-1,"threadsTotal":0}`},
		{"text count", `{"messagesTotal":"1","threadsTotal":0}`},
		{"fractional count", `{"messagesTotal":1.5,"threadsTotal":0}`},
		{"missing count", `{"messagesTotal":1}`},
		{"duplicate key", `{"messagesTotal":1,"messagesTotal":2,"threadsTotal":1}`},
		{"not an object", `[]`},
		{"address without an at", `{"messagesTotal":1,"threadsTotal":1,"emailAddress":"abc"}`},
		{"address with two", `{"messagesTotal":1,"threadsTotal":1,"emailAddress":"a@b@c"}`},
		{"address with a space", `{"messagesTotal":1,"threadsTotal":1,"emailAddress":"a @c"}`},
		{"numeric address", `{"messagesTotal":1,"threadsTotal":1,"emailAddress":7}`},
		{"history with a letter", `{"messagesTotal":1,"threadsTotal":1,"historyId":"9a"}`},
		{"history of 21 digits", `{"messagesTotal":1,"threadsTotal":1,"historyId":"123456789012345678901"}`},
		{"numeric history", `{"messagesTotal":1,"threadsTotal":1,"historyId":9}`},
	}
	for c in cases {
		check_refused(t, c.label, project_profile(as_bytes(c.body), &out), .Bad_Response, &out)
	}
	huge := make([]u8, MAX_LIST_BODY + 1, context.temp_allocator)
	check_refused(t, "oversize", project_profile(huge, &out), .Limit, &out)
}

@(test)
labels_projection_keeps_ids_and_names_only :: proc(t: ^testing.T) {
	check_id_sets(t)
	out := fresh()
	good := `{"labels":[{"id":"INBOX","name":"Inbox","type":"system"},{"id":"Label_1","name":"Work é","color":{"x":1}}]}`
	testing.expect_value(t, project_labels(as_bytes(good), &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"labels":[{"id":"INBOX","name":"Inbox","type":"system"},{"id":"Label_1","name":"Work é"}]}`)
	strings.builder_reset(&out)
	full := `{"labels":[{"id":"a","name":"x","type":"user","messageListVisibility":"show","labelListVisibility":"labelShow","color":{"textColor":"#000000","backgroundColor":"#A1b2C3"}}]}`
	testing.expect_value(t, project_labels(as_bytes(full), &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), full)
	strings.builder_reset(&out)
	testing.expect_value(t, project_labels(as_bytes(`{}`), &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"labels":[]}`)
	strings.builder_reset(&out)
	// A name is data. A quote in it is escaped on the way out.
	quoted := `{"labels":[{"id":"x","name":"a\"b"}]}`
	testing.expect_value(t, project_labels(as_bytes(quoted), &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), quoted)
	strings.builder_reset(&out)
	longest := strings.concatenate({`{"labels":[{"id":"x","name":"`, strings.repeat("n", MAX_LABEL_NAME, context.temp_allocator), `"}]}`}, context.temp_allocator)
	testing.expect_value(t, project_labels(as_bytes(longest), &out), Status.Ok)
	strings.builder_reset(&out)
	too_long := strings.concatenate({`{"labels":[{"id":"x","name":"`, strings.repeat("n", MAX_LABEL_NAME + 1, context.temp_allocator), `"}]}`}, context.temp_allocator)
	check_refused(t, "name above the cap", project_labels(as_bytes(too_long), &out), .Bad_Response, &out)
	cases := [?]struct {
		label: string,
		body:  string,
	} {
		{"duplicate id", `{"labels":[{"id":"a","name":"x"},{"id":"a","name":"y"}]}`},
		{"empty name", `{"labels":[{"id":"a","name":""}]}`},
		{"missing name", `{"labels":[{"id":"a"}]}`},
		{"unsafe id", `{"labels":[{"id":"a b","name":"x"}]}`},
		{"path id", `{"labels":[{"id":"a/b","name":"x"}]}`},
		{"invalid encoding", "{\"labels\":[{\"id\":\"a\",\"name\":\"\xff\"}]}"},
		{"list is not an array", `{"labels":{"id":"a"}}`},
		{"item is not an object", `{"labels":["a"]}`},
		{"duplicate key in an item", `{"labels":[{"id":"a","id":"b","name":"x"}]}`},
		{"escaped key", `{"labels":[{"` + JSON_U + `0069d":"a","name":"x"}]}`},
		{"escaped key for name", `{"labels":[{"id":"a","na` + JSON_U + `006de":"x"}]}`},
		{"type with a digit", `{"labels":[{"id":"a","name":"x","type":"a1"}]}`},
		{"numeric visibility", `{"labels":[{"id":"a","name":"x","labelListVisibility":1}]}`},
		{"short colour", `{"labels":[{"id":"a","name":"x","color":{"textColor":"#000"}}]}`},
		{"colour is not an object", `{"labels":[{"id":"a","name":"x","color":"#000000"}]}`},
	}
	for c in cases {
		check_refused(t, c.label, project_labels(as_bytes(c.body), &out), .Bad_Response, &out)
	}
	// Control: the same item with ordinary keys is accepted.
	testing.expect_value(t, project_labels(as_bytes(`{"labels":[{"id":"a","name":"x"}]}`), &out), Status.Ok)
	strings.builder_reset(&out)
	testing.expect_value(t, project_labels(as_bytes(labels_body(MAX_LABELS)), &out), Status.Ok)
	strings.builder_reset(&out)
	check_refused(t, "one label over the cap", project_labels(as_bytes(labels_body(MAX_LABELS + 1)), &out), .Limit, &out)
}

@(test)
thread_projection_binds_every_message_to_the_thread :: proc(t: ^testing.T) {
	out := fresh()
	// Different message ids in one thread are all kept, in provider order.
	good := `{"id":"t1","historyId":"1","messages":[{"id":"m1","threadId":"t1","labelIds":["INBOX"]},{"id":"m2","threadId":"t1"}]}`
	testing.expect_value(t, project_thread(as_bytes(good), "t1", &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"id":"t1","historyId":"1","messages":[{"id":"m1","threadId":"t1"},{"id":"m2","threadId":"t1"}]}`)
	strings.builder_reset(&out)
	with_text := `{"id":"t1","snippet":"s","messages":[{"id":"m1","threadId":"t1","snippet":"one"}]}`
	testing.expect_value(t, project_thread(as_bytes(with_text), "t1", &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), with_text)
	strings.builder_reset(&out)
	cases := [?]struct {
		label: string,
		body:  string,
	} {
		{"repeated message id", `{"id":"t1","messages":[{"id":"m1","threadId":"t1"},{"id":"m1","threadId":"t1"}]}`},
		{"message names another thread", `{"id":"t1","messages":[{"id":"m1","threadId":"t1"},{"id":"m2","threadId":"t2"}]}`},
		{"message without a thread", `{"id":"t1","messages":[{"id":"m1"}]}`},
		{"thread answers for another id", `{"id":"t2","messages":[{"id":"m1","threadId":"t2"}]}`},
		{"missing messages", `{"id":"t1"}`},
		{"empty messages", `{"id":"t1","messages":[]}`},
		{"messages is not an array", `{"id":"t1","messages":{"id":"m1"}}`},
		{"unsafe message id", `{"id":"t1","messages":[{"id":"m 1","threadId":"t1"}]}`},
		{"numeric thread history", `{"id":"t1","historyId":1,"messages":[{"id":"m1","threadId":"t1"}]}`},
		{"numeric message snippet", `{"id":"t1","messages":[{"id":"m1","threadId":"t1","snippet":1}]}`},
		{"duplicate key", `{"id":"t1","id":"t1","messages":[{"id":"m1","threadId":"t1"}]}`},
	}
	for c in cases {
		check_refused(t, c.label, project_thread(as_bytes(c.body), "t1", &out), .Bad_Response, &out)
	}
	testing.expect_value(t, project_thread(as_bytes(thread_body(MAX_THREAD_MESSAGES)), "t1", &out), Status.Ok)
	strings.builder_reset(&out)
	check_refused(t, "one message over the cap", project_thread(as_bytes(thread_body(MAX_THREAD_MESSAGES + 1)), "t1", &out), .Limit, &out)
}

@(test)
threads_projection_checks_pages_tokens_and_repeats :: proc(t: ^testing.T) {
	out := fresh()
	good := `{"threads":[{"id":"t1","snippet":"kept","historyId":"12","other":1},{"id":"t2"}],"nextPageToken":"n1","resultSizeEstimate":5}`
	testing.expect_value(t, project_threads(as_bytes(good), 25, &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"threads":[{"id":"t1","snippet":"kept","historyId":"12"},{"id":"t2"}],"nextPageToken":"n1","resultSizeEstimate":5}`)
	strings.builder_reset(&out)
	testing.expect_value(t, project_threads(as_bytes(`{}`), 25, &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"threads":[]}`)
	strings.builder_reset(&out)
	// Exactly the page size is accepted. One more is not.
	testing.expect_value(t, project_threads(as_bytes(`{"threads":[{"id":"a"},{"id":"b"}]}`), 2, &out), Status.Ok)
	strings.builder_reset(&out)
	check_refused(t, "above the page size", project_threads(as_bytes(`{"threads":[{"id":"a"},{"id":"b"}]}`), 1, &out), .Bad_Response, &out)
	longest := strings.concatenate({`{"nextPageToken":"`, strings.repeat("k", MAX_TEXT, context.temp_allocator), `"}`}, context.temp_allocator)
	testing.expect_value(t, project_threads(as_bytes(longest), 25, &out), Status.Ok)
	strings.builder_reset(&out)
	too_long := strings.concatenate({`{"nextPageToken":"`, strings.repeat("k", MAX_TEXT + 1, context.temp_allocator), `"}`}, context.temp_allocator)
	check_refused(t, "token above the cap", project_threads(as_bytes(too_long), 25, &out), .Bad_Response, &out)
	// A token that is printed can be given back as --after.
	testing.expect_value(t, project_threads(as_bytes(`{"nextPageToken":"a b%c"}`), 25, &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"threads":[],"nextPageToken":"a b%c"}`)
	req, pst := parse({"threads", "list", "--account", "acct1", "--after", "a b%c"})
	testing.expect_value(t, pst, Status.Ok)
	testing.expect_value(t, req.after, "a b%c")
	strings.builder_reset(&out)
	// What is printed, read back and given as --after reaches the request whole.
	// The expected bytes are spelled here, not taken from the encoder.
	Token :: struct {
		token, sent: string,
	}
	most := strings.repeat("k", MAX_TEXT, context.temp_allocator)
	tokens := [?]Token {
		{"a b%c", "a%20b%25c"},
		{" % ", "%20%25%20"},
		{most, most},
		{strings.repeat(" %", MAX_TEXT / 2, context.temp_allocator), strings.repeat("%20%25", MAX_TEXT / 2, context.temp_allocator)},
	}
	for row, i in tokens {
		body := strings.concatenate({`{"nextPageToken":"`, row.token, `"}`}, context.temp_allocator)
		testing.expect_value(t, project_threads(as_bytes(body), 25, &out), Status.Ok)
		value, perr := json.parse(as_bytes(strings.to_string(out)), .JSON, true, context.temp_allocator)
		testing.expect_value(t, perr, json.Error.None)
		object, _ := value.(json.Object)
		printed, _ := object["nextPageToken"].(json.String)
		again, ast := parse({"threads", "list", "--account", "acct1", "--after", string(printed)})
		testing.expect_value(t, ast, Status.Ok)
		target, tst := threads_target(again.first, again.after, again.q, again.has_q, context.temp_allocator)
		testing.expect_value(t, tst, Status.Ok)
		want := strings.concatenate({"/gmail/v1/users/me/threads?maxResults=25&pageToken=", row.sent, "&fields=threads%28id%2Csnippet%2ChistoryId%29%2CnextPageToken%2CresultSizeEstimate"}, context.temp_allocator)
		testing.expectf(t, target == want, "token %d: %d bytes, want %d", i, len(target), len(want))
		strings.builder_reset(&out)
	}
	// One that could not be given back is a bad response.
	for body in ([]string{`{"nextPageToken":"a\nb"}`, `{"nextPageToken":"a` + JSON_U + `0000b"}`, `{"nextPageToken":"a` + JSON_U + `007fb"}`}) {
		check_refused(t, "token with a control byte", project_threads(as_bytes(body), 25, &out), .Bad_Response, &out)
	}
	cases := [?]struct {
		label: string,
		body:  string,
	} {
		{"repeated thread id", `{"threads":[{"id":"t1"},{"id":"t1"}]}`},
		{"empty continuation", `{"threads":[],"nextPageToken":""}`},
		{"numeric continuation", `{"threads":[],"nextPageToken":7}`},
		{"unsafe id", `{"threads":[{"id":"a/b"}]}`},
		{"item is not an object", `{"threads":["t1"]}`},
		{"list is not an array", `{"threads":{"id":"t1"}}`},
		{"duplicate continuation key", `{"nextPageToken":"a","nextPageToken":"b"}`},
		{"negative estimate", `{"resultSizeEstimate":-1}`},
		{"numeric snippet", `{"threads":[{"id":"t1","snippet":1}]}`},
		{"history with a letter", `{"threads":[{"id":"t1","historyId":"x"}]}`},
	}
	for c in cases {
		check_refused(t, c.label, project_threads(as_bytes(c.body), 25, &out), .Bad_Response, &out)
	}
}

@(test)
attachment_projection_checks_size_and_encoding_and_never_echoes_data :: proc(t: ^testing.T) {
	out := fresh()
	good := [?]struct {
		body: string,
		size: int,
	}{{`{"size":3,"data":"YWJj"}`, 3}, {`{"size":2,"data":"YWI="}`, 2}, {`{"size":2,"data":"YWI"}`, 2}, {`{"size":1,"data":"YQ=="}`, 1}, {`{"size":1,"data":"YQ"}`, 1}, {`{"size":0,"data":""}`, 0}}
	for c in good {
		testing.expect_value(t, project_attachment(as_bytes(c.body), "m1", "a1", &out), Status.Ok)
		wrote := strings.to_string(out)
		testing.expectf(t, strings.has_prefix(wrote, `{"messageId":"m1","id":"a1","size":`), "%s wrote %s", c.body, wrote)
		testing.expectf(t, strings.contains(wrote, strings.concatenate({`"size":`, itoa(c.size), "}"}, context.temp_allocator)), "%s wrote %s", c.body, wrote)
		testing.expect(t, !strings.contains(wrote, "YWJj") && !strings.contains(wrote, "YWI") && !strings.contains(wrote, "YQ"))
		strings.builder_reset(&out)
	}
	cases := [?]struct {
		label: string,
		body:  string,
		want:  Status,
	} {
		{"stated size is larger than the data", `{"size":4,"data":"YWJj"}`, .Bad_Response},
		{"stated size is smaller than the data", `{"size":2,"data":"YWJj"}`, .Bad_Response},
		{"standard alphabet plus", `{"size":3,"data":"YW+j"}`, .Bad_Response},
		{"standard alphabet slash", `{"size":3,"data":"YW/j"}`, .Bad_Response},
		{"one trailing sextet", `{"size":3,"data":"YWJjZ"}`, .Bad_Response},
		{"padding on a full group", `{"size":3,"data":"YWJj===="}`, .Bad_Response},
		{"padding with the wrong length", `{"size":2,"data":"YWI=="}`, .Bad_Response},
		{"short padding", `{"size":1,"data":"YQ="}`, .Bad_Response},
		{"padding only", `{"size":0,"data":"==="}`, .Bad_Response},
		{"whitespace in data", "{\"size\":3,\"data\":\"YWJj\\n\"}", .Bad_Response},
		{"missing data", `{"size":0}`, .Bad_Response},
		{"missing size", `{"data":""}`, .Bad_Response},
		{"negative size", `{"size":-1,"data":""}`, .Bad_Response},
		{"text size", `{"size":"3","data":"YWJj"}`, .Bad_Response},
		{"fractional size", `{"size":3.5,"data":"YWJj"}`, .Bad_Response},
		{"data is not text", `{"size":3,"data":7}`, .Bad_Response},
		{"duplicate size", `{"size":3,"size":3,"data":"YWJj"}`, .Bad_Response},
		{"duplicate data", `{"size":3,"data":"YWJj","data":"YWJj"}`, .Bad_Response},
		{"above the inspection cap", `{"size":15000001,"data":""}`, .Limit},
		{"cap size with no data", `{"size":15000000,"data":""}`, .Bad_Response},
	}
	for c in cases {
		check_refused(t, c.label, project_attachment(as_bytes(c.body), "m1", "a1", &out), c.want, &out)
	}
	huge := make([]u8, MAX_ENVELOPE + 1)
	defer delete(huge)
	check_refused(t, "oversize envelope", project_attachment(huge, "m1", "a1", &out), .Limit, &out)
}

@(private = "file")
itoa :: proc(n: int) -> string {
	b := fresh()
	strings.write_int(&b, n)
	return strings.to_string(b)
}

@(test)
base64url_length_is_exact_for_every_remainder :: proc(t: ^testing.T) {
	good := [?]struct {
		text: string,
		n:    int,
	}{{"", 0}, {"YQ", 1}, {"YQ==", 1}, {"YWI", 2}, {"YWI=", 2}, {"YWJj", 3}, {"YWJjZA", 4}, {"YWJjZA==", 4}, {"-_-_", 3}, {"YWJjZGU", 5}}
	for c in good {
		n, ok := base64url_decoded_len(c.text)
		testing.expectf(t, ok && n == c.n, "%q gave %d %v, want %d", c.text, n, ok, c.n)
	}
	for text in ([]string{"Y", "YQ=", "YQ===", "Y Q", "Y+Q", "Y/Q", "YWJjZ", "====", "=", "YWI==", "YW\x00"}) {
		_, ok := base64url_decoded_len(text)
		testing.expectf(t, !ok, "%q must be refused", text)
	}
	// The metadata read takes the same padding, however it is spelled, as the
	// streaming decoder of save and collection.
	out := fresh()
	for data in ([]string{"YQ==", "YQ=" + JSON_U + "003d", "YQ" + JSON_U + "003D="}) {
		body := strings.concatenate({`{"size":1,"data":"`, data, `"}`}, context.temp_allocator)
		testing.expectf(t, project_attachment(as_bytes(body), "m1", "a1", &out) == .Ok, "%s", data)
		testing.expect_value(t, strings.to_string(out), `{"messageId":"m1","id":"a1","size":1}`)
		strings.builder_reset(&out)
	}
	for data in ([]string{"YWJj" + JSON_U + "003d", "YQ" + JSON_U + "003dAA", "YQ==" + JSON_U + "003d"}) {
		body := strings.concatenate({`{"size":3,"data":"`, data, `"}`}, context.temp_allocator)
		check_refused(t, data, project_attachment(as_bytes(body), "m1", "a1", &out), .Bad_Response, &out)
	}
}

@(test)
malformed_json_is_refused_by_every_projection :: proc(t: ^testing.T) {
	bodies := [?]string{``, `nul`, `{`, `{"a":`, `[]`, `"s"`, `7`, `{"a":1}}`, `}{`, `{"a" 1}`, `{"a":[}`}
	out := fresh()
	for body in bodies {
		raw := as_bytes(body)
		check_refused(t, body, project_profile(raw, &out), .Bad_Response, &out)
		check_refused(t, body, project_labels(raw, &out), .Bad_Response, &out)
		check_refused(t, body, project_thread(raw, "t1", &out), .Bad_Response, &out)
		check_refused(t, body, project_threads(raw, 25, &out), .Bad_Response, &out)
		check_refused(t, body, project_attachment(raw, "m1", "a1", &out), .Bad_Response, &out)
	}
}
