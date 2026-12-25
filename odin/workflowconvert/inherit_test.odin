#+test
package workflowconvert

import "core:mem/virtual"
import "core:testing"
import cli "../workflowcli"

@(test)
string_extends_merges_by_id :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	// The parent's file for node a does not exist. The child replaces a.
	results := run_table(t, &arena, {bundle("/child"), bundle("/parent", true)}, {
		{0, "", `{"id":"child","extends":"parent","nodes":[{"id":"a","kind":"agent","prompt":"A2."},` +
			`{"id":"c","kind":"agent","prompt":"C."}],"steps":[{"id":"b","nodeId":"b","transitions":[{"toStepId":"c"}]},` +
			`{"id":"c","nodeId":"c"}]}`},
		{1, "", `{"id":"parent","nodes":[{"id":"a","nodeFile":"missing.json"},{"id":"b","kind":"agent","prompt":"B."}],` +
			`"steps":[{"id":"a","nodeId":"a","transitions":[{"toStepId":"b"}]},{"id":"b","nodeId":"b"}]}`},
	})
	if !testing.expect_value(t, len(results), 1) {
		return
	}
	result := results[0]
	testing.expect_value(t, result.id, "child")
	testing.expect_value(t, len(result.refusals), 0)
	testing.expect(t, contains(result.bytes, `"value": "A2.\n\nInput:\n"`))
	testing.expect(t, contains(result.bytes, `"value": "B.\n\nInput:\n"`))
	testing.expect(t, contains(result.bytes, `"value": "C.\n\nInput:\n"`))
}

@(test)
string_extends_refuses_missing_cycle_and_ambiguous :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	missing := run_one(t, &arena, `{"id":"m","extends":"nope"}`)
	testing.expect(t, has(missing.refusals, .Inheritance, "workflow", "extends"))
	cycle := run_table(t, &arena, {bundle("/x"), bundle("/y")}, {
		{0, "", `{"id":"x","extends":"y"}`},
		{1, "", `{"id":"y","extends":"x"}`},
	})
	testing.expect_value(t, len(cycle), 2)
	for result in cycle {
		testing.expect(t, has(result.refusals, .Inheritance, "workflow", "extends"))
	}
	ambiguous := run_table(t, &arena, {bundle("/c"), bundle("/p", true), bundle("/q", true)}, {
		{0, "", `{"id":"c","extends":"p"}`},
		{1, "", `{"id":"p","nodes":[{"id":"n","kind":"agent","prompt":"x"}]}`},
		{2, "", `{"id":"p","nodes":[{"id":"n","kind":"agent","prompt":"y"}]}`},
	})
	if testing.expect_value(t, len(ambiguous), 1) {
		testing.expect(t, has(ambiguous[0].refusals, .Inheritance, "workflow", "extends"))
	}
}

@(test)
replacements_run_longest_first :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	results := run_table(t, &arena, {bundle("/c"), bundle("/p", true)}, {
		{0, "", `{"workflowId":"child","extends":{"workflowId":"base","stringReplacements":{"b":"c","aa":"b"}}}`},
		{1, "", `{"workflowId":"base","nodes":[{"id":"n","kind":"agent","prompt":"aab"}]}`},
	})
	if !testing.expect_value(t, len(results), 1) {
		return
	}
	testing.expect_value(t, len(results[0].refusals), 0)
	testing.expect(t, contains(results[0].bytes, `"value": "cc\n\nInput:\n"`))
}

@(test)
replacements_keep_file_names_and_keys :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	tree, ok := cli.read_document(`{"nodeFile":"old.json","executable":["old"],"old":"old","list":["old"]}`, a)
	testing.expect(t, ok)
	state := State{a = a}
	testing.expect(t, replace_tree(&state, &tree, "", {{"old", "new"}}))
	testing.expect_value(t, string_of(tree, "nodeFile"), "old.json")
	testing.expect_value(t, member(tree, "executable").children[0].text, "old")
	testing.expect_value(t, string_of(tree, "old"), "new")
	testing.expect_value(t, member(tree, "list").children[0].text, "new")

	results := run_table(t, &arena, {bundle("/c"), bundle("/p", true)}, {
		{0, "", `{"workflowId":"child","extends":{"workflowId":"base","stringReplacements":{"old":"new","prompt":"zzz"}}}`},
		{1, "", `{"workflowId":"base","nodes":[{"id":"old-a","nodeFile":"old-a.json"}]}`},
		{1, "old-a.json", `{"id":"old-a","prompt":"Do old prompt."}`},
	})
	if !testing.expect_value(t, len(results), 1) {
		return
	}
	testing.expect_value(t, len(results[0].refusals), 0)
	testing.expect(t, contains(results[0].bytes, `"id": "new-a"`))
	testing.expect(t, contains(results[0].bytes, `"value": "Do new zzz.\n\nInput:\n"`))
}

@(test)
patches_apply_and_refuse :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	parent :: `{"workflowId":"base","nodes":[{"id":"n","nodeFile":"n.json"}]}`
	open :: `{"agentSandbox":"read-only","model":"m","prompt":"P."}`
	frozen :: `{"agentSandbox":"read-only","model":"m","modelFreeze":true,"prompt":"P."}`
	child :: proc(patches: string) -> string {
		return join(context.temp_allocator, `{"workflowId":"child","extends":{"workflowId":"base",`, patches, `}}`)
	}
	applied := run_table(t, &arena, {bundle("/c"), bundle("/p", true)}, {
		{0, "", child(`"agentNodePatch":{"agentSandbox":"workspace-write"},"nodePatch":{"n":{"agentSandbox":"danger-full-access"}}`)},
		{1, "", parent},
		{1, "n.json", open},
	})
	if testing.expect_value(t, len(applied), 1) {
		testing.expect_value(t, len(applied[0].refusals), 0)
		testing.expect(t, contains(applied[0].bytes, `"agentSandbox": "danger-full-access"`))
	}
	Case :: struct {
		patches, payload: string,
	}
	for c in ([]Case{
		{`"nodePatch":{"zz":{"effort":"low"}}`, open},
		{`"nodePatch":{"n":{"effort":null}}`, open},
		{`"nodePatch":{"n":{"model":"other"}}`, frozen},
	}) {
		results := run_table(t, &arena, {bundle("/c"), bundle("/p", true)}, {
			{0, "", child(c.patches)},
			{1, "", parent},
			{1, "n.json", c.payload},
		})
		if testing.expect_value(t, len(results), 1) {
			testing.expect(t, has_code(results[0].refusals, .Inheritance), c.patches)
		}
	}
}

@(test)
parent_is_unchanged_by_its_children :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	results := run_table(t, &arena, {bundle("/c"), bundle("/p")}, {
		{0, "", `{"workflowId":"child","extends":{"workflowId":"base","stringReplacements":{"old":"new"}}}`},
		{1, "", `{"workflowId":"base","nodes":[{"id":"n","nodeFile":"n.json"}]}`},
		{1, "n.json", `{"prompt":"Keep old."}`},
	})
	if !testing.expect_value(t, len(results), 2) {
		return
	}
	testing.expect(t, contains(results[0].bytes, `"value": "Keep new.\n\nInput:\n"`))
	testing.expect(t, contains(results[1].bytes, `"value": "Keep old.\n\nInput:\n"`))
}
