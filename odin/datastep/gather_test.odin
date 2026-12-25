#+test
package datastep

import "core:testing"

// Lowercase SHA-256 of the canonical batch texts, computed with Python hashlib.
@(private="file")
DIGEST_A :: "3f2d3382920cf76f6c108c87a501b0c6742601774c5db8bd3d71732299a9d852"

@(private="file")
BATCH_SOURCE :: `{"items":[{"id":"a"},{"id":"b"}],"size":1,"uniqueBy":"id","bindItems":true,"context":{"origin":"fixture"}}`

@(private="file")
ITEMS := [2]string{`[{"id":"a"}]`, `[{"id":"b"}]`}

// The stored result of the fan-out step, produced by the batch operation.
@(private="file")
source_text :: proc(t: ^testing.T) -> string {
	out := make([]u8, 4096, context.temp_allocator)
	n, reason := evaluate({op = .Batch, config = BATCH_SOURCE, input = "null"}, out, context.allocator)
	testing.expect_value(t, reason, Reason.None)
	return string(out[:n])
}

@(private="file")
gather :: proc(config, outputs: string, join: Join_Source) -> (string, Reason) {
	out := make([]u8, 4096, context.temp_allocator)
	n, reason := evaluate({op = .Gather, config = config, input = outputs, join = join}, out, context.allocator)
	return string(out[:n]), reason
}

@(test)
gather_round_trip_uses_the_runner_join :: proc(t: ^testing.T) {
	items := ITEMS
	join := Join_Source{"g", source_text(t), items[:]}
	got, reason := gather(`{"groupId":"g","selectedIdsFrom":"/selected"}`, `["{\"selected\":[]}","{\"selected\":[\"b\"]}"]`, join)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, got, `{"context":{"origin":"fixture"},"itemCount":2,"items":[{"id":"b"}],"selectedCount":1}`)
	// A worker text that is not JSON stays a string.
	got, reason = gather(`{"groupId":"g"}`, `["done","done"]`, join)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, got, `{"context":{"origin":"fixture"},"itemCount":2,"items":[{"id":"a"},{"id":"b"}],"selectedCount":2}`)
	// A stated join must equal the runner's.
	_, reason = gather(`{"groupId":"g","join":"{{input}}"}`, `["x","y"]`, join)
	testing.expect_value(t, reason, Reason.None)
	_, reason = gather(`{"groupId":"g","join":{"groupId":"g"}}`, `["x","y"]`, join)
	testing.expect_value(t, reason, Reason.Join)
	_, reason = gather(`{"groupId":"other"}`, `["x","y"]`, join)
	testing.expect_value(t, reason, Reason.Join)
	_, reason = gather(`{"groupId":"g"}`, `["x"]`, join)
	testing.expect_value(t, reason, Reason.Join)
}

@(test)
gather_refuses_a_changed_item_and_a_missing_receipt :: proc(t: ^testing.T) {
	forged := [2]string{`[{"id":"a"}]`, `[{"id":"forged"}]`}
	_, reason := gather(`{"groupId":"g"}`, `["x","y"]`, {"g", source_text(t), forged[:]})
	testing.expect_value(t, reason, Reason.Receipt)
	items := ITEMS
	_, reason = gather(`{"groupId":"g"}`, `["x","y"]`, {"g", `{"items":[]}`, items[:]})
	testing.expect_value(t, reason, Reason.Receipt)
}

// Joins the runner cannot build are checked against the operation itself.
@(private="file")
direct :: proc(config, join: string) -> (string, Reason) {
	w: Work
	work_begin(&w, context.allocator, {}, default_limits())
	defer work_end(&w)
	c, r1 := parse_json(&w, config)
	j, r2 := parse_json(&w, join)
	if r1 != .None || r2 != .None {return "", .Input}
	v, reason := op_gather(&w, c, j)
	if reason != .None {return "", reason}
	out := make([]u8, 4096, context.temp_allocator)
	n, fits := write_value(v, out)
	if !fits {return "", .Limit}
	return string(out[:n]), .None
}

@(private="file")
DIGEST_B_FIELD :: `"batchDigests":["` + DIGEST_A + `","`

@(test)
gather_checks_indices_selection_and_partial_failures :: proc(t: ^testing.T) {
	// The digest of the second batch comes from the batch operation's receipt.
	source := source_text(t)
	w: Work
	work_begin(&w, context.allocator, {}, default_limits())
	defer work_end(&w)
	parsed, r := parse_json(&w, source)
	testing.expect_value(t, r, Reason.None)
	receipt, found := member(parsed, "receipt")
	testing.expect(t, found)
	text, er := encode(&w, receipt)
	testing.expect_value(t, er, Reason.None)

	head := `{"groupId":"g","allBranchesCompleted":true,"context":`
	a := `{"index":0,"status":"completed","item":[{"id":"a"}],"output":{"selected":["a"]}}`
	b := `{"index":1,"status":"completed","item":[{"id":"b"}],"output":{"selected":["b"]}}`
	join := proc(head, receipt, first, second: string) -> string {
		return strings_join({head, receipt, `,"branches":[`, first, `,`, second, `]}`})
	}
	config := `{"groupId":"g","selectedIdsFrom":"/selected"}`
	// Reordered branches give the same order of items.
	got, reason := direct(config, join(head, text, b, a))
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, got, `{"context":{"origin":"fixture"},"itemCount":2,"items":[{"id":"a"},{"id":"b"}],"selectedCount":2}`)
	_, reason = direct(config, join(head, text, a, `{"index":0,"status":"completed","item":[{"id":"b"}],"output":{"selected":["b"]}}`))
	testing.expect_value(t, reason, Reason.Join)
	_, reason = direct(config, join(head, text, a, `{"index":2,"status":"completed","item":[{"id":"b"}],"output":{"selected":["b"]}}`))
	testing.expect_value(t, reason, Reason.Join)
	_, reason = direct(config, join(head, text, `{"index":0,"status":"completed","item":[{"id":"a"}],"output":{"selected":["b"]}}`, b))
	testing.expect_value(t, reason, Reason.Identity)

	partial := `{"groupId":"g","allBranchesCompleted":false,"context":`
	failed := `{"index":1,"status":"failed","item":[{"id":"b"}]}`
	got, reason = direct(`{"groupId":"g","allowPartial":true}`, join(partial, text, a, failed))
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, got, `{"context":{"origin":"fixture"},"failedBatchCount":1,"failedItemIds":["b"],"itemCount":2,"items":[{"id":"a"}],"selectedCount":1}`)
	// complete = true contradicts a failed branch.
	_, reason = direct(`{"groupId":"g","allowPartial":true}`, join(head, text, a, failed))
	testing.expect_value(t, reason, Reason.Join)
	_, reason = direct(`{"groupId":"g"}`, join(partial, text, a, failed))
	testing.expect_value(t, reason, Reason.Join)

	// The same batch twice passes the digests and fails on identity.
	twice := `{"version":1,"identityKey":"id","context":null,` + DIGEST_B_FIELD + DIGEST_A + `"]}`
	again := `{"index":1,"status":"completed","item":[{"id":"a"}],"output":{"selected":["a"]}}`
	_, reason = direct(`{"groupId":"g"}`, join(head, twice, a, again))
	testing.expect_value(t, reason, Reason.Identity)
}
