package connector_registry

@(private = "file")
public_workflow_hosts := [?]string{
	"www.bing.com", "html.duckduckgo.com", "api.github.com", "hn.algolia.com", "openrouter.ai",
}

@(private = "file")
public_workflow_credentials := [?]string{"openrouter.ai"}

@(private = "file")
public_workflow_operations := [?]Operation{{"search", .Read, "search-discovery-only"}}

@(private = "file")
public_workflow := Family{
	id = "publicworkflow", title = "Public workflow discovery",
	hosts = public_workflow_hosts[:], credential_hosts = public_workflow_credentials[:],
	credential_header = "Authorization", credential_prefix = "Bearer ",
	operations = public_workflow_operations[:],
}

@(init, private = "file")
register_public_workflow :: proc "contextless" () {
	add(&public_workflow)
}
