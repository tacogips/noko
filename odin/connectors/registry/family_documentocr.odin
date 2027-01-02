package connector_registry

import spec "../documentocr/spec"

@(private = "file")
documentocr_operations: [spec.COUNT]Operation

@(private = "file")
documentocr_family := Family {
	id = spec.FAMILY,
	title = "Google Document OCR",
	configured_host = true, // derived from the location in the checked policy
	credential_header = "Authorization",
	credential_prefix = "Bearer ",
	operations = documentocr_operations[:],
}

@(init, private = "file")
register_documentocr :: proc "contextless" () {
	for i in 0..<spec.COUNT {
		row := spec.at(i)
		effect := Effect.Read
		if row.role == .Writer {effect = .Write}
		if row.role == .Deleter {effect = .Delete}
		documentocr_operations[i] = {row.operation, effect, row.operation}
	}
	add(&documentocr_family)
}
