#+test
package main

import sapi "../../serviceapi"
import sm "../../servicemanifest"
import gql "../../../vendor/odin-graphql/graphql"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
service_effects_cli_parses_closed_options :: proc(t: ^testing.T) {
	opts, ok := service_effects_parse({"--scope", "read", "--profile", "reader", "--id", "web.fetch"})
	testing.expect(t, ok)
	testing.expect_value(t, opts.ceiling, sm.Scopes{.Discover, .Read})
	testing.expect_value(t, opts.request.requested, sm.Scopes{.Read})
	testing.expect_value(t, opts.request.id, "web.fetch")
	for tail in ([?][]string{
		{}, {"--profile", "reader", "--root", "/unused"}, {"--profile", "reader", "--id", ""},
		{"--profile", "reader", "--profile", "inspect"}, {"--profile", "reader", "--scope", "public_web"},
		{"--profile", "reader", "--scope", "read", "--scope", "read"}, {"--profile", "Reader"},
		{"--profile", "reader", "--executable-only"}, {"--profile", "reader", "--id", "--help"},
	}) {
		_, ok = service_effects_parse(tail)
		testing.expectf(t, !ok, "accepted %v", tail)
	}
	serve, good := service_serve_parse({"--effects", "--root", "/unused", "--profile", "inspect", "--once"})
	testing.expect(t, good && serve.effects)
	_, good = service_serve_parse({"--effects", "--effects", "--root", "/unused", "--profile", "inspect", "--once"})
	testing.expect(t, !good)
}

@(test)
service_effects_comparison_refuses_ambiguous_or_hidden_rows :: proc(t: ^testing.T) {
	storage: Service_Effects_Storage
	snapshot, err := service_effects_build(&storage, .Darwin)
	if !testing.expect_value(t, err, sm.Error.None) {return}
	testing.expect_value(t, snapshot.count, 13)
	for i in 1 ..< snapshot.count {
		testing.expect(t, snapshot.rows[i-1].id < snapshot.rows[i].id)
	}
	selection, denied := sm.effects_select(&snapshot, {.Discover}, {id = "noko.pdf.info"})
	testing.expect_value(t, denied, sm.Error.Denied)
	testing.expect_value(t, selection.count, 0)
	selection, denied = sm.effects_select(&snapshot, {.Discover, .Read}, {requested = {.Read}, has_requested = true})
	testing.expect_value(t, denied, sm.Error.None)
	testing.expect_value(t, selection.count, 0)
	_, denied = sm.effects_select(&snapshot, {.Discover}, {requested = {.Read}, has_requested = true})
	testing.expect_value(t, denied, sm.Error.Not_Granted)
	_, denied = sm.effects_select(&snapshot, {.Discover}, {id = "WEB.fetch"})
	testing.expect_value(t, denied, sm.Error.Unknown_Id)
	_, denied = sm.effects_select(&snapshot, {.Read}, {})
	testing.expect_value(t, denied, sm.Error.Denied)
	duplicates := [?]sm.Effect_Row{snapshot.rows[0], snapshot.rows[0]}
	refused, why := sm.effects_compile(duplicates[:], .Darwin)
	testing.expect_value(t, why, sm.Error.Duplicate_Key)
	testing.expect(t, !refused.valid)
	too_many: [sm.MAX_OPERATIONS + 1]sm.Effect_Row
	refused, why = sm.effects_compile(too_many[:], .Darwin)
	testing.expect_value(t, why, sm.Error.Budget)
	testing.expect(t, !refused.valid)
}

@(private = "file")
expect_effect_graphql :: proc(t: ^testing.T, api: ^sapi.Api, body, expected: string, success: bool) {
	resp, err := sapi.execute(api, sapi.principal(api), transmute([]u8)body)
	if !testing.expect_value(t, err, gql.Exec_Error.None) {return}
	defer gql.destroy_response(&resp, context.allocator)
	output := string(resp.body)
	testing.expectf(t, strings.contains(output, expected), "%s expected in %s", expected, output)
	testing.expect_value(t, strings.contains(output, `"data":{`), success)
}

@(test)
service_effects_mounts_one_root_and_preserves_grants :: proc(t: ^testing.T) {
	storage: Service_Effects_Storage
	snapshot, err := service_effects_build(&storage, .Darwin)
	if !testing.expect_value(t, err, sm.Error.None) {return}
	api: sapi.Api
	if !testing.expect(t, sapi.init_effects(&api, &snapshot, "reader")) {return}
	expect_effect_graphql(t, &api,
		`{"query":"query E($id:String){connectorEffects(id:$id){rows{id serviceInvocation operations{id effect reason requiredGrants limits{redirectsMax bodyBytes}}}}}","variables":{"id":"web.rest_write"}}`,
		`"effect":"write_remote","reason":"separate_approval_required","requiredGrants":["web_mutate"],"limits":{"redirectsMax":0,"bodyBytes":65536}`, true)
	expect_effect_graphql(t, &api, `{"query":"{connectorEffects(scopes:[read]){rows{id}}}"}`, `"rows":[]`, true)
	expect_effect_graphql(t, &api, `{"query":"{connector\u0045ffects(id:\"marketing\"){rows{id operations{id}}}}"}`, `"operations":[]`, true)
	for body in ([?]string{
		`{"query":"{connectorEffects(scopes:[read,read]){rows{id}}}"}`,
		`{"query":"{connectorEffects(scopes:[]){rows{id}}}"}`,
		`{"query":"{connectorEffects(id:\"noko.pdf.info\",scopes:[discover]){rows{id}}}"}`,
		`{"query":"{connectorEffects(id:\"no.such.id\"){rows{id}}}"}`,
		`{"query":"{serviceManifest{rows{id}}}"}`,
		`{"query":"{connectorEffects{profile} serviceManifest{profile}}"}`,
		`{"query":"mutation {connectorEffects{profile}}"}`,
	}) {
		expect_effect_graphql(t, &api, body, `"errors"`, false)
	}
}

@(test)
service_effects_limits_and_missing_routes_are_fail_closed :: proc(t: ^testing.T) {
	o := [?]sm.Effect_Operation{{
		id = "fixture", cli = "noko fixture", input = "Input", output = "Output",
		effect = .Read_Local, persistence = "none", requirements = "fixture", platforms = {.Darwin},
	}}
	rows := [?]sm.Effect_Row{{id = "fixture", family = "fixture", version = 1, operations = o[:]}}
	snapshot, err := sm.effects_compile(rows[:], .Darwin)
	if !testing.expect_value(t, err, sm.Error.None) {return}
	selection, denied := sm.effects_select(&snapshot, {.Discover}, {})
	if !testing.expect_value(t, denied, sm.Error.None) {return}
	backing: [4096]u8
	line, rendered := sapi.render_effects_json(backing[:], &snapshot, selection, "inspect")
	if !testing.expect_value(t, rendered, sapi.Effects_Output_Error.None) {return}
	testing.expect(t, strings.contains(line, `"routeSupported":false,"reason":"missing_route"`))
	n := len(line)
	_, rendered = sapi.render_effects_json(backing[:n], &snapshot, selection, "inspect")
	testing.expect_value(t, rendered, sapi.Effects_Output_Error.None)
	line, rendered = sapi.render_effects_json(backing[:n-1], &snapshot, selection, "inspect")
	testing.expect_value(t, rendered, sapi.Effects_Output_Error.Too_Large)
	testing.expect_value(t, line, "")
	api: sapi.Api
	if !testing.expect(t, sapi.init_effects(&api, &snapshot, "inspect")) {return}
	expect_effect_graphql(t, &api, `{"query":"{connectorEffects{rows{operations{routeSupported reason}}}}"}`,
		`"routeSupported":false,"reason":"missing_route"`, true)
	o[0].linked = true
	snapshot, err = sm.effects_compile(rows[:], .Linux)
	if !testing.expect_value(t, err, sm.Error.None) {return}
	if !testing.expect(t, sapi.init_effects(&api, &snapshot, "inspect")) {return}
	expect_effect_graphql(t, &api, `{"query":"{connectorEffects{rows{operations{routeSupported reason}}}}"}`,
		`"routeSupported":false,"reason":"unsupported_platform"`, true)
}

@(private = "file")
Effects_Failing_Allocator :: struct {
	backing: mem.Allocator,
	fail_at, calls: int,
	failed: bool,
}

@(private = "file")
effects_failing_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Effects_Failing_Allocator)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {
			f.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
service_effects_allocation_refusals_are_atomic :: proc(t: ^testing.T) {
	storage: Service_Effects_Storage
	snapshot, err := service_effects_build(&storage, .Darwin)
	if !testing.expect_value(t, err, sm.Error.None) {return}
	selected, denied := sm.effects_select(&snapshot, {.Discover, .Read}, {})
	if !testing.expect_value(t, denied, sm.Error.None) {return}
	output: [sapi.RESPONSE_BYTES]u8
	baseline: [sapi.RESPONSE_BYTES]u8
	want, rendered := sapi.render_effects_json(baseline[:], &snapshot, selected, "reader")
	if !testing.expect_value(t, rendered, sapi.Effects_Output_Error.None) {return}

	api: sapi.Api
	if !testing.expect(t, sapi.init_effects(&api, &snapshot, "reader")) {return}
	body := transmute([]byte)string(`{"query":"{connectorEffects{profile rows{id operations{effect requiredGrants limits{urlBytes bodyBytes}}}}}"}`)
	full, executed := sapi.execute(&api, sapi.principal(&api), body)
	if !testing.expect_value(t, executed, gql.Exec_Error.None) {return}
	defer gql.destroy_response(&full, context.allocator)
	testing.expect_value(t, full.outcome, gql.Outcome.Data)

	cli_done, graph_done := false, false
	for n in 1 ..< 4000 {
		fail := Effects_Failing_Allocator{backing = context.allocator, fail_at = n}
		a := mem.Allocator{procedure = effects_failing_allocate, data = &fail}
		if !cli_done {
			got, why := sapi.render_effects_json(output[:], &snapshot, selected, "reader", a)
			if why == .None {
				testing.expect_value(t, got, want)
			} else {
				testing.expect(t, fail.failed && why == .Memory && got == "")
			}
			cli_done = !fail.failed
		}
		if !graph_done {
			fail = {backing = context.allocator, fail_at = n}
			resp, why := sapi.execute(&api, sapi.principal(&api), body, a)
			if why == .None {
				if resp.outcome == .Data {
					testing.expect_value(t, string(resp.body), string(full.body))
				} else {
					testing.expect(t, fail.failed && !strings.contains(string(resp.body), `"data":{`))
				}
				gql.destroy_response(&resp, a)
			} else {
				testing.expect(t, fail.failed)
			}
			graph_done = !fail.failed
		}
		if cli_done && graph_done {break}
	}
	testing.expect(t, cli_done && graph_done)
}

@(test)
service_effects_response_budget_refuses_the_whole_comparison :: proc(t: ^testing.T) {
	padding: [512]u8
	for &b in padding {b = 'a'}
	text := string(padding[:])
	ops := [?]sm.Effect_Operation{
		{id = "first", cli = text, input = "Input", output = "Output", effect = .Read_Local,
		 persistence = text, requirements = text, platforms = {.Darwin}, linked = true},
		{id = "second", cli = text, input = "Input", output = "Output", effect = .Read_Local,
		 persistence = text, requirements = text, platforms = {.Darwin}, linked = true},
	}
	names: [sm.MAX_OPERATIONS][3]u8
	rows: [sm.MAX_OPERATIONS]sm.Effect_Row
	for &name, i in names {
		name = {'r', u8('a' + i / 16), u8('a' + i % 16)}
		rows[i] = {id = string(name[:]), family = "fixture", version = 1, operations = ops[:]}
	}
	snapshot, err := sm.effects_compile(rows[:], .Darwin)
	if !testing.expect_value(t, err, sm.Error.None) {return}
	selected, denied := sm.effects_select(&snapshot, {.Discover}, {})
	if !testing.expect_value(t, denied, sm.Error.None) {return}
	testing.expect_value(t, selected.count, sm.MAX_OPERATIONS)
	output: [sapi.RESPONSE_BYTES]u8
	line, why := sapi.render_effects_json(output[:], &snapshot, selected, "inspect")
	testing.expect_value(t, why, sapi.Effects_Output_Error.Too_Large)
	testing.expect_value(t, line, "")

	api: sapi.Api
	if !testing.expect(t, sapi.init_effects(&api, &snapshot, "inspect")) {return}
	body := transmute([]byte)string(`{"query":"{connectorEffects{rows{operations{cli persistence requirements}}}}"}`)
	resp, executed := sapi.execute(&api, sapi.principal(&api), body)
	if !testing.expect_value(t, executed, gql.Exec_Error.None) {return}
	defer gql.destroy_response(&resp, context.allocator)
	testing.expect_value(t, resp.code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, resp.limit, gql.Limit_Kind.Response_Bytes)
	testing.expect(t, !strings.contains(string(resp.body), `"data":{`))
}
