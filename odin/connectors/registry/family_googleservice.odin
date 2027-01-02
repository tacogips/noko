// Metadata only. The host still selects one credential origin for each request.
package connector_registry

import spec "../googleservice/spec"

@(private = "file")
google_service_hosts := [?]string{
	"cloudresourcemanager.googleapis.com",
	"serviceusage.googleapis.com",
	"apikeys.googleapis.com",
	"cloudbilling.googleapis.com",
}

@(private = "file")
google_service_operations: [spec.COUNT]Operation

@(private = "file")
google_service_family := Family {
	id = spec.FAMILY,
	title = "Google Service",
	hosts = google_service_hosts[:],
	credential_hosts = google_service_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations = google_service_operations[:],
}

@(init, private = "file")
register_google_service :: proc "contextless" () {
	for index in 0..<spec.COUNT {
		row := spec.at(index)
		effect := Effect.Read
		if row.mutation {effect = .Write}
		if row.method == .Delete {effect = .Delete}
		google_service_operations[index] = {row.suffix, effect, row.grant}
	}
	add(&google_service_family)
}
