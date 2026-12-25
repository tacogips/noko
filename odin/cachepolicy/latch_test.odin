#+test
package cachepolicy

import "core:mem"
import "core:testing"

@(private = "file")
refusing :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

@(test)
latch_records_a_refused_allocation :: proc(t: ^testing.T) {
	latch := Latch{backing = {procedure = refusing}}
	a := latch_allocator(&latch)
	// Freeing is not a failure.
	_ = mem.free_all(a)
	testing.expect(t, !latch.failed)
	_, err := make([]u8, 8, a)
	testing.expect(t, err != nil)
	testing.expect(t, latch.failed)
}

@(test)
latch_stays_clear_while_allocations_succeed :: proc(t: ^testing.T) {
	latch := Latch{backing = context.temp_allocator}
	value, ok := parse(`{"a":[1,"b",{"c":null}]}`, latch_allocator(&latch))
	testing.expect(t, ok)
	testing.expect_value(t, canonical(value, context.temp_allocator), `{"a":[1,"b",{"c":null}]}`)
	testing.expect(t, !latch.failed)
}
