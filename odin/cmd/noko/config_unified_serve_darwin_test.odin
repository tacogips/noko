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
unified_open :: proc(t: ^testing.T, store: ^Unified_Store) {
	parent := posix.realpath(".raven", raw_data(store.root[:]))
	if parent == nil {testing.fail_now(t, "cannot resolve .raven")}
	n := len(string(parent))
	suffix := "/cfg unified-XXXXXX"
	copy(store.root[n:], suffix)
	store.n = n + len(suffix)
	store.root[store.n] = 0
	if posix.mkdtemp(raw_data(store.root[:])) == nil {testing.fail_now(t, "cannot create fixture")}
	loc, r := lc.resolve(unified_root(store), "default")
	testing.expect_value(t, r, lc.Reason.None)
	_, r = lc.init(&loc)
	testing.expect_value(t, r, lc.Reason.None)
}

// One fresh launch and one request. The result is temporary memory.
unified_run :: proc(t: ^testing.T, store: ^Unified_Store, field, document: string, grant := ca.Grant{}, variables := "{}") -> (string, gql.Outcome) {
	server := new(Config_Unified_Server)
	defer free(server)
	opts := Config_Unified_Options{root = unified_root(store), allow = field, field = config_unified_field(field), grant = grant}
	testing.expect(t, config_unified_server_init(server, opts))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	testing.expect(t, rs.rs_identify(&server.session, true))
	escaped, _ := strings.replace_all(document, `"`, `\"`, context.temp_allocator)
	text := strings.concatenate({`{"query":"`, escaped, `","variables":`, variables, `}`}, context.temp_allocator)
	response, err := config_unified_execute_proc(rawptr(server), config_unified_principal(server), transmute([]byte)text, config_admin_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None {return "", .Rejected}
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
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
	unified_open(t, &store)
	body, outcome := unified_run(t, &store, "createProfileConfiguration", `mutation { made: createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "other"}) { p: profile revision profiles } }`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, body, `{"data":{"made":{"p":"default","revision":2,"profiles":["default","other"]}}}`)

	body, outcome = unified_run(t, &store, "updateAppearanceConfiguration", `mutation { updateAppearanceConfiguration(input: {expectedRevision: 1, expectedProfile: "default", colorScheme: "dark"}) { revision } }`)
	testing.expect(t, outcome != .Data && strings.contains(body, "CONFIGURATION_CONFLICT"))
	body, outcome = unified_run(t, &store, "updateAppearanceConfiguration", `mutation { updateAppearanceConfiguration(input: {expectedRevision: 2, expectedProfile: "default", colorScheme: "DARK"}) { revision } }`)
	testing.expect(t, outcome != .Data && strings.contains(body, "INVALID_CONFIGURATION"))
	body, outcome = unified_run(t, &store, "updateHTTPServerConfiguration", `mutation { updateHTTPServerConfiguration(input: {expectedRevision: 2, configuredPort: 9000}) { revision server { configuredPort } } }`, {kind = .Http})
	testing.expect_value(t, body, `{"data":{"updateHTTPServerConfiguration":{"revision":3,"server":{"configuredPort":9000}}}}`)
	body, outcome = unified_run(t, &store, "switchProfileConfiguration", `mutation { switchProfileConfiguration(input: {expectedRevision: 3, expectedProfile: "default", name: "other"}) { profile revision server { configuredPort } } }`)
	testing.expect_value(t, body, `{"data":{"switchProfileConfiguration":{"profile":"other","revision":4,"server":{"configuredPort":9000}}}}`)
	body, outcome = unified_run(t, &store, "configuration", `{ configuration { profile revision profiles } }`)
	testing.expect_value(t, body, `{"data":{"configuration":{"profile":"other","revision":4,"profiles":["default","other"]}}}`)
}

// A private directory beside, never inside, the configuration root.
@(private = "file")
unified_directory :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil {testing.fail_now(t, "cannot resolve .raven")}
	n := len(string(parent))
	n += copy(buf[n:], "/cfg granted-XXXXXX")
	buf[n] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create directory")}
	return string(buf[:n])
}

@(test)
config_unified_administration_uses_the_same_counter :: proc(t: ^testing.T) {
	home := test_model_home_open(t)
	defer test_model_home_close(t, home)
	store: Unified_Store
	unified_open(t, &store)
	added_buf, storage_buf: [posix.PATH_MAX + 1]u8
	added := unified_directory(t, &added_buf)
	storage := unified_directory(t, &storage_buf)
	for leaf in ([]string{"/workflows", "/packages"}) {
		path := strings.clone_to_cstring(strings.concatenate({storage, leaf}, context.temp_allocator), context.temp_allocator)
		testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK)
	}

	body, _ := unified_run(t, &store, "updateAssistantConfiguration",
		`mutation { updateAssistantConfiguration(input: {expectedRevision: 1, expectedProfile: "default", vendor: "openai", model: "fake-codex-default"}) { revision assistant { vendor model } } }`,
		{kind = .Assistant})
	testing.expect(t, strings.contains(body, "INVALID_CONFIGURATION"))
	body, _ = unified_run(t, &store, "configuration", `{ configuration { revision } }`)
	testing.expect_value(t, body, `{"data":{"configuration":{"revision":1}}}`)
	test_model_seed(t, home.path, .Codex, "fake-codex-default")
	body, _ = unified_run(t, &store, "updateAssistantConfiguration",
		`mutation { updateAssistantConfiguration(input: {expectedRevision: 1, expectedProfile: "default", vendor: "openai", model: "fake-codex-default"}) { revision assistant { vendor model } } }`,
		{kind = .Assistant})
	testing.expect_value(t, body, `{"data":{"updateAssistantConfiguration":{"revision":2,"assistant":{"vendor":"openai","model":"fake-codex-default"}}}}`)

	document := strings.concatenate({`mutation { addWorkflowDirectoryConfiguration(input: {expectedRevision: 2, expectedProfile: "default", path: "`, added, `"}) { revision } }`}, context.temp_allocator)
	body, _ = unified_run(t, &store, "addWorkflowDirectoryConfiguration", document, {kind = .Add_Directory, directory = added})
	testing.expect_value(t, body, `{"data":{"addWorkflowDirectoryConfiguration":{"revision":3}}}`)

	document = strings.concatenate({`mutation { updateWorkflowStorageConfiguration(input: {expectedRevision: 3, expectedProfile: "default", directory: "`, storage, `"}) { revision workflowStorage { isDefault } } }`}, context.temp_allocator)
	body, _ = unified_run(t, &store, "updateWorkflowStorageConfiguration", document, {kind = .Storage, storage = storage})
	testing.expect_value(t, body, `{"data":{"updateWorkflowStorageConfiguration":{"revision":4,"workflowStorage":{"isDefault":false}}}}`)

	bound := ca.Grant{kind = .Instance, identity = "i1", workflow = "w", source_identity = "s"}
	body, _ = unified_run(t, &store, "updateWorkflowInstanceConfiguration",
		`mutation($i: WorkflowInstanceConfigurationInput!) { updateWorkflowInstanceConfiguration(input: $i) { revision } }`,
		bound, `{"i":{"expectedRevision":4,"expectedProfile":"default","identity":"i1","workflowVariables":{"n":3}}}`)
	testing.expect_value(t, body, `{"data":{"updateWorkflowInstanceConfiguration":{"revision":5}}}`)

	bound.kind = .Event
	body, _ = unified_run(t, &store, "registerEventSourceConfiguration",
		`mutation($i: EventSourceConfigurationInput!) { registerEventSourceConfiguration(input: $i) { revision } }`,
		bound, `{"i":{"expectedRevision":5,"expectedProfile":"default","identity":"i1","source":{"id":"src","kind":"cron","schedule":"0 * * * *","enabled":true},"binding":{"id":"b","sourceId":"src","workflowName":"w","enabled":true,"inputMapping":{"mode":"event-input","mirrorToHumanInput":true}}}}`)
	testing.expect_value(t, body, `{"data":{"registerEventSourceConfiguration":{"revision":6}}}`)

	outcome: gql.Outcome
	body, outcome = unified_run(t, &store, "createProfileConfiguration", `mutation { createProfileConfiguration(input: {expectedRevision: 6, expectedProfile: "default", name: "other"}) { revision } }`)
	testing.expect_value(t, body, `{"data":{"createProfileConfiguration":{"revision":7}}}`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	body, _ = unified_run(t, &store, "removeProfileConfiguration", `mutation { removeProfileConfiguration(input: {expectedRevision: 7, expectedProfile: "default", name: "other"}) { revision profiles } }`)
	testing.expect_value(t, body, `{"data":{"removeProfileConfiguration":{"revision":8,"profiles":["default"]}}}`)
}

// The stored shared image, copied into temporary memory.
@(private = "file")
unified_image :: proc(t: ^testing.T, store: ^Unified_Store) -> string {
	path := strings.clone_to_cstring(strings.concatenate({unified_root(store), "/.profiles"}, context.temp_allocator), context.temp_allocator)
	fd := posix.open(path, {})
	if fd < 0 {testing.fail_now(t, "cannot open the shared image")}
	defer posix.close(fd)
	buf: [16384]u8
	n := posix.read(fd, raw_data(buf[:]), uint(len(buf)))
	testing.expect(t, n > 0 && int(n) < len(buf))
	return strings.clone(string(buf[:max(n, 0)]), context.temp_allocator)
}

@(test)
config_unified_refusals_keep_the_adopted_image_and_wire_codes :: proc(t: ^testing.T) {
	store: Unified_Store
	unified_open(t, &store)
	create := "createProfileConfiguration"
	_, outcome := unified_run(t, &store, create, `mutation { createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "other"}) { revision } }`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	image := unified_image(t, &store)

	// A stale request keeps the alias in the error path.
	body, _ := unified_run(t, &store, create, `mutation { made: createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "third"}) { revision } }`)
	testing.expect_value(t, body, `{"data":null,"errors":[{"message":"configuration revision or profile changed","path":["made"],"extensions":{"code":"CONFIGURATION_CONFLICT"}}]}`)
	testing.expect_value(t, unified_image(t, &store), image)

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
		document := strings.concatenate({"mutation { ", refusal.field, "(input: {", refusal.input, "}) { revision } }"}, context.temp_allocator)
		body, outcome = unified_run(t, &store, refusal.field, document)
		testing.expectf(t, outcome != .Data && strings.contains(body, refusal.code), "case %d: %s", i, body)
		testing.expectf(t, unified_image(t, &store) == image, "case %d changed the image", i)
	}

	// The grant names one directory and the request names another.
	body, outcome = unified_run(t, &store, "addWorkflowDirectoryConfiguration",
		`mutation { addWorkflowDirectoryConfiguration(input: {expectedRevision: 2, expectedProfile: "default", path: "/nonexistent/other"}) { revision } }`,
		{kind = .Add_Directory, directory = "/nonexistent/granted"})
	testing.expect(t, outcome != .Data && strings.contains(body, "FORBIDDEN"))

	one := `createProfileConfiguration(input: {expectedRevision: 2, expectedProfile: "default", name: "third"})`
	for document, i in ([]string{
		strings.concatenate({"mutation { a: ", one, " { revision } b: ", one, " { revision } }"}, context.temp_allocator),
		strings.concatenate({"mutation A { ", one, " { revision } } mutation B { ", one, " { revision } }"}, context.temp_allocator),
		strings.concatenate({"mutation { ", one, " @skip(if: true) { revision } }"}, context.temp_allocator),
		strings.concatenate({"mutation { ", one, " { revision absent } }"}, context.temp_allocator),
		`{ configuration { revision } }`,
	}) {
		_, outcome = unified_run(t, &store, create, document)
		testing.expectf(t, outcome != .Data, "document %d", i)
		testing.expectf(t, unified_image(t, &store) == image, "document %d changed the image", i)
	}

	// At the Int maximum a stale request reports exhaustion before the fence.
	txn: lc.Owner_Txn
	testing.expect_value(t, lc.owner_begin(unified_root(&store), &txn), lc.Owner_Outcome.Admit)
	txn.state.revision = lc.SHARED_MAX_REVISION
	testing.expect_value(t, lc.owner_commit(&txn), lc.Owner_Outcome.Admit)
	lc.owner_end(&txn)
	image = unified_image(t, &store)
	body, outcome = unified_run(t, &store, "switchProfileConfiguration", `mutation { switchProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "wrong", name: "other"}) { revision } }`)
	testing.expect(t, outcome != .Data && strings.contains(body, "INVALID_CONFIGURATION"))
	testing.expect_value(t, unified_image(t, &store), image)
}

@(test)
config_unified_refused_documents_publish_nothing :: proc(t: ^testing.T) {
	store: Unified_Store
	unified_open(t, &store)
	one := `createProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "other"})`
	for document in ([]string{
		strings.concatenate({"mutation { a: ", one, " { revision } b: ", one, " { revision } }"}, context.temp_allocator),
		strings.concatenate({"mutation { ", one, " @skip(if: true) { revision } }"}, context.temp_allocator),
		`mutation { switchProfileConfiguration(input: {expectedRevision: 1, expectedProfile: "default", name: "default"}) { revision } }`,
	}) {
		_, outcome := unified_run(t, &store, "createProfileConfiguration", document)
		testing.expect(t, outcome != .Data)
		testing.expect(t, !lc.root_adopted(unified_root(&store)))
	}
}
