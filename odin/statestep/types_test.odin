#+test
package statestep

import "core:strings"
import "core:testing"

@(test)
operation_ids_round_trip :: proc(t: ^testing.T) {
	count := 0
	for op in Op {
		id := op_id(op)
		testing.expect(t, strings.has_prefix(id, "noko/"))
		found, ok := op_of(id)
		testing.expect(t, ok && found == op)
		count += 1
	}
	testing.expect_value(t, count, 30)
	_, ok := op_of("noko/kv-setx")
	testing.expect(t, !ok)
}

// The effect of every operation, written out from section 5.
@(test)
effect_table_is_fixed :: proc(t: ^testing.T) {
	Row :: struct {id: string, plain, loading: Effect}
	rows := []Row{
		{"noko/kv-set", .Write, .Write},
		{"noko/kv-get", .Read, .Read},
		{"noko/kv-delete", .Write, .Write},
		{"noko/kv-list", .Read, .Read},
		{"noko/page-state", .Write, .Read},
		{"noko/collection-checkpoint", .Write, .Read},
		{"noko/cache-configure", .Write, .Write},
		{"noko/cache-exchange", .Write, .Write},
		{"noko/cache-put", .Write, .Write},
		{"noko/cache-get", .Read, .Read},
		{"noko/cache-delete", .Write, .Write},
		{"noko/cache-prune", .Write, .Write},
		{"noko/cache-protect", .Write, .Write},
		{"noko/cache-reconcile", .Write, .Write},
		{"noko/cache-maintain", .Write, .Write},
		{"noko/memory-save", .Write, .Write},
		{"noko/memory-update", .Write, .Write},
		{"noko/memory-load", .Read, .Read},
		{"noko/memory-search", .Read, .Read},
		{"noko/routine-create", .Receipt, .Receipt},
		{"noko/routine-get", .Read, .Read},
		{"noko/routine-list", .Read, .Read},
		{"noko/routine-update-status", .Receipt, .Receipt},
		{"noko/routine-complete", .Receipt, .Receipt},
		{"noko/routine-delete", .Receipt, .Receipt},
		{"noko/durable-queue", .Receipt, .Receipt},
		{"noko/snapshot-store", .Receipt, .Read},
		{"noko/snapshot-scan", .Read, .Read},
		{"noko/snapshot-rotate", .Receipt, .Receipt},
		{"noko/write-intent-store", .Receipt, .Read},
	}
	testing.expect_value(t, len(rows), 30)
	for row, ordinal in rows {
		op, ok := op_of(row.id)
		if !testing.expectf(t, ok, "unknown id %s", row.id) {continue}
		testing.expect_value(t, int(op), ordinal)
		testing.expectf(t, effect_of(op, false) == row.plain, "%s", row.id)
		testing.expectf(t, effect_of(op, true) == row.loading, "%s loading", row.id)
	}
}

@(test)
failure_text_is_fixed_words :: proc(t: ^testing.T) {
	buf: [192]u8
	n := render_failure(buf[:], .Kv_Set, .Out_Of_Memory)
	testing.expect_value(t, string(buf[:n]), `{"status":"failed","op":"noko/kv-set","reason":"out_of_memory"}`)
	n = render_omitted(buf[:], .Memory_Save)
	testing.expect_value(t, string(buf[:n]), `{"status":"ok","op":"noko/memory-save","resultOmitted":true}`)
	testing.expect_value(t, render_failure(buf[:8], .Kv_Set, .Config), 0)
	// The longest line fits the 192 bytes the host requires.
	for op in Op {
		for reason in Reason {
			testing.expect(t, render_failure(buf[:], op, reason) > 0)
		}
	}
}

@(test)
allowances_are_checked_by_kind :: proc(t: ^testing.T) {
	a, ok := parse_allow("kv:a")
	testing.expect(t, ok && a.kind == .Kv && a.name == "a")
	a, ok = parse_allow("memory:x")
	testing.expect(t, ok && a.kind == .Memory && a.name == "x")
	// Only the first colon separates the kind.
	a, ok = parse_allow("kv:a:b")
	testing.expect(t, ok && a.name == "a:b")
	_, ok = parse_allow("cache:shared")
	testing.expect(t, ok)
	_, ok = parse_allow("maintain:main")
	testing.expect(t, ok)
	for bad in ([]string{"kv:", "foo:a", "kv", ":a", "kv:a\n", "memory:a.b", "memory:a b"}) {
		_, got := parse_allow(bad)
		testing.expectf(t, !got, "admitted %q", bad)
	}
	long := strings.concatenate({"kv:", strings.repeat("x", 512, context.temp_allocator)}, context.temp_allocator)
	_, ok = parse_allow(long)
	testing.expect(t, ok)
	_, ok = parse_allow(strings.concatenate({long, "x"}, context.temp_allocator))
	testing.expect(t, !ok)
	list := []Allowance{{.Kv, "a"}}
	testing.expect(t, allowed(list, .Kv, "a"))
	testing.expect(t, !allowed(list, .Cache, "a"))
	testing.expect(t, !allowed(list, .Kv, "b"))
}
