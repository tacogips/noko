#+test
#+build darwin
package main

// Native tests of the configuration host over real private stores. Each test
// owns a fresh mkdtemp directory under .raven and removes it.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import cg "../../configgraph"
import lc "../../localconfig"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

@(private = "file")
CONFIG_READ_DOC :: `{ configuration { profile revision profiles appearance { colorScheme } } }`
@(private = "file")
CONFIG_WRITE_DOC :: `mutation { updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "DARK"}) { profile revision profiles appearance { colorScheme } } }`
@(private = "file")
CONFIG_INITIAL :: "format=1\nrevision=1\n"
@(private = "file")
CONFIG_UPDATED :: "format=1\nrevision=2\ncolor_scheme=dark\n"

@(private = "file")
Config_Store :: struct {
	root: [posix.PATH_MAX + 1]u8,
	n:    int,
	path: [posix.PATH_MAX + 1]u8,
	data: [lc.MAX_SETTINGS_BYTES]u8,
}

@(private = "file")
config_path :: proc(store: ^Config_Store, rest: string) -> cstring {
	n := copy(store.path[:], store.root[:store.n])
	n += copy(store.path[n:], rest)
	store.path[n] = 0
	return cstring(&store.path[0])
}

@(private = "file")
config_locator :: proc(t: ^testing.T, store: ^Config_Store, name: string) -> lc.Locator {
	loc, r := lc.resolve(string(store.root[:store.n]), name)
	testing.expect_value(t, r, lc.Reason.None)
	return loc
}

// A private root holding the profiles dev and sibling at revision 1.
@(private = "file")
config_store_open :: proc(t: ^testing.T, store: ^Config_Store) {
	parent := posix.realpath(".raven", raw_data(store.root[:]))
	if parent == nil { testing.fail_now(t, "cannot resolve .raven") }
	n := len(string(parent))
	suffix := "/cfg serve-XXXXXX"
	copy(store.root[n:], suffix)
	store.n = n + len(suffix)
	store.root[store.n] = 0
	if posix.mkdtemp(raw_data(store.root[:])) == nil { testing.fail_now(t, "cannot create fixture") }
	for name in ([]string{"dev", "sibling"}) {
		loc := config_locator(t, store, name)
		_, r := lc.init(&loc)
		testing.expect_value(t, r, lc.Reason.None)
	}
}

@(private = "file")
config_store_close :: proc(store: ^Config_Store) {
	for name in ([]string{"/dev/settings", "/sibling/settings"}) { _ = posix.unlink(config_path(store, name)) }
	for name in ([]string{"/dev", "/sibling", ""}) { _ = posix.rmdir(config_path(store, name)) }
}

@(private = "file")
config_settings :: proc(store: ^Config_Store, name := "/dev/settings") -> string {
	fd := posix.open(config_path(store, name), {})
	if fd < 0 { return "" }
	defer posix.close(fd)
	n := posix.read(fd, raw_data(store.data[:]), uint(len(store.data)))
	if n < 0 { return "" }
	return string(store.data[:n])
}

@(private = "file")
config_replace :: proc(t: ^testing.T, store: ^Config_Store, text: string) {
	testing.expect(t, posix.unlink(config_path(store, "/dev/settings")) == .OK)
	fd := posix.open(config_path(store, "/dev/settings"), {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 { testing.fail_now(t, "cannot replace settings") }
	defer posix.close(fd)
	testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK)
	testing.expect(t, int(posix.write(fd, raw_data(text), uint(len(text)))) == len(text))
}

// A server driven to the point where the transport has authenticated a request.
@(private = "file")
config_request_server :: proc(t: ^testing.T, server: ^Config_Server, store: ^Config_Store, grant: cg.Grant) {
	testing.expect(t, config_server_init(server, config_locator(t, store, "dev"), grant))
	testing.expect(t, config_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	testing.expect(t, rs.rs_identify(&server.session, true))
}

@(private = "file")
config_body :: proc(document: string) -> []byte {
	escaped, _ := strings.replace_all(document, `"`, `\"`, context.temp_allocator)
	text := strings.concatenate({`{"query":"`, escaped, `"}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
config_run :: proc(server: ^Config_Server, body: []byte, principal: rawptr = nil) -> (text: string, outcome: gql.Outcome) {
	who := principal if principal != nil else config_principal(server)
	response, err := config_server_execute_proc(rawptr(server), who, body, config_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

@(test)
config_serve_parse_accepts_only_the_exact_forms :: proc(t: ^testing.T) {
	good := []string{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--allow", "read", "--once"}
	opts, help, ok := config_serve_parse(good)
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.grant, cg.Grant.Read)
	testing.expect_value(t, lc.locator_name(&opts.loc), "dev")
	testing.expect_value(t, lc.locator_root(&opts.loc), "/r")
	update := []string{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--allow", "update-appearance", "--once"}
	opts, help, ok = config_serve_parse(update)
	testing.expect(t, ok && !help && opts.grant == .Update_Appearance)
	_, help, ok = config_serve_parse({"--configuration", "--help"})
	testing.expect(t, ok && help)
	bad := [][]string {
		{"--configuration"},
		good[:7],
		{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--allow", "read", "--once", "--once"},
		{"--configuration", "--profile", "dev", "--profile-dir", "/r", "--allow", "read", "--once"},
		{"--configuration", "--profile-dir", "relative", "--profile", "dev", "--allow", "read", "--once"},
		{"--configuration", "--profile-dir", "/r/", "--profile", "dev", "--allow", "read", "--once"},
		{"--configuration", "--profile-dir", "/r", "--profile", "Dev", "--allow", "read", "--once"},
		{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--allow", "write", "--once"},
		{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--allow", "Read", "--once"},
		{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--allow", "read", "--control"},
		{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--once", "--allow", "read"},
		{"--configuration", "--help", "--once"},
	}
	for tail, i in bad {
		_, _, accepted := config_serve_parse(tail)
		testing.expectf(t, !accepted, "case %d", i)
	}
}

@(test)
config_help_matches_the_independent_oracle :: proc(t: ^testing.T) {
	oracle := `usage: noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow read --once
       noko workflow serve --configuration --profile-dir ROOT --profile NAME --allow update-appearance --once
Serve one local profile on 127.0.0.1 over GraphQL. ROOT is an existing private
(0700) absolute directory and NAME matches [a-z][a-z0-9_-]{0,31}, as for
"noko config". Nothing is read from HOME, XDG or the environment, and no other
profile is listed or opened.
grants (exactly one):
  read                 query { configuration { ... } } and nothing else
  update-appearance    mutation updateAppearanceConfiguration and nothing else
stdin carries exactly 64 lowercase hex characters and one LF, then EOF; the
request sends it as "Authorization: Bearer <secret>". On success stdout
receives one line, http://127.0.0.1:PORT/graphql. Exactly one request is
served and any refusal spends it. The server stops after 60 seconds (hard
alarm at 61). Limits: 32 KiB body, 8 KiB document, one root field without
aliases and at most 64 KiB of response.
colorScheme is light, dark or system in any ASCII letter case on input. A
profile without a stored value reads as system.
examples:
  query { configuration { profile revision profiles appearance { colorScheme } } }
  mutation { updateAppearanceConfiguration(input: {expectedProfile: "dev",
    expectedRevision: "1", colorScheme: "DARK"}) { revision appearance { colorScheme } } }
A refused, stale, busy or unconfirmed request answers with a fixed error and no
data. After a lost or uncertain reply, read again with a new launch before
another change.
`
	testing.expect_value(t, CONFIG_SERVE_HELP, oracle)
}

@(test)
config_read_returns_only_the_granted_profile_and_keeps_bytes :: proc(t: ^testing.T) {
	store: Config_Store
	config_store_open(t, &store)
	defer config_store_close(&store)
	server: Config_Server
	config_request_server(t, &server, &store, .Read)
	text, outcome := config_run(&server, config_body(CONFIG_READ_DOC))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"configuration":{"profile":"dev","revision":"1","profiles":["dev"],"appearance":{"colorScheme":"system"}}}}`)
	testing.expect_value(t, server.reads, 1)
	testing.expect_value(t, server.writes, 0)
	testing.expect_value(t, config_settings(&store), CONFIG_INITIAL)
	// The launch is spent.
	again, _ := config_run(&server, config_body(CONFIG_READ_DOC))
	testing.expect(t, strings.contains(again, "FORBIDDEN"), again)
	testing.expect_value(t, server.reads, 1)
	testing.expect(t, rs.rs_finish(&server.session, true))
}

@(test)
config_update_normalizes_and_advances_once :: proc(t: ^testing.T) {
	store: Config_Store
	config_store_open(t, &store)
	defer config_store_close(&store)
	server: Config_Server
	config_request_server(t, &server, &store, .Update_Appearance)
	text, outcome := config_run(&server, config_body(CONFIG_WRITE_DOC))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"updateAppearanceConfiguration":{"profile":"dev","revision":"2","profiles":["dev"],"appearance":{"colorScheme":"dark"}}}}`)
	testing.expect_value(t, server.writes, 1)
	testing.expect_value(t, config_settings(&store), CONFIG_UPDATED)
	testing.expect_value(t, config_settings(&store, "/sibling/settings"), CONFIG_INITIAL)
	// A fresh read launch sees the committed value.
	reader: Config_Server
	config_request_server(t, &reader, &store, .Read)
	seen, _ := config_run(&reader, config_body(CONFIG_READ_DOC))
	testing.expect(t, strings.contains(seen, `"revision":"2"`) && strings.contains(seen, `"colorScheme":"dark"`), seen)

	// Variables and a field subset select the same single write.
	second: Config_Server
	config_request_server(t, &second, &store, .Update_Appearance)
	body := `{"query":"mutation($i: UpdateAppearanceConfigurationInput!) { updateAppearanceConfiguration(input: $i) { revision } }","variables":{"i":{"expectedProfile":"dev","expectedRevision":"2","colorScheme":"SyStEm"}}}`
	subset, so := config_run(&second, transmute([]byte)string(body))
	testing.expect_value(t, so, gql.Outcome.Data)
	testing.expect_value(t, subset, `{"data":{"updateAppearanceConfiguration":{"revision":"3"}}}`)
	testing.expect_value(t, config_settings(&store), "format=1\nrevision=3\ncolor_scheme=system\n")
}

@(test)
config_refused_documents_perform_no_owner_call :: proc(t: ^testing.T) {
	store: Config_Store
	config_store_open(t, &store)
	defer config_store_close(&store)
	update :: proc(input, selection: string) -> string {
		return strings.concatenate({`mutation { updateAppearanceConfiguration(input: {`, input, `}) { `, selection, ` } }`}, context.temp_allocator)
	}
	GOOD :: `expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"`
	refused := []string {
		CONFIG_READ_DOC,
		`{ configurationUnavailable }`,
		`{ __typename }`,
		`mutation { updateAssistantConfiguration { revision } }`,
		update(GOOD, "revision server"),
		update(GOOD, "revision nope @skip(if: true)"),
		update(`expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark", vendor: "x"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "1"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: 1, colorScheme: "dark"`, "revision"),
		update(`expectedProfile: "sibling", expectedRevision: "1", colorScheme: "dark"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "0", colorScheme: "dark"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "01", colorScheme: "dark"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "18446744073709551615", colorScheme: "dark"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "18446744073709551616", colorScheme: "dark"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "1", colorScheme: ""`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "1", colorScheme: " dark"`, "revision"),
		update(`expectedProfile: "dev", expectedRevision: "1", colorScheme: "blue"`, "revision"),
		`mutation { a: updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"}) { revision } }`,
		`mutation { updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"}) { a: revision } }`,
		`mutation { updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"}) @skip(if: true) { revision } }`,
		`mutation { updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"}) { revision } updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"}) { revision } }`,
		`mutation { ...F ...F } fragment F on Mutation { updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"}) { revision } }`,
		`mutation A { updateAppearanceConfiguration(input: {expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"}) { revision } } query B { configurationUnavailable }`,
		`mutation {`,
	}
	for document, i in refused {
		server: Config_Server
		config_request_server(t, &server, &store, .Update_Appearance)
		text, outcome := config_run(&server, config_body(document))
		testing.expectf(t, outcome != .Data && strings.contains(text, "errors"), "case %d: %s", i, text)
		testing.expectf(t, server.writes == 0 && server.reads == 0, "case %d reached the owner", i)
		testing.expectf(t, config_settings(&store) == CONFIG_INITIAL, "case %d changed settings", i)
	}
	// The read grant never admits the mutation.
	reader: Config_Server
	config_request_server(t, &reader, &store, .Read)
	text, outcome := config_run(&reader, config_body(CONFIG_WRITE_DOC))
	testing.expectf(t, outcome != .Data, "%s", text)
	testing.expect(t, reader.writes == 0 && reader.reads == 0)
	testing.expect_value(t, config_settings(&store), CONFIG_INITIAL)
}

@(test)
config_owner_refusals_are_redacted_and_keep_bytes :: proc(t: ^testing.T) {
	store: Config_Store
	config_store_open(t, &store)
	defer config_store_close(&store)
	root := string(store.root[:store.n])

	config_replace(t, &store, "format=1\nrevision=7\n")
	stale: Config_Server
	config_request_server(t, &stale, &store, .Update_Appearance)
	text, outcome := config_run(&stale, config_body(CONFIG_WRITE_DOC))
	testing.expect_value(t, outcome, gql.Outcome.Failed)
	testing.expect_value(t, text, CONFIG_FAILURE_BODY)
	testing.expect_value(t, stale.reason, lc.Reason.Stale)
	testing.expect_value(t, stale.writes, 1)
	testing.expect_value(t, config_settings(&store), "format=1\nrevision=7\n")

	config_replace(t, &store, "garbage\n")
	for grant in ([]cg.Grant{.Read, .Update_Appearance}) {
		server: Config_Server
		config_request_server(t, &server, &store, grant)
		reply, o := config_run(&server, config_body(CONFIG_READ_DOC if grant == .Read else CONFIG_WRITE_DOC))
		testing.expect_value(t, o, gql.Outcome.Failed)
		testing.expect(t, strings.contains(reply, `"data":null`) && !strings.contains(reply, root) && !strings.contains(reply, "garbage"), reply)
		testing.expect_value(t, server.reason, lc.Reason.Invalid)
		testing.expect_value(t, config_settings(&store), "garbage\n")
	}

	config_replace(t, &store, CONFIG_INITIAL)
	held := posix.open(config_path(&store, "/dev"), {})
	testing.expect(t, held >= 0 && config_test_flock(i32(held), 2 | 4) == 0)
	busy: Config_Server
	config_request_server(t, &busy, &store, .Update_Appearance)
	text, _ = config_run(&busy, config_body(CONFIG_WRITE_DOC))
	posix.close(held)
	testing.expect_value(t, text, CONFIG_FAILURE_BODY)
	testing.expect_value(t, busy.reason, lc.Reason.Busy)
	testing.expect_value(t, config_settings(&store), CONFIG_INITIAL)
}

foreign import config_test_libc "system:c"

@(default_calling_convention = "c")
foreign config_test_libc {
	@(private = "file", link_name = "flock")
	config_test_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(test)
config_expired_retired_and_foreign_requests_never_write :: proc(t: ^testing.T) {
	store: Config_Store
	config_store_open(t, &store)
	defer config_store_close(&store)

	expired: Config_Server
	config_request_server(t, &expired, &store, .Update_Appearance)
	expired.start = time.Tick{}
	text, _ := config_run(&expired, config_body(CONFIG_WRITE_DOC))
	testing.expect_value(t, text, CONFIG_FAILURE_BODY)
	testing.expect_value(t, expired.writes, 0)

	retired: Config_Server
	config_request_server(t, &retired, &store, .Update_Appearance)
	cg.gate_retire(&retired.gate)
	_, outcome := config_run(&retired, config_body(CONFIG_WRITE_DOC))
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, retired.writes, 0)

	foreign_server: Config_Server
	config_request_server(t, &foreign_server, &store, .Update_Appearance)
	other: u8
	text, _ = config_run(&foreign_server, config_body(CONFIG_WRITE_DOC), rawptr(&other))
	testing.expect(t, strings.contains(text, "UNAUTHENTICATED"), text)
	testing.expect_value(t, foreign_server.writes, 0)
	testing.expect_value(t, config_settings(&store), CONFIG_INITIAL)
}

@(test)
config_identify_needs_the_exact_host_and_bearer :: proc(t: ^testing.T) {
	store: Config_Store
	config_store_open(t, &store)
	defer config_store_close(&store)
	token := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	good := []transport.Header{{"Host", "127.0.0.1:4000"}, {"Authorization", strings.concatenate({"Bearer ", token}, context.temp_allocator)}}
	bad := [][]transport.Header {
		{good[1]},
		{good[0]},
		{good[0], good[0], good[1]},
		{good[0], good[1], good[1]},
		{{"Host", "localhost:4000"}, good[1]},
		{good[0], {"Authorization", "Bearer 0123"}},
	}
	for headers, i in bad {
		serve: Config_Serve
		config_request_server(t, &serve.server, &store, .Read)
		copy(serve.token[:], token)
		serve.authority_len = copy(serve.authority[:], "127.0.0.1:4000")
		_, ok := config_serve_identify(rawptr(&serve), headers, context.temp_allocator)
		testing.expectf(t, !ok, "case %d", i)
	}
	serve: Config_Serve
	testing.expect(t, config_server_init(&serve.server, config_locator(t, &store, "dev"), .Read))
	testing.expect(t, rs.rs_prepare(&serve.server.session, true) && rs.rs_bind(&serve.server.session, true) && rs.rs_begin(&serve.server.session))
	copy(serve.token[:], token)
	serve.authority_len = copy(serve.authority[:], "127.0.0.1:4000")
	principal, ok := config_serve_identify(rawptr(&serve), good, context.temp_allocator)
	testing.expect(t, ok && principal == config_principal(&serve.server))
}

@(private = "file")
Config_Failing :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
}

@(private = "file")
config_failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Config_Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count >= f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
}

// Fail every allocation from the nth one on. The settings change exactly when
// a success body was handed to the caller.
@(test)
config_allocation_failure_never_publishes_without_a_reply :: proc(t: ^testing.T) {
	store: Config_Store
	config_store_open(t, &store)
	defer config_store_close(&store)
	completed := false
	for n := 1; n <= 512 && !completed; n += 1 {
		config_replace(t, &store, CONFIG_INITIAL)
		server: Config_Server
		config_request_server(t, &server, &store, .Update_Appearance)
		failing := Config_Failing{backing = context.allocator, fail_at = n}
		allocator := mem.Allocator{config_failing_proc, &failing}
		response, err := config_server_execute_proc(rawptr(&server), config_principal(&server), config_body(CONFIG_WRITE_DOC), config_limits(), allocator)
		success := err == .None && response.outcome == .Data && len(response.body) > 0
		testing.expectf(t, config_settings(&store) == (CONFIG_UPDATED if success else CONFIG_INITIAL), "allocation %d", n)
		if response.body != nil { gql.destroy_response(&response, allocator) }
		completed = success && failing.count < n
	}
	testing.expect(t, completed, "the sweep never reached a failure free run")
}

@(test)
config_uncertain_publication_is_never_success :: proc(t: ^testing.T) {
	// Only builds with fault injection can force the directory sync to fail.
	when lc.FAULTS {
		store: Config_Store
		config_store_open(t, &store)
		defer config_store_close(&store)
		server: Config_Server
		config_request_server(t, &server, &store, .Update_Appearance)
		lc.inject_fault(.Dir_Sync)
		text, outcome := config_run(&server, config_body(CONFIG_WRITE_DOC))
		testing.expect_value(t, outcome, gql.Outcome.Failed)
		testing.expect_value(t, text, CONFIG_FAILURE_BODY)
		testing.expect_value(t, server.reason, lc.Reason.Uncertain)
		testing.expect_value(t, config_settings(&store), CONFIG_UPDATED)
	}
}
