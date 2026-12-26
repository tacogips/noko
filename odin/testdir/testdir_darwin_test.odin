#+build darwin
#+test
package testdir

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
refuse_all :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		(^int)(data)^ += 1
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

@(test)
a_refused_path_is_reported_and_nothing_stays :: proc(t: ^testing.T) {
	refused := 0
	dir, made := make_private("testdir", mem.Allocator{refuse_all, &refused})
	testing.expect_value(t, made, Made.No_Memory)
	testing.expect(t, dir == "" && refused == 1)
}

@(test)
a_made_directory_is_private_and_owned_by_the_caller :: proc(t: ^testing.T) {
	// The test runner's tracking allocator reports a path that is not deleted or
	// is deleted with another size.
	dir, made := make_private("testdir", context.allocator)
	if !testing.expect_value(t, made, Made.Ok) {return}
	defer delete(dir)
	defer os.remove(dir)
	testing.expect(t, os.is_dir(dir) && strings.contains(dir, "/testdir."))
}
