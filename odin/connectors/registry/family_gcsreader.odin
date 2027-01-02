package connector_registry

import spec "../gcsreader/spec"

@(private = "file")
gcsreader_hosts := [?]string{spec.HOST}

@(private = "file")
gcsreader_operations: [len(spec.NAMES)]Operation

@(private = "file")
gcsreader_family := Family {
	id = spec.FAMILY,
	title = "Google Cloud Storage reader for Document OCR",
	hosts = gcsreader_hosts[:],
	credential_hosts = gcsreader_hosts[:],
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations = gcsreader_operations[:],
}

@(init, private = "file")
register_gcsreader :: proc "contextless" () {
	for name, grant in spec.NAMES {gcsreader_operations[int(grant)] = {name, .Read, name}}
	add(&gcsreader_family)
}
