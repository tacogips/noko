// Public GitHub repository snapshots for `noko package`, read only, no
// credential (odin/connectors/github).
package connector_registry

@(private = "file")
github_hosts := [?]string{"github.com", "codeload.github.com"}

@(private = "file")
github_operations := [?]Operation{{"archive", .Read, "public_repository"}}

@(private = "file")
github := Family {
	id         = "github",
	title      = "GitHub",
	hosts      = github_hosts[:],
	operations = github_operations[:],
}

@(init, private = "file")
register_github :: proc "contextless" () {
	add(&github)
}
