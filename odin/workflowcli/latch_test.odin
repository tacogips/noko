#+test
package workflowcli

import "core:mem"
import "core:testing"

// An object inside an object, nine keys and a nine element array, so the key set,
// the child arrays and the output all grow more than once. Keys are out of order.
@(private = "file")
NESTED :: `{"id":"demo","題":{"い":["日本\u8a9e",1.50,3,4,5,6,7,8,9],"あ9":9,"あ8":8,"あ7":7,"あ6":6,"あ5":5,"あ4":4,"あ3":3,"あ2":2,"あ1":"改\n行"}}`
@(private = "file")
NESTED_COMPACT :: `{"id":"demo","題":{"あ1":"改\n行","あ2":2,"あ3":3,"あ4":4,"あ5":5,"あ6":6,"あ7":7,"あ8":8,"あ9":9,"い":["日本語",1.50,3,4,5,6,7,8,9]}}`
@(private = "file")
NESTED_PRETTY :: `{
  "id": "demo",
  "題": {
    "あ1": "改\n行",
    "あ2": 2,
    "あ3": 3,
    "あ4": 4,
    "あ5": 5,
    "あ6": 6,
    "あ7": 7,
    "あ8": 8,
    "あ9": 9,
    "い": [
      "日本語",
      1.50,
      3,
      4,
      5,
      6,
      7,
      8,
      9
    ]
  }
}`

@(private = "file")
Refuse_Nth :: struct {
	backing:       mem.Allocator,
	seen, fail_at: int,
}

@(private = "file")
refuse_nth :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Refuse_Nth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen - 1 == f.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
Rendering :: #type proc(a: mem.Allocator) -> (string, bool)

// Every allocation of one rendering fails once. A failed run returns nothing and
// the first run without a failure returns exactly the expected bytes.
@(private = "file")
sweep :: proc(t: ^testing.T, render: Rendering, expected: string, name: string) {
	for fail_at in 0 ..< 4096 {
		f := Refuse_Nth{backing = context.temp_allocator, fail_at = fail_at}
		out, ok := render({procedure = refuse_nth, data = &f})
		if f.seen <= fail_at {
			testing.expectf(t, ok && out == expected, "%s: clean run gave %v %q", name, ok, out)
			testing.expectf(t, fail_at > 0, "%s: nothing was allocated", name)
			return
		}
		if !testing.expectf(t, !ok && out == "", "%s: allocation %d was refused but gave %q", name, fail_at, out) {
			return
		}
	}
	testing.expectf(t, false, "%s: the sweep did not reach a clean run", name)
}

@(test)
refused_allocations_never_shorten_a_rendering :: proc(t: ^testing.T) {
	sweep(t, proc(a: mem.Allocator) -> (string, bool) {
			return render_definition(NESTED, true, a, a)
		}, NESTED_COMPACT, "compact")
	sweep(t, proc(a: mem.Allocator) -> (string, bool) {
			return render_definition(NESTED, false, a, a)
		}, NESTED_PRETTY, "pretty")
	sweep(t, proc(a: mem.Allocator) -> (string, bool) {
			return format_exported("demo", NESTED, .Text, false, a, a)
		}, NESTED_PRETTY + "\n", "exported text")
	sweep(t, proc(a: mem.Allocator) -> (string, bool) {
			return format_exported("demo", NESTED, .Json, false, a, a)
		}, `{"definition":` + NESTED_COMPACT + `,"id":"demo"}` + "\n", "exported json")
	sweep(t, proc(a: mem.Allocator) -> (string, bool) {
			return format_show({}, NESTED, .Text, true, a, a)
		}, NESTED_COMPACT + "\n", "show")
	sweep(t, proc(a: mem.Allocator) -> (string, bool) {
			return format_exported_path("demo", "/出力/定義.json", false, .Json, a)
		}, `{"file":"/出力/定義.json","id":"demo"}` + "\n", "exported path")
	sweep(t, proc(a: mem.Allocator) -> (string, bool) {
			return format_imported({{id = "demo", digest = "ab", revision = 3}}, .Json, a)
		}, `{"count":1,"imported":[{"digest":"ab","id":"demo","revision":3}]}` + "\n", "imported")
	// The duplicate rule holds when nothing is refused.
	_, ok := render_definition(`{"題":{"あ":1,"あ":2}}`, true, context.temp_allocator, context.temp_allocator)
	testing.expect(t, !ok)
	sweep_mutation_replies(t)
}

@(private = "file")
Mutation_Allocation :: struct {
	bytes: rawptr,
	size:  int,
}

@(private = "file")
Mutation_Allocator :: struct {
	backing:        mem.Allocator,
	live:           [8]Mutation_Allocation,
	last_allocated: rawptr,
	fail_at, seen, refused, recovered, resizes, wrong: int,
}

@(private = "file")
mutation_allocator_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Mutation_Allocator)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed
	if allocating {
		f.seen += 1
		if f.seen == f.fail_at {
			f.refused += 1
			return nil, .Out_Of_Memory
		}
	}
	if !allocating && mode != .Free {
		if mode == .Free_All {
			f.wrong += 1
			return nil, .Mode_Not_Implemented
		}
		return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
	}
	slot := -1
	for entry, i in f.live {
		if entry.bytes == old {
			slot = i
			break
		}
	}
	if slot < 0 || (old != nil && f.live[slot].size != old_size) {
		f.wrong += 1
		return nil, .Invalid_Argument
	}
	out, err := f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
	if err != nil {return nil, err}
	f.live[slot] = {}
	if allocating {
		f.last_allocated = raw_data(out)
		if old != nil && size > old_size {f.resizes += 1}
		if f.refused != 0 {f.recovered += 1}
		if len(out) != 0 {f.live[slot] = {raw_data(out), size}}
	}
	return out, nil
}

@(private = "file")
Mutation_Reply_Case :: struct {
	name, expected: string,
	item: Item,
	mode: Output,
	updated: bool,
}

@(private = "file")
mutation_reply_attempt :: proc(t: ^testing.T, row: Mutation_Reply_Case, wrapper: bool, fail_at: int) -> (seen, refused, recovered, resizes: int) {
	f := Mutation_Allocator{backing = context.allocator, fail_at = fail_at}
	a := mem.Allocator{mutation_allocator_proc, &f}
	out: string
	ok: bool
	if wrapper {
		out = format_updated(row.item, row.mode, a) if row.updated else format_deleted(row.item.meta.id, row.mode, a)
		ok = out != ""
	} else if row.updated {
		out, ok = format_updated_checked(row.item, row.mode, a)
	} else {
		out, ok = format_deleted_checked(row.item.meta.id, row.mode, a)
	}
	if f.refused != 0 {
		testing.expectf(t, !ok && out == "", "%s wrapper=%v refusal %d exposed %q", row.name, wrapper, fail_at, out)
	} else {
		testing.expectf(t, ok && out == row.expected, "%s wrapper=%v clean ordinal %d gave %q", row.name, wrapper, fail_at, out)
		testing.expectf(t, rawptr(raw_data(out)) == f.last_allocated, "%s wrapper=%v did not publish the final allocation", row.name, wrapper)
	}
	if out != "" {release_output(out, a)}
	testing.expectf(t, f.wrong == 0, "%s wrapper=%v ordinal %d used the wrong allocation size", row.name, wrapper, fail_at)
	for entry in f.live {
		if entry.bytes != nil {
			testing.expectf(t, false, "%s wrapper=%v ordinal %d leaked %d bytes", row.name, wrapper, fail_at, entry.size)
			_ = mem.free_with_size(entry.bytes, entry.size, f.backing)
		}
	}
	return f.seen, f.refused, f.recovered, f.resizes
}

@(private = "file")
sweep_mutation_replies :: proc(t: ^testing.T) {
	CHUNK :: "題\"\\\n\r\t\b\f\x01日本語0123456789"
	ESCAPED :: `題\"\\\n\r\t\b\f\u0001日本語0123456789`
	ID_PART :: CHUNK + CHUNK + CHUNK + CHUNK
	ESCAPED_PART :: ESCAPED + ESCAPED + ESCAPED + ESCAPED
	ID :: ID_PART + ID_PART + ID_PART + ID_PART
	JSON_ID :: ESCAPED_PART + ESCAPED_PART + ESCAPED_PART + ESCAPED_PART
	DIGEST :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	UPDATE_TAIL :: `,"digest":"` + DIGEST + `","id":"` + JSON_ID + `","revision":12345,"workflow_id":"` + JSON_ID + `"}` + "\n"
	active := Item{meta = {id = ID, active = true, revision = 12345}, digest = DIGEST}
	inactive := active
	inactive.meta.active = false
	for row in ([]Mutation_Reply_Case{
		{"update text", ID + "\n", active, .Text, true},
		{"update active JSON", `{"active":true` + UPDATE_TAIL, active, .Json, true},
		{"update inactive JSON", `{"active":false` + UPDATE_TAIL, inactive, .Json, true},
		{"delete text", ID + "\n", {meta = {id = ID}}, .Text, false},
		{"delete JSON", `{"deleted":true,"id":"` + JSON_ID + `","workflow_id":"` + JSON_ID + `"}` + "\n", {meta = {id = ID}}, .Json, false},
	}) {
		for wrapper in ([]bool{false, true}) {
			reached_clean, recovered_middle := false, false
			for fail_at in 1 ..= 4096 {
				seen, refused, recovered, resizes := mutation_reply_attempt(t, row, wrapper, fail_at)
				if refused == 0 {
					reached_clean = true
					testing.expectf(t, seen == fail_at - 1 && seen >= 2, "%s wrapper=%v omitted builder or clone allocations", row.name, wrapper)
					if row.mode == .Json {
						testing.expectf(t, resizes >= 2 && recovered_middle, "%s wrapper=%v did not exercise growth and recovery after a middle refusal", row.name, wrapper)
					}
					break
				}
				testing.expect_value(t, refused, 1)
				if fail_at > 1 && recovered > 0 {recovered_middle = true}
			}
			testing.expectf(t, reached_clean, "%s wrapper=%v never reached a clean run", row.name, wrapper)
		}
	}
}
