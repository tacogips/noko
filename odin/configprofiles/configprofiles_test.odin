#+test
#+build darwin
package configprofiles

import "core:mem"
import "core:strings"
import "core:testing"
import localconfig "../localconfig"
import gql "../../vendor/odin-graphql/graphql"

@(private = "file")
test_limits :: proc() -> gql.Limits {
	return {
		body_bytes = 32768, document_bytes = 8192, tokens = 1024, depth = 12, container_entries = 128,
		input_value_nodes = 512, selections = 128, aliases = 32, root_fields = 1,
		fragment_expansions = 32, result_nodes = 2048, projected_nodes = 4096, response_bytes = 65536,
	}
}

@(private = "file")
test_principal: u8

// Admit one body and release any refusal.
@(private = "file")
admitted :: proc(grant: Grant, body: string) -> (Request, bool) {
	req, refusal, ok := admit(grant, rawptr(&test_principal), transmute([]u8)body, test_limits(), context.allocator)
	if !ok {gql.destroy_response(&refusal, context.allocator)}
	return req, ok
}

SWITCH_BODY :: `{"query":"mutation M($i: ProfileConfigurationInput!) { switchProfileConfiguration(input: $i) { revision profile profiles } }","variables":{"i":{"expectedRevision":1,"expectedProfile":"default","name":"work"}}}`

@(test)
admission_records_typed_variables_and_literals :: proc(t: ^testing.T) {
	req, ok := admitted(.Switch, SWITCH_BODY)
	testing.expect(t, ok)
	testing.expect(t, req.input_valid)
	testing.expect_value(t, req.expected_revision, i64(1))
	testing.expect_value(t, localconfig.name_string(&req.name), "work")
	testing.expect_value(t, req.selected_count, 3)
	testing.expect_value(t, req.selected[0], Selected.Revision)

	literal, literal_ok := admitted(.Create, `{"query":"mutation { createProfileConfiguration(input: {expectedRevision: 0, expectedProfile: \"default\", name: \"BAD\"}) { revision } }"}`)
	testing.expect(t, literal_ok)
	testing.expect(t, !literal.input_valid)

	_, read_ok := admitted(.Read, `{"query":"{ configuration { profile revision profiles } }"}`)
	testing.expect(t, read_ok)
}

@(test)
admission_refuses_every_other_shape :: proc(t: ^testing.T) {
	_, control := admitted(.Read, `{"query":"query Q { configuration { profile } }"}`)
	testing.expect(t, control)
	for body in ([]string{
		``,
		`[]`,
		`[{"query":"{ configuration { profile } }"}]`,
		`{"query":"{ configuration { profile } }"`,
		`{"query":"{ configuration { profile } }","query":"{ configuration { profile } }"}`,
		`{"query":"{ configuration { profile } }","extra":1}`,
		`{"query":"{ a: configuration { profile } }"}`,
		`{"query":"{ configuration { p: profile } }"}`,
		`{"query":"{ configuration { profile profile } }"}`,
		`{"query":"{ configuration { profile } configuration { revision } }"}`,
		`{"query":"{ configuration { profile } __typename }"}`,
		`{"query":"{ configuration { __typename } }"}`,
		`{"query":"{ configuration { profile appearance } }"}`,
		`{"query":"{ configuration { ...F } } fragment F on Configuration { profile }"}`,
		`{"query":"{ configuration { profile @include(if: true) } }"}`,
		`{"query":"{ __schema { types { name } } }"}`,
		`{"query":"query A { configuration { profile } } query B { configuration { profile } }","operationName":"A"}`,
		`{"query":"mutation { createProfileConfiguration(input: {expectedRevision: 0, expectedProfile: \"default\", name: \"x\"}) { revision } }"}`,
		`{"query":"{ configuration(x: 1) { profile } }"}`,
		`{"query":"{ configuration { profile } }","variables":{"a":[[[[1]]]]}}`,
	}) {
		_, ok := admitted(.Read, body)
		testing.expectf(t, !ok, "%s", body)
	}
	for body in ([]string{
		`{"query":"{ configuration { profile } }"}`,
		`{"query":"mutation { removeProfileConfiguration(input: {expectedRevision: 1, expectedProfile: \"default\", name: \"work\"}) { revision } }"}`,
		`{"query":"mutation { a: switchProfileConfiguration(input: {expectedRevision: 1, expectedProfile: \"default\", name: \"work\"}) { revision } b: switchProfileConfiguration(input: {expectedRevision: 2, expectedProfile: \"work\", name: \"default\"}) { revision } }"}`,
		`{"query":"mutation { switchProfileConfiguration(input: {expectedRevision: 1, expectedProfile: \"default\", name: \"work\"}) { revision nope } }"}`,
		`{"query":"mutation { switchProfileConfiguration(input: {expectedRevision: 1, expectedProfile: \"default\", name: \"work\", path: \"/x\"}) { revision } }"}`,
		`{"query":"mutation { switchProfileConfiguration(input: {expectedRevision: 2147483648, expectedProfile: \"default\", name: \"work\"}) { revision } }"}`,
		`{"query":"mutation { switchProfileConfiguration(input: {expectedRevision: 1, name: \"work\"}) { revision } }"}`,
	}) {
		_, ok := admitted(.Switch, body)
		testing.expectf(t, !ok, "%s", body)
	}
	padding := strings.repeat(" ", 8193)
	defer delete(padding)
	long := strings.concatenate({`{"query":"{ configuration { profile } }`, padding, `"}`})
	defer delete(long)
	_, ok := admitted(.Read, long)
	testing.expect(t, !ok)
}

// Fails every allocation from the chosen one on.
@(private = "file")
Failing :: struct {
	backing:   mem.Allocator,
	remaining: int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := cast(^Failing)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if f.remaining == 0 {return nil, .Out_Of_Memory}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
failed_reservation_performs_no_change :: proc(t: ^testing.T) {
	req, ok := admitted(.Switch, SWITCH_BODY)
	testing.expect(t, ok)
	// The root does not exist. A first allocation failure must not reach it.
	failing := Failing{backing = context.allocator}
	response, confirmed := run("/nonexistent-configprofiles", &req, test_limits(), mem.Allocator{failing_proc, &failing})
	testing.expect(t, !confirmed)
	gql.destroy_response(&response, context.allocator)

	response, confirmed = run("/nonexistent-configprofiles", &req, test_limits(), context.allocator)
	testing.expect(t, !confirmed)
	testing.expect(t, strings.contains(string(response.body), "CONFIGURATION_IO_FAILURE"))
	gql.destroy_response(&response, context.allocator)

	invalid := req
	invalid.input_valid = false
	response, confirmed = run("/nonexistent-configprofiles", &invalid, test_limits(), context.allocator)
	testing.expect(t, strings.contains(string(response.body), "INVALID_CONFIGURATION"))
	gql.destroy_response(&response, context.allocator)
}
