// The Google account that Gmail, Docs and Calendar connectors sign in with.
// Secrets travel in the form body, so there is no credential host or header.
// The id is also the credential store's service name.
package connector_registry

@(private = "file")
SCOPE :: "oauth2"

@(private = "file")
google_hosts := [?]string{"oauth2.googleapis.com"}

@(private = "file")
google_operations := [?]Operation{{"sign_in", .Write, SCOPE}, {"refresh", .Write, SCOPE}, {"revoke", .Write, SCOPE}}

@(private = "file")
google := Family {
	id         = "google",
	title      = "Google account",
	hosts      = google_hosts[:],
	operations = google_operations[:],
}

@(init, private = "file")
register_google :: proc "contextless" () {
	add(&google)
}
