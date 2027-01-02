#+test
package connector_web

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import collection "../webcollect"

@(private)
Collect_Fault_Allocator :: struct {
	backing: mem.Allocator,
	fail_at, allocations, releases: int,
}

@(private)
collect_fault_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                             old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := cast(^Collect_Fault_Allocator)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.allocations += 1
		if f.allocations == f.fail_at {return nil, .Out_Of_Memory}
	case .Free:
		if old != nil {f.releases += 1}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private)
collection_allocation_failures :: proc(t: ^testing.T) {
	raw :: "https://page.web.test/news/"
	source, found := collection.source_of(raw)
	if !testing.expect(t, found) {return}
	home_buffer: [1025]u8
	home, err := os.lookup_env(home_buffer[:], "HOME")
	if !testing.expect(t, err == nil && home != "") {return}
	private_home, created := os.make_directory_temp(home, "web-allocation-*", context.allocator)
	if !testing.expect(t, created == nil) {return}
	defer {
		testing.expect_value(t, os.remove_all(private_home), os.Error(nil))
		delete(private_home)
	}
	if !testing.expect(t, os.chmod(private_home, {.Read_User, .Write_User, .Execute_User}) == nil) {return}
	cmd := Command{url = raw, key = "allocation-probe", action = .Stop}
	backing := context.allocator
	for i in 1..=3 {
		fault := Collect_Fault_Allocator{backing = backing, fail_at = i}
		context.allocator = {collect_fault_alloc, &fault}
		out: strings.Builder
		out.buf.allocator = context.allocator
		st, _ := collect_with_home(nil, cmd, &out, {}, source, private_home)
		length := len(out.buf)
		ok := strings.contains(strings.to_string(out), `"phase":"stopped"`)
		strings.builder_destroy(&out)
		context.allocator = backing
		terminal := Status.Ok if ODIN_OS == .Darwin else Status.Unsupported
		testing.expect_value(t, st, .Memory if i < 3 else terminal)
		if i == 3 && terminal == .Ok {
			testing.expect(t, ok)
		} else {
			testing.expect_value(t, length, 0)
		}
		testing.expect_value(t, fault.releases, i - 1)
	}
}
