#+test
#+build darwin
package main

// Native tests of the configuration host over real private stores. Each test
// owns a fresh private directory under the fixture temporary parent.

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
	data: [lc.MAX_SETTINGS_BYTES + 1]u8,
}

// The terminated path borrows caller-owned scratch separate from the root.
@(private)
config_fixture_path :: proc(t: ^testing.T, buf: []u8, root, leaf: string) -> (cstring, bool) {
	limit := min(len(buf), posix.PATH_MAX)
	if !testing.expect(t, len(leaf) < limit && len(root) < limit - len(leaf),
		"configuration fixture path is too long") { return nil, false }
	n := copy(buf, root)
	n += copy(buf[n:], leaf)
	buf[n] = 0
	return cstring(&buf[0]), true
}

@(private = "file")
config_path :: proc(t: ^testing.T, store: ^Config_Store, rest: string) -> (cstring, bool) {
	return config_fixture_path(t, store.path[:], string(store.root[:store.n]), rest)
}

@(private = "file")
config_locator :: proc(t: ^testing.T, store: ^Config_Store, name: string) -> (lc.Locator, bool) {
	loc, reason := lc.resolve(string(store.root[:store.n]), name)
	return loc, testing.expect_value(t, reason, lc.Reason.None)
}

// Initialize dev and sibling independently at revision 1 in the caller's root.
@(private = "file")
config_store_init :: proc(t: ^testing.T, store: ^Config_Store, root: string) -> bool {
	store.n = len(root)
	for name in ([]string{"dev", "sibling"}) {
		loc, ok := config_locator(t, store, name)
		if !ok { return false }
		_, reason := lc.init(&loc)
		if !testing.expect_value(t, reason, lc.Reason.None) { return false }
	}
	return true
}

@(private)
config_fixture_read :: proc(t: ^testing.T, path: cstring, buf: []u8) -> (int, bool) {
	fd := posix.open(path, {})
	for fd < 0 && posix.errno() == .EINTR { fd = posix.open(path, {}) }
	if !testing.expect(t, fd >= 0, "cannot open configuration fixture file") { return 0, false }

	used := 0
	closed := false
	{
		defer { closed = testing.expect(t, posix.close(fd) == .OK, "cannot close configuration fixture file") }
		for used < len(buf) {
			remaining := len(buf) - used
			n := posix.read(fd, raw_data(buf[used:]), uint(remaining))
			if n < 0 && posix.errno() == .EINTR { continue }
			if !testing.expect(t, n >= 0, "cannot read configuration fixture file") { return 0, false }
			if n == 0 { break }
			used += int(n)
		}
	}
	return used, closed
}

@(private = "file")
config_settings :: proc(t: ^testing.T, store: ^Config_Store, name := "/dev/settings") -> (string, bool) {
	path, joined := config_path(t, store, name)
	if !joined { return "", false }
	// The extra byte distinguishes an exact-size file from a truncated read.
	n, read := config_fixture_read(t, path, store.data[:])
	if !read || !testing.expect(t, n <= lc.MAX_SETTINGS_BYTES, "settings exceed the fixture read bound") {
		return "", false
	}
	return string(store.data[:n]), true
}

@(private = "file")
config_replace :: proc(t: ^testing.T, store: ^Config_Store, text: string) -> bool {
	path, joined := config_path(t, store, "/dev/settings")
	if !joined { return false }
	if !testing.expect(t, posix.unlink(path) == .OK, "cannot unlink settings") { return false }
	mode := transmute(posix.mode_t)u16(0o600)
	flags: posix.O_Flags = {.CREAT, .EXCL, .WRONLY}
	fd := posix.open(path, flags, mode)
	for fd < 0 && posix.errno() == .EINTR { fd = posix.open(path, flags, mode) }
	if !testing.expect(t, fd >= 0, "cannot replace settings") { return false }

	closed := false
	{
		defer { closed = testing.expect(t, posix.close(fd) == .OK, "cannot close replacement settings") }
		mode_result := posix.fchmod(fd, mode)
		for mode_result != .OK && posix.errno() == .EINTR { mode_result = posix.fchmod(fd, mode) }
		if !testing.expect(t, mode_result == .OK, "cannot set replacement settings mode") { return false }
		used := 0
		for used < len(text) {
			remaining := len(text) - used
			n := posix.write(fd, raw_data(text[used:]), uint(remaining))
			if n < 0 && posix.errno() == .EINTR { continue }
			if !testing.expect(t, n > 0, "cannot write replacement settings") { return false }
			used += int(n)
		}
	}
	return closed
}

// Prepare a request, optionally driving the transport through identification.
@(private = "file")
config_request_server :: proc(t: ^testing.T, server: ^Config_Server, store: ^Config_Store, grant: cg.Grant, identified := true) -> bool {
	loc, ok := config_locator(t, store, "dev")
	if !ok { return false }
	if !testing.expect(t, config_server_init(server, loc, grant), "configuration server init") { return false }
	if !testing.expect(t, config_server_mount_ok(server), "configuration server mount") { return false }
	if !testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true),
		"configuration server prepare and bind") { return false }
	if !testing.expect(t, rs.rs_begin(&server.session), "configuration server begin") { return false }
	return !identified || testing.expect(t, rs.rs_identify(&server.session, true), "configuration server identify")
}

@(private)
config_fixture_text :: proc(t: ^testing.T, parts: []string) -> (string, bool) {
	text, err := strings.concatenate(parts, context.temp_allocator)
	return text, testing.expect(t, err == nil, "cannot concatenate configuration fixture text")
}

@(private)
config_fixture_body :: proc(t: ^testing.T, document: string, variables := "") -> ([]byte, bool) {
	escaped := document
	if strings.contains(document, `"`) {
		replaced: bool
		escaped, replaced = strings.replace_all(document, `"`, `\"`, context.temp_allocator)
		if !testing.expect(t, replaced, "cannot escape configuration fixture request") { return nil, false }
	}
	text: string
	ok: bool
	if variables == "" {
		text, ok = config_fixture_text(t, {`{"query":"`, escaped, `"}`})
	} else {
		text, ok = config_fixture_text(t, {`{"query":"`, escaped, `","variables":`, variables, `}`})
	}
	return transmute([]byte)text, ok
}

@(private = "file")
config_run :: proc(t: ^testing.T, server: ^Config_Server, body: []byte, principal: rawptr = nil) -> (string, gql.Outcome, bool) {
	who := principal if principal != nil else config_principal(server)
	response, err := config_server_execute_proc(rawptr(server), who, body, config_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected, true }
	text, clone_err := strings.clone(string(response.body), context.temp_allocator)
	return text, response.outcome, testing.expect(t, clone_err == nil, "cannot copy configuration fixture reply")
}

@(private = "file")
config_run_document :: proc(t: ^testing.T, server: ^Config_Server, document: string, principal: rawptr = nil) -> (string, gql.Outcome, bool) {
	body, built := config_fixture_body(t, document)
	if !built { return "", .Rejected, false }
	return config_run(t, server, body, principal)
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
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !config_store_init(t, &store, root) { return }
	server: Config_Server
	if !config_request_server(t, &server, &store, .Read) { return }
	text, outcome, ran := config_run_document(t, &server, CONFIG_READ_DOC)
	if !ran { return }
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"configuration":{"profile":"dev","revision":"1","profiles":["dev"],"appearance":{"colorScheme":"system"}}}}`)
	testing.expect_value(t, server.reads, 1)
	testing.expect_value(t, server.writes, 0)
	settings, read := config_settings(t, &store)
	if !read { return }
	testing.expect_value(t, settings, CONFIG_INITIAL)
	// The launch is spent.
	text, _, ran = config_run_document(t, &server, CONFIG_READ_DOC)
	if !ran { return }
	testing.expect(t, strings.contains(text, "FORBIDDEN"), text)
	testing.expect_value(t, server.reads, 1)
	testing.expect(t, rs.rs_finish(&server.session, true))
}

@(test)
config_update_normalizes_and_advances_once :: proc(t: ^testing.T) {
	store: Config_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !config_store_init(t, &store, root) { return }
	server: Config_Server
	if !config_request_server(t, &server, &store, .Update_Appearance) { return }
	text, outcome, ran := config_run_document(t, &server, CONFIG_WRITE_DOC)
	if !ran { return }
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"updateAppearanceConfiguration":{"profile":"dev","revision":"2","profiles":["dev"],"appearance":{"colorScheme":"dark"}}}}`)
	testing.expect_value(t, server.writes, 1)
	settings, read := config_settings(t, &store)
	if !read { return }
	testing.expect_value(t, settings, CONFIG_UPDATED)
	sibling, sibling_read := config_settings(t, &store, "/sibling/settings")
	if !sibling_read { return }
	testing.expect_value(t, sibling, CONFIG_INITIAL)
	// A fresh read launch sees the committed value.
	reader: Config_Server
	if !config_request_server(t, &reader, &store, .Read) { return }
	text, _, ran = config_run_document(t, &reader, CONFIG_READ_DOC)
	if !ran { return }
	testing.expect(t, strings.contains(text, `"revision":"2"`) && strings.contains(text, `"colorScheme":"dark"`), text)

	// Variables and a field subset select the same single write.
	second: Config_Server
	if !config_request_server(t, &second, &store, .Update_Appearance) { return }
	body := `{"query":"mutation($i: UpdateAppearanceConfigurationInput!) { updateAppearanceConfiguration(input: $i) { revision } }","variables":{"i":{"expectedProfile":"dev","expectedRevision":"2","colorScheme":"SyStEm"}}}`
	text, outcome, ran = config_run(t, &second, transmute([]byte)string(body))
	if !ran { return }
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"updateAppearanceConfiguration":{"revision":"3"}}}`)
	settings, read = config_settings(t, &store)
	if !read { return }
	testing.expect_value(t, settings, "format=1\nrevision=3\ncolor_scheme=system\n")
}

@(test)
config_refused_documents_perform_no_owner_call :: proc(t: ^testing.T) {
	store: Config_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !config_store_init(t, &store, root) { return }
	UPDATE_PREFIX :: `mutation { updateAppearanceConfiguration(input: {`
	UPDATE_SUFFIX :: ` } }`
	REVISION_ONLY :: `}) { revision` + UPDATE_SUFFIX
	GOOD :: `expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark"`
	refused := []string {
		CONFIG_READ_DOC,
		`{ configurationUnavailable }`,
		`{ __typename }`,
		`mutation { updateAssistantConfiguration { revision } }`,
		UPDATE_PREFIX + GOOD + `}) { revision server` + UPDATE_SUFFIX,
		UPDATE_PREFIX + GOOD + `}) { revision nope @skip(if: true)` + UPDATE_SUFFIX,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "1", colorScheme: "dark", vendor: "x"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "1"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: 1, colorScheme: "dark"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "sibling", expectedRevision: "1", colorScheme: "dark"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "0", colorScheme: "dark"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "01", colorScheme: "dark"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "18446744073709551615", colorScheme: "dark"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "18446744073709551616", colorScheme: "dark"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "1", colorScheme: ""` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "1", colorScheme: " dark"` + REVISION_ONLY,
		UPDATE_PREFIX + `expectedProfile: "dev", expectedRevision: "1", colorScheme: "blue"` + REVISION_ONLY,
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
		if !config_request_server(t, &server, &store, .Update_Appearance) { return }
		text, outcome, ran := config_run_document(t, &server, document)
		if !ran { return }
		testing.expectf(t, outcome != .Data && strings.contains(text, "errors"), "case %d: %s", i, text)
		testing.expectf(t, server.writes == 0 && server.reads == 0, "case %d reached the owner", i)
		settings, read := config_settings(t, &store)
		if !read { return }
		testing.expectf(t, settings == CONFIG_INITIAL, "case %d changed settings", i)
	}
	// The read grant never admits the mutation.
	reader: Config_Server
	if !config_request_server(t, &reader, &store, .Read) { return }
	text, outcome, ran := config_run_document(t, &reader, CONFIG_WRITE_DOC)
	if !ran { return }
	testing.expectf(t, outcome != .Data, "%s", text)
	testing.expect(t, reader.writes == 0 && reader.reads == 0)
	settings, read := config_settings(t, &store)
	if !read { return }
	testing.expect_value(t, settings, CONFIG_INITIAL)
}

@(test)
config_owner_refusals_are_redacted_and_keep_bytes :: proc(t: ^testing.T) {
	store: Config_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !config_store_init(t, &store, root) { return }

	if !config_replace(t, &store, "format=1\nrevision=7\n") { return }
	stale: Config_Server
	if !config_request_server(t, &stale, &store, .Update_Appearance) { return }
	text, outcome, ran := config_run_document(t, &stale, CONFIG_WRITE_DOC)
	if !ran { return }
	testing.expect_value(t, outcome, gql.Outcome.Failed)
	testing.expect_value(t, text, CONFIG_FAILURE_BODY)
	testing.expect_value(t, stale.reason, lc.Reason.Stale)
	testing.expect_value(t, stale.writes, 1)
	settings, read := config_settings(t, &store)
	if !read { return }
	testing.expect_value(t, settings, "format=1\nrevision=7\n")

	if !config_replace(t, &store, "garbage\n") { return }
	for grant in ([]cg.Grant{.Read, .Update_Appearance}) {
		server: Config_Server
		if !config_request_server(t, &server, &store, grant) { return }
		reply, o, invalid_ran := config_run_document(t, &server, CONFIG_READ_DOC if grant == .Read else CONFIG_WRITE_DOC)
		if !invalid_ran { return }
		testing.expect_value(t, o, gql.Outcome.Failed)
		testing.expect(t, strings.contains(reply, `"data":null`) && !strings.contains(reply, root) && !strings.contains(reply, "garbage"), reply)
		testing.expect_value(t, server.reason, lc.Reason.Invalid)
		invalid_settings, invalid_read := config_settings(t, &store)
		if !invalid_read { return }
		testing.expect_value(t, invalid_settings, "garbage\n")
	}

	if !config_replace(t, &store, CONFIG_INITIAL) { return }
	busy: Config_Server
	{
		path, joined := config_path(t, &store, "/dev")
		if !joined { return }
		held := posix.open(path, {})
		for held < 0 && posix.errno() == .EINTR { held = posix.open(path, {}) }
		if !testing.expect(t, held >= 0, "cannot open profile directory for flock") { return }
		defer testing.expect(t, posix.close(held) == .OK, "cannot close locked profile directory")
		locked := config_test_flock(i32(held), 2 | 4)
		for locked != 0 && posix.errno() == .EINTR { locked = config_test_flock(i32(held), 2 | 4) }
		if !testing.expect(t, locked == 0, "cannot acquire fixture flock") { return }
		if !config_request_server(t, &busy, &store, .Update_Appearance) { return }
		reply, _, busy_ran := config_run_document(t, &busy, CONFIG_WRITE_DOC)
		if !busy_ran { return }
		text = reply
	}
	testing.expect_value(t, text, CONFIG_FAILURE_BODY)
	testing.expect_value(t, busy.reason, lc.Reason.Busy)
	settings, read = config_settings(t, &store)
	if !read { return }
	testing.expect_value(t, settings, CONFIG_INITIAL)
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
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !config_store_init(t, &store, root) { return }

	expired: Config_Server
	if !config_request_server(t, &expired, &store, .Update_Appearance) { return }
	expired.start = time.Tick{}
	text, _, ran := config_run_document(t, &expired, CONFIG_WRITE_DOC)
	if !ran { return }
	testing.expect_value(t, text, CONFIG_FAILURE_BODY)
	testing.expect_value(t, expired.writes, 0)

	retired: Config_Server
	if !config_request_server(t, &retired, &store, .Update_Appearance) { return }
	cg.gate_retire(&retired.gate)
	outcome: gql.Outcome
	_, outcome, ran = config_run_document(t, &retired, CONFIG_WRITE_DOC)
	if !ran { return }
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, retired.writes, 0)

	foreign_server: Config_Server
	if !config_request_server(t, &foreign_server, &store, .Update_Appearance) { return }
	other: u8
	text, _, ran = config_run_document(t, &foreign_server, CONFIG_WRITE_DOC, rawptr(&other))
	if !ran { return }
	testing.expect(t, strings.contains(text, "UNAUTHENTICATED"), text)
	testing.expect_value(t, foreign_server.writes, 0)
	settings, read := config_settings(t, &store)
	if !read { return }
	testing.expect_value(t, settings, CONFIG_INITIAL)
}

@(test)
config_identify_needs_the_exact_host_and_bearer :: proc(t: ^testing.T) {
	store: Config_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !config_store_init(t, &store, root) { return }
	token := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	bearer, built := config_fixture_text(t, {"Bearer ", token})
	if !built { return }
	good := []transport.Header{{"Host", "127.0.0.1:4000"}, {"Authorization", bearer}}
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
		if !config_request_server(t, &serve.server, &store, .Read) { return }
		copy(serve.token[:], token)
		serve.authority_len = copy(serve.authority[:], "127.0.0.1:4000")
		_, ok := config_serve_identify(rawptr(&serve), headers, context.temp_allocator)
		testing.expectf(t, !ok, "case %d", i)
	}
	serve: Config_Serve
	if !config_request_server(t, &serve.server, &store, .Read, identified = false) { return }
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
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !config_store_init(t, &store, root) { return }
	completed := false
	injected := false
	for n := 1; n <= 512 && !completed; n += 1 {
		if !config_replace(t, &store, CONFIG_INITIAL) { return }
		server: Config_Server
		if !config_request_server(t, &server, &store, .Update_Appearance) { return }
		body, built := config_fixture_body(t, CONFIG_WRITE_DOC)
		if !built { return }

		failing := Config_Failing{backing = context.allocator, fail_at = n}
		allocator := mem.Allocator{config_failing_proc, &failing}
		response, err := config_server_execute_proc(rawptr(&server), config_principal(&server), body, config_limits(), allocator)
		defer if response.body != nil { gql.destroy_response(&response, allocator) }
		success := err == .None && response.outcome == .Data && len(response.body) > 0
		settings, read := config_settings(t, &store)
		if !read { return }
		testing.expectf(t, settings == (CONFIG_UPDATED if success else CONFIG_INITIAL), "allocation %d", n)
		injected = injected || failing.count >= n
		completed = success && failing.count < n
		if completed { testing.expect_value(t, server.writes, 1) }
	}
	testing.expect(t, injected, "the sweep never reached an injected allocation failure")
	testing.expect(t, completed, "the sweep never reached a failure free run")
}

@(test)
config_uncertain_publication_is_never_success :: proc(t: ^testing.T) {
	// Only builds with fault injection can force the directory sync to fail.
	when lc.FAULTS {
		store: Config_Store
		identity: Web_Identity
		root, opened := web_fixture_create(t, store.root[:], "/cfg serve-XXXXXX", &identity)
		if !opened { return }
		defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
		if !config_store_init(t, &store, root) { return }
		server: Config_Server
		if !config_request_server(t, &server, &store, .Update_Appearance) { return }
		body, built := config_fixture_body(t, CONFIG_WRITE_DOC)
		if !built { return }
		defer lc.inject_fault(.None)
		lc.inject_fault(.Dir_Sync)
		text, outcome, ran := config_run(t, &server, body)
		if !ran { return }
		testing.expect_value(t, server.writes, 1)
		testing.expect_value(t, outcome, gql.Outcome.Failed)
		testing.expect_value(t, text, CONFIG_FAILURE_BODY)
		testing.expect_value(t, server.reason, lc.Reason.Uncertain)
		settings, read := config_settings(t, &store)
		if !read { return }
		testing.expect_value(t, settings, CONFIG_UPDATED)
	}
}
