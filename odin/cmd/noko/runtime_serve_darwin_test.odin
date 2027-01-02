#+test
#+build darwin
package main

import "core:testing"
import operator "../../operator"
import rs "../../runtimesession"
import "../../../vendor/odin-graphql/graphql/transport"

// The byte oracle for `noko workflow serve --runtime --help`, written here
// independently of RUNTIME_SERVE_HELP. tests/graphql_runtime/check.py carries a
// second, separate copy and compares it with the built executable.
RUNTIME_HELP_ORACLE :: "usage: noko workflow serve --runtime N --store ROOT --once\n" +
	"Serve one confirmed session receipt on 127.0.0.1 over GraphQL. N is the run id\n" +
	"(a positive decimal) and ROOT an absolute private store. Nothing launches,\n" +
	"resumes, repairs or writes a run. stdin carries exactly 64 lowercase hex\n" +
	"characters and one LF, then EOF; the request sends it as\n" +
	"\"Authorization: Bearer <secret>\". On success stdout receives one line,\n" +
	"http://127.0.0.1:PORT/graphql. Exactly one request is served, the server\n" +
	"stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n" +
	"Query: { sessionStatus { sessionId revision terminal { cause } } }\n" +
	"With --events after --once the one root is instead sessionEvents(after: Int! = 0,\n" +
	"limit: Int! = 32), one confirmed page of the committed journal as\n" +
	"noko session events prints it. after is 0 to 4096 and limit is 1 to 64.\n" +
	"With --models after --once the one root is instead sessionModels, the sealed\n" +
	"model choices of the run as noko workflow model inspect reports them, with no\n" +
	"arguments. It reads the committed prefix once and reveals no digests or paths.\n" +
	"One root field and a document of at most 8 KiB. sessionId and revision are\n" +
	"decimal strings; terminal is null for a confirmed nonterminal receipt,\n" +
	"otherwise its cause. A missing, denied, corrupt or stale receipt answers with\n" +
	"the RESOLVER error and null data, with no read detail.\n"

@(test)
runtime_help_matches_the_independent_oracle :: proc(t: ^testing.T) {
	testing.expect_value(t, RUNTIME_SERVE_HELP, RUNTIME_HELP_ORACLE)
	testing.expect_value(t, RUNTIME_SERVE_USAGE, "usage: noko workflow serve --runtime N --store ROOT --once\n")
	// The operator registry only names the command; it never copies the text.
	entry, ok := operator.lookup("noko.workflow.serve.runtime")
	testing.expect(t, ok)
	testing.expect_value(t, entry.syntax, "noko workflow serve --runtime N --store ROOT --once")
	testing.expect(t, entry.syntax != RUNTIME_SERVE_HELP && entry.offline != RUNTIME_SERVE_HELP)
}

@(test)
runtime_serve_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	opts, help, ok := runtime_serve_parse([]string{"--runtime", "7", "--store", "/private/store", "--once"})
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.run_id, u64(7))
	testing.expect_value(t, opts.root, "/private/store")
	opts, help, ok = runtime_serve_parse([]string{"--runtime", "18446744073709551615", "--store", "/", "--once"})
	testing.expect(t, ok && !help && opts.run_id == max(u64))
	_, help, ok = runtime_serve_parse([]string{"--runtime", "--help"})
	testing.expect(t, ok && help)
	invalid := [?][]string {
		{}, {"--runtime"}, {"--runtime", "7"}, {"--runtime", "7", "--store", "/r"},
		{"--runtime", "7", "--store", "/r", "--once", "--once"},
		{"--runtime", "7", "--once", "--store", "/r"},
		{"--runtime", "--store", "/r", "7", "--once"},
		{"--runtime", "7", "--store", "/r", "--once", "--read"},
		{"--runtime", "7", "--store", "/r", "--catalog"},
		{"--runtime", "7", "--store", "/r", "--once", "--catalog"},
		{"--runtime", "0", "--store", "/r", "--once"},
		{"--runtime", "07", "--store", "/r", "--once"},
		{"--runtime", "+7", "--store", "/r", "--once"},
		{"--runtime", "-7", "--store", "/r", "--once"},
		{"--runtime", "7x", "--store", "/r", "--once"},
		{"--runtime", "18446744073709551616", "--store", "/r", "--once"},
		{"--runtime", "7", "--store", "relative", "--once"},
		{"--runtime", "7", "--store", "/r/", "--once"},
		{"--runtime", "7", "--store", "/r/../s", "--once"},
		{"--runtime", "7", "--store", "", "--once"},
		{"--runtime", "7", "--runtime", "8", "--store", "/r"},
		{"--runtime", "7", "--store", "/r", "--store", "/s"},
		{"--runtime", "--help", "--once"},
		{"--runtime", "--help", "7"},
		{"--once", "--runtime", "7", "--store", "/r"},
		{"7", "--store", "/r", "--once"},
	}
	for form in invalid {
		_, _, valid := runtime_serve_parse(form)
		testing.expectf(t, !valid, "%v parsed", form)
	}
}

@(test)
runtime_serve_identify_needs_the_launch_bearer_and_wrapper_acceptance :: proc(t: ^testing.T) {
	serve: Runtime_Serve
	fake := Fake_Read{ok = true}
	testing.expect(t, runtime_server_init(&serve.server, "/r", 7, fake_read, &fake))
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
		_, ok := runtime_serve_identify(&serve, headers, context.allocator)
		testing.expect(t, !ok)
	}
	// Outside Busy the wrapper refuses identification even for a good bearer.
	good := []transport.Header{{"Host", host}, {"authorization", bearer}}
	_, ok := runtime_serve_identify(&serve, good, context.allocator)
	testing.expect(t, !ok)
	testing.expect(t, rs.rs_prepare(&serve.server.session, true) && rs.rs_bind(&serve.server.session, true) && rs.rs_begin(&serve.server.session))
	principal, accepted := runtime_serve_identify(&serve, good, context.allocator)
	testing.expect(t, accepted && principal == runtime_principal(&serve.server))
	_, ok = runtime_serve_identify(nil, good, context.allocator)
	testing.expect(t, !ok)
}

@(test)
runtime_group_is_registered_and_pinned :: proc(t: ^testing.T) {
	testing.expect_value(t, int(operator.Operation.Document_Detect), 68)
	testing.expect_value(t, int(operator.Operation.Document_Convert), 69)
	testing.expect_value(t, int(operator.Operation.Serve_Runtime), 70)
	entry, ok := operator.at(70)
	testing.expect(t, ok && entry.group == .Runtime && entry.grant == .Loopback && entry.id == "noko.workflow.serve.runtime")
}
