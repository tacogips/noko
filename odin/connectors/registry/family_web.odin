// Public web pages and feeds, read only, no credential (odin/connectors/web).
package connector_registry

@(private = "file")
web_operations := [?]Operation{{"fetch", .Read, "public_web"}, {"feed", .Read, "public_web"}, {"collect", .Read, "public_web"}}

@(private = "file")
web := Family {
	id         = "web",
	title      = "Public web",
	any_host   = true,
	operations = web_operations[:],
}

@(init, private = "file")
register_web :: proc "contextless" () {
	add(&web)
}
