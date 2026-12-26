#+build darwin
#+test
package anydoc_local

import "base:runtime"
import "core:testing"
import "core:mem"
import pdf "../../../vendor/odin-pdf"
import anydoc ".."

@(private = "file")
Pdf_Fake :: struct {calls: int, fail_retry: bool, changed: bool, oversized: bool, still_short: bool, variant: int, pages: [4]u32, requests: [4]u64, fail_second_page: bool}

@(private = "file")
pdf_fake_read :: proc(ctx: rawptr, page: u32, cap: u64, a: runtime.Allocator) -> pdf.Page_Units {
 // lifetime: the calling test owns the fake throughout this synchronous call.
 f := cast(^Pdf_Fake)ctx
 if f.calls < len(f.pages) {f.pages[f.calls] = page; f.requests[f.calls] = cap}
 f.calls += 1
 if f.fail_second_page && page == 2 {return {status = .Missing}}
 if f.fail_retry && f.calls == 2 {return {status = .Missing}}
 first := [?]u16{'\r', '\n', '\r', '\n', 'X'}
 second := [?]u16{'b'}
 surrogate := [?]u16{'a', 0xD83D, 0xDE00, 'x'}
 trailing := [?]u16{'a', ' ', ' ', ' ', ' '}
 abcd := [?]u16{'A', 'B', 'C', 'D'}
 cde := [?]u16{'C', 'D', 'E'}
 invalid := [?]u16{'C', 1, 'E'}
 split := [?]u16{'C', 0xD83D, 0xDE00}
 src := first[:]
 if page == 2 {src = second[:]} else if f.variant == 1 {src = surrogate[:]} else if f.variant == 2 {src = trailing[:]}
 if f.variant >= 3 {
  src = abcd[:]
  if page == 2 {src = cde[:]; if f.variant == 4 {src = invalid[:]} else if f.variant == 5 {src = split[:]}}
 }
 total := u64(len(src))
 if f.changed && f.calls == 2 {total += 1}
 if f.oversized {total = anydoc.PDF_PAGE_UNITS + 1}
 n := min(int(cap), len(src))
 if f.still_short && f.calls == 2 {n -= 1}
 units, err := make([]u16, n, a)
 if err != nil {return {status = .No_Memory}}
 copy(units, src[:n])
 return {status = .Ok, units = units, total_units = total}
}

@(test)
pdf_short_pages_are_resolved_before_publication :: proc(t: ^testing.T) {
 expected := [?]string{"\n", "\n\n", "\n\nX", "\n\nX\n", "\n\nX\nb"}
 for cap in 1 ..= 5 {
  buf: [5]u8
  fake: Pdf_Fake
  b: anydoc.Budget
  result := pdf_write_pages(pdf_fake_read, &fake, 2, buf[:cap], &b, anydoc.DEFAULT_LIMITS, context.allocator)
  testing.expect_value(t, result.failure, anydoc.Failure.None)
  testing.expect_value(t, string(buf[:result.length]), expected[cap-1])
  testing.expect_value(t, result.truncated, cap < 5)
  testing.expect_value(t, result.charged, cap)
  testing.expect_value(t, fake.calls, 3 if cap < 4 else 2)
  testing.expect_value(t, b.work, u64(2 * (cap + 1) + (5 if cap < 4 else 0)))
 }
}

@(test)
pdf_retry_rejects_failure_inconsistency_and_limits :: proc(t: ^testing.T) {
 for mode in 0 ..< 5 {
  buf: [3]u8
  fake := Pdf_Fake{fail_retry = mode == 0, changed = mode == 1, oversized = mode == 2, still_short = mode == 4}
  b: anydoc.Budget
  track: mem.Tracking_Allocator
  mem.tracking_allocator_init(&track, context.allocator)
  limits := anydoc.DEFAULT_LIMITS
  if mode == 3 {limits.work = 8} // initial four plus retry five requires nine
  result := pdf_write_pages(pdf_fake_read, &fake, 2, buf[:], &b, limits, mem.tracking_allocator(&track))
  testing.expect(t, result.failure != .None)
  testing.expect_value(t, result.length, 0)
  testing.expect_value(t, result.charged, 0)
  testing.expect_value(t, fake.calls, 1 if mode == 2 || mode == 3 else 2)
  testing.expect_value(t, b.work, u64(9) if mode == 0 || mode == 1 || mode == 4 else u64(4))
  testing.expect_value(t, len(track.allocation_map), 0)
  testing.expect_value(t, len(track.bad_free_array), 0)
  mem.tracking_allocator_destroy(&track)
 }
}

@(test)
pdf_retry_handles_split_surrogate_and_trailing_space :: proc(t: ^testing.T) {
 for variant in 1 ..= 2 {
  track: mem.Tracking_Allocator
  mem.tracking_allocator_init(&track, context.allocator)
  buf: [1]u8
  fake := Pdf_Fake{variant = variant}
  b: anydoc.Budget
  result := pdf_write_pages(pdf_fake_read, &fake, 1, buf[:], &b, anydoc.DEFAULT_LIMITS, mem.tracking_allocator(&track))
  testing.expect_value(t, result.failure, anydoc.Failure.None)
  testing.expect_value(t, string(buf[:result.length]), "a")
  testing.expect_value(t, result.truncated, variant == 1)
  testing.expect_value(t, fake.calls, 2)
  testing.expect_value(t, len(track.allocation_map), 0)
  testing.expect_value(t, len(track.bad_free_array), 0)
  mem.tracking_allocator_destroy(&track)
 }
}

@(test)
pdf_known_loss_avoids_retry_but_validates :: proc(t: ^testing.T) {
 for mode in 0 ..< 5 {
  track: mem.Tracking_Allocator
  mem.tracking_allocator_init(&track, context.allocator)
  buf: [1]u8
  fake := Pdf_Fake{variant = 3, fail_second_page = mode == 2}
  if mode == 3 {fake.variant = 4} else if mode == 4 {fake.variant = 5}
  b: anydoc.Budget
  limits := anydoc.DEFAULT_LIMITS
  limits.work = 4
  pages: u64 = 2
  if mode == 1 {pages = 1; limits.work = 2}
  result := pdf_write_pages(pdf_fake_read, &fake, pages, buf[:], &b, limits, mem.tracking_allocator(&track))
  expected := anydoc.Failure.None
  if mode == 2 {expected = .Missing_Text} else if mode == 3 {expected = .Malformed}
  testing.expect_value(t, result.failure, expected)
  testing.expect_value(t, result.charged, 1)
  testing.expect_value(t, result.length, 1 if expected == .None else 0)
  if expected == .None {testing.expect_value(t, string(buf[:result.length]), "A"); testing.expect(t, result.truncated)}
  testing.expect_value(t, fake.calls, int(pages))
  testing.expect_value(t, b.work, u64(2 * pages))
  testing.expect_value(t, fake.pages[0], u32(1)); testing.expect_value(t, fake.requests[0], u64(2))
  if pages == 2 {testing.expect_value(t, fake.pages[1], u32(2)); testing.expect_value(t, fake.requests[1], u64(2))}
  testing.expect_value(t, len(track.allocation_map), 0)
  testing.expect_value(t, len(track.bad_free_array), 0)
  mem.tracking_allocator_destroy(&track)
 }
}
