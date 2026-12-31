package connector_registry

import spec "../wrike/spec"

@(private = "file")
wrike_operations: [spec.COUNT]Operation

@(private = "file")
wrike_family := Family {
	id = spec.FAMILY, title = "Wrike",
	hosts = spec.HOSTS[:], credential_hosts = spec.HOSTS[:],
	credential_header = "Authorization", credential_prefix = "Bearer ",
	operations = wrike_operations[:],
}

@(init, private = "file")
register_wrike_family :: proc "contextless" () {
	for index in 0..<spec.COUNT {
		row := spec.get(spec.ID(index + 1))
		effect: Effect = .Read
		if row.role == .Writer {effect = .Write}
		if row.role == .Admin {effect = .Delete}
		wrike_operations[index] = {row.name, effect, row.name}
	}
	add(&wrike_family)
}
