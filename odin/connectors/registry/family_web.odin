// Public web without credentials (odin/connectors/web).
package connector_registry

@(private = "file")
web_operations := [?]Operation{{"fetch", .Read, "public_web"}, {"feed", .Read, "public_web"}, {"collect", .Read, "public_web"},
	{"rest_get", .Read, "public_web"}, {"rest_write", .Write, "web_mutate"}, {"rest_delete", .Delete, "web_mutate"},
	{"strategy_read", .Read, "public_web"}, {"strategy_save", .Write, "web_strategy_local"}, {"strategy_model", .Send, "web_model_input"},
}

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
