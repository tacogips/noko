package guides

import registry "../connectors/registry"

// Family guides render only after the immutable registry has validated them.
render_social :: proc(family: registry.Social_Family, storage: []u8, skill := false) -> (string, bool) {
	row, valid := registry.find(registry.social_family_name(family))
	if !valid || row.social == nil {return "", false}
	writer := Writer{buf = storage}
	if skill {
		put(&writer, "---\nname: noko-connector-")
		put(&writer, row.id)
		put(&writer, "\ndescription: Use the native ")
		put(&writer, row.id)
		put(&writer, " connector with explicit operation grants.\n---\n\n")
	}
	put(&writer, "# noko connector ")
	put(&writer, row.id)
	put(&writer, "\n\n")
	put(&writer, row.social.guide)
	put(&writer, "\n\nList executable operations with `noko connector ")
	put(&writer, row.id)
	put(&writer, " --help --operations`.\n")
	put(&writer, "Use `noko connector ")
	put(&writer, row.id)
	put(&writer, " OP --help --operation` for exact rights, effects, limits and result.\n")
	return finish(&writer)
}
