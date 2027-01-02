#+test
#+build darwin
package main

// The runtime catalog over real private stores, and a second caller of the
// typed registration that has no argv and no listener.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import ca "../../configadmin"
import lc "../../localconfig"
import mc "../../modelcatalog"
import modelconfig "../../modelconfig"
import mstore "../../modelconfig/store"
import pv "../../providers"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// Tests that mutate HOME run with ODIN_TEST_THREADS=1.
Test_Model_Home :: struct {
	buf:       [posix.PATH_MAX + 1]u8,
	identity:  Web_Identity,
	previous:  string,
	allocator: mem.Allocator,
	was_set:   bool,
}

test_model_home_save :: proc(t: ^testing.T, fixture: ^Test_Model_Home) -> bool {
	previous := posix.getenv("HOME")
	fixture.was_set = previous != nil
	if !fixture.was_set || len(previous) == 0 { return true }

	fixture.allocator = context.allocator
	saved, err := strings.clone(string(previous), fixture.allocator)
	if !testing.expect(t, err == nil, "cannot save HOME") { return false }
	fixture.previous = saved
	return true
}

test_model_home_install :: proc(t: ^testing.T, path: string) -> bool {
	if !testing.expect(t, os.set_env("HOME", path) == nil, "cannot set fixture HOME") { return false }
	if !testing.expect_value(t, process_home(), path) { return false }
	_, status := mstore.load(path, context.temp_allocator)
	return testing.expect_value(t, status, mstore.Status.Absent)
}

test_model_home_restore :: proc(t: ^testing.T, fixture: ^Test_Model_Home) {
	if fixture.was_set {
		testing.expect(t, os.set_env("HOME", fixture.previous) == nil, "cannot restore HOME")
	} else {
		testing.expect(t, os.unset_env("HOME"), "cannot unset fixture HOME")
	}
	restored := posix.getenv("HOME")
	if fixture.was_set {
		testing.expect(t, restored != nil && string(restored) == fixture.previous, "restored HOME differs")
	} else {
		testing.expect(t, restored == nil, "HOME is still set")
	}
}

Test_Model_Choice :: struct {route: modelconfig.Route, model: string}
test_model_change :: proc(ctx: rawptr, current: ^modelconfig.Config) -> (modelconfig.Config, modelconfig.Reason) {
    choice := cast(^Test_Model_Choice)ctx
    return modelconfig.apply_user(current, choice.route, choice.model)
}
test_model_seed :: proc(t: ^testing.T, home: string, route: modelconfig.Route, token: string) -> bool {
	choice := Test_Model_Choice{route, token}
	_, status, why := mstore.update(home, test_model_change, &choice, context.temp_allocator)
	ready := testing.expect_value(t, status, mstore.Status.Ready)
	applied := testing.expect_value(t, why, modelconfig.Reason.None)
	if !ready || !applied { return false }
	config, loaded := mstore.load(home, context.temp_allocator)
	if !testing.expect_value(t, loaded, mstore.Status.Ready) { return false }
	return testing.expect_value(t, config.routes[route].user, token)
}

@(private = "file")
Catalog_Store :: struct {
	root: [posix.PATH_MAX + 1]u8,
	n:    int,
}

@(private = "file")
catalog_root :: proc(store: ^Catalog_Store) -> string {
	return string(store.root[:store.n])
}

@(private = "file")
catalog_init :: proc(t: ^testing.T, store: ^Catalog_Store, root: string) -> bool {
	store.n = len(root)
	loc, reason := lc.resolve(root, "default")
	if !testing.expect_value(t, reason, lc.Reason.None) { return false }
	_, reason = lc.init(&loc)
	return testing.expect_value(t, reason, lc.Reason.None)
}

@(private = "file")
catalog_add :: proc(t: ^testing.T, store: ^Catalog_Store, id, driver: string, models: []string, expected: u64) -> bool {
	loc, resolved := provider_resolve(catalog_root(store), "default", PROVIDER_DEFAULT_ACTOR)
	if !testing.expect_value(t, resolved, pv.Reason.None) { return false }
	cmd, ok := provider_command(.Add, id, driver, "", models, len(models) > 0)
	if !testing.expect(t, ok, "cannot prepare catalog registration") { return false }
	scope := Provider_Scope{loc = loc, actor = PROVIDER_DEFAULT_ACTOR, grant = {.Add}, expected = expected}
	snap, err := new(pv.Snapshot, context.temp_allocator)
	if !testing.expect(t, err == nil && snap != nil, "cannot allocate catalog snapshot") { return false }
	return testing.expect_value(t, provider_apply(&scope, &cmd, snap), pv.Reason.None)
}

@(private = "file")
catalog_reg :: proc(snap: ^pv.Snapshot, id: string, driver: pv.Driver, models: []string) {
	reg := &snap.regs[snap.reg_count]
	reg.id, _ = pv.text_make(id)
	reg.driver = driver
	for model in models {_ = pv.models_add(&reg.custom, model)}
	snap.reg_count += 1
}

@(test)
runtime_catalog_keys_name_one_instance :: proc(t: ^testing.T) {
	snap := new(pv.Snapshot, context.temp_allocator)
	snap.revision = 1
	catalog_reg(snap, "a", .Codex, {"shared", "only-a"})
	catalog_reg(snap, "a/b", .Codex, {"shared"})
	catalog_reg(snap, "empty", .OpenAI, {})
	snap.defaults[.Claude_Code], _ = pv.text_make("fake-claude-default")
	snap.defaults[.Codex], _ = pv.text_make("fake-codex-default")
	snap.defaults[.Antigravity], _ = pv.text_make("fake-agy-default")
	catalog := new(mc.Runtime_Catalog, context.temp_allocator)
	mc.runtime_catalog(snap, NOKO_VENDORS, catalog)
	testing.expect_value(t, catalog.count, 5)
	for i in 0 ..< catalog.count {
		group := &catalog.groups[i]
		for model in group.models[:group.model_count] {
			index, found := mc.runtime_lookup(catalog, mc.runtime_vendor(group), model)
			testing.expect(t, found && index == i)
			testing.expect(t, ca.valid_choice_syntax(mc.runtime_vendor(group), model))
		}
	}
	nested, found := mc.runtime_lookup(catalog, "instance/a/b", "shared")
	testing.expect(t, found && catalog.groups[nested].instance == "a/b")
	_, found = mc.runtime_lookup(catalog, "instance/a/b", "only-a")
	testing.expect(t, !found)
	vendor, model, _, selected := mc.runtime_select(catalog, NOKO_VENDORS, "", "")
	testing.expect_value(t, selected, mc.Selection.Selected)
	testing.expect_value(t, vendor, ca.VENDOR_ANTHROPIC)
	testing.expect_value(t, model, "fake-claude-default")
	for id in ([]string{"", "a", "a/b", "/a", "A", "a_b-c", "a b", "instance", strings.repeat("x", 65, context.temp_allocator)}) {
		testing.expectf(t, ca.valid_instance_id(id) == pv.valid_id(id), "%q", id)
	}

	// An unavailable instance is not selectable and an unknown one still is.
	snap.obs[0] = {state = .Unavailable, driver = .Codex}
	snap.obs[0].id, _ = pv.text_make("a")
	snap.obs[1] = {state = .Unknown, driver = .Codex}
	snap.obs[1].id, _ = pv.text_make("a/b")
	snap.obs_count = 2
	mc.runtime_catalog(snap, NOKO_VENDORS, catalog)
	_, found = mc.runtime_lookup(catalog, "instance/a", "only-a")
	testing.expect(t, !found)
	_, found = mc.runtime_lookup(catalog, "instance/a/b", "shared")
	testing.expect(t, found)
}

@(private = "file")
Composed_Host :: struct {
	unified:  ^Config_Unified_Server,
	provider: ^Provider_Server,
}

@(private = "file")
composed_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	composed := cast(^Composed_Host)host
	if principal != host || kind != .Query {return .Deny}
	session := field == noko_root_name(.Configuration) ? &composed.unified.session : &composed.provider.session
	return .Allow if rs.rs_check(session, true) else .Deny
}

@(private = "file")
composed_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	composed := cast(^Composed_Host)host
	if field == noko_root_name(.Configuration) {
		return config_unified_resolve(rawptr(composed.unified), config_unified_principal(composed.unified), kind, field, args, arena)
	}
	return provider_gql_resolve(rawptr(composed.provider), provider_principal(composed.provider), kind, field, args, arena)
}

@(private = "file")
composed_ready :: proc(session: ^rs.Runtime_Session) -> bool {
	return rs.rs_prepare(session, true) && rs.rs_bind(session, true) && rs.rs_begin(session) && rs.rs_identify(session, true)
}

@(private = "file")
composed_query :: proc(t: ^testing.T, store: ^Catalog_Store, document: string) -> (string, bool) {
	unified, unified_err := new(Config_Unified_Server)
	if !testing.expect(t, unified_err == nil && unified != nil, "cannot allocate unified catalog server") { return "", false }
	defer free(unified)
	opts := Config_Unified_Options{root = catalog_root(store), allow = "configuration", field = .Read}
	if !testing.expect(t, config_unified_server_init(unified, opts), "cannot initialize unified catalog server") { return "", false }
	provider, provider_err := new(Provider_Server)
	if !testing.expect(t, provider_err == nil && provider != nil, "cannot allocate provider catalog server") { return "", false }
	defer free(provider)
	loc, resolved := lc.resolve(catalog_root(store), "default")
	if !testing.expect_value(t, resolved, lc.Reason.None) { return "", false }
	if !testing.expect(t, provider_server_init(provider, loc, PROVIDER_DEFAULT_ACTOR, .List, 0),
		"cannot initialize provider catalog server") { return "", false }
	provider.historical_models = true
	if !testing.expect(t, composed_ready(&unified.session) && composed_ready(&provider.session),
		"cannot prepare composed catalog sessions") { return "", false }
	composed := Composed_Host{unified = unified, provider = provider}
	schema, schema_err := new(Noko_Schema)
	if !testing.expect(t, schema_err == nil && schema != nil, "cannot allocate composed catalog schema") { return "", false }
	defer free(schema)
	all: Noko_Roots
	for root in Noko_Root {all += {root}}
	noko_register(schema, all, composed_resolve)
	limits := provider_limits()
	mounted, mount_err := gql.mount(schema.schema, composed_authorize, rawptr(&composed), limits)
	if !testing.expect_value(t, mount_err, gql.Config_Error.None) { return "", false }
	body, built := config_fixture_body(t, document)
	if !built { return "", false }
	response, err := gql.execute_json(&mounted, rawptr(&composed), body, limits, context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if unified.open {lc.owner_end(&unified.txn)}
	if !testing.expect_value(t, err, gql.Exec_Error.None) { return "", false }
	text, clone_err := strings.clone(string(response.body), context.temp_allocator)
	return text, testing.expect(t, clone_err == nil, "cannot copy composed catalog reply")
}

@(test)
runtime_catalog_registration_composes_for_a_second_caller :: proc(t: ^testing.T) {
	home: Test_Model_Home
	if !test_model_home_save(t, &home) { return }
	defer if len(home.previous) > 0 { delete(home.previous, home.allocator) }
	home_path, home_created := web_fixture_create(t, home.buf[:], "/model-home-XXXXXX", &home.identity)
	if !home_created { return }
	defer web_fixture_remove(t, cstring(&home.buf[0]), home.identity, true)
	defer test_model_home_restore(t, &home)
	if !test_model_home_install(t, home_path) { return }
	store: Catalog_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/runtime-catalog-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !catalog_init(t, &store, root) { return }
	if !catalog_add(t, &store, "a", "codex", {"shared"}, 0) { return }
	empty, queried := composed_query(t, &store, `{ configuration { assistant { vendor model modelCatalogs { vendor models } } } }`)
	if !queried { return }
	testing.expect_value(t, empty, `{"data":{"configuration":{"assistant":{"vendor":"anthropic","model":"","modelCatalogs":[{"vendor":"instance/a","models":["shared"]}]}}}}`)
	empty_filtered: string
	empty_filtered, queried = composed_query(t, &store, `{ modelCatalog(providerInstanceId: "a") { providers { instanceId models { id label origin { remote } } } } }`)
	if !queried { return }
	testing.expect_value(t, empty_filtered, `{"data":{"modelCatalog":{"providers":[{"instanceId":"a","models":[{"id":"shared","label":"shared","origin":{"remote":"local"}}]}]}}}`)
	if !test_model_seed(t, home_path, .Claude_Code, "fake-claude-default") { return }
	if !test_model_seed(t, home_path, .Codex, "fake-codex-default") { return }
	if !test_model_seed(t, home_path, .Antigravity, "fake-agy-default") { return }
	configuration: string
	configuration, queried = composed_query(t, &store, `{ configuration { assistant { vendor model modelCatalogs { vendor models } } } }`)
	if !queried { return }
	testing.expect_value(t, configuration, `{"data":{"configuration":{"assistant":{"vendor":"anthropic","model":"fake-claude-default","modelCatalogs":[{"vendor":"anthropic","models":["fake-claude-default"]},{"vendor":"openai","models":["fake-codex-default"]},{"vendor":"google","models":["fake-agy-default"]},{"vendor":"instance/a","models":["fake-codex-default","shared"]}]}}}}`)
	filtered: string
	filtered, queried = composed_query(t, &store, `{ modelCatalog(providerInstanceId: "a") { providers { instanceId models { id label origin { remote } } } } }`)
	if !queried { return }
	testing.expect_value(t, filtered, `{"data":{"modelCatalog":{"providers":[{"instanceId":"a","models":[{"id":"fake-codex-default","label":null,"origin":{"remote":"local"}},{"id":"shared","label":"shared","origin":{"remote":"local"}}]}]}}}`)
}

@(test)
runtime_catalog_listener_observation_drives_server_state :: proc(t: ^testing.T) {
	Case :: struct {
		enabled:  bool,
		listener: Maybe(u16),
		restart:  bool,
	}
	for c in ([]Case{{true, nil, true}, {false, nil, false}, {true, u16(9000), false}, {true, u16(9001), true}, {false, u16(9000), true}}) {
		status := ca.http_status(c.enabled, 9000, c.listener)
		testing.expect_value(t, status.restart_required, c.restart)
		testing.expect_value(t, status.running, c.listener != nil)
	}
	store: Catalog_Store
	identity: Web_Identity
	root, opened := web_fixture_create(t, store.root[:], "/runtime-catalog-XXXXXX", &identity)
	if !opened { return }
	defer web_fixture_remove(t, cstring(&store.root[0]), identity, true)
	if !catalog_init(t, &store, root) { return }
	server, server_err := new(Config_Unified_Server)
	if !testing.expect(t, server_err == nil && server != nil, "cannot allocate listener catalog server") { return }
	defer free(server)
	opts := Config_Unified_Options{root = catalog_root(&store), allow = "configuration", field = .Read}
	if !testing.expect(t, config_unified_server_init(server, opts), "cannot initialize listener catalog server") { return }
	server.admin.listener = u16(9001)
	if !testing.expect(t, composed_ready(&server.session), "cannot prepare listener catalog session") { return }
	text := `{"query":"{ configuration { server { boundPort restartRequired state } } }"}`
	response, err := config_unified_execute_proc(rawptr(server), config_unified_principal(server), transmute([]byte)text, config_admin_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if !testing.expect_value(t, err, gql.Exec_Error.None) { return }
	testing.expect_value(t, string(response.body), `{"data":{"configuration":{"server":{"boundPort":9001,"restartRequired":true,"state":"running"}}}}`)
}
