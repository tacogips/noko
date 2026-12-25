// Matrix rooms (odin/connectors/matrix). The user's transport configuration
// names the one homeserver, which receives the access token.
package connector_registry

@(private = "file")
SCOPE :: "room"

@(private = "file")
matrix_operations := [?]Operation{{"sync", .Read, SCOPE}, {"message_send", .Send, SCOPE}}

@(private = "file")
matrix_family := Family {
	id                = "matrix",
	title             = "Matrix",
	configured_host   = true,
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations        = matrix_operations[:],
}

@(init, private = "file")
register_matrix :: proc "contextless" () {
	add(&matrix_family)
}
