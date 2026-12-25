#+test
package nodecatalog

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
expect_ids :: proc(t: ^testing.T, c: ^Collector, ids: []string, loc := #caller_location) {
	testing.expect_value(t, len(c.rows), len(ids), loc = loc)
	for row, i in c.rows {
		if i < len(ids) {
			testing.expect_value(t, row.id, ids[i], loc = loc)
		}
	}
}

@(test)
test_builtins_are_the_executable_kinds :: proc(t: ^testing.T) {
	c: Collector
	defer destroy(&c)
	testing.expect(t, begin(&c, {}))
	testing.expect(t, add_builtins(&c))
	expect_ids(t, &c, {"agent", "fail", "literal", "pass"})
	for row in c.rows {
		testing.expect_value(t, support(row.sources), Support.Executable)
	}
}

@(test)
test_query_is_literal_contiguous_bytes :: proc(t: ^testing.T) {
	testing.expect(t, matches("pass", ""))
	testing.expect(t, matches("pass", "ass"))
	testing.expect(t, !matches("pass", "Pass"))
	testing.expect(t, !matches("pass", "p.ss"))
	testing.expect(t, !matches("pass", "a*"))
	testing.expect(t, matches("é漢", "漢"))
}

@(test)
test_rows_are_ordered_distinct_and_merged :: proc(t: ^testing.T) {
	c: Collector
	defer destroy(&c)
	testing.expect(t, begin(&c, {}))
	for id in ([]string{"é", "z", "a", "Z", "a"}) {
		testing.expect(t, add(&c, id, .User_Workflow))
	}
	testing.expect(t, add(&c, "a", .Project_Workflow))
	expect_ids(t, &c, {"Z", "a", "z", "é"})
	testing.expect(t, c.rows[1].sources == Sources{.User_Workflow, .Project_Workflow})
	testing.expect_value(t, support(c.rows[1].sources), Support.Metadata)
	testing.expect(t, add(&c, "a", .Builtin))
	testing.expect_value(t, support(c.rows[1].sources), Support.Executable)
}

@(test)
test_id_bounds :: proc(t: ^testing.T) {
	longest := strings.repeat("x", MAX_ID_BYTES)
	over := strings.repeat("x", MAX_ID_BYTES + 1)
	defer delete(longest)
	defer delete(over)
	testing.expect(t, valid_id(longest))
	testing.expect(t, !valid_id(over))
	for bad in ([]string{"", "a\nb", "a\tb", "a\u007fb", "a\u0085b", "a\u2028b", "a\u2029b", "a\xffb"}) {
		testing.expectf(t, !valid_id(bad), "accepted %q", bad)
	}
}

@(test)
test_row_bound :: proc(t: ^testing.T) {
	c: Collector
	defer destroy(&c)
	testing.expect(t, begin(&c, {}))
	buf: [16]u8
	for i in 0 ..< MAX_ROWS {
		testing.expect(t, add(&c, fmt.bprintf(buf[:], "n%05d", i), .User_Workflow))
	}
	testing.expect(t, add(&c, "n00000", .Project_Workflow))
	testing.expect(t, !add(&c, "over", .User_Workflow))
	testing.expect_value(t, c.error, Error.Limit)
	testing.expect_value(t, len(c.rows), 0)
}

@(test)
test_package_guard_and_first_package_wins :: proc(t: ^testing.T) {
	c: Collector
	defer destroy(&c)
	testing.expect(t, begin(&c, {query = "mail"}))
	testing.expect(t, add_package(&c, "r", "mail", "d", {"tools/mail"}))
	testing.expect(t, add_package(&c, "r", "mail", "d", {"later/mail"}))
	testing.expect(t, add_package(&c, "r", "post", "d", {"post/mail"}))
	testing.expect(t, add_package(&c, "r", "mail", "e", {"other/mail", "other"}))
	expect_ids(t, &c, {"other/mail", "tools/mail"})
	testing.expect(t, !package_eligible("ail", "mail", "tools/mail"))
	testing.expect(t, package_eligible("", "post", "anything"))
}

@(test)
test_package_bound_and_invalid_package_id :: proc(t: ^testing.T) {
	c: Collector
	defer destroy(&c)
	testing.expect(t, begin(&c, {}))
	buf: [16]u8
	for i in 0 ..< MAX_ROWS {
		testing.expect(t, add_package(&c, "r", fmt.bprintf(buf[:], "p%05d", i), "d", {}))
	}
	testing.expect(t, add_package(&c, "r", "p00000", "d", {}))
	testing.expect(t, !add_package(&c, "r", "over", "d", {}))
	testing.expect_value(t, c.error, Error.Limit)

	destroy(&c)
	testing.expect(t, begin(&c, {}))
	testing.expect(t, !add_package(&c, "r", "mail", "d", {"tools/mail", "a\nb"}))
	testing.expect_value(t, c.error, Error.Invalid_Id)
	testing.expect_value(t, len(c.rows), 0)
}

@(test)
test_store_and_record_decisions :: proc(t: ^testing.T) {
	testing.expect_value(t, store_decision(.List, true), Error.Store_Unsupported)
	testing.expect_value(t, store_decision(.List, false), Error.None)
	testing.expect_value(t, store_decision(.Search, true), Error.None)
	check :: proc(t: ^testing.T, decoded, stale, enabled, admitted, contribute: bool, err: Error) {
		got, failure := record_decision(decoded, stale, enabled, admitted)
		testing.expect_value(t, got, contribute)
		testing.expect_value(t, failure, err)
	}
	check(t, true, false, true, true, true, .None)
	check(t, true, false, false, false, false, .None)
	check(t, false, false, false, false, false, .Invalid_Record)
	check(t, true, true, false, true, false, .Invalid_Record)
	check(t, true, false, true, false, false, .Invalid_Record)
}

@(test)
test_refusal_is_sticky_and_drops_rows :: proc(t: ^testing.T) {
	c: Collector
	testing.expect(t, !begin(&c, {refresh = true}))
	testing.expect_value(t, c.error, Error.Refresh_Unsupported)
	testing.expect(t, !add_builtins(&c))
	testing.expect_value(t, len(c.rows), 0)
	destroy(&c)
	testing.expect(t, begin(&c, {}))
	testing.expect(t, add_builtins(&c))
	testing.expect(t, !add(&c, "", .User_Workflow))
	testing.expect_value(t, c.error, Error.Invalid_Id)
	testing.expect(t, !fail(&c, .Io))
	testing.expect_value(t, c.error, Error.Invalid_Id)
	testing.expect(t, !finish(&c))
	testing.expect_value(t, len(c.rows), 0)
	destroy(&c)
	destroy(&c)
}

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location = #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_every_allocation_failure_rolls_back :: proc(t: ^testing.T) {
	succeeded := false
	for budget in 0 ..< 64 {
		f := Failing{context.allocator, budget}
		c: Collector
		ok := begin(&c, {}, mem.Allocator{failing_proc, &f}) &&
			add_builtins(&c) &&
			add_package(&c, "r", "mail", "d", {"tools/mail"}) &&
			finish(&c)
		if ok {
			succeeded = true
		} else {
			testing.expect_value(t, c.error, Error.Out_Of_Memory)
			testing.expect_value(t, len(c.rows), 0)
		}
		destroy(&c)
	}
	testing.expect(t, succeeded)
}
