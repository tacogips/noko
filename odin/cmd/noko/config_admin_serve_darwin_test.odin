#+test
#+build darwin
package main

// Refusals of the production executor that must precede any settings access.
// ROOT does not exist and the resolution count stays zero.

import "core:strings"
import "core:testing"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
BODY :: `{"query":"mutation { addWorkflowDirectoryConfiguration(input: {expectedRevision: 1, expectedProfile: \"p\", path: \"/noko-test/granted\"}) { revision } }"}`

@(private = "file")
OTHER_BODY :: `{"query":"mutation { addWorkflowDirectoryConfiguration(input: {expectedRevision: 1, expectedProfile: \"p\", path: \"/noko-test/other\"}) { revision } }"}`

@(private = "file")
refusal_server :: proc(t: ^testing.T) -> ^Config_Admin_Server {
	server := new(Config_Admin_Server)
	opts, help, ok := config_admin_parse(
		[]string{"--configuration-admin", "p", "--root", "/noko-test/absent", "--once", "--allow", "addWorkflowDirectoryConfiguration", "--directory", "/noko-test/granted"},
	)
	testing.expect(t, ok && !help)
	testing.expect(t, config_admin_server_init(server, opts))
	return server
}

@(private = "file")
refused_before_access :: proc(t: ^testing.T, server: ^Config_Admin_Server, principal: rawptr, body, code: string) {
	text := body
	response, err := config_admin_execute_proc(rawptr(server), principal, transmute([]byte)text, config_admin_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expectf(t, strings.contains(string(response.body), code), "%s", string(response.body))
	testing.expect_value(t, server.resolutions, 0)
	testing.expect_value(t, server.pin_count, 0)
}

@(test)
config_admin_foreign_principals_open_nothing :: proc(t: ^testing.T) {
	server := refusal_server(t)
	defer free(server)
	retired := refusal_server(t)
	defer free(retired)

	refused_before_access(t, server, nil, BODY, "UNAUTHENTICATED")
	refused_before_access(t, server, config_admin_principal(retired), BODY, "UNAUTHENTICATED")
}

@(test)
config_admin_ungranted_argument_opens_nothing :: proc(t: ^testing.T) {
	server := refusal_server(t)
	defer free(server)

	refused_before_access(t, server, config_admin_principal(server), OTHER_BODY, "FORBIDDEN")
}
