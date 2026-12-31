package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

SELECTION_VARS :: `["inp","saved","lowered","preview","observed","draftBeforeSend","previousExact"]`
SELECTION_STATE :: `{"#meta":{"index":0},"inp":{"op":"init","sequence":{"#bigint":"0"}},"saved":"","lowered":{},"preview":{},"observed":{},"draftBeforeSend":false,"previousExact":false}`
PUBLICATION_VARS :: `["inp","st","answer"]`
PUBLICATION_STATE :: `{"#meta":{"index":0},"inp":{"op":"init","seconds":{"#bigint":"0"}},"st":{},"answer":{}}`

fixture_itf :: proc(model: ^Model, run: string, a: mem.Allocator) -> string {
	vars := SELECTION_VARS if model.name == "selection" else PUBLICATION_VARS
	state := SELECTION_STATE if model.name == "selection" else PUBLICATION_STATE
	source := model.source
	if run != "" do source = fmt.aprintf("%s::%s", source, run, allocator = a)
	return fmt.aprintf("{{\"#meta\":{{\"source\":\"%s\"}},\"vars\":%s,\"states\":[%s]}}\n",
	                   source, vars, state, allocator = a)
}

fixture_products :: proc(t: ^testing.T, root: string, model: ^Model, a: mem.Allocator) -> []string {
	part := join_checked({root, fmt.aprintf("%s-model", model.name, allocator = a)}, a) or_else testing.fail_now(t)
	runs := join_checked({part, "runs"}, a) or_else testing.fail_now(t)
	random := join_checked({part, "random"}, a) or_else testing.fail_now(t)
	if !testing.expect(t, os.make_directory_all(runs, DIRECTORY_MODE) == nil) ||
	   !testing.expect(t, os.make_directory(random, DIRECTORY_MODE) == nil) {
		testing.fail_now(t)
	}
	paths, alloc_err := make([]string, RANDOM_COUNT + len(model.runs), a)
	if alloc_err != nil do testing.fail_now(t)
	// Deliberately scramble the kinds and reverse the random sequence.
	for run, i in model.runs {
		paths[i] = fmt.aprintf("%s/%s.itf.json", runs, run, allocator = a)
		if !testing.expect(t, os.write_entire_file(paths[i], fixture_itf(model, run, a)) == nil) {
			testing.fail_now(t)
		}
	}
	random_data := fixture_itf(model, "", a)
	for i in 0..<RANDOM_COUNT {
		slot := len(model.runs) + RANDOM_COUNT - 1 - i
		paths[slot] = fmt.aprintf("%s/%d.itf.json", random, i, allocator = a)
		if !testing.expect(t, os.write_entire_file(paths[slot], random_data) == nil) {
			testing.fail_now(t)
		}
	}
	paths[0], paths[len(paths)-1] = paths[len(paths)-1], paths[0]
	return paths
}

fixture_root :: proc(t: ^testing.T, a: mem.Allocator) -> string {
	// The coordinator sets TMPDIR to the run's private scratch directory.
	temp, err := os.temp_directory(a)
	if err != nil || temp == "" do testing.fail_now(t)
	root, made := private_directory(temp, "corpus-test.*", a)
	if !made do testing.fail_now(t)
	return root
}

fixture_scope :: proc(t: ^testing.T, root, nonce: string, a: mem.Allocator) -> string {
	base := join_checked({root, "flowproof"}, a) or_else testing.fail_now(t)
	dir := join_checked({base, nonce}, a) or_else testing.fail_now(t)
	if !testing.expect(t, os.make_directory_all(dir, DIRECTORY_MODE) == nil) do testing.fail_now(t)
	return dir
}

read_fixture_file :: proc(t: ^testing.T, parts: []string, a: mem.Allocator) -> []byte {
	path := join_checked(parts, a) or_else testing.fail_now(t)
	data, err := os.read_entire_file(path, a)
	if !testing.expectf(t, err == nil, "read %q: %v", path, err) do testing.fail_now(t)
	return data
}

@(test)
scoped_recording_is_complete_and_reuse_keeps_identical_bytes :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	root := fixture_root(t, a)
	defer remove_owned(root)
	first := fixture_scope(t, root, "first", a)
	reused := fixture_scope(t, root, "reused", a)
	for &model in MODELS {
		input := fixture_products(t, root, &model, a)
		if !testing.expect(t, record_corpus(input, root, first)) do return
		entries, inventory_ok := identify_inventory(input, a)
		if !testing.expect(t, inventory_ok) do return

		// Raven is free to restore the same bytes into a different part directory.
		old_part := fmt.aprintf("%s/%s-model", root, model.name, allocator = a)
		new_part := fmt.aprintf("%s/%s-restored", root, model.name, allocator = a)
		if !testing.expect(t, os.rename(old_part, new_part) == nil) do return
		for &path in input {
			path = fmt.aprintf("%s%s", new_part, strings.trim_prefix(path, old_part), allocator = a)
		}
		if !testing.expect(t, record_corpus(input, root, reused)) do return
		expected := read_fixture_file(t, {first, model.name, "manifest.json"}, a)
		actual := read_fixture_file(t, {reused, model.name, "manifest.json"}, a)
		testing.expect_value(t, string(actual), string(expected))
		testing.expect(t, !record_corpus(input, root, first), "existing scoped module must be refused")
		testing.expect_value(t, string(read_fixture_file(t, {first, model.name, "manifest.json"}, a)), string(expected))

		manifest: Manifest
		err := json.unmarshal(actual, &manifest, allocator = a)
		if !testing.expect(t, err == nil) ||
		   !testing.expect(t, len(manifest.named) == len(model.runs) && len(manifest.random) == RANDOM_COUNT) {
			return
		}
		testing.expect_value(t, manifest.schema, 1)
		testing.expect_value(t, manifest.module, model.name)
		testing.expect_value(t, manifest.model, model.source)
		for product, i in manifest.named {
			testing.expect_value(t, product.path, fmt.aprintf("named/%s.itf.json", model.runs[i], allocator = a))
			retained := read_fixture_file(t, {reused, model.name, product.path}, a)
			testing.expect_value(t, product.bytes, len(retained))
			testing.expect_value(t, string(retained), fixture_itf(entries.model, model.runs[i], a))
		}
		for product, i in manifest.random {
			testing.expect_value(t, product.path, fmt.aprintf("random/%d.itf.json", i, allocator = a))
			retained := read_fixture_file(t, {reused, model.name, product.path}, a)
			testing.expect_value(t, product.bytes, len(retained))
			testing.expect_value(t, string(retained), fixture_itf(entries.model, "", a))
		}
		if model.name == "selection" {
			testing.expect_value(t, manifest.random[0].sha256,
			                     "1575ba4a2f2bbe5e65cd10e130d40ffb7af5836950626fd78fb0ef37933b59b6")
		}
	}
}

@(test)
invalid_inventories_never_publish_or_leave_staging :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	root := fixture_root(t, a)
	defer remove_owned(root)
	scope := fixture_scope(t, root, "negative", a)
	model := &MODELS[0]
	paths := fixture_products(t, root, model, a)
	inventory, inventory_ok := identify_inventory(paths, a)
	if !testing.expect(t, inventory_ok) do return
	testing.expect(t, !record_corpus(paths[:len(paths)-1], root, scope))
	extended, alloc_err := make([]string, len(paths)+1, a)
	if alloc_err != nil do testing.fail_now(t)
	copy(extended, paths)
	extended[len(paths)] = paths[0]
	testing.expect(t, !record_corpus(extended, root, scope))

	last := paths[len(paths)-1]
	paths[len(paths)-1] = paths[0]
	testing.expect(t, !record_corpus(paths, root, scope))
	paths[len(paths)-1] = fmt.aprintf("%s/foreign/runs/scope_run.itf.json", root, allocator = a)
	testing.expect(t, !record_corpus(paths, root, scope))
	paths[len(paths)-1] = last

	late := inventory.random[RANDOM_COUNT-1]
	if !testing.expect(t, os.remove(late) == nil) do return
	if !testing.expect(t, os.write_entire_file(late, `{"vars":[`) == nil) do return
	testing.expect(t, !record_corpus(paths, root, scope))
	files, err := os.read_all_directory_by_path(scope, a)
	testing.expect(t, err == nil && len(files) == 0, "late malformed trace must remove the entire staging directory")

	wrong_run := fixture_itf(model, "secondary_run", a)
	if !testing.expect(t, os.remove(inventory.named[0]) == nil) do return
	if !testing.expect(t, os.write_entire_file(inventory.named[0], wrong_run) == nil) do return
	testing.expect(t, !record_corpus(paths, root, scope))
	files, err = os.read_all_directory_by_path(scope, a)
	testing.expect(t, err == nil && len(files) == 0)
}

@(test)
unscoped_invocations_create_fresh_directories :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	root := fixture_root(t, a)
	defer remove_owned(root)
	model := &MODELS[0]
	input := fixture_products(t, root, model, a)
	outside := join_checked({root, "outside"}, a) or_else testing.fail_now(t)
	if !testing.expect(t, os.make_directory(outside, DIRECTORY_MODE) == nil) do return
	testing.expect(t, !record_corpus(input, root, outside))
	base := join_checked({root, "flowproof"}, a) or_else testing.fail_now(t)
	link := join_checked({base, "escape"}, a) or_else testing.fail_now(t)
	if !testing.expect(t, os.symlink(outside, link) == nil) do return
	testing.expect(t, !record_corpus(input, root, link))
	if !testing.expect(t, os.remove(link) == nil) do return

	for _ in 0..<2 {
		if !testing.expect(t, record_corpus(input, root, "")) do return
	}
	dirs, err := os.read_all_directory_by_path(base, a)
	if !testing.expect(t, err == nil && len(dirs) == 2) do return
	first := read_fixture_file(t, {dirs[0].fullpath, model.name, "manifest.json"}, a)
	second := read_fixture_file(t, {dirs[1].fullpath, model.name, "manifest.json"}, a)
	testing.expect_value(t, string(first), string(second))
}
