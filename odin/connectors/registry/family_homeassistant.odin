package connector_registry

@(private = "file")
home_assistant_operations := [?]Operation{
	{"state", .Read, "entity-state"},
	{"states", .Read, "entity-list"},
	{"config", .Read, "configuration"},
	{"service", .Write, "service-call"},
}

@(private = "file")
home_assistant := Family{
	id = "homeassistant",
	title = "Home Assistant",
	configured_host = true,
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations = home_assistant_operations[:],
}

@(init, private = "file")
register_home_assistant :: proc "contextless" () {
	add(&home_assistant)
}
