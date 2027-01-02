#+test
package main

// Production validation of the provider GraphQL root without a socket: the
// same execute procedure the loopback host passes to the transport.

import "core:strings"
import "core:sys/posix"
import "core:testing"
import lc "../../localconfig"
import pv "../../providers"
import ps "../../providers/store"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
Provider_Fixture :: struct {
	root:     [posix.PATH_MAX + 1]u8,
	identity: Web_Identity,
	loc:      lc.Locator,
}

@(private = "file")
provider_fixture :: proc(t: ^testing.T, f: ^Provider_Fixture) -> bool {
	root, created := web_fixture_create(t, f.root[:], "/provider-gql-XXXXXX", &f.identity)
	if !created { return false }
	transferred := false
	defer if !transferred {
		web_fixture_remove(t, cstring(&f.root[0]), f.identity, populated = true)
	}

	loc, r := lc.resolve(root, "p")
	if !testing.expect_value(t, r, lc.Reason.None) { return false }
	_, ir := lc.init(&loc)
	if !testing.expect_value(t, ir, lc.Reason.None) { return false }
	f.loc = loc
	transferred = true
	return true
}

// One fresh admitted session and one request, as one served attempt.
@(private = "file")
provider_request :: proc(t: ^testing.T, f: ^Provider_Fixture, op: pv.Op, expected: u64, body: string, want_applies: int, wide: ^gql.Limits = nil, loc := #caller_location) -> string {
	server := new(Provider_Server, context.temp_allocator)
	testing.expect(t, provider_server_init(server, f.loc, "local", op, expected), loc = loc)
	s := &server.session
	testing.expect(t, rs.rs_prepare(s, provider_server_mount_ok(server)) && rs.rs_bind(s, true) && rs.rs_begin(s) && rs.rs_identify(s, true), loc = loc)
	limits := wide != nil ? wide^ : provider_limits()
	response, err := provider_execute_proc(server, provider_principal(server), transmute([]byte)body, limits, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None, loc = loc)
	testing.expect_value(t, server.applies, want_applies, loc = loc)
	out := strings.clone(string(response.body), context.temp_allocator)
	gql.destroy_response(&response, context.allocator)
	return out
}

@(private = "file")
provider_revision :: proc(t: ^testing.T, f: ^Provider_Fixture) -> u64 {
	s := new(pv.Snapshot, context.temp_allocator)
	testing.expect_value(t, ps.load(&f.loc, "local", s), pv.Reason.None)
	return s.revision
}

@(private = "file")
SAVE :: `{"query":"mutation { saveProviderInstance(input:{instanceId:\"fixture\",driver:\"codex\",customModels:[\"model-one\",\"model-one\"]}) { revision provider { instanceId models { id sources } } } }"}`

@(test)
provider_graphql_commits_once_and_reads_back :: proc(t: ^testing.T) {
	f: Provider_Fixture
	if !provider_fixture(t, &f) { return }
	defer web_fixture_remove(t, cstring(&f.root[0]), f.identity, populated = true)
	// A partial typed update through variables. It never creates a missing entry.
	update := `{"query":"mutation($input: SaveProviderInstanceInput!) { saveProviderInstance(input:$input) { revision provider { driver label models { id } } } }","variables":{"input":{"instanceId":"fixture","label":"Shown","driver":null}}}`
	testing.expect_value(t, provider_request(t, &f, .Update, 0, update, 1), PROVIDER_ERROR_BODY)
	testing.expect_value(t, provider_revision(t, &f), u64(0))
	added := provider_request(t, &f, .Add, 0, SAVE, 1)
	testing.expect(t, strings.has_prefix(added, `{"data":{"saveProviderInstance":{"revision":"1","provider":{"instanceId":"fixture"`), added)
	testing.expect_value(t, strings.count(added, `"id":"model-one"`), 1)
	stale := provider_request(t, &f, .Add, 0, SAVE, 1)
	testing.expect_value(t, stale, PROVIDER_ERROR_BODY)
	testing.expect_value(t, provider_revision(t, &f), u64(1))
	shown := provider_request(t, &f, .Show, 0, `{"query":"{ alias: provider(instanceId:\"fixture\") { provider { driver builtIn availability account } } }"}`, 1)
	testing.expect_value(t, shown, `{"data":{"alias":{"provider":{"driver":"codex","builtIn":false,"availability":null,"account":null}}}}`)
	absent := provider_request(t, &f, .Show, 0, `{"query":"{ provider(instanceId:\"hidden\") { revision } }"}`, 1)
	testing.expect_value(t, absent, PROVIDER_ERROR_BODY)
	// The same update now applies and preserves the declarations.
	updated := provider_request(t, &f, .Update, 1, update, 1)
	testing.expect(t, strings.has_prefix(updated, `{"data":{"saveProviderInstance":{"revision":"2","provider":{"driver":"codex","label":"Shown"`), updated)
	testing.expect_value(t, strings.count(updated, `"id":"model-one"`), 1)
	testing.expect_value(t, provider_request(t, &f, .Update, 1, update, 1), PROVIDER_ERROR_BODY)
	testing.expect_value(t, provider_revision(t, &f), u64(2))
}

@(test)
provider_graphql_denials_have_no_effect :: proc(t: ^testing.T) {
	f: Provider_Fixture
	if !provider_fixture(t, &f) { return }
	defer web_fixture_remove(t, cstring(&f.root[0]), f.identity, populated = true)
	denied := provider_request(t, &f, .List, 0, SAVE, 0)
	testing.expect_value(t, denied, PROVIDER_FORBIDDEN_BODY)
	bad := []string{
		``,
		`{`,
		`{"query":"mutation { saveProviderInstance("}`,
		`{"query":"mutation { a: saveProviderInstance(input:{instanceId:\"a\",driver:\"codex\"}) { revision } b: saveProviderInstance(input:{instanceId:\"b\",driver:\"codex\"}) { revision } }"}`,
		`{"query":"mutation { saveProviderInstance(input:{instanceId:\"a\",driver:\"codex\",account:\"x\"}) { revision } }"}`,
		`{"query":"mutation { saveProviderInstance(input:{instanceId:\"a\",driver:\"codex\"}) { revision nope } }"}`,
		`{"query":"mutation { ...f } fragment f on Mutation { ...f }"}`,
		`{"query":"mutation { saveProviderInstance(input:{instanceId:\"a\",driver:\"codex\"}) @skip(if:true) { revision } }"}`,
	}
	for body in bad {
		out := provider_request(t, &f, .Add, 0, body, 0)
		testing.expect(t, !strings.contains(out, `"revision"`), body)
	}
	for body in ([]string{
		`{"query":"mutation { saveProviderInstance(input:{instanceId:\"BAD\",driver:\"codex\"}) { revision } }"}`,
		`{"query":"mutation { saveProviderInstance(input:{instanceId:\"a\",driver:\"cursor\"}) { revision } }"}`,
		`{"query":"mutation { saveProviderInstance(input:{instanceId:\"a\",driver:\"openai\",apiKeyEnvironment:\"sk-literal\"}) { revision } }"}`,
	}) {
		testing.expect_value(t, provider_request(t, &f, .Add, 0, body, 0), PROVIDER_ERROR_BODY)
	}
	// A wider caller limit still admits one raw root only.
	wide := provider_limits()
	wide.root_fields = 8
	two := `{"query":"mutation { a: saveProviderInstance(input:{instanceId:\"a\",driver:\"codex\"}) { revision } b: saveProviderInstance(input:{instanceId:\"b\",driver:\"codex\"}) { revision } }"}`
	refused := provider_request(t, &f, .Add, 0, two, 0, &wide)
	testing.expect(t, strings.contains(refused, "RESOURCE_LIMIT"), refused)
	testing.expect_value(t, provider_revision(t, &f), u64(0))
	// A write is refused before it starts under a lower output budget.
	for which in 0 ..< 3 {
		narrow := provider_limits()
		switch which {
		case 0: narrow.result_nodes -= 1
		case 1: narrow.projected_nodes -= 1
		case 2: narrow.response_bytes -= 1
		}
		testing.expect_value(t, provider_request(t, &f, .Add, 0, SAVE, 0, &narrow), PROVIDER_ERROR_BODY)
	}
	testing.expect_value(t, provider_revision(t, &f), u64(0))
	// Each of the two refused aliased roots is valid on its own.
	first := provider_request(t, &f, .Add, 0, `{"query":"mutation { a: saveProviderInstance(input:{instanceId:\"a\",driver:\"codex\"}) { revision } }"}`, 1, &wide)
	testing.expect_value(t, first, `{"data":{"a":{"revision":"1"}}}`)
	second := provider_request(t, &f, .Add, 1, `{"query":"mutation { b: saveProviderInstance(input:{instanceId:\"b\",driver:\"codex\"}) { revision } }"}`, 1, &wide)
	testing.expect_value(t, second, `{"data":{"b":{"revision":"2"}}}`)
}

@(test)
provider_graphql_foreign_principal_is_unauthenticated :: proc(t: ^testing.T) {
	f: Provider_Fixture
	if !provider_fixture(t, &f) { return }
	defer web_fixture_remove(t, cstring(&f.root[0]), f.identity, populated = true)
	server := new(Provider_Server, context.temp_allocator)
	testing.expect(t, provider_server_init(server, f.loc, "local", .Add, 0))
	foreign_principal: u8
	body := SAVE
	response, err := provider_execute_proc(server, &foreign_principal, transmute([]byte)string(body), provider_limits(), context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, response.code, gql.Error_Code.Unauthenticated)
	gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, server.applies, 0)
}

@(test)
provider_parse_rejects_unsupported_options :: proc(t: ^testing.T) {
	base := []string{"add", "--profile-dir", "/r", "--profile", "p", "--id", "a", "--driver", "codex", "--expected-revision", "0"}
	_, ok := provider_parse(base)
	testing.expect(t, ok)
	_, ok = provider_parse({"serve", "--once", "--operation", "update", "--profile-dir", "/r", "--profile", "p", "--expected-revision", "1"})
	testing.expect(t, ok)
	for option in ([]string{"--account", "--provider-name", "--provider-proxy", "--label", "--base-url", "--executable", "--listen", "--id"}) {
		args := make([]string, len(base) + 2, context.temp_allocator)
		copy(args, base)
		args[len(base)], args[len(base) + 1] = option, "x"
		_, ok = provider_parse(args)
		testing.expect(t, !ok, option)
	}
}
