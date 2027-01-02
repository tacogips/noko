#+test
package connector_web

import "core:mem"
import "core:strings"
import "core:testing"

@(private)
strategy_allocation_failures :: proc(t: ^testing.T) {
	source :: "https://page.web.test/news/"
	backing := context.allocator
	for i in 1..=3 {
		fault := Collect_Fault_Allocator{backing = backing, fail_at = i}
		context.allocator = {collect_fault_alloc, &fault}
		url, st := canonical_https(source)
		owned := url == source
		delete(url)
		context.allocator = backing
		testing.expect_value(t, st, .Memory if i < 3 else .Ok)
		testing.expect_value(t, owned, i == 3)
		testing.expect_value(t, fault.releases, i - 1)
	}

	// The output builder must publish a complete line even when allocating its
	// backing buffer fails. The payload allocation is owned separately.
	for i in 1..=2 {
		fault := Collect_Fault_Allocator{backing = backing, fail_at = i}
		out: strings.Builder
		out.buf.allocator = {collect_fault_alloc, &fault}
		st := render_data(&out, Rest_Output{200, "body", true, NOTICE})
		if i == 1 {
			testing.expect_value(t, st, .Memory)
			testing.expect_value(t, len(out.buf), 0)
		} else {
			testing.expect_value(t, st, .Ok)
			testing.expect(t, strings.has_suffix(strings.to_string(out), "}\n"))
		}
		strings.builder_destroy(&out)
	}
	// A failed item URL allocation leaves the whole result unpublished.
	fault := Collect_Fault_Allocator{backing = backing, fail_at = 1}
	items: Items
	st := add_item(&items, source, "story", "Story", nil, mem.Allocator{collect_fault_alloc, &fault})
	testing.expect_value(t, st, .Memory)
	testing.expect_value(t, items.count, 0)
	// Duplicate decoded keys are refused before the JSON library can collapse them.
	arena_memory: [4096]u8
	arena: mem.Arena
	mem.arena_init(&arena, arena_memory[:])
	value, parsed := strict_json(`[{"url":"/a","title":"A","\u0074itle":"B"}]`, 2, mem.arena_allocator(&arena))
	testing.expect_value(t, parsed, .Invalid_Sample)
	testing.expect(t, value == nil)
}
