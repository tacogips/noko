#+build darwin
package handoff

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
ENQUEUE_TRACE :: #load("testdata/enqueue.itf.json", string)

@(private)
FULL_TRACE :: #load("testdata/full.itf.json", string)

@(private)
SERIAL_BOUNDARY_TRACE :: #load("testdata/serial-ceiling.itf.json", string)

@(test)
handoff_public_enqueue_and_capacity :: proc(t: ^testing.T) {
	s := Site{"handoff_public_enqueue_and_capacity", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(home), nil)

	leaf: [posix.PATH_MAX]byte
	if !testing.expect(t, len(home) + len("/trace.itf.json") < len(leaf)) {return}
	trace := fmt.bprintf(leaf[:], "%s/trace.itf.json", home)
	if !testing.expect_value(t, os.write_entire_file(trace, ENQUEUE_TRACE), nil) {return}
	testing.expect(t, check_trace(trace, context.allocator))
	if !testing.expect_value(t, os.write_entire_file(trace, FULL_TRACE), nil) {return}
	testing.expect(t, check_trace(trace, context.allocator))
}

@(test)
handoff_rejects_changed_projection_and_serial_divergence :: proc(t: ^testing.T) {
	s := Site{"handoff_rejects_changed_projection_and_serial_divergence", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(home), nil)

	leaf: [posix.PATH_MAX]byte
	if !testing.expect(t, len(home) + len("/trace.itf.json") < len(leaf)) {return}
	trace := fmt.bprintf(leaf[:], "%s/trace.itf.json", home)
	copy_data, copied := make([]byte, len(ENQUEUE_TRACE), context.allocator)
	if !testing.expect_value(t, copied, mem.Allocator_Error(nil)) {return}
	defer delete(copy_data)
	copy(copy_data, ENQUEUE_TRACE)
	field :: `"issued":{"#bigint":"0"}`
	offset := strings.last_index(string(copy_data), field)
	if !testing.expect(t, offset >= 0) {return}
	copy_data[offset + len(field) - 3] = '1'
	if !testing.expect_value(t, os.write_entire_file(trace, copy_data), nil) {return}
	// The valid edit would claim one execution as early as enqueue.
	testing.expect(t, !check_trace(trace, context.allocator))
	if !testing.expect_value(t, os.write_entire_file(trace, SERIAL_BOUNDARY_TRACE), nil) {return}
	// A fresh real registry assigns 1. The model can request SERIAL_MAX.
	testing.expect(t, !check_trace(trace, context.allocator))
}

@(test)
handoff_itf_rejects_invalid_final_row :: proc(t: ^testing.T) {
	s := Site{"handoff_itf_rejects_invalid_final_row", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(home), nil)
	leaf: [posix.PATH_MAX]byte
	if !testing.expect(t, len(home) + len("/trace.itf.json") < len(leaf)) {return}
	trace := fmt.bprintf(leaf[:], "%s/trace.itf.json", home)

	// Keep the initial rows valid and make the final row index incorrect.
	copy_data, copied := make([]byte, len(ENQUEUE_TRACE), context.allocator)
	if !testing.expect_value(t, copied, mem.Allocator_Error(nil)) {return}
	defer delete(copy_data)
	copy(copy_data, ENQUEUE_TRACE)
	field :: `"index":4`
	offset := strings.last_index(string(copy_data), field)
	if !testing.expect(t, offset >= 0) {return}
	copy_data[offset + len(field) - 1] = '3'
	if !testing.expect_value(t, os.write_entire_file(trace, copy_data), nil) {return}
	testing.expect(t, !check_trace(trace, context.allocator))
}
