package googleanalytics_consumer

import "core:mem"
import "core:strings"
import "core:testing"
import ga "../../../odin/connectors/googleanalytics"
import spec "../../../odin/connectors/googleanalytics/spec"
import registry "../../../odin/connectors/registry"

@(test)
googleanalytics_discovery :: proc(t: ^testing.T) {
	family, found := registry.find("google-analytics")
	if !testing.expect(t, found && family != nil) do return
	if !testing.expect(t, family.social != nil) do return
	testing.expect_value(t, len(family.operations), 251)
	testing.expect_value(t, len(family.social.operations), 251)
	for id in 1..=spec.ROW_COUNT {
		row := spec.get(spec.ID(id))
		if row.supported {
			testing.expect_value(t, spec.resolve(row.name), row.id)
			testing.expect(t, spec.field_row(row.field).id == row.id)
		} else {
			testing.expect_value(t, spec.resolve(row.name), spec.ID(0))
		}
	}
	for field in ([]string{"gaCreateProperty", "gtmPublishVersion", "gaBatchGetAccountAccessBindings"}) {
		row := spec.field_row(field)
		testing.expect(t, row.id != 0 && !row.supported)
	}
}

@(test)
googleanalytics_wire_and_negative_grammar :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	target: [16384]u8
	body: [65536]u8
	cases := []struct{args: []string, authority, target, body: string}{
		{[]string{"ga_account", "--account", "ar", "--grant", "ga_account", "--name", "accounts/1", "--select", "displayName"},
		 "analyticsadmin.googleapis.com", "/v1beta/accounts/1", ""},
		{[]string{"ga_metadata", "--account", "ar", "--grant", "ga_metadata", "--name", "properties/123/metadata"},
		 "analyticsdata.googleapis.com", "/v1beta/properties/123/metadata", ""},
		{[]string{"gtm_tags", "--account", "ar", "--grant", "gtm_tags", "--parent",
			"accounts/123/containers/456/workspaces/789", "--page", `{"nextPageToken":"a+/="}`},
		 "tagmanager.googleapis.com", "/tagmanager/v2/accounts/123/containers/456/workspaces/789/tags?pageToken=a%2B%2F%3D", ""},
		{[]string{"ga_create_audience", "--account", "aw", "--grant", "ga_create_audience", "--parent", "properties/123",
			"--body", `{"z":{"z":1,"a":2},"displayName":"Synthetic"}`, "--plan"},
		 "analyticsadmin.googleapis.com", "/v1alpha/properties/123/audiences", `{"displayName":"Synthetic","z":{"a":2,"z":1}}`},
		{[]string{"gtm_create_tag", "--account", "tw", "--grant", "gtm_create_tag", "--parent",
			"accounts/123/containers/456/workspaces/789", "--body", `{"displayName":"Synthetic"}`, "--plan"},
		 "tagmanager.googleapis.com", "/tagmanager/v2/accounts/123/containers/456/workspaces/789/tags", `{"displayName":"Synthetic"}`},
		{[]string{"ga_delete_property", "--account", "aa", "--grant", "ga_delete_property",
			"--name", "properties/123", "--allow-delete", "--plan"},
		 "analyticsadmin.googleapis.com", "/v1alpha/properties/123", ""},
	}
	for example in cases {
		cmd, parsed := ga.parse(example.args, a)
		if !testing.expect(t, parsed, example.args[0]) do continue
		wire, built := ga.build_wire(cmd.id, cmd.operands, target[:], body[:], a)
		if !testing.expect(t, built, example.args[0]) do continue
		testing.expect_value(t, wire.authority, example.authority)
		testing.expect_value(t, wire.target, example.target)
		testing.expect_value(t, string(wire.body), example.body)
	}
	invalid := [][]string{
		{"gtm_tags", "--account", "ar", "--grant", "gtm_tags", "--parent", "accounts/123/containers/456/workspaces/789",
		 "--page", `{"pageSize":1}`},
		{"ga_delete_property", "--account", "aa", "--grant", "ga_delete_property", "--name", "accounts/123", "--allow-delete", "--plan"},
		{"ga_delete_property", "--account", "aa", "--grant", "ga_delete_property", "--name", "properties/123", "--plan"},
		{"ga_create_property", "--account", "aw", "--grant", "ga_create_property", "--plan"},
		{"ga_account", "--account", "ar", "--name", "accounts/1"},
		{"ga_account", "--account", "ar", "--grant", "gaAccount", "--name", "accounts/1"},
		{"ga_account", "--account", "ar", "--grant", "ga_account", "--name", "accounts/1", "--endpoint", "https://localhost"},
	}
	for argv in invalid {
		_, parsed := ga.parse(argv, a)
		testing.expect(t, !parsed, argv[0])
	}
}

@(test)
googleanalytics_graphql_preflight :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	doc, result := ga.parse_document(`query A($name: String!) { acct: gaAccount(name: $name) { label: displayName } }`,
		`{"name":"accounts/123"}`, .Reader, a)
	testing.expect_value(t, result, ga.Document_Error.Ok)
	testing.expect_value(t, doc.count, u8(1))
	testing.expect_value(t, doc.roots[0].key, "acct")
	_, unsupported := ga.parse_document(`mutation { p: gaCreateProperty }`, "", .Writer, a)
	testing.expect_value(t, unsupported, ga.Document_Error.Unsupported)
	_, wrong_tier := ga.parse_document(`mutation { hidden: gaDeleteProperty(name:"properties/123", confirm:"properties/123") }`, "", .Writer, a)
	testing.expect_value(t, wrong_tier, ga.Document_Error.Tier)
	_, double := ga.parse_document(`mutation {
		first: gaCreateAudience(parent:"properties/123", body:{displayName:"Synthetic"})
		second: gtmCreateTag(parent:"accounts/1/containers/2/workspaces/3", body:{displayName:"Synthetic"})
	}`, "", .Writer, a)
	testing.expect_value(t, double, ga.Document_Error.Invalid)
	_, nested := ga.parse_document(`{ gaAccount(name:"accounts/123") { hidden: gaDeleteProperty } }`, "", .Admin, a)
	testing.expect_value(t, nested, ga.Document_Error.Invalid)
	_, variables := ga.parse_document(`query A($name:String!) {gaAccount(name:$name){displayName}}`, `{"name":1}`, .Reader, a)
	testing.expect_value(t, variables, ga.Document_Error.Invalid)
	bad, bad_result := ga.parse_document(`{ gaRunReport(property:"properties/123",request:{dimensions:[{name:44}]}){rowCount} }`, "", .Reader, a)
	if bad_result == .Ok {
		testing.expect(t, !ga.preflight({id = bad.roots[0].operation, operands = bad.roots[0].operands}, a))
	}
	buffer: [65536]u8
	n, ok := ga.schema(.Writer, buffer[:])
	if testing.expect(t, ok) {
		sdl := string(buffer[:n])
		testing.expect(t, strings.contains(sdl, "gaCreateProperty: JSON @deprecated"))
		testing.expect(t, !strings.contains(sdl, "gaRunReport("))
		testing.expect(t, !strings.contains(sdl, "gaDeleteProperty("))
	}
	reader_n, reader_ok := ga.schema(.Reader, buffer[:])
	if testing.expect(t, reader_ok) {
		testing.expect(t, strings.contains(string(buffer[:reader_n]), "gaRunReport(property: String!, request: GAReportRequestInput!): GAReport"))
	}
}

@(test)
googleanalytics_every_discovery_example_is_a_typed_request :: proc(t: ^testing.T) {
	family, found := registry.find("google-analytics")
	if !testing.expect(t, found && family != nil) do return
	if !testing.expect(t, family.social != nil) do return
	for row in family.social.operations {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		// Family examples use single-quoted JSON with no unescaped spaces.
		text := row.example
		fields: [32]string
		count := 0
		for field in strings.split_iterator(&text, " ") {
			if !testing.expect(t, count < len(fields), row.name) do return
			fields[count] = strings.trim(field, "'")
			count += 1
		}
		if !testing.expect(t, count >= 4, row.name) do continue
		parsed, ok := ga.parse(fields[3:count], a)
		if !testing.expect(t, ok, row.name) do continue
		testing.expect(t, parsed.id == spec.resolve(row.name), row.name)
		testing.expect(t, ga.preflight(parsed, a), row.name)
	}
}
