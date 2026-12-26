#+test
package pdfwrite

import "core:strings"
import "core:testing"

@(private = "file")
resolve_list :: proc(spec: string, count: u32, want: []u32) -> (Status, bool) {
	out: [dynamic]u32
	defer delete(out)
	f := list_resolve(spec, count, &out)
	if f != nil {
		return status_of(f), false
	}
	if len(out) != len(want) {
		return .Ok, false
	}
	for v, i in out {
		if v != want[i] {
			return .Ok, false
		}
	}
	return .Ok, true
}

@(test)
test_list_grammar :: proc(t: ^testing.T) {
	Case :: struct {
		spec: string,
		want: []u32,
	}
	for c in ([]Case{{"3,1", {2, 0}}, {"1-", {0, 1, 2}}, {"2-2", {1}}}) {
		status, same := resolve_list(c.spec, 3, c.want)
		testing.expect(t, status == .Ok && same, c.spec)
	}
	for spec in ([]string{"", "0", "01", "1,,2", "1,", "3-1", "4", "1-2,2", "-1", "1-2-3", " 1", "100001"}) {
		status, _ := resolve_list(spec, 3, nil)
		testing.expectf(t, status == .Usage, "%q gave %v", spec, status)
	}
	testing.expect(t, list_syntax("100000"))
}

@(test)
test_rotation_vectors :: proc(t: ^testing.T) {
	Case :: struct {
		old:   i64,
		delta: i32,
		want:  i64,
	}
	for c in ([]Case{{0, 90, 90}, {270, 90, 0}, {0, -90, 270}, {-90, -90, 180}, {450, 180, 270}, {min(i64) + 8, 90, 90}}) {
		got, ok := turn(c.old, c.delta)
		testing.expectf(t, ok && got == c.want, "turn(%d, %d) = %d", c.old, c.delta, got)
	}
	_, ok := turn(45, 90)
	testing.expect(t, !ok)
}

@(test)
test_public_plans_are_validated :: proc(t: ^testing.T) {
	input := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R /PageLabels << /Nums [0 << /S /D >>] >> >>",
			"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Page /Parent 2 0 R >>",
		},
	)
	s: Session
	defer session_close(&s)
	testing.expect(t, session_open(&s, {input}) == nil)
	refused :: proc(t: ^testing.T, s: ^Session, picks: []Pick, code: string, loc := #caller_location) {
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = picks})
		defer output_destroy(&out)
		expect_fault(t, f, .Usage, code, loc = loc)
		testing.expect_value(t, len(out.buf), 0, loc = loc)
	}
	refused(t, &s, picks_of(0), "page-coverage")
	refused(t, &s, picks_of(1), "page-coverage")
	refused(t, &s, picks_of(0, 0), "page-duplicate")
	refused(t, &s, picks_of(0, 1, 1), "page-duplicate")
	for delta in ([]i32{45, 1, -180, -270, 360, -360, min(i32), max(i32)}) {
		picks := picks_of(0, 1)
		picks[1].delta = delta
		refused(t, &s, picks, "rotate-delta")
	}

	// The same emitter then writes, and derives the order itself.
	for delta in ([]i32{90, 180, 270, -90}) {
		picks := picks_of(0, 1)
		picks[1].delta = delta
		out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = picks})
		defer output_destroy(&out)
		testing.expectf(t, f == nil, "%d: %v", delta, f)
		testing.expect(t, strings.contains(object_text(out.buf[:], 1), "/PageLabels"))
		testing.expect(t, out.warnings == Warnings{})
	}
	out, f := emitter_write(&s.emitter, Plan{mode = .Full, picks = picks_of(1, 0), reordered = false})
	defer output_destroy(&out)
	testing.expect(t, f == nil)
	testing.expect(t, !strings.contains(object_text(out.buf[:], 1), "/PageLabels"))
	testing.expect(t, out.warnings == Warnings{.Page_Labels})

	// A short list with a repeat is a repeat first, and a short one without is not.
	three := build_pdf(
		{
			"<< /Type /Catalog /Pages 2 0 R >>",
			"<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Page /Parent 2 0 R >>",
			"<< /Type /Page /Parent 2 0 R >>",
		},
	)
	longer: Session
	defer session_close(&longer)
	if !testing.expect(t, session_open(&longer, {three}) == nil) {
		return
	}
	refused(t, &longer, picks_of(0, 0), "page-duplicate")
	refused(t, &longer, picks_of(0, 1), "page-coverage")
	refused(t, &longer, picks_of(0, 0, 3), "page-range")
	whole, wf := emitter_write(&longer.emitter, Plan{mode = .Full, picks = picks_of(0, 1, 2)})
	defer output_destroy(&whole)
	testing.expect(t, wf == nil)
	testing.expect_value(t, whole.pages, 3)
	testing.expect(t, len(whole.buf) > 0)
}

@(test)
test_padding_vectors :: proc(t: ^testing.T) {
	for c in ([][2]int{{0, 16}, {1, 16}, {15, 16}, {16, 32}, {17, 32}}) {
		testing.expect_value(t, padded_len(c[0]), c[1])
	}
}
