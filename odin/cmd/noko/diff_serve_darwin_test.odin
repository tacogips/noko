#+test
#+build darwin
package main

import "core:testing"
import rs "../../runtimesession"
import "../../../vendor/odin-graphql/graphql/transport"

// The byte oracle for `noko workflow serve --session-diff --help`, written here
// independently of DIFF_SERVE_HELP. tests/graphql_diff/check.py carries a second,
// separate copy and compares it with the built executable.
DIFF_HELP_ORACLE :: "usage: noko workflow serve --session-diff LEFT RIGHT --store ROOT --once\n" +
	"Serve one confirmed comparison of two saved runs on 127.0.0.1 over GraphQL.\n" +
	"LEFT and RIGHT are run ids (positive decimals, equal ids compare a run with\n" +
	"itself) and ROOT an absolute private store. The ordered pair and the store are\n" +
	"fixed at launch and no request can name another. Nothing launches, resumes,\n" +
	"repairs or writes a run. stdin carries exactly 64 lowercase hex characters\n" +
	"and one LF, then EOF. The request sends it as\n" +
	"\"Authorization: Bearer <secret>\". On success stdout receives one line,\n" +
	"http://127.0.0.1:PORT/graphql. Exactly one request is served, the server\n" +
	"stops after 60 seconds (hard alarm at 61), and the response is at most 512 KiB.\n" +
	"Query: { sessionDiff {\n" +
	"  left { sessionId revision terminal rows }\n" +
	"  right { sessionId revision terminal rows }\n" +
	"  compatible equal definitionChanged policyChanged terminalChanged\n" +
	"  added removed changed unchanged\n" +
	"  entries { kind step wave item occurrence left right leftFailure rightFailure\n" +
	"            leftAttempt rightAttempt leftIssuances rightIssuances resultChanged } } }\n" +
	"One root field without arguments, no aliases, and a document of at most 8 KiB.\n" +
	"Any valid subset of the fields may be selected. The answer equals the diff of\n" +
	"noko session diff LEFT RIGHT --store ROOT --output json for the same confirmed\n" +
	"heads. Ids, revisions and attempts are decimal strings. The four counts are\n" +
	"null when the definitions are incompatible. A busy, missing, torn, stale or\n" +
	"mismatched run answers with the RESOLVER error and null data, with no read\n" +
	"detail.\n"

@(test)
diff_help_matches_the_independent_oracle :: proc(t: ^testing.T) {
	testing.expect_value(t, DIFF_SERVE_HELP, DIFF_HELP_ORACLE)
	testing.expect_value(t, DIFF_SERVE_USAGE, "usage: noko workflow serve --session-diff LEFT RIGHT --store ROOT --once\n")
}

@(test)
diff_serve_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	opts, help, ok := diff_serve_parse([]string{"--session-diff", "7", "9", "--store", "/private/store", "--once"})
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.left, u64(7))
	testing.expect_value(t, opts.right, u64(9))
	testing.expect_value(t, opts.root, "/private/store")
	// The order is kept and a self comparison is allowed.
	opts, help, ok = diff_serve_parse([]string{"--session-diff", "9", "7", "--store", "/s", "--once"})
	testing.expect(t, ok && !help && opts.left == 9 && opts.right == 7)
	opts, help, ok = diff_serve_parse([]string{"--session-diff", "4", "4", "--store", "/s", "--once"})
	testing.expect(t, ok && !help && opts.left == 4 && opts.right == 4)
	opts, help, ok = diff_serve_parse([]string{"--session-diff", "18446744073709551615", "1", "--store", "/", "--once"})
	testing.expect(t, ok && !help && opts.left == max(u64))
	_, help, ok = diff_serve_parse([]string{"--session-diff", "--help"})
	testing.expect(t, ok && help)
	invalid := [?][]string {
		{}, {"--session-diff"}, {"--session-diff", "1"}, {"--session-diff", "1", "2"},
		{"--session-diff", "1", "2", "--store", "/r"},
		{"--session-diff", "1", "2", "--store", "/r", "--once", "--once"},
		{"--session-diff", "1", "2", "--once", "--store", "/r"},
		{"--session-diff", "1", "--store", "/r", "2", "--once"},
		{"--session-diff", "--store", "/r", "1", "2", "--once"},
		{"--session-diff", "1", "2", "--store", "/r", "--once", "--read"},
		{"--session-diff", "1", "2", "--store", "/r", "--once", "--output", "json"},
		{"--session-diff", "1", "2", "--store", "/r", "--catalog"},
		{"--session-diff", "1", "2", "--store", "/r", "--once", "--runtime", "3"},
		{"--session-diff", "--runtime", "3", "--store", "/r", "--once"},
		{"--session-diff", "0", "2", "--store", "/r", "--once"},
		{"--session-diff", "1", "0", "--store", "/r", "--once"},
		{"--session-diff", "01", "2", "--store", "/r", "--once"},
		{"--session-diff", "1", "+2", "--store", "/r", "--once"},
		{"--session-diff", "-1", "2", "--store", "/r", "--once"},
		{"--session-diff", "1x", "2", "--store", "/r", "--once"},
		{"--session-diff", "1", "18446744073709551616", "--store", "/r", "--once"},
		{"--session-diff", "1", "2", "--store", "relative", "--once"},
		{"--session-diff", "1", "2", "--store", "/r/", "--once"},
		{"--session-diff", "1", "2", "--store", "/r/../s", "--once"},
		{"--session-diff", "1", "2", "--store", "", "--once"},
		{"--session-diff", "1", "2", "--store", "/r", "--store", "/s", "--once"},
		{"--session-diff", "--help", "--once"},
		{"--session-diff", "--help", "1"},
		{"--once", "--session-diff", "1", "2", "--store", "/r"},
		{"1", "2", "--store", "/r", "--once"},
	}
	for form in invalid {
		_, _, valid := diff_serve_parse(form)
		testing.expectf(t, !valid, "%v parsed", form)
	}
}

@(test)
diff_serve_identify_needs_the_launch_bearer_and_wrapper_acceptance :: proc(t: ^testing.T) {
	serve: Diff_Serve
	fake := Fake_Diff_Read{ok = true}
	testing.expect(t, diff_server_init(&serve.server, "/r", 7, 9, fake_diff_read, &fake))
	serve.session = &serve.server.session
	serve.principal = diff_principal(&serve.server)
	for i in 0 ..< CATALOG_SERVE_TOKEN_BYTES { serve.token[i] = 'a' }
	serve.authority_len = catalog_serve_authority(serve.authority[:], 8080)
	good_buf, bad_buf: [7 + CATALOG_SERVE_TOKEN_BYTES]u8
	copy(good_buf[:], "Bearer ")
	copy(bad_buf[:], "Bearer ")
	for i in 0 ..< CATALOG_SERVE_TOKEN_BYTES { good_buf[7 + i] = 'a'; bad_buf[7 + i] = 'a' }
	bad_buf[7 + CATALOG_SERVE_TOKEN_BYTES - 1] = 'b'
	bearer := string(good_buf[:])
	host := "127.0.0.1:8080"
	refused := [?][]transport.Header {
		{{"Host", "localhost:8080"}, {"Authorization", bearer}},
		{{"Host", host}},
		{{"Authorization", bearer}},
		{{"Host", host}, {"Authorization", string(bad_buf[:])}},
		{{"Host", host}, {"Authorization", bearer}, {"Authorization", bearer}},
		{{"Host", host}, {"Host", host}, {"Authorization", bearer}},
		{{"Host", host}, {"Authorization", "Bearer"}},
	}
	for headers in refused {
		_, ok := oneshot_identify(&serve.shot, headers, context.allocator)
		testing.expect(t, !ok)
	}
	// Outside Busy the wrapper refuses identification even for a good bearer.
	good := []transport.Header{{"Host", host}, {"authorization", bearer}}
	_, ok := oneshot_identify(&serve.shot, good, context.allocator)
	testing.expect(t, !ok)
	testing.expect(t, rs.rs_prepare(&serve.server.session, true) && rs.rs_bind(&serve.server.session, true) && rs.rs_begin(&serve.server.session))
	principal, accepted := oneshot_identify(&serve.shot, good, context.allocator)
	testing.expect(t, accepted && principal == diff_principal(&serve.server))
	_, ok = oneshot_identify(nil, good, context.allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, fake.calls, 0)
}
