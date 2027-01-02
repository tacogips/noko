#+test
#+build darwin
package webcli

import "core:testing"

@(test)
webcli_catalog_registry_flags_need_the_catalog_and_pair_the_project :: proc(t: ^testing.T) {
	base := []string{"--graphql-public", "--graphql-catalog", "/p/store", "--graphql-catalog-config", "/p/config"}
	args := make([dynamic]string, context.temp_allocator)
	defer free_all(context.temp_allocator)
	append(&args, ..base)
	append(&args, "--graphql-catalog-registry", "--graphql-catalog-bundle", "first=/p/first.json", "--graphql-catalog-consolidate-min", "1")
	request, message := parse(args[:])
	testing.expect_value(t, message, "")
	testing.expect(t, request.graphql_registry.registry && !request.graphql_registry.author)
	testing.expect_value(t, request.graphql_registry.bundle_count, 1)
	testing.expect_value(t, request.graphql_registry.consolidate_min, 1)

	refused := [?][]string{
		{"--graphql-public", "--graphql-catalog-registry"},
		{"--graphql-catalog-author", "--graphql-catalog-author"},
		{"--graphql-catalog-project", "/p/project"},
		{"--graphql-catalog-consolidate-min", "0"},
	}
	for extra, i in refused {
		clear(&args)
		if i > 0 {append(&args, ..base)}
		append(&args, ..extra)
		_, why := parse(args[:])
		testing.expect(t, why != "")
	}
}
