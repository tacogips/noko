#+test
package workflowconvert

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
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

@(test)
searches_that_find_nothing_are_charged :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	// Longest first: "aa" over "aab" costs 4, "b" over "bb" costs 3.
	pairs := []Pair{{"aa", "b"}, {"b", "c"}}
	fits := State{a = a, scanned = MAX_SCANNED - 7}
	text, ok := replace_text(&fits, "aab", pairs)
	testing.expect(t, ok)
	testing.expect_value(t, text, "cc")
	testing.expect_value(t, fits.scanned, MAX_SCANNED)
	_, ok = replace_text(&fits, "", pairs)
	testing.expect(t, !ok)

	short := State{a = a, scanned = MAX_SCANNED - 6}
	_, ok = replace_text(&short, "aab", pairs)
	testing.expect(t, !ok)
	// The second search did not run.
	testing.expect_value(t, short.scanned, MAX_SCANNED - 2)

	// Two siblings miss within the allowance, the third text does not start.
	miss := []Pair{{"zz", "y"}}
	siblings := State{a = a, scanned = MAX_SCANNED - 10}
	for _ in 0 ..< 2 {
		_, ok = replace_text(&siblings, "aaaa", miss)
		testing.expect(t, ok)
	}
	_, ok = replace_text(&siblings, "aaaa", miss)
	testing.expect(t, !ok)

	end := State{a = a, scanned = MAX_SCANNED - 10}
	text, ok = replace_text(&end, "xxxxxxxab", {{"ab", "c"}})
	testing.expect(t, ok)
	testing.expect_value(t, text, "xxxxxxxc")
}

// count children of one base whose metadata holds 20000 values.
@(private = "file")
family :: proc(count: int) -> ([]Source, []File) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"id":"base","metadata":{"list":[0`)
	for _ in 1 ..< 20000 {
		strings.write_string(&b, ",0")
	}
	strings.write_string(&b, `]},"nodes":[{"id":"n","kind":"agent","prompt":"Keep old of {{workflowId}}."}]}`)
	sources := make([]Source, count + 1, context.temp_allocator)
	files := make([]File, count + 1, context.temp_allocator)
	sources[0], files[0] = bundle("/base", true), {0, "", strings.to_string(b)}
	for i in 1 ..= count {
		sources[i] = bundle(fmt.tprintf("/c%d", i))
		files[i] = {i, "", fmt.tprintf(
			`{{"workflowId":"c%d","extends":{{"workflowId":"base","stringReplacements":{{"old":"new%d"}}}}}}`, i, i)}
	}
	return sources, files
}

@(test)
children_share_one_working_tree :: proc(t: ^testing.T) {
	// limit bounds what is live on scratch, result_limit all that is ever asked
	// of the result arena. The two are never added.
	measure :: proc(t: ^testing.T, count, limit, result_limit: int) -> (peak, requested, requests: int, converted: bool) {
		arena: virtual.Arena
		defer virtual.arena_destroy(&arena)
		live := Live{sizes = make(map[rawptr]int, 16, runtime.heap_allocator()), limit = limit}
		defer delete(live.sizes)
		kept := Capped{backing = virtual.arena_allocator(&arena), limit = result_limit}
		sources, files := family(count)
		table := Table{files = files}
		results, ok := convert(sources, {data = &table, read = table_read},
			{capped_proc, &kept}, {live_proc, &live})
		testing.expect_value(t, live.live, 0)
		if !ok {
			testing.expect_value(t, len(results), 0)
			return live.peak, kept.used, live.requests, false
		}
		testing.expect_value(t, len(results), count)
		// Read after every working tree was returned and overwritten.
		for result, i in results {
			testing.expect_value(t, result.id, fmt.tprintf("c%d", i + 1))
			testing.expect_value(t, len(result.refusals), 0)
			testing.expect(t, contains(result.bytes, fmt.tprintf(`"value": "Keep new%d of c%d.\n\nInput:\n"`, i + 1, i + 1)))
			testing.expect(t, has_code(result.notes, .Result_Limit))
		}
		return live.peak, kept.used, live.requests, true
	}
	TREE :: 20000 * size_of(Node)
	one, one_kept, one_requests, ok := measure(t, 1, max(int), max(int))
	testing.expect(t, ok)
	testing.expect(t, one > TREE)
	// Fifteen more sources, reports and documents fit in two trees. A tree kept
	// for each of them would need fifteen.
	many_kept, many_requests: int
	_, many_kept, many_requests, ok = measure(t, 16, one + one / 2, one_kept + 2 * TREE)
	testing.expect(t, ok, "a tree per child")
	// Tracking a block costs no request, so requests grow with the children
	// alone. A list that doubles under longer ids costs a few more.
	testing.expect(t, many_requests <= 16 * one_requests + 16)
	testing.expect(t, many_kept - one_kept <= 2 * TREE)
	// Less than one tree: nothing is published.
	_, _, _, ok = measure(t, 2, TREE / 2, max(int))
	testing.expect(t, !ok)
}

@(test)
a_spent_search_allowance_keeps_its_name_through_parents :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	heap := context.allocator
	// judge_one expects its own memory as the context's, as convert_one sets it.
	context.allocator = a
	// One pair more than a declaration may hold: too-large for another reason.
	many := strings.builder_make(a)
	for i in 0 ..= MAX_REPLACEMENTS {
		fmt.sbprintf(&many, `%s"k%d":"v"`, "," if i > 0 else "", i)
	}
	files := []File{
		{0, "", `{"workflowId":"base","nodes":[{"id":"n","kind":"agent","prompt":"P."}]}`},
		{1, "", `{"workflowId":"p","extends":{"workflowId":"base","stringReplacements":{"absent":"x"}}}`},
		{2, "", `{"id":"c","extends":"p"}`},
		// A parent that is unusable for its own reason.
		{3, "", join(a, `{"workflowId":"bad","extends":{"workflowId":"base","stringReplacements":{`, strings.to_string(many), `}}}`)},
		{4, "", `{"id":"d","extends":"bad"}`},
	}
	sources := []Source{bundle("/base", true), bundle("/p", true), bundle("/c"), bundle("/bad", true), bundle("/d")}
	table := Table{files = files}
	watched := Watched{backing = a}
	loaded: [5]Loaded
	state := State{sources = sources, files = {data = &table, read = table_read}, a = a, watched = &watched,
		backing = heap, loaded = loaded[:]}
	for i in 0 ..< len(sources) {
		loaded[i] = load_source(&state, i)
	}

	state.scanned = MAX_SCANNED - 1
	result := judge_one(&state, 2, false)
	testing.expect_value(t, state.scanned, MAX_SCANNED - 1)
	testing.expect_value(t, len(result.bytes), 0)
	if testing.expect_value(t, len(result.refusals), 1) {
		testing.expect_value(t, result.refusals[0], Finding{.Too_Large, "workflow", "extends.stringReplacements", ""})
	}

	// The next workflow is judged afresh.
	other := judge_one(&state, 4, false)
	testing.expect(t, has(other.refusals, .Inheritance, "workflow", "extends"))
	testing.expect(t, !has_code(other.refusals, .Too_Large))

	// With allowance the same chain converts, and its searches stay counted.
	state.scanned = 0
	converted := judge_one(&state, 2, false)
	testing.expect_value(t, len(converted.refusals), 0)
	testing.expect(t, len(converted.bytes) > 0)
	spent := state.scanned
	testing.expect(t, spent > 0)
	_ = judge_one(&state, 2, false)
	testing.expect_value(t, state.scanned, 2 * spent)
	testing.expect(t, !watched.failed)
}
