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
}
