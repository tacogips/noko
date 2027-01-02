#+test
#+build darwin
package runhost

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import rs "../runstate"
import st "../runstore"

// Refuses the read fold and nothing else.
Fold_Refusal :: struct {
	refused: int,
}

@(private = "file")
refuse_fold :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == size_of(Read_Fold) {
		(^Fold_Refusal)(data).refused += 1
		return nil, .Out_Of_Memory
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

fold_refusing_allocator :: proc(r: ^Fold_Refusal) -> mem.Allocator {
	return {procedure = refuse_fold, data = r}
}

// Open descriptors on files of one store. Sibling tests use other stores.
@(private = "file")
store_descriptors :: proc(root: string) -> (n: int) {
	F_GETPATH :: 50
	for fd in 0 ..< 1024 {
		path: [posix.PATH_MAX + 1]u8
		if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &path) != 0 {continue}
		if strings.has_prefix(string(cstring(raw_data(path[:]))), root) {n += 1}
	}
	return n
}

@(private = "file")
Seen :: struct {
	calls: int,
}

@(private = "file")
count_record :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	(^Seen)(ctx).calls += 1
}

@(test)
a_refused_read_fold_returns_an_error_and_holds_nothing :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	c: Derive_Ctx
	out: Report
	res: Derive_Outcome
	code := rerun_derive(derive_request(&h, GF_TEST_CHILD, "end"), derive_platform(&c), context.allocator, &out, &res)
	if !testing.expect(t, code == 0 && res.published) {return}

	// One ordinary and one derived run of the same store.
	for id in ([2]u64{SELECT_PARENT, GF_TEST_CHILD}) {
		seen: Seen
		good, reason := session_read_observed(h.root, id, count_record, &seen)
		if !testing.expect_value(t, reason, st.Reason.None) {return}
		testing.expect(t, seen.calls > 0)
		held := store_descriptors(h.root)

		seen = {}
		refuse: Fold_Refusal
		previous := context.allocator
		context.allocator = fold_refusing_allocator(&refuse)
		bad, bad_reason := session_read_observed(h.root, id, count_record, &seen)
		context.allocator = previous
		testing.expect_value(t, refuse.refused, 1)
		testing.expect_value(t, bad_reason, st.Reason.IO)
		testing.expect(t, bad == Receipt_Data{})
		testing.expect_value(t, seen.calls, 0)
		testing.expect_value(t, store_descriptors(h.root), held)

		again, again_reason := session_read(h.root, id)
		testing.expect(t, again_reason == .None && again == good)
	}
}
