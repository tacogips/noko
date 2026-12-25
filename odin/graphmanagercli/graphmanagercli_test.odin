#+test
package graphmanagercli

import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
ZEROS :: "0000000000000000000000000000000000000000000000000000000000000000"

@(test)
commands_parse_in_any_order_and_refuse_ambiguity :: proc(t: ^testing.T) {
	for word in ([]string{WORD_RETRY, WORD_RETRY_DELIVERY, WORD_REPLAY}) {
		before := parse(word, {"c", "--workflow", "w", "--execution", "7"})
		after := parse(word, {"--execution", "7", "--workflow", "w", "--communication-id", "c"})
		testing.expect(t, before.kind == .Run && after.kind == .Run, word)
		testing.expect_value(t, target_of(before), "c")
		testing.expect_value(t, target_of(after), "c")
	}
	dashed := parse(WORD_SEND, {"--message", "--not-an-option", "--workflow", "w", "--execution", "7"})
	testing.expect(t, dashed.kind == .Run && dashed.values[.Message] == "--not-an-option")
	refused := [][]string {
		{"--workflow", "w", "--execution", "7"},
		{"--store", "/s"},
		{"--message", "m", "--message-file", "f", "--workflow", "w", "--execution", "7"},
		{"--message", "m", "--workflow", "w"},
		{"--message", "m", "--workflow", "--execution", "--execution", "7"},
		{"--message", "m", "--message", "m", "--workflow", "w", "--execution", "7"},
		{"extra", "--message", "m", "--workflow", "w", "--execution", "7"},
		{"--message", "m", "--workflow", "w", "--execution", "7", "--session-store", "/s"},
		{"--message", "m", "--workflow", "w", "--execution", "7", "--output", "jsonl"},
		{"--message", "m", "--workflow", "w", "--execution", "7", "--store", ""},
		{"--message", "m", "--workflow", "w", "--execution", "7", "--reason", "r"},
		{"--message", "m", "--workflow", "w", "--execution", "7", "--actions"},
	}
	for args, i in refused {
		testing.expectf(t, parse(WORD_SEND, args).kind == .Usage, "send form %d was accepted", i)
	}
	testing.expect_value(t, parse(WORD_REPLAY, {}).kind, Kind.Usage)
	testing.expect_value(t, parse(WORD_SESSION, {}).kind, Kind.Usage)
	testing.expect_value(t, parse(WORD_SEND, {}).kind, Kind.Missing_Target)
	testing.expect_value(t, parse(WORD_RETRY, {}).kind, Kind.Missing_Target)
	testing.expect_value(t, parse(WORD_RETRY_DELIVERY, {}).kind, Kind.Missing_Target)
	testing.expect_value(t, parse(WORD_SESSION, {"-h", "junk"}).kind, Kind.Help)
	testing.expect_value(t, parse(WORD_SESSION, {"m", "--help"}).kind, Kind.Usage)
	testing.expect_value(t, parse("session", {"7"}).kind, Kind.Usage)
}

@(test)
help_and_missing_target_keep_the_historical_text :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	testing.expect_value(t, help_text("gql", parse(WORD_SESSION, {"-h"}), a), "Usage: noko gql manager-session <manager-session-id> [options]\nOptions: --output --store\n")
	testing.expect_value(t, help_text("graphql", parse(WORD_SEND, {"--help"}), a), "Usage: noko graphql send-manager-message [options]\nOptions: --workflow --execution --message --message-file --actions --attachments --idempotency-key --manager-session-id --manager-node-exec-id --output --store\n")
	testing.expect_value(t, help_text("graphql", parse(WORD_RETRY, {"-h"}), a), "Usage: noko graphql retry-communication [options]\nOptions: --workflow --execution --communication-id --reason --idempotency-key --manager-session-id --output --store\n")
	body, ok := missing_target(parse(WORD_SEND, {}), a)
	testing.expect(t, ok)
	testing.expect_value(t, body, `{"command":"send-manager-message","error":"graphql send-manager-message requires a persisted session id","exitCode":1,"scope":"graphql"}`)
}

@(test)
only_the_canonical_default_database_names_a_root :: proc(t: ^testing.T) {
	root, ok := default_root("/h", "/h/.noko/nokoapp/sessions/runtime-message-log.sqlite")
	testing.expect(t, ok)
	testing.expect_value(t, root, "/h/.noko/nokoapp/sessions")
	for database in ([]string {
		"/h/.noko/nokoapp/sessions/other.sqlite",
		"/h/.noko/nokoapp/sessions/sub/runtime-message-log.sqlite",
		"/other/.noko/nokoapp/sessions/runtime-message-log.sqlite",
		"/h/x/.noko/nokoapp/sessions/runtime-message-log.sqlite",
		"/srv/runtime-message-log.sqlite",
	}) {
		_, accepted := default_root("/h", database)
		testing.expect(t, !accepted, database)
	}
}

@(test)
one_invocation_dispatches_once_and_only_when_confirmed :: proc(t: ^testing.T) {
	good := Request{valid = true, asked = .Send, issued = .Send, bound = true, run_id = 7, fence = 3, confirmed_run = 7, confirmed_fence = 3}
	cases := [?]struct {
		edit: proc(r: ^Request),
		want: Verdict,
	}{
		{proc(r: ^Request) {r.valid = false}, .Invalid},
		{proc(r: ^Request) {r.issued = .Retry}, .Invalid},
		{proc(r: ^Request) {r.bound = false}, .Unbound},
		{proc(r: ^Request) {r.run_id = 8}, .Wrong_Execution},
		{proc(r: ^Request) {r.confirmed_run, r.run_id = 0, 0}, .Wrong_Execution},
		{proc(r: ^Request) {r.fence = 2}, .Stale_Fence},
		{proc(r: ^Request) {r.confirmed_fence, r.fence = 0, 0}, .Stale_Fence},
	}
	for c, i in cases {
		gate: Gate
		request := good
		c.edit(&request)
		testing.expectf(t, decide(&gate, request) == c.want, "case %d", i)
		testing.expect(t, !gate.spent)
	}
	gate: Gate
	testing.expect_value(t, decide(&gate, good), Verdict.Dispatch)
	testing.expect_value(t, decide(&gate, good), Verdict.Spent)
	read: Gate
	testing.expect_value(t, decide(&read, {valid = true, asked = .Session, issued = .Session, bound = true}), Verdict.Dispatch)
}

@(test)
encoded_variables_preserve_presence_and_escaping :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	send := parse(WORD_SEND, {"--message", `say "hi" \ now`, "--workflow", ZEROS, "--execution", "7"})
	body, ok := encode(send, {message = send.values[.Message], actions = true}, a)
	testing.expect(t, ok)
	text := string(body)
	variables, has_variables := member(text, "variables")
	testing.expect(t, has_variables)
	input, has_input := member(variables, "input")
	testing.expect(t, has_input)
	for pair in ([][2]string{{"message", `"say \"hi\" \\ now"`}, {"actions", "[]"}, {"attachments", "null"}, {"idempotencyKey", "null"}}) {
		value, found := member(input, pair[0])
		testing.expectf(t, found && value == pair[1], "%s is %s", pair[0], value)
	}
	testing.expect(t, !text_safe("a\nb") && !text_safe("\xff") && text_safe("é"))
	testing.expect_value(t, classify_array(" [ ] "), Array_Input.Empty)
	testing.expect_value(t, classify_array("null"), Array_Input.Absent)
	testing.expect_value(t, classify_array("[1]"), Array_Input.Unsupported)
	testing.expect_value(t, classify_array(`{"a":1}`), Array_Input.Unsupported)
	testing.expect_value(t, classify_array("["), Array_Input.Malformed)
}

@(test)
responses_select_one_field_and_never_pass_partial_data :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	read := transmute([]u8)string(`{"data":{"managerSession":{"session":{"b":"}","a":[1,{}]},"messages":[]}}}`)
	selected, failure := decode(read, .Session, a)
	testing.expect_value(t, failure, "")
	testing.expect_value(t, render(selected, false, a), `{"session":{"b":"}","a":[1,{}]},"messages":[]}` + "\n")
	testing.expect_value(t, render(selected, true, a), `session: {"b":"}","a":[1,{}]}` + "\nmessages: []\n")
	cases := [?][2]string {
		{`{"data":{"managerSession":null}}`, SESSION_MISSING},
		{`{"data":{"managerSession":{}},"errors":[{"message":"Manager control refused","extensions":{"code":"INVALID_INPUT"}}]}  `, "INVALID_INPUT:Manager control refused"},
		{`{"errors":[{}]}`, "GRAPHQL_ERROR:GraphQL request failed"},
		{`{"data":{}}`, "GRAPHQL_ERROR:GraphQL request failed"},
		{`{"data":`, "GRAPHQL_ERROR:GraphQL request failed"},
	}
	for c in cases {
		value, line := decode(transmute([]u8)c[0], .Session, a)
		testing.expect_value(t, value, "")
		testing.expect(t, strings.compare(line, c[1]) == 0, c[0])
	}
}
