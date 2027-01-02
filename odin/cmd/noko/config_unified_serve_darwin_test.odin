#+test
#+build darwin
package main

// Native tests of the unified configuration mount over real private stores.

import "core:strings"
import "core:sys/posix"
import "core:testing"
import ca "../../configadmin"
import lc "../../localconfig"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
Unified_Store :: struct {
	root: [posix.PATH_MAX + 1]u8,
	n:    int,
}

@(private = "file")
unified_root :: proc(store: ^Unified_Store) -> string {
	return string(store.root[:store.n])
}

@(private = "file")
unified_init :: proc(t: ^testing.T, store: ^Unified_Store, root: string) -> bool {
	store.n = len(root)
	loc, reason := lc.resolve(root, "default")
	if !testing.expect_value(t, reason, lc.Reason.None) { return false }
	_, reason = lc.init(&loc)
	return testing.expect_value(t, reason, lc.Reason.None)
}

// One fresh launch and one request. The result is temporary memory.
unified_run :: proc(t: ^testing.T, store: ^Unified_Store, field, document: string, grant := ca.Grant{}, variables := "{}") -> (string, gql.Outcome, bool) {
	server, alloc_err := new(Config_Unified_Server)
	if !testing.expect(t, alloc_err == nil && server != nil, "cannot allocate unified configuration server") { return "", .Rejected, false }
	defer free(server)
	opts := Config_Unified_Options{root = unified_root(store), allow = field, field = config_unified_field(field), grant = grant}
	if !testing.expect(t, config_unified_server_init(server, opts), "unified configuration server init") { return "", .Rejected, false }
	if !testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true),
		"unified configuration server prepare and bind") { return "", .Rejected, false }
	if !testing.expect(t, rs.rs_begin(&server.session), "unified configuration server begin") { return "", .Rejected, false }
	if !testing.expect(t, rs.rs_identify(&server.session, true), "unified configuration server identify") { return "", .Rejected, false }
	body, built := config_fixture_body(t, document, variables)
	if !built { return "", .Rejected, false }
	response, err := config_unified_execute_proc(rawptr(server), config_unified_principal(server), body, config_admin_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected, true }
	text, clone_err := strings.clone(string(response.body), context.temp_allocator)
	return text, response.outcome, testing.expect(t, clone_err == nil, "cannot copy unified configuration reply")
}

@(test)
config_unified_parse_accepts_only_the_exact_forms :: proc(t: ^testing.T) {
	good := []string{"--configuration", "--profiles", "--profile-dir", "/r", "--allow", "configuration", "--once"}
	_, help, ok := config_unified_parse(good)
	testing.expect(t, ok && !help && config_unified_selected(good))
	old := []string{"--configuration", "--profile-dir", "/r", "--profile", "dev", "--allow", "read", "--once"}
	testing.expect(t, !config_unified_selected(old))
	testing.expect(t, !config_unified_selected({"--configuration-admin", "dev"}))
	bad := [][]string {
		{"--configuration", "--profiles", "--profile-dir", "/r", "--allow", "read", "--once"},
		{"--configuration", "--profiles", "--profile-dir", "r", "--allow", "configuration", "--once"},
		{"--configuration", "--profiles", "--profile-dir", "/r", "--allow", "configuration", "--once", "--once"},
		{"--configuration", "--profiles", "--profile-dir", "/r", "--allow", "addWorkflowDirectoryConfiguration", "--once"},
		{"--configuration", "--configuration-admin", "dev"},
		{"--once", "--configuration"},
	}
	for tail, i in bad {
		testing.expectf(t, config_unified_selected(tail), "selector %d", i)
		_, _, accepted := config_unified_parse(tail)
		testing.expectf(t, !accepted, "case %d", i)
	}
}

@(test)
config_unified_revision_is_shared_across_operations :: proc(t: ^testing.T) {
	store: Unified_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg unified-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !unified_init(t, &store, root) { return }
	body, outcome, ran := unified_run(t, &store, "createProfileConfiguration", `mutation { made: createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "other"}) { p: profile revision profiles } }`)
	if !ran { return }
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, body, `{"data":{"made":{"p":"default","revision":2,"profiles":["default","other"]}}}`)

	body, outcome, ran = unified_run(t, &store, "updateAppearanceConfiguration", `mutation { updateAppearanceConfiguration(input: {expectedRevision: 1, expectedProfile: "default", colorScheme: "dark"}) { revision } }`)
	if !ran { return }
	testing.expect(t, outcome != .Data && strings.contains(body, "CONFIGURATION_CONFLICT"))
	body, outcome, ran = unified_run(t, &store, "updateAppearanceConfiguration", `mutation { updateAppearanceConfiguration(input: {expectedRevision: 2, expectedProfile: "default", colorScheme: "DARK"}) { revision } }`)
	if !ran { return }
	testing.expect(t, outcome != .Data && strings.contains(body, "INVALID_CONFIGURATION"))
	body, outcome, ran = unified_run(t, &store, "updateHTTPServerConfiguration", `mutation { updateHTTPServerConfiguration(input: {expectedRevision: 2, configuredPort: 9000}) { revision server { configuredPort } } }`, {kind = .Http})
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"updateHTTPServerConfiguration":{"revision":3,"server":{"configuredPort":9000}}}}`)
	body, outcome, ran = unified_run(t, &store, "switchProfileConfiguration", `mutation { switchProfileConfiguration(input: {expectedRevision: 3, expectedProfile: "default", name: "other"}) { profile revision server { configuredPort } } }`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"switchProfileConfiguration":{"profile":"other","revision":4,"server":{"configuredPort":9000}}}}`)
	body, outcome, ran = unified_run(t, &store, "configuration", `{ configuration { profile revision profiles } }`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"configuration":{"profile":"other","revision":4,"profiles":["default","other"]}}}`)
}

@(test)
config_unified_administration_uses_the_same_counter :: proc(t: ^testing.T) {
	home: Test_Model_Home
	if !test_model_home_save(t, &home) { return }
	defer if len(home.previous) > 0 { delete(home.previous, home.allocator) }
	home_path, home_created := web_fixture_create(t, home.buf[:], "/model-home-XXXXXX", &home.identity)
	if !home_created { return }
	defer web_fixture_remove(t, cstring(&home.buf[0]), home.identity, true)
	defer test_model_home_restore(t, &home)
	if !test_model_home_install(t, home_path) { return }
	store: Unified_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg unified-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !unified_init(t, &store, root) { return }
	added_buf, storage_buf: [posix.PATH_MAX + 1]u8
	added_identity, storage_identity: Web_Identity
	added, added_created := web_fixture_create(t, added_buf[:], "/cfg granted-XXXXXX", &added_identity)
	if !added_created { return }
	defer web_fixture_remove(t, cstring(&added_buf[0]), added_identity, false)
	storage, storage_created := web_fixture_create(t, storage_buf[:], "/cfg granted-XXXXXX", &storage_identity)
	if !storage_created { return }
	defer web_fixture_remove(t, cstring(&storage_buf[0]), storage_identity, true)
	path_buf: [posix.PATH_MAX + 1]u8
	for leaf in ([]string{"/workflows", "/packages"}) {
		path, joined := config_fixture_path(t, path_buf[:], storage, leaf)
		if !joined { return }
		if !testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK,
			"cannot create granted storage directory") { return }
	}

	body, _, ran := unified_run(t, &store, "updateAssistantConfiguration",
		`mutation { updateAssistantConfiguration(input: {expectedRevision: 1, expectedProfile: "default", vendor: "openai", model: "fake-codex-default"}) { revision assistant { vendor model } } }`,
		{kind = .Assistant})
	if !ran { return }
	testing.expect(t, strings.contains(body, "INVALID_CONFIGURATION"))
	body, _, ran = unified_run(t, &store, "configuration", `{ configuration { revision } }`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"configuration":{"revision":1}}}`)
	if !test_model_seed(t, home_path, .Codex, "fake-codex-default") { return }
	body, _, ran = unified_run(t, &store, "updateAssistantConfiguration",
		`mutation { updateAssistantConfiguration(input: {expectedRevision: 1, expectedProfile: "default", vendor: "openai", model: "fake-codex-default"}) { revision assistant { vendor model } } }`,
		{kind = .Assistant})
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"updateAssistantConfiguration":{"revision":2,"assistant":{"vendor":"openai","model":"fake-codex-default"}}}}`)

	document, built := config_fixture_text(t, {`mutation { addWorkflowDirectoryConfiguration(input: {expectedRevision: 2, expectedProfile: "default", path: "`, added, `"}) { revision } }`})
	if !built { return }
	body, _, ran = unified_run(t, &store, "addWorkflowDirectoryConfiguration", document, {kind = .Add_Directory, directory = added})
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"addWorkflowDirectoryConfiguration":{"revision":3}}}`)

	document, built = config_fixture_text(t, {`mutation { updateWorkflowStorageConfiguration(input: {expectedRevision: 3, expectedProfile: "default", directory: "`, storage, `"}) { revision workflowStorage { isDefault } } }`})
	if !built { return }
	body, _, ran = unified_run(t, &store, "updateWorkflowStorageConfiguration", document, {kind = .Storage, storage = storage})
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"updateWorkflowStorageConfiguration":{"revision":4,"workflowStorage":{"isDefault":false}}}}`)

	bound := ca.Grant{kind = .Instance, identity = "i1", workflow = "w", source_identity = "s"}
	body, _, ran = unified_run(t, &store, "updateWorkflowInstanceConfiguration",
		`mutation($i: WorkflowInstanceConfigurationInput!) { updateWorkflowInstanceConfiguration(input: $i) { revision } }`,
		bound, `{"i":{"expectedRevision":4,"expectedProfile":"default","identity":"i1","workflowVariables":{"n":3}}}`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"updateWorkflowInstanceConfiguration":{"revision":5}}}`)

	bound.kind = .Event
	body, _, ran = unified_run(t, &store, "registerEventSourceConfiguration",
		`mutation($i: EventSourceConfigurationInput!) { registerEventSourceConfiguration(input: $i) { revision } }`,
		bound, `{"i":{"expectedRevision":5,"expectedProfile":"default","identity":"i1","source":{"id":"src","kind":"cron","schedule":"0 * * * *","enabled":true},"binding":{"id":"b","sourceId":"src","workflowName":"w","enabled":true,"inputMapping":{"mode":"event-input","mirrorToHumanInput":true}}}}`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"registerEventSourceConfiguration":{"revision":6}}}`)

	outcome: gql.Outcome
	body, outcome, ran = unified_run(t, &store, "createProfileConfiguration", `mutation { createProfileConfiguration(input: {expectedRevision: 6, expectedProfile: "default", name: "other"}) { revision } }`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"createProfileConfiguration":{"revision":7}}}`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	body, _, ran = unified_run(t, &store, "removeProfileConfiguration", `mutation { removeProfileConfiguration(input: {expectedRevision: 7, expectedProfile: "default", name: "other"}) { revision profiles } }`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":{"removeProfileConfiguration":{"revision":8,"profiles":["default"]}}}`)
}

// The stored shared image, copied into temporary memory.
@(private = "file")
unified_image :: proc(t: ^testing.T, store: ^Unified_Store) -> (string, bool) {
	path_buf: [posix.PATH_MAX + 1]u8
	path, joined := config_fixture_path(t, path_buf[:], unified_root(store), "/.profiles")
	if !joined { return "", false }
	buf: [16384]u8
	n, read := config_fixture_read(t, path, buf[:])
	if !read || !testing.expect(t, n > 0 && n < len(buf), "invalid shared image length") { return "", false }
	image, err := strings.clone(string(buf[:n]), context.temp_allocator)
	return image, testing.expect(t, err == nil, "cannot copy shared image")
}

@(test)
config_unified_refusals_keep_the_adopted_image_and_wire_codes :: proc(t: ^testing.T) {
	store: Unified_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg unified-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !unified_init(t, &store, root) { return }
	create := "createProfileConfiguration"
	_, outcome, ran := unified_run(t, &store, create, `mutation { createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "other"}) { revision } }`)
	if !ran { return }
	testing.expect_value(t, outcome, gql.Outcome.Data)
	image, read := unified_image(t, &store)
	if !read { return }

	// A stale request keeps the alias in the error path.
	body: string
	body, _, ran = unified_run(t, &store, create, `mutation { made: createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "third"}) { revision } }`)
	if !ran { return }
	testing.expect_value(t, body, `{"data":null,"errors":[{"message":"configuration revision or profile changed","path":["made"],"extensions":{"code":"CONFIGURATION_CONFLICT"}}]}`)
	current: string
	current, read = unified_image(t, &store)
	if !read { return }
	testing.expect_value(t, current, image)

	Refusal :: struct {
		field, input, code: string,
	}
	refusals := []Refusal {
		{create, `expectedRevision: -1, expectedProfile: "default", name: "third"`, "CONFIGURATION_CONFLICT"},
		{create, `expectedRevision: 2, expectedProfile: "default ", name: "third"`, "CONFIGURATION_CONFLICT"},
		{create, `expectedRevision: 1, expectedProfile: "default", name: "../bad"`, "CONFIGURATION_CONFLICT"},
		{create, `expectedRevision: 2, expectedProfile: "default", name: "other"`, "INVALID_CONFIGURATION"},
		{"switchProfileConfiguration", `expectedRevision: 2, expectedProfile: "default", name: "absent"`, "INVALID_CONFIGURATION"},
		{"removeProfileConfiguration", `expectedRevision: 2, expectedProfile: "default", name: "default"`, "INVALID_CONFIGURATION"},
	}
	for refusal, i in refusals {
		document, built := config_fixture_text(t, {"mutation { ", refusal.field, "(input: {", refusal.input, "}) { revision } }"})
		if !built { return }
		body, outcome, ran = unified_run(t, &store, refusal.field, document)
		if !ran { return }
		testing.expectf(t, outcome != .Data && strings.contains(body, refusal.code), "case %d: %s", i, body)
		refused_image, image_read := unified_image(t, &store)
		if !image_read { return }
		testing.expectf(t, refused_image == image, "case %d changed the image", i)
	}

	// The grant names one directory and the request names another.
	body, outcome, ran = unified_run(t, &store, "addWorkflowDirectoryConfiguration",
		`mutation { addWorkflowDirectoryConfiguration(input: {expectedRevision: 2, expectedProfile: "default", path: "/nonexistent/other"}) { revision } }`,
		{kind = .Add_Directory, directory = "/nonexistent/granted"})
	if !ran { return }
	testing.expect(t, outcome != .Data && strings.contains(body, "FORBIDDEN"))

	one := `createProfileConfiguration(input: {expectedRevision: 2, expectedProfile: "default", name: "third"})`
	for parts, i in ([][]string{
		{"mutation { a: ", one, " { revision } b: ", one, " { revision } }"},
		{"mutation A { ", one, " { revision } } mutation B { ", one, " { revision } }"},
		{"mutation { ", one, " @skip(if: true) { revision } }"},
		{"mutation { ", one, " { revision absent } }"},
		{`{ configuration { revision } }`},
	}) {
		document, built := config_fixture_text(t, parts)
		if !built { return }
		_, outcome, ran = unified_run(t, &store, create, document)
		if !ran { return }
		testing.expectf(t, outcome != .Data, "document %d", i)
		refused_image, image_read := unified_image(t, &store)
		if !image_read { return }
		testing.expectf(t, refused_image == image, "document %d changed the image", i)
	}

	// At the Int maximum a stale request reports exhaustion before the fence.
	{
		txn: lc.Owner_Txn
		if !testing.expect_value(t, lc.owner_begin(unified_root(&store), &txn), lc.Owner_Outcome.Admit) { return }
		defer lc.owner_end(&txn)
		txn.state.revision = lc.SHARED_MAX_REVISION
		if !testing.expect_value(t, lc.owner_commit(&txn), lc.Owner_Outcome.Admit) { return }
	}
	image, read = unified_image(t, &store)
	if !read { return }
	body, outcome, ran = unified_run(t, &store, "switchProfileConfiguration", `mutation { switchProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "wrong", name: "other"}) { revision } }`)
	if !ran { return }
	testing.expect(t, outcome != .Data && strings.contains(body, "INVALID_CONFIGURATION"))
	current, read = unified_image(t, &store)
	if !read { return }
	testing.expect_value(t, current, image)
}

@(test)
config_unified_refused_documents_publish_nothing :: proc(t: ^testing.T) {
	store: Unified_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/cfg unified-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !unified_init(t, &store, root) { return }
	one := `createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "other"})`
	for parts in ([][]string{
		{"mutation { a: ", one, " { revision } b: ", one, " { revision } }"},
		{"mutation { ", one, " @skip(if: true) { revision } }"},
		{`mutation { switchProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "default"}) { revision } }`},
	}) {
		document, built := config_fixture_text(t, parts)
		if !built { return }
		_, outcome, ran := unified_run(t, &store, "createProfileConfiguration", document)
		if !ran { return }
		testing.expect(t, outcome != .Data)
		testing.expect(t, !lc.root_adopted(unified_root(&store)))
	}
}
