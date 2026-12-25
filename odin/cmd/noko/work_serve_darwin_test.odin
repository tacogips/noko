#+test
#+build darwin
package main

import "core:testing"
import operator "../../operator"
import rs "../../runtimesession"
import "../../../vendor/odin-graphql/graphql/transport"

// The byte oracle for `noko work serve --help`, written here independently of
// WORK_SERVE_HELP. tests/graphql_work/check.py carries a second, separate copy
// and compares it with the built executable.
WORK_HELP_ORACLE :: "usage: noko work serve --store ROOT --topic TOPIC --once\n" +
	"Serve the committed task list of one topic on 127.0.0.1 over GraphQL. ROOT is\n" +
	"an absolute private work board directory and TOPIC is topic:SLUG. Both are fixed\n" +
	"at launch and no request can name another store or topic. Nothing is created,\n" +
	"repaired, written or launched. stdin carries exactly 64 lowercase hex\n" +
	"characters and one LF, then EOF. The request sends it as\n" +
	"\"Authorization: Bearer <secret>\". On success stdout receives one line,\n" +
	"http://127.0.0.1:PORT/graphql. Exactly one request is served, the server stops\n" +
	"after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n" +
	"Query: { workList { topic storeVersion totalRows truncated\n" +
	"         rows { id anchor title status revision } } }\n" +
	"One root field without arguments and a document of at most 8 KiB. The answer\n" +
	"comes from one committed snapshot, the same read as noko work list --store ROOT\n" +
	"--topic TOPIC --json. storeVersion is that board-wide version, so a change in\n" +
	"another topic can advance it. rows are the first 6 rows of the list in the same\n" +
	"ID order, including the anchor row. totalRows counts all rows and truncated is\n" +
	"true when more than 6 exist. id, storeVersion and revision are decimal strings.\n" +
	"A missing, empty, unregistered, unsafe or corrupt board answers with the\n" +
	"RESOLVER error and null data, with no read detail.\n"

@(test)
work_help_matches_the_independent_oracle :: proc(t: ^testing.T) {
	testing.expect_value(t, WORK_SERVE_HELP, WORK_HELP_ORACLE)
	testing.expect_value(t, WORK_SERVE_USAGE, "usage: noko work serve --store ROOT --topic TOPIC --once\n")
	entry, ok := operator.lookup("noko.work.serve")
	testing.expect(t, ok)
	testing.expect_value(t, entry.syntax, "noko work serve --store ROOT --topic TOPIC --once")
	testing.expect(t, entry.syntax != WORK_SERVE_HELP && entry.offline != WORK_SERVE_HELP)
}

@(test)
work_serve_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	opts, help, ok := work_serve_parse([]string{"--store", "/private/board", "--topic", "topic:ops", "--once"})
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.root, "/private/board")
	testing.expect_value(t, opts.topic, work_topic())
	_, help, ok = work_serve_parse([]string{"--help"})
	testing.expect(t, ok && help)
	invalid := [?][]string {
		{}, {"--store"}, {"--store", "/r"}, {"--store", "/r", "--topic", "topic:ops"},
		{"--store", "/r", "--topic", "topic:ops", "--once", "--once"},
		{"--topic", "topic:ops", "--store", "/r", "--once"},
		{"--store", "/r", "--once", "--topic", "topic:ops"},
		{"--store", "/r", "--topic", "topic:ops", "--once", "--json"},
		{"--store", "/r", "--topic", "topic:ops", "--once", "--write"},
		{"--store", "/r", "--topic", "topic:ops", "--once", "--profile", "local"},
		{"--store", "/r", "--topic", "topic:ops", "--store", "/s"},
		{"--store", "/r", "--topic", "topic:ops", "--topic", "topic:b"},
		{"--store", "/r", "--topic", "ops", "--once"},
		{"--store", "/r", "--topic", "topic:", "--once"},
		{"--store", "/r", "--topic", "topic:Ops", "--once"},
		{"--store", "/r", "--topic", "", "--once"},
		{"--store", "relative", "--topic", "topic:ops", "--once"},
		{"--store", "/r/", "--topic", "topic:ops", "--once"},
		{"--store", "/r/../s", "--topic", "topic:ops", "--once"},
		{"--store", "", "--topic", "topic:ops", "--once"},
		{"--help", "--once"},
		{"--help", "--store", "/r"},
		{"--once", "--store", "/r", "--topic", "topic:ops"},
		{"--catalog"},
	}
	for form in invalid {
		_, _, valid := work_serve_parse(form)
		testing.expectf(t, !valid, "%v parsed", form)
	}
}

@(test)
work_serve_identify_needs_the_launch_bearer_and_wrapper_acceptance :: proc(t: ^testing.T) {
	serve: Work_Serve
	fake := Fake_Work_Read{ok = true}
	testing.expect(t, work_server_init(&serve.server, "/r", work_topic(), fake_work_read, &fake))
	serve.session = &serve.server.session
	serve.principal = work_principal(&serve.server)
	for i in 0 ..< CATALOG_SERVE_TOKEN_BYTES { serve.token[i] = 'b' }
	serve.authority_len = catalog_serve_authority(serve.authority[:], 8081)
	good_buf, bad_buf: [7 + CATALOG_SERVE_TOKEN_BYTES]u8
	copy(good_buf[:], "Bearer ")
	copy(bad_buf[:], "Bearer ")
	for i in 0 ..< CATALOG_SERVE_TOKEN_BYTES { good_buf[7 + i] = 'b'; bad_buf[7 + i] = 'b' }
	bad_buf[7 + CATALOG_SERVE_TOKEN_BYTES - 1] = 'c'
	bearer := string(good_buf[:])
	host := "127.0.0.1:8081"
	refused := [?][]transport.Header {
		{{"Host", "localhost:8081"}, {"Authorization", bearer}},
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
	testing.expect(t, accepted && principal == work_principal(&serve.server))
	_, ok = oneshot_identify(nil, good, context.allocator)
	testing.expect(t, !ok)
}

@(test)
work_group_is_registered_and_pinned :: proc(t: ^testing.T) {
	testing.expect_value(t, int(operator.Operation.Serve_Runtime), 70)
	testing.expect_value(t, int(operator.Operation.Serve_Work), 71)
	entry, ok := operator.at(71)
	testing.expect(t, ok && entry.group == .Work_Service && entry.grant == .Loopback && entry.id == "noko.work.serve")
	testing.expect_value(t, entry.effect, operator.Effects{.Reads_Store, .Listens})
}
