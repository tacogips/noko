#+test
#+build darwin
package runhost

import "core:testing"

@(test)
desktop_catalog_review_has_no_run_number_or_store_dependency :: proc(t: ^testing.T) {
	source := transmute([]u8)string(`{"format":"noko-local-v1","id":"test","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"fixture"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`)
	constraint := "01010101010101010101010101010101/test/1"
	req, kind := parse_request("run", {"--store", "/preview", "--run-id", "1", CATALOG_OPTION, constraint})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	compiled, code := admit_source_inputs(source, {}, false, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&compiled)
	key := Catalog_Selected{req.snapshot, source, compiled.revision, compiled.instance}
	req.root, req.run_id = "", 0
	review, ok := catalog_launch_preflight(req, key, context.allocator)
	if !testing.expect(t, ok && review.count == 0 && review.revision == compiled.revision) {return}
	before := desktop_catalog_preview(req, &review)
	req.root, req.run_id = "/different-private-run", 7
	testing.expect(t, desktop_catalog_preview(req, &review) == before)
	key.instance[0] = ~key.instance[0]
	_, admitted := catalog_launch_preflight(req, key, context.allocator)
	testing.expect(t, !admitted)
}
