#+build darwin
#+test
package anydoc_local

// In-package seams for what a real reader cannot be made to produce: the page writer is
// called directly with synthetic pages, and the bounded allocator is built with a tiny
// ceiling. Production passes the 384 MiB constant; nothing here exists in a release build.

import "base:runtime"
import "core:mem"
import "core:testing"
import epub "../../../vendor/odin-epub"
import anydoc ".."

@(private = "file")
Written :: struct {
	text:   string,
	result: anydoc.Convert_Result,
	work:   u64,
}

@(private = "file")
write :: proc(pages: []string, allowance: int, work_cap: u64 = anydoc.DEFAULT_LIMITS.work) -> Written {
	out := make([]u8, allowance, context.temp_allocator)
	b: anydoc.Budget
	l := anydoc.DEFAULT_LIMITS
	l.work = work_cap
	r := epub_write_pages(pages, out, &b, l)
	return Written{text = string(out[:r.length]), result = r, work = b.work}
}

// Direct procedure calls: the allocator interface is the contract under test.
@(private = "file")
grab :: proc(a: runtime.Allocator, size, alignment: int) -> ([]byte, runtime.Allocator_Error) {
	return a.procedure(a.data, .Alloc, size, alignment, nil, 0)
}

@(private = "file")
regrow :: proc(a: runtime.Allocator, old: []byte, size, alignment: int) -> ([]byte, runtime.Allocator_Error) {
	return a.procedure(a.data, .Resize, size, alignment, raw_data(old), len(old))
}

@(private = "file")
release :: proc(a: runtime.Allocator, old: []byte) -> runtime.Allocator_Error {
	_, err := a.procedure(a.data, .Free, 0, 0, raw_data(old), 0) // no size is reported on free
	return err
}

@(test)
pages_join_with_two_line_feeds :: proc(t: ^testing.T) {
	w := write({"春", "海", "春"}, 64)
	testing.expect_value(t, w.text, "春\n\n海\n\n春")
	testing.expect_value(t, len(w.text), 13)
	testing.expect(t, !w.result.truncated)
	testing.expect_value(t, w.result.failure, anydoc.Failure.None)
	testing.expect_value(t, w.work, u64(22)) // 9 validated bytes + 13 written
	testing.expect_value(t, w.result.charged, 13)
	// Exact fit is not truncation.
	exact := write({"春", "海", "春"}, 13)
	testing.expect(t, !exact.result.truncated)
	testing.expect_value(t, exact.text, "春\n\n海\n\n春")
}

@(test)
pages_skip_empty_strings_without_framing :: proc(t: ^testing.T) {
	w := write({"", "春", "", "", "海", ""}, 64)
	testing.expect_value(t, w.text, "春\n\n海")
	testing.expect_value(t, w.work, u64(6 + 8))
	lone := write({"", "a b", ""}, 16)
	testing.expect_value(t, lone.text, "a b")
}

@(test)
pages_publish_the_longest_complete_scalar_prefix :: proc(t: ^testing.T) {
	Cut :: struct {
		allowance: int,
		want:      string,
	}
	cuts := [?]Cut{{12, "春\n\n海\n\n"}, {6, "春\n\n"}, {5, "春\n\n"}, {4, "春\n"}, {3, "春"}, {2, ""}, {0, ""}}
	for c in cuts {
		w := write({"春", "海", "春"}, c.allowance)
		testing.expectf(t, w.text == c.want, "allowance %d: %q", c.allowance, w.text)
		testing.expectf(t, w.result.truncated, "allowance %d not truncated", c.allowance)
		testing.expect_value(t, w.result.failure, anydoc.Failure.None)
	}
}

@(test)
pages_validate_every_page_after_the_prefix_is_full :: proc(t: ^testing.T) {
	// Synthetic invalid UTF-8: the real reader never yields it, so only a direct call proves it.
	bad := [?]string{"\xff", "\xe6\x97", "\xed\xa0\x80", "\xc0\xaf", "ok\xf0\x9f"}
	for page in bad {
		w := write({"春", "海", page}, 3)
		testing.expectf(t, w.result.failure == .Malformed, "%q: %v", page, w.result.failure)
		testing.expect_value(t, w.result.charged, 3) // the prefix stays charged, nothing published
		first := write({page, "春"}, 64)
		testing.expectf(t, first.result.failure == .Malformed, "first %q: %v", page, first.result.failure)
	}
}

@(test)
pages_without_text_are_missing :: proc(t: ^testing.T) {
	testing.expect_value(t, write({}, 8).result.failure, anydoc.Failure.Missing_Text)
	testing.expect_value(t, write({"", ""}, 8).result.failure, anydoc.Failure.Missing_Text)
}

@(test)
pages_work_is_exact_and_one_unit_short_fails :: proc(t: ^testing.T) {
	ok := write({"春", "海", "春"}, 64, 22)
	testing.expect_value(t, ok.result.failure, anydoc.Failure.None)
	testing.expect_value(t, ok.work, u64(22))
	for limit in 0 ..< u64(22) {
		short := write({"春", "海", "春"}, 64, limit)
		testing.expectf(t, short.result.failure == .Limit, "limit %d: %v", limit, short.result.failure)
		testing.expect(t, short.work <= limit)
	}
	// Exhaustion after a prefix keeps the written high-water mark charged for the rollback.
	late := write({"春", "海", "春"}, 64, 21)
	testing.expect_value(t, late.result.charged, 10)
	testing.expect_value(t, late.result.length, 0)
}

@(test)
reader_codes_map_to_closed_failures :: proc(t: ^testing.T) {
	testing.expect_value(t, epub_failure(.None, false), anydoc.Failure.None)
	testing.expect_value(t, epub_failure(.Limit, false), anydoc.Failure.Limit)
	testing.expect_value(t, epub_failure(.Exhausted, false), anydoc.Failure.Limit)
	testing.expect_value(t, epub_failure(.Out_Of_Memory, false), anydoc.Failure.Allocation)
	testing.expect_value(t, epub_failure(.Out_Of_Memory, true), anydoc.Failure.Limit)
	// Everything else, including a code the pin never returns, is Malformed. Never Unsupported.
	for code in ([?]epub.Error{.Invalid, .Closed, .Busy, .IO, .Stale_Record, .Unsupported, .Unsafe_Path, .Corrupt, .Markup, .Invalid_Spine, .Cancelled, .Rich_Data}) {
		testing.expectf(t, epub_failure(code, false) == .Malformed, "%v", code)
		testing.expectf(t, epub_failure(code, true) == .Malformed, "%v refused", code)
	}
}

@(test)
bounded_allocator_refuses_what_the_cap_cannot_hold :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	h := bounded_make(mem.tracking_allocator(&track), 4096)
	a := bounded_allocator(&h)

	// The system would grant this; the ceiling does not.
	big, err := grab(a, 8192, 16)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, big == nil)
	testing.expect(t, h.refused)
	testing.expect_value(t, h.live, u64(0))
	testing.expect_value(t, len(track.allocation_map), 0)

	h.refused = false
	small, serr := grab(a, 1024, 64)
	testing.expect_value(t, serr, runtime.Allocator_Error.None)
	testing.expect_value(t, len(small), 1024)
	testing.expect_value(t, uintptr(raw_data(small)) % 64, uintptr(0))
	for i in 0 ..< len(small) {small[i] = u8(i)}
	testing.expect_value(t, h.live, u64(1024))

	// Old and new storage coexist during a resize: 1024 + 4096 does not fit, old data survives.
	grown, rerr := regrow(a, small, 4096, 64)
	testing.expect_value(t, rerr, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, grown == nil)
	testing.expect(t, h.refused)
	testing.expect_value(t, h.live, u64(1024))
	for i in 0 ..< len(small) {
		if small[i] != u8(i) {
			testing.fail_now(t, "refused resize damaged the old storage")
		}
	}

	// 1024 + 2048 fits: contents move, the old block is freed and counted out.
	h.refused = false
	bigger, gerr := regrow(a, small, 2048, 64)
	testing.expect_value(t, gerr, runtime.Allocator_Error.None)
	testing.expect_value(t, len(bigger), 2048)
	testing.expect(t, !h.refused)
	testing.expect_value(t, h.live, u64(2048))
	for i in 0 ..< 1024 {
		if bigger[i] != u8(i) {
			testing.fail_now(t, "resize lost data")
		}
	}
	for i in 1024 ..< 2048 {
		if bigger[i] != 0 {
			testing.fail_now(t, "resize did not zero the new tail")
		}
	}

	// Frees return the room, and a free without a size is still accounted.
	testing.expect_value(t, release(a, bigger), runtime.Allocator_Error.None)
	testing.expect_value(t, h.live, u64(0))
	again, aerr := grab(a, 4096, 16)
	testing.expect_value(t, aerr, runtime.Allocator_Error.None)
	testing.expect_value(t, h.live, u64(4096))
	_, over := grab(a, 1, 16)
	testing.expect_value(t, over, runtime.Allocator_Error.Out_Of_Memory) // exactly full
	testing.expect_value(t, release(a, again), runtime.Allocator_Error.None)
	testing.expect_value(t, h.live, u64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
bounded_allocator_reports_parent_failure_without_counting :: proc(t: ^testing.T) {
	failing := runtime.Allocator {
		procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
			return nil, .Out_Of_Memory
		},
	}
	h := bounded_make(failing, 4096)
	_, err := grab(bounded_allocator(&h), 64, 16)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, !h.refused) // the system refused, not the ceiling
	testing.expect_value(t, h.live, u64(0))
}
