#+test
package gmail

import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
grant :: proc(op: Operation, expires: i64 = 100) -> Grant {
	return Grant{account = "acct1", op = op, readonly = true, expires = expires, store_read = true, store_write = true}
}

@(private = "file")
read_grants := [?]Grant {
	{account = "acct1", op = .Message_Get, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Messages_List, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Messages_Search, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Collect, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Resume, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Digest, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Profile, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Labels, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Thread_Get, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Threads_List, readonly = true, expires = 100, store_read = true, store_write = true},
	{account = "acct1", op = .Attachment_Get, readonly = true, expires = 100, store_read = true, store_write = true},
}

@(private = "file")
trusted :: proc(now: i64 = 10) -> Context {
	return Context{principal = "p1", grants = read_grants[:], now = now}
}

@(test)
parse_accepts_each_read_route :: proc(t: ^testing.T) {
	req, st := parse({"message", "get", "--account", "acct1", "--id", "fixture-1"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.op, Operation.Message_Get)
	testing.expect_value(t, req.id, "fixture-1")
	req, st = parse({"messages", "search", "--account", "acct1", "--q", "from:a b", "--first", "100", "--after", "tok"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.first, 100)
	testing.expect_value(t, req.after, "tok")
	req, st = parse({"messages", "list", "--account", "acct1"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.first, DEFAULT_FIRST)
	_, st = parse({"collect", "--account", "acct1", "--q", "x"})
	testing.expect_value(t, st, Status.Ok)
	_, st = parse({"digest", "--account", "acct1", "--q", "x"})
	testing.expect_value(t, st, Status.Ok)
}

@(test)
parse_refuses_malformed_arguments :: proc(t: ^testing.T) {
	cases := [?][]string {
		{"message", "get", "--account", "acct1"},
		{"message", "get", "--account", "acct1", "--id", "../other"},
		{"message", "get", "--account", "acct1", "--id", "a?fields=all"},
		{"message", "get", "--account", "acct1", "--id", ""},
		{"message", "get", "--id", "x"},
		{"message", "get", "--account", "acct1", "--account", "acct1", "--id", "x"},
		{"message", "get", "--account", "acct1", "--id", "x", "--first", "3"},
		{"messages", "list", "--account", "acct1", "--first", "0"},
		{"messages", "list", "--account", "acct1", "--first", "101"},
		{"messages", "list", "--account", "acct1", "--first", "1x"},
		{"messages", "list", "--account", "acct1", "--bogus", "1"},
		{"messages", "list", "--account", "acct1", "--after"},
		{"messages", "search", "--account", "acct1"},
		{"collect", "--account", "acct1"},
		{"digest", "--account", "acct1", "--q", "x", "--after", "t"},
		{"profile", "--account", "acct1", "--id", "x"},
	}
	for c in cases {
		_, st := parse(c)
		testing.expect_value(t, st, Status.Invalid)
	}
	long := strings.repeat("a", MAX_ID + 1, context.temp_allocator)
	_, st := parse({"message", "get", "--account", "acct1", "--id", long})
	testing.expect_value(t, st, Status.Invalid)
	_, st = parse({"message", "get", "--account", "acct1", "--id", strings.repeat("a", MAX_ID, context.temp_allocator)})
	testing.expect_value(t, st, Status.Ok)
	// A query is refused on the reads that have no use for it, and stays
	// optional on the lists. The same words without it are taken.
	unqueried := [?][]string {
		{"profile", "--account", "acct1"},
		{"labels", "--account", "acct1"},
		{"message", "get", "--account", "acct1", "--id", "m1"},
		{"thread", "get", "--account", "acct1", "--id", "t1"},
		{"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a1"},
	}
	for c in unqueried {
		_, plain := parse(c)
		testing.expectf(t, plain == .Ok, "%v: %v", c, plain)
		queried := make([dynamic]string, context.temp_allocator)
		append(&queried, ..c)
		append(&queried, "--q", "x")
		_, got := parse(queried[:])
		testing.expectf(t, got == .Invalid, "%v: %v", queried[:], got)
	}
	for words in ([]string{"messages", "threads"}) {
		_, without := parse({words, "list", "--account", "acct1"})
		req, with := parse({words, "list", "--account", "acct1", "--q", "x"})
		testing.expect(t, without == .Ok && with == .Ok && req.has_q)
	}
	for words in ([][]string{{"messages", "search"}, {"collect"}, {"resume"}, {"digest"}}) {
		line := make([dynamic]string, context.temp_allocator)
		append(&line, ..words)
		append(&line, "--account", "acct1")
		_, without := parse(line[:])
		append(&line, "--q", "x")
		_, with := parse(line[:])
		testing.expectf(t, without == .Invalid && with == .Ok, "%v: %v %v", words, without, with)
	}

	big := strings.repeat("q", MAX_TEXT + 1, context.temp_allocator)
	_, st = parse({"messages", "search", "--account", "acct1", "--q", big})
	testing.expect_value(t, st, Status.Invalid)
	check_text_encoding(t)
}

// A query or token is valid UTF-8. A lone continuation byte and a cut sequence
// are refused while the arguments are read, before anything is done.
@(private = "file")
check_text_encoding :: proc(t: ^testing.T) {
	for value in ([]string{"\x80", "ok\xbf", "a\xc3", "\xe2\x82"}) {
		for words in ([]string{"messages", "threads"}) {
			for flag in ([]string{"--q", "--after"}) {
				_, st := parse({words, "list", "--account", "acct1", flag, value})
				testing.expectf(t, st == .Invalid, "%s %s of %d bytes: %v", words, flag, len(value), st)
			}
		}
	}
	// The limit counts bytes: two byte letters fill it and one byte more is over.
	full := strings.concatenate({strings.repeat("\u00e9", MAX_TEXT / 2, context.temp_allocator), strings.repeat("a", MAX_TEXT % 2, context.temp_allocator)}, context.temp_allocator)
	req, st := parse({"messages", "list", "--account", "acct1", "--q", full})
	testing.expect(t, st == .Ok && req.q == full && len(req.q) == MAX_TEXT)
	_, st = parse({"messages", "list", "--account", "acct1", "--q", strings.concatenate({full, "a"}, context.temp_allocator)})
	testing.expect_value(t, st, Status.Invalid)
	target, tst := list_target(25, "\u00e9\u20ac %", "\u00fc", true, context.temp_allocator)
	testing.expect_value(t, tst, Status.Ok)
	testing.expect_value(t, target, "/gmail/v1/users/me/messages?maxResults=25&pageToken=%C3%A9%E2%82%AC%20%25&q=%C3%BC&fields=messages%28id%2CthreadId%29%2CnextPageToken")
}

@(test)
parse_separates_missing_from_denied :: proc(t: ^testing.T) {
	_, st := parse({})
	testing.expect_value(t, st, Status.Missing)
	_, st = parse({"nonsense"})
	testing.expect_value(t, st, Status.Missing)
	_, st = parse({"message", "frobnicate"})
	testing.expect_value(t, st, Status.Missing)
	for name in ([]string{"send", "draft", "mailbox", "raw", "delete", "modify"}) {
		_, st = parse({name, "--account", "acct1"})
		testing.expect_value(t, st, Status.Denied)
	}
}

@(test)
admit_needs_exact_grant_scope_and_time :: proc(t: ^testing.T) {
	req, _ := parse({"message", "get", "--account", "acct1", "--id", "m1"})
	testing.expect_value(t, admit(nil, req, true), Status.Denied)
	empty := Context{principal = "", grants = read_grants[:], now = 1}
	testing.expect_value(t, admit(&empty, req, true), Status.Denied)
	ctx := trusted()
	testing.expect_value(t, admit(&ctx, req, true), Status.Ok)
	// The grant expires at 100. Expiry is exclusive.
	ctx.now = 99
	testing.expect_value(t, admit(&ctx, req, true), Status.Ok)
	ctx.now = 100
	testing.expect_value(t, admit(&ctx, req, true), Status.Denied)
	testing.expect_value(t, authority_of(&ctx, req), Authority.Expired)
	// Another account selector gets nothing.
	other, _ := parse({"message", "get", "--account", "acct2", "--id", "m1"})
	ctx.now = 10
	testing.expect_value(t, admit(&ctx, other, true), Status.Denied)
	// Missing readonly scope.
	weak := [?]Grant{{account = "acct1", op = .Message_Get, readonly = false, expires = 100}}
	wctx := Context{principal = "p1", grants = weak[:], now = 1}
	testing.expect_value(t, admit(&wctx, req, true), Status.Denied)
	// Duplicate matching grants are ambiguous.
	dup := [?]Grant{grant(.Message_Get), grant(.Message_Get)}
	dctx := Context{principal = "p1", grants = dup[:], now = 1}
	testing.expect_value(t, admit(&dctx, req, true), Status.Denied)
}

@(test)
admit_checks_nested_and_store_authority :: proc(t: ^testing.T) {
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	ctx := trusted()
	testing.expect_value(t, admit(&ctx, req, true), Status.Ok)
	// Collection needs list and get reads, not only its own grant.
	only := [?]Grant{grant(.Collect), grant(.Messages_List)}
	octx := Context{principal = "p1", grants = only[:], now = 1}
	testing.expect_value(t, admit(&octx, req, true), Status.Denied)
	nostore := [?]Grant {
		{account = "acct1", op = .Collect, readonly = true, expires = 100, store_write = false},
		grant(.Messages_List),
		grant(.Message_Get),
	}
	nctx := Context{principal = "p1", grants = nostore[:], now = 1}
	testing.expect_value(t, admit(&nctx, req, true), Status.Denied)
	// Expiry of only a nested read still refuses.
	nested := [?]Grant{grant(.Collect), grant(.Messages_List, 5), grant(.Message_Get)}
	xctx := Context{principal = "p1", grants = nested[:], now = 5}
	testing.expect_value(t, admit(&xctx, req, true), Status.Denied)
	collection_grants_are_one_policy(t)
}

// Each grant of a collection omitted, duplicated and expired refuses its
// admission. The three grants together give no standalone nested read. The
// Darwin host test checks that nothing is sent or made then.
@(private = "file")
collection_grants_are_one_policy :: proc(t: ^testing.T) {
	Row :: struct {
		op:   Operation,
		want: []Operation,
	}
	for row in ([]Row{
		{.Collect, {.Collect, .Messages_List, .Message_Get}},
		{.Resume, {.Resume, .Messages_List, .Message_Get}},
		{.Message_Get, {.Message_Get}},
		{.Profile, {.Profile}},
		{.Attachment_Get, {.Attachment_Get}},
		{.Digest, {.Digest}},
	}) {
		storage: [3]Operation
		got := required_grants(row.op, &storage)
		testing.expectf(t, slice.equal(got, row.want), "%v needs %v", row.op, got)
	}
	for command in ([]string{"collect", "resume"}) {
		req, pst := parse({command, "--account", "acct1", "--q", "x"})
		testing.expect_value(t, pst, Status.Ok)
		full := [3]Grant{grant(req.op), grant(.Messages_List), grant(.Message_Get)}
		fctx := Context{principal = "p1", grants = full[:], now = 10}
		testing.expect_value(t, authority_of(&fctx, req), Authority.Granted)
		for i in 0 ..< 3 {
			omitted: [2]Grant
			n := 0
			for g, j in full {
				if j == i {continue}
				omitted[n] = g
				n += 1
			}
			duplicate := [4]Grant{full[0], full[1], full[2], full[i]}
			stale := full
			stale[i].expires = 10
			Bad :: struct {
				grants: []Grant,
				want:   Authority,
			}
			for bad in ([]Bad{{omitted[:], .Denied}, {duplicate[:], .Denied}, {stale[:], .Expired}}) {
				ctx := Context{principal = "p1", grants = bad.grants, now = 10}
				testing.expect_value(t, authority_of(&ctx, req), bad.want)
				testing.expect_value(t, admit(&ctx, req, true), Status.Denied)
			}
		}
		for args in ([][]string{
			{"profile", "--account", "acct1"},
			{"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a1"},
		}) {
			standalone, ast := parse(args)
			testing.expect_value(t, ast, Status.Ok)
			testing.expect_value(t, admit(&fctx, standalone, true), Status.Denied)
		}
	}
}

@(test)
admit_reports_unimplemented_after_authority :: proc(t: ^testing.T) {
	ctx := trusted()
	// Without a transport a read is unimplemented and a digest still runs.
	get, _ := parse({"message", "get", "--account", "acct1", "--id", "m1"})
	testing.expect_value(t, admit(&ctx, get, false), Status.Unimplemented)
	dig, _ := parse({"digest", "--account", "acct1", "--q", "x"})
	testing.expect_value(t, admit(&ctx, dig, false), Status.Ok)
	// Authority is checked first. A route without grants is denied not unimplemented,
	// with or without a transport, for every read route.
	bare := Context{principal = "p1", now = 10}
	all_reads := [?][]string {
		{"message", "get", "--account", "acct1", "--id", "m1"},
		{"profile", "--account", "acct1"},
		{"labels", "--account", "acct1"},
		{"thread", "get", "--account", "acct1", "--id", "t1"},
		{"threads", "list", "--account", "acct1"},
		{"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a1"},
	}
	for args in all_reads {
		req, pst := parse(args)
		testing.expect_value(t, pst, Status.Ok)
		testing.expect_value(t, admit(&bare, req, true), Status.Denied)
		testing.expect_value(t, admit(&bare, req, false), Status.Denied)
		testing.expect_value(t, admit(nil, req, true), Status.Denied)
	}
}

@(test)
parse_accepts_and_refuses_the_five_read_routes :: proc(t: ^testing.T) {
	req, st := parse({"profile", "--account", "acct1"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.op, Operation.Profile)
	req, st = parse({"labels", "--account", "acct1"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.op, Operation.Labels)
	req, st = parse({"thread", "get", "--account", "acct1", "--id", "thread-1"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.op, Operation.Thread_Get)
	testing.expect_value(t, req.id, "thread-1")
	req, st = parse({"threads", "list", "--account", "acct1", "--first", "2", "--after", "tp1", "--q", "x"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.op, Operation.Threads_List)
	testing.expect_value(t, req.first, 2)
	testing.expect_value(t, req.after, "tp1")
	testing.expect_value(t, req.q, "x")
	req, st = parse({"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a1"})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, req.op, Operation.Attachment_Get)
	testing.expect_value(t, req.message, "m1")
	testing.expect_value(t, req.id, "a1")
	cases := [?][]string {
		// An attachment is only reachable through its message.
		{"attachment", "get", "--account", "acct1", "--id", "a1"},
		{"attachment", "get", "--account", "acct1", "--message", "m1"},
		{"attachment", "get", "--account", "acct1", "--message", "../m", "--id", "a1"},
		{"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a?1"},
		{"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a1", "--first", "2"},
		{"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a1", "--after", "t"},
		{"message", "get", "--account", "acct1", "--id", "m1", "--message", "m2"},
		{"thread", "get", "--account", "acct1"},
		{"thread", "get", "--account", "acct1", "--id", "a/b"},
		{"thread", "get", "--account", "acct1", "--id", "t1", "--first", "2"},
		{"thread", "get", "--account", "acct1", "--id", "t1", "--after", "t"},
		{"profile", "--account", "acct1", "--first", "2"},
		{"profile", "--account", "acct1", "--after", "t"},
		{"labels", "--account", "acct1", "--first", "2"},
		{"labels", "--account", "acct1", "--id", "x"},
		{"threads", "list", "--account", "acct1", "--first", "0"},
		{"threads", "list", "--account", "acct1", "--first", "101"},
		{"threads", "list", "--account", "acct1", "--id", "t1"},
		{"threads", "list", "--account", "acct1", "--after"},
		{"threads", "list"},
		{"threads"},
		{"thread"},
		{"attachment"},
	}
	for c in cases {
		_, bad := parse(c)
		testing.expectf(t, bad == .Invalid || bad == .Missing, "%v gave %v", c, bad)
	}
	// Both words of a two word route are required and exact.
	_, st = parse({"threads", "get", "--account", "acct1", "--id", "t1"})
	testing.expect_value(t, st, Status.Missing)
	_, st = parse({"thread", "list", "--account", "acct1"})
	testing.expect_value(t, st, Status.Missing)
}

@(test)
admit_runs_each_new_route_only_with_a_transport :: proc(t: ^testing.T) {
	ctx := trusted()
	routes := [?][]string {
		{"profile", "--account", "acct1"},
		{"labels", "--account", "acct1"},
		{"thread", "get", "--account", "acct1", "--id", "t1"},
		{"threads", "list", "--account", "acct1"},
		{"attachment", "get", "--account", "acct1", "--message", "m1", "--id", "a1"},
	}
	for args in routes {
		req, pst := parse(args)
		testing.expect_value(t, pst, Status.Ok)
		testing.expect(t, has_transport_route(req.op))
		// With the authorized fixture transport the route runs. Without one it is
		// the ordinary refusal and nothing else.
		testing.expectf(t, admit(&ctx, req, true) == .Ok, "%v with a transport", args)
		testing.expectf(t, admit(&ctx, req, false) == .Unimplemented, "%v without a transport", args)
		// Authority comes first at the exact expiry and for another account.
		expired := trusted(100)
		testing.expectf(t, admit(&expired, req, true) == .Denied, "%v at expiry", args)
		other := req
		other.account = "acct2"
		testing.expectf(t, admit(&ctx, other, true) == .Denied, "%v for another account", args)
		// Reads of the store grant nothing here. A grant for another operation does not carry over.
		one := [?]Grant{grant(.Profile)}
		wrong := Context{principal = "p1", grants = one[:], now = 10}
		if req.op != .Profile {
			testing.expectf(t, admit(&wrong, req, true) == .Denied, "%v with only a profile grant", args)
		}
		// Two matching grants are ambiguous and refuse.
		twice := [?]Grant{grant(req.op), grant(req.op)}
		dup := Context{principal = "p1", grants = twice[:], now = 10}
		testing.expectf(t, admit(&dup, req, true) == .Denied, "%v with duplicate grants", args)
	}
	// These routes never need store authority and never touch the store.
	for op in ([]Operation{.Profile, .Labels, .Thread_Get, .Threads_List, .Attachment_Get}) {
		testing.expect(t, !writes_store(op) && !reads_store(op))
	}
	testing.expect(t, !has_transport_route(.None))
}

@(test)
targets_are_exact_and_encoded_once :: proc(t: ^testing.T) {
	target, st := message_target("fixture-1", context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, target, "/gmail/v1/users/me/messages/fixture-1?format=metadata&fields=id%2CthreadId%2Csnippet")
	_, bad := message_target("../other", context.temp_allocator)
	testing.expect_value(t, bad, Status.Invalid)
	list, lst := list_target(25, "tok en", "a&b=c", true, context.temp_allocator)
	testing.expect_value(t, lst, Status.Ok)
	testing.expect_value(t, list, "/gmail/v1/users/me/messages?maxResults=25&pageToken=tok%20en&q=a%26b%3Dc&fields=messages%28id%2CthreadId%29%2CnextPageToken")
	_, big := list_target(101, "", "", false, context.temp_allocator)
	testing.expect_value(t, big, Status.Invalid)
	// Without memory there is no target, never a shortened one.
	f := Flaky{backing = context.temp_allocator, fail_at = 1}
	none, nst := list_target(25, "tok en", "a&b=c", true, flaky_allocator(&f))
	testing.expect_value(t, nst, Status.Storage)
	testing.expect_value(t, none, "")
}

@(test)
message_projection_drops_extra_fields_and_checks_identity :: proc(t: ^testing.T) {
	good := `{"id":"fixture-1","threadId":"thread-1","snippet":"synthetic","payload":{"headers":[{"name":"X"}]}}`
	m, st := project_message(transmute([]u8)good, "fixture-1", context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	b := strings.builder_make(context.temp_allocator)
	message_json(&b, m)
	testing.expect_value(t, strings.to_string(b), `{"id":"fixture-1","threadId":"thread-1","snippet":"synthetic"}`)
	_, st = project_message(transmute([]u8)good, "fixture-2", context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	// The provider may leave out an empty snippet. Another type stays refused.
	missing := `{"id":"fixture-1","threadId":"thread-1"}`
	bare, bare_st := project_message(transmute([]u8)missing, "fixture-1", context.temp_allocator)
	testing.expect_value(t, bare_st, Status.Ok)
	testing.expect_value(t, bare.snippet, "")
	wrong := `{"id":"fixture-1","threadId":"thread-1","snippet":7}`
	_, st = project_message(transmute([]u8)wrong, "fixture-1", context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	empty_thread := `{"id":"fixture-1","threadId":"","snippet":"s"}`
	_, st = project_message(transmute([]u8)empty_thread, "fixture-1", context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	_, st = project_message(transmute([]u8)string("[]"), "fixture-1", context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	huge := make([]u8, MAX_METADATA + 1, context.temp_allocator)
	_, st = project_message(huge, "fixture-1", context.temp_allocator)
	testing.expect_value(t, st, Status.Limit)
	deep := strings.repeat("[", MAX_JSON_DEPTH + 1, context.temp_allocator)
	_, st = project_message(transmute([]u8)deep, "fixture-1", context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
}

@(test)
list_projection_checks_tokens_and_counts :: proc(t: ^testing.T) {
	body := `{"messages":[{"id":"a","threadId":"t1","extra":1},{"id":"b","threadId":"t1"}],"nextPageToken":"n1"}`
	refs, next, st := project_refs(transmute([]u8)body, 25, context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, len(refs), 2)
	testing.expect_value(t, next, "n1")
	_, _, st = project_refs(transmute([]u8)body, 1, context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	empty_token := `{"messages":[],"nextPageToken":""}`
	_, _, st = project_refs(transmute([]u8)empty_token, 25, context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	last := `{}`
	refs, next, st = project_refs(transmute([]u8)last, 25, context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, len(refs), 0)
	testing.expect_value(t, next, "")
	// A token that is taken can be given back as --after, byte for byte.
	longest := strings.repeat("a", MAX_TEXT, context.temp_allocator)
	for token in ([]string{"a b%c", longest}) {
		page := strings.concatenate({`{"nextPageToken":"`, token, `"}`}, context.temp_allocator)
		_, got, gst := project_refs(transmute([]u8)page, 25, context.temp_allocator)
		testing.expectf(t, gst == .Ok && got == token, "token of %d bytes: %v", len(token), gst)
		req, pst := parse({"messages", "list", "--account", "acct1", "--after", got})
		testing.expect_value(t, pst, Status.Ok)
		testing.expect_value(t, req.after, token)
		_, tst := list_target(req.first, req.after, req.q, req.has_q, context.temp_allocator)
		testing.expect_value(t, tst, Status.Ok)
	}
	// One that could not be given back is a bad response.
	over := strings.concatenate({`"`, longest, `a"`}, context.temp_allocator)
	for value in ([]string{`"a\nb"`, `"a` + JSON_U + `0000b"`, `"a` + JSON_U + `007fb"`, over, `7`}) {
		page := strings.concatenate({`{"nextPageToken":`, value, `}`}, context.temp_allocator)
		_, got, bst := project_refs(transmute([]u8)page, 25, context.temp_allocator)
		testing.expectf(t, bst == .Bad_Response && got == "", "token %d bytes: %v", len(value), bst)
	}
}

// Refuses one allocation, the one with index at, and passes every other one on.
@(private)
Refused_At :: struct {
	backing:  mem.Allocator,
	at, seen: int,
	hit:      bool,
}

@(private)
refused_at :: proc(r: ^Refused_At) -> mem.Allocator {
	return {refused_at_proc, r}
}

@(private = "file")
refused_at_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refused_At)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			r.seen += 1
			if r.seen - 1 == r.at {
				r.hit = true
				return nil, .Out_Of_Memory
			}
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A stream that takes what each step says; after the steps, everything.
@(private = "file")
Stream :: struct {
	steps: []struct {
		n:      int,
		result: Write_Result,
	},
	at:    int,
	taken: [64]u8,
	len:   int,
}

@(private = "file")
stream_write :: proc(ctx: rawptr, data: []u8) -> (int, Write_Result) {
	s := (^Stream)(ctx)
	n, result := len(data), Write_Result.Wrote
	if s.at < len(s.steps) {
		n, result = s.steps[s.at].n, s.steps[s.at].result
		s.at += 1
	}
	if result == .Wrote && n > 0 && n <= len(data) {s.len += copy(s.taken[s.len:], data[:n])}
	return n, result
}

// Short writes and interruptions arrive once and whole; a failure and no
// progress end the delivery.
@(private = "file")
check_delivery :: proc(t: ^testing.T) {
	Step :: type_of(Stream{}.steps[0])
	Row :: struct {
		steps: []Step,
		want:  bool,
		taken: string,
	}
	for row in ([]Row{
		{{}, true, "abcdefgh\n"},
		{{{3, .Wrote}, {0, .Interrupted}, {1, .Wrote}}, true, "abcdefgh\n"},
		{{{3, .Wrote}, {0, .Failed}}, false, "abc"},
		{{{3, .Wrote}, {0, .Wrote}}, false, "abc"},
		{{{100, .Wrote}}, false, ""},
		{{{-1, .Wrote}}, false, ""},
	}) {
		stream := Stream{steps = row.steps}
		testing.expect_value(t, deliver({stream_write, &stream}, "abcdefgh\n"), row.want)
		testing.expect_value(t, string(stream.taken[:stream.len]), row.taken)
	}
}

// A line with escapes is published whole, after what was there, or not at all.
@(private = "file")
check_whole_lines :: proc(t: ^testing.T) {
	write :: proc(b: ^strings.Builder) {
		strings.write_string(b, "{\"data\":")
		for _ in 0 ..< 40 {write_json_string(b, "q\"\\\n\x01 and more text")}
		strings.write_string(b, "}\n")
	}
	plain := strings.builder_make(context.temp_allocator)
	write(&plain)
	want := strings.concatenate({"kept|", strings.to_string(plain)}, context.temp_allocator)
	done := false
	for at in 0 ..< 64 {
		refusal := Refused_At{backing = context.allocator, at = at}
		out := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out)
		strings.write_string(&out, "kept|")
		line: Output
		testing.expect(t, output_init(&line, refused_at(&refusal)))
		defer output_destroy(&line)
		write(&line.text)
		committed := output_commit(&line, &out)
		testing.expect_value(t, committed, !refusal.hit)
		testing.expect_value(t, strings.to_string(out), "kept|" if refusal.hit else want)
		if !refusal.hit {
			done = true
			break
		}
	}
	testing.expect(t, done, "the refusals never ended")

	// A destination that cannot grow takes nothing of a line that does not fit.
	room: [12]u8
	full := strings.builder_from_bytes(room[:])
	strings.write_string(&full, "kept|")
	line: Output
	testing.expect(t, output_init(&line))
	defer output_destroy(&line)
	strings.write_string(&line.text, "longer than what is left")
	testing.expect(t, !output_commit(&line, &full))
	testing.expect_value(t, strings.to_string(full), "kept|")
	testing.expect_value(t, write_failure(&full, .Storage), 5)
	testing.expect_value(t, strings.to_string(full), "kept|")
}

// The rows of one page: each id with its t- and s- fields. ok is false, and
// there are no rows, when the slice or a field had no memory.
@(private)
items :: proc(ids: ..string) -> (rows: []Item, ok: bool) {
	out, err := make([]Item, len(ids), context.temp_allocator)
	if err != nil {return nil, false}
	for id, i in ids {
		thread, terr := strings.concatenate({"t-", id}, context.temp_allocator)
		snippet, serr := strings.concatenate({"s-", id}, context.temp_allocator)
		if terr != nil || serr != nil {return nil, false}
		out[i] = Item{id, thread, snippet}
	}
	return out, true
}

// Admits one read and commits its page. Invalid: the rows had no memory, and
// nothing was admitted or offered.
@(private = "file")
step :: proc(c: ^Collection, ids: []string, next: string, auth: Authority = .Granted, cancelled := false) -> Status {
	rows, built := items(..ids)
	if !built {return .Invalid}
	st := page_admit(c, auth, cancelled)
	if st != .Ok {return st}
	return page_commit(c, Page{gen = c.gen, cursor = c.cursor, items = rows, next = next}, auth, cancelled)
}

// Everything a collection holds. ids are its rows in their order of storage and
// consumed the cursor history in the order of the commits.
@(private)
Held :: struct {
	ids, consumed: []string,
	cursor:        string,
	gen, calls:    u64,
	done:          bool,
}

// Whether c holds exactly this: no other row, field, cursor or read.
@(private)
holds :: proc(c: ^Collection, want: Held) -> bool {
	if c.gen != want.gen || c.calls != want.calls || c.done != want.done || c.cursor != want.cursor {return false}
	if len(c.attachments) != 0 || len(c.rows) != len(want.ids) || len(c.cursors) != len(want.consumed) {return false}
	for id, i in want.ids {
		r := c.rows[i]
		if r.id != id || !strings.has_prefix(r.thread, "t-") || r.thread[2:] != id || !strings.has_prefix(r.snippet, "s-") || r.snippet[2:] != id {return false}
	}
	for tok, i in want.consumed {
		if c.cursors[i] != tok {return false}
	}
	return true
}

@(private)
expect_holds :: proc(t: ^testing.T, c: ^Collection, want: Held, loc := #caller_location) -> bool {
	return testing.expectf(t, holds(c, want), "rows %v, history %v, cursor %q, gen %d, calls %d, done %v; want %v",
		c.rows[:], c.cursors[:], c.cursor, c.gen, c.calls, c.done, want, loc = loc)
}

// Each allocation of the rows refused in turn, the slice and both fields of the
// first two rows: no rows come out, and a step neither admits nor commits.
@(private = "file")
check_items :: proc(t: ^testing.T) {
	none, empty := items()
	testing.expect(t, empty && len(none) == 0)
	rows, built := items("A", "B")
	testing.expect(t, built && len(rows) == 2 && rows[0] == Item{"A", "t-A", "s-A"} && rows[1] == Item{"B", "t-B", "s-B"})
	scratch := context.temp_allocator
	for at in 1 ..= 5 {
		f := Flaky{backing = scratch, fail_at = at}
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		context.temp_allocator = flaky_allocator(&f)
		out, ok := items("A", "B")
		f.calls = 0
		st := step(&c, {"A", "B"}, "p2")
		context.temp_allocator = scratch
		testing.expectf(t, !ok && out == nil && f.refused > 0, "allocation %d gave rows", at)
		testing.expectf(t, st == .Invalid, "allocation %d: %v", at, st)
		expect_holds(t, &c, {})
	}
}

// The evidence that the gate asks of a seeded defect. Each line is logged only
// for the outcome that the defect alone can produce, on a collection of its own:
// another refusal, such as Stale, or a setup that fails logs something else.
@(private = "file")
check_duplicate_union :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	first := step(&c, {"A", "B"}, "p2")
	second := step(&c, {"B"}, "")
	if !testing.expect(t, first == .Ok && second == .Ok, "the union was not set up") {return}
	repeated := false
	for i in 1 ..< len(c.rows) {
		if c.rows[i - 1].id == c.rows[i].id {repeated = true}
	}
	testing.expect(t, !repeated, "gmail behavior: a repeated message is stored twice")
}

// A collection of one message A then B, at cursor p3 with p2 consumed.
@(private = "file")
two_pages :: proc(t: ^testing.T, c: ^Collection) -> bool {
	first := step(c, {"A"}, "p2")
	second := step(c, {"B"}, "p3")
	return testing.expect(t, first == .Ok && second == .Ok, "the two pages were not set up")
}

// One refusal for each defect that drops a guard of page_admit or page_commit.
@(private = "file")
check_refusal_evidence :: proc(t: ^testing.T) {
	x, built := items("X")
	if !testing.expect(t, built, "there are no items") {return}
	{
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		if !two_pages(t, &c) {return}
		got := page_admit(&c, .Denied, false)
		testing.expect(t, got != .Ok, "gmail behavior: a denied read was admitted")
	}
	{
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		if !two_pages(t, &c) {return}
		got := page_admit(&c, .Granted, true)
		testing.expect(t, got != .Ok, "gmail behavior: a cancelled read was admitted")
	}
	{
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		if !two_pages(t, &c) {return}
		got := page_commit(&c, Page{gen = c.gen, cursor = c.cursor, items = x, next = "p2"}, .Granted, false)
		testing.expect(t, got != .Ok, "gmail behavior: a page that repeats a cursor was committed")
	}
	{
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		if !two_pages(t, &c) {return}
		got := page_commit(&c, Page{gen = c.gen, cursor = c.cursor, items = x, next = "p9"}, .Granted, true)
		testing.expect(t, got != .Cancelled || c.cursor == "p3", "gmail behavior: a late cancellation moved the cursor")
	}
}

@(test)
pages_commit_the_union_and_advance_once :: proc(t: ^testing.T) {
	check_duplicate_union(t)
	check_items(t)
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	testing.expect_value(t, step(&c, {"A", "B"}, "p2"), Status.Ok)
	expect_holds(t, &c, {ids = {"A", "B"}, cursor = "p2", gen = 1, calls = 1})
	testing.expect_value(t, step(&c, {"B", "C", "C"}, ""), Status.Ok)
	all := Held{ids = {"A", "B", "C"}, consumed = {"p2"}, gen = 2, calls = 2, done = true}
	expect_holds(t, &c, all)
	testing.expect_value(t, step(&c, {"D"}, ""), Status.Complete)
	expect_holds(t, &c, all)

	// The comparison refuses as many rows under another name, another history
	// and one read too many.
	other := all
	other.ids = {"A", "B", "D"}
	testing.expect(t, !holds(&c, other))
	other = all
	other.consumed = {"p3"}
	testing.expect(t, !holds(&c, other))
	other = all
	other.calls = 3
	testing.expect(t, !holds(&c, other))
}

@(test)
every_refusal_preserves_rows_and_head :: proc(t: ^testing.T) {
	check_refusal_evidence(t)
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	testing.expect_value(t, step(&c, {"A"}, "p2"), Status.Ok)
	expect_holds(t, &c, {ids = {"A"}, cursor = "p2", gen = 1, calls = 1})
	testing.expect_value(t, step(&c, {"B"}, "p3"), Status.Ok)
	// Only the count of admitted reads moves from here on.
	want := Held{ids = {"A", "B"}, consumed = {"p2"}, cursor = "p3", gen = 2, calls = 2}
	expect_holds(t, &c, want)
	x, built := items("X")
	if !testing.expect(t, built, "there are no items") {return}
	gen := c.gen
	// A read that is not admitted is not charged.
	testing.expect_value(t, step(&c, {"X"}, "p4", .Denied), Status.Denied)
	expect_holds(t, &c, want)
	testing.expect_value(t, step(&c, {"X"}, "p4", .Expired), Status.Denied)
	expect_holds(t, &c, want)
	testing.expect_value(t, step(&c, {"X"}, "p4", .Granted, true), Status.Cancelled)
	expect_holds(t, &c, want)
	// A cursor cycle back to p2, an earlier consumed token, is refused.
	testing.expect_value(t, step(&c, {"X"}, "p2"), Status.Cycle)
	want.calls = 3
	expect_holds(t, &c, want)
	// A self cycle is refused.
	testing.expect_value(t, step(&c, {"X"}, "p3"), Status.Cycle)
	want.calls = 4
	expect_holds(t, &c, want)
	// Stale generation and stale cursor are refused.
	stale := page_commit(&c, Page{gen = gen - 1, cursor = c.cursor, items = x, next = "p9"}, .Granted, false)
	testing.expect_value(t, stale, Status.Stale)
	expect_holds(t, &c, want)
	stale = page_commit(&c, Page{gen = gen, cursor = "p1", items = x, next = "p9"}, .Granted, false)
	testing.expect_value(t, stale, Status.Stale)
	expect_holds(t, &c, want)
	// Authority lost between the read and the commit.
	testing.expect_value(t, page_admit(&c, .Granted, false), Status.Ok)
	want.calls = 5
	late := page_commit(&c, Page{gen = gen, cursor = c.cursor, items = x, next = "p9"}, .Expired, false)
	testing.expect_value(t, late, Status.Denied)
	expect_holds(t, &c, want)
	// Cancellation observed after the read and before the commit.
	cancel_late := page_commit(&c, Page{gen = gen, cursor = c.cursor, items = x, next = "p9"}, .Granted, true)
	testing.expect_value(t, cancel_late, Status.Cancelled)
	expect_holds(t, &c, want)
	// Inconsistent identity of one message is refused.
	clash := [?]Item{{"A", "other-thread", "s-A"}}
	bad := page_commit(&c, Page{gen = gen, cursor = c.cursor, items = clash[:], next = "p9"}, .Granted, false)
	testing.expect_value(t, bad, Status.Duplicate)
	expect_holds(t, &c, want)
}

@(test)
digest_is_stable_across_arrival_order :: proc(t: ^testing.T) {
	a := collection_make(context.allocator)
	defer collection_destroy(&a)
	b := collection_make(context.allocator)
	defer collection_destroy(&b)
	testing.expect_value(t, step(&a, {"m2", "m1"}, "x"), Status.Ok)
	testing.expect_value(t, step(&a, {"m3"}, ""), Status.Ok)
	testing.expect_value(t, step(&b, {"m3", "m1"}, "y"), Status.Ok)
	testing.expect_value(t, step(&b, {"m2", "m1"}, ""), Status.Ok)
	da := digest(&a, context.temp_allocator)
	db := digest(&b, context.temp_allocator)
	testing.expect_value(t, da, db)
	testing.expect(t, strings.contains(da, `"messages":3`))
	testing.expect(t, strings.contains(da, `"threads":3`))
	testing.expect(t, !strings.contains(da, "\"x\""))
}

@(test)
text_summary_follows_the_reference_bounds :: proc(t: ^testing.T) {
	text := "  Invoice \n\t number   7  "
	testing.expect_value(t, text_summary(transmute([]u8)text, context.temp_allocator), "Invoice number 7")
	// A code point split by the 256000 byte cap is dropped.
	data := make([]u8, MAX_TEXT_PREFIX + 1, context.temp_allocator)
	for i in 0 ..< len(data) {data[i] = 'a'}
	data[MAX_TEXT_PREFIX - 1] = 0xE3
	data[MAX_TEXT_PREFIX] = 0x81
	out := text_summary(data, context.temp_allocator)
	testing.expect_value(t, len(out), MAX_SUMMARY_SCALARS)
	cut := []u8{'o', 'k', 0xE3, 0x81}
	testing.expect_value(t, text_summary(cut, context.temp_allocator), "ok")
	// An invalid interior byte is replaced.
	bad := []u8{'a', 0xFF, 'b'}
	testing.expect_value(t, text_summary(bad, context.temp_allocator), "a�b")
	// Precedence is billing, contract, incident, report.
	testing.expect_value(t, classify_text("Quarterly REPORT of an INCIDENT under CONTRACT with INVOICE"), "billing")
	testing.expect_value(t, classify_text("contract incident report"), "contract")
	testing.expect_value(t, classify_text("incident report"), "incident_report")
	testing.expect_value(t, classify_text("a report"), "report")
	testing.expect_value(t, classify_text("hello"), "text_attachment")
}

@(test)
shipping_status_codes_are_distinct :: proc(t: ^testing.T) {
	check_delivery(t)
	check_whole_lines(t)
	testing.expect_value(t, exit_code(.Ok), 0)
	testing.expect_value(t, exit_code(.Missing), 2)
	testing.expect_value(t, exit_code(.Invalid), 2)
	testing.expect_value(t, exit_code(.Denied), 3)
	testing.expect_value(t, exit_code(.Unimplemented), 4)
	testing.expect_value(t, exit_code(.Cancelled), 6)
	testing.expect_value(t, exit_code(.Auth), 5)
}

when FIXTURE {
	@(test)
	oauth_fixture_rejects_unsafe_responses :: proc(t: ^testing.T) {
		body, _ := fixture_oauth_response("good")
		tok, exp, st := parse_oauth(body, 10)
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, tok, FIXTURE_TOKEN)
		testing.expect_value(t, exp, i64(3610))
		for name in ([]string{"overprivileged", "expired"}) {
			b, _ := fixture_oauth_response(name)
			_, _, st = parse_oauth(b, 10)
			testing.expect_value(t, st, Status.Denied)
		}
		for name in ([]string{"empty_token", "no_token", "wrong_type", "mismatched", "malformed"}) {
			b, _ := fixture_oauth_response(name)
			_, _, st = parse_oauth(b, 10)
			testing.expect(t, st != .Ok)
		}
	}
}
