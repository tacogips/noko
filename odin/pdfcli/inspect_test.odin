#+test
package pdfcli

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "../pdfinspect"

// --- argument decisions --------------------------------------------------------------------

@(test)
test_inspect_verbs_are_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, inspect_verb_of("validate"), Inspect_Verb.Validate)
	testing.expect_value(t, inspect_verb_of("attachments"), Inspect_Verb.Attachments)
	testing.expect_value(t, inspect_verb_of("images"), Inspect_Verb.Images)
	testing.expect_value(t, inspect_verb_of("extract-attachments"), Inspect_Verb.Extract_Attachments)
	testing.expect_value(t, inspect_verb_of("extract-images"), Inspect_Verb.Extract_Images)
	testing.expect_value(t, inspect_verb_of("Validate"), Inspect_Verb.None)
	testing.expect_value(t, inspect_verb_of("extract"), Inspect_Verb.None)
	testing.expect_value(t, inspect_verb_of("info"), Inspect_Verb.None)
}

@(test)
test_inspect_decide_table :: proc(t: ^testing.T) {
	d := inspect_decide({"validate", "a.pdf"})
	testing.expect_value(t, d.stop, Inspect_Stop.None)
	testing.expect_value(t, d.path, "a.pdf")
	d = inspect_decide({"validate", "--", "-weird.pdf"})
	testing.expect_value(t, d.stop, Inspect_Stop.None)
	testing.expect_value(t, d.path, "-weird.pdf")
	d = inspect_decide({"extract-images", "--output-dir", "/tmp/x", "a.pdf"})
	testing.expect_value(t, d.stop, Inspect_Stop.None)
	testing.expect_value(t, d.dir, "/tmp/x")
	d = inspect_decide({"extract-images", "--output-dir", "/tmp/x", "--", "--output-dir"})
	testing.expect_value(t, d.path, "--output-dir")
	testing.expect_value(t, d.stop, Inspect_Stop.None)

	refused := [?]struct {
		args: []string,
		stop: Inspect_Stop,
	} {
		{{"validate"}, .File_Required},
		{{"validate", "a", "b"}, .File_Arity},
		{{"validate", "--bogus", "a"}, .Option_Unknown},
		{{"validate", "--output-dir", "/x", "a"}, .Option_Unknown},
		{{"validate", "a", "--bogus"}, .Option_Unknown},
		{{"validate", ""}, .File_Invalid},
		{{"validate", "-"}, .File_Stdin},
		{{"validate", "https://example.invalid/a.pdf"}, .File_Url},
		{{"images", "--help"}, .Help},
		{{"images", "-h"}, .Help},
		{{"extract-images", "a.pdf"}, .Dir_Required},
		{{"extract-images", "--output-dir"}, .Option_Missing_Value},
		{{"extract-images", "--output-dir", "/x", "--output-dir", "/y", "a"}, .Option_Repeated},
		{{"extract-images", "a.pdf", "--output-dir", "/x"}, .Option_Misplaced},
		{{"extract-attachments", "--output-dir", "", "a.pdf"}, .File_Invalid},
	}
	for c in refused {
		got := inspect_decide(c.args)
		testing.expect_value(t, got.stop, c.stop)
	}
	long := strings.repeat("a", MAX_PATH_BYTES + 1, context.temp_allocator)
	testing.expect_value(t, inspect_decide({"validate", long}).stop, Inspect_Stop.File_Too_Long)
}

// --- scripted host -----------------------------------------------------------------------------

@(private = "file")
Script :: struct {
	bytes:     []u8,
	snap:      Snapshot_Status,
	agree:     bool,
	write_ok:  bool,
	out:       [dynamic]u8,
	err:       [dynamic]u8,
	out_calls: int,
	agrees:    int,
}

@(private = "file")
s_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	s := (^Script)(ctx)
	if s.snap != .Ok {
		return Snapshot{status = s.snap}
	}
	buf, err := make([]u8, len(s.bytes) + 1, a)
	if err != nil {
		return Snapshot{status = .No_Memory}
	}
	copy(buf, s.bytes)
	return Snapshot{status = .Ok, bytes = buf[:len(s.bytes)], backing = buf}
}

@(private = "file")
s_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	s := (^Script)(ctx)
	if stream == .Err {
		append(&s.err, ..transmute([]u8)data)
		return true
	}
	s.out_calls += 1
	if !s.write_ok {
		return false
	}
	append(&s.out, ..transmute([]u8)data)
	return true
}

@(private = "file")
s_agree :: proc(ctx: rawptr, bytes: []u8, pages: int) -> bool {
	s := (^Script)(ctx)
	s.agrees += 1
	return s.agree
}

@(private = "file")
run_script :: proc(s: ^Script, args: []string) -> int {
	host := Inspect_Host {
		base = Host{ctx = s, snapshot = s_snapshot, write = s_write},
		fs = pdfinspect.Fs{},
		agree = s_agree,
	}
	return execute_inspect(args, host, context.allocator)
}

// One page, no resources. Offsets are computed from the text itself.
@(private = "file")
tiny_pdf :: proc() -> []u8 {
	parts := [3]string {
		"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
		"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
		"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] >>\nendobj\n",
	}
	b := make([dynamic]u8, context.allocator)
	head := "%PDF-1.7\n"
	append(&b, ..transmute([]u8)head)
	offs: [3]int
	for p, k in parts {
		offs[k] = len(b)
		append(&b, ..transmute([]u8)p)
	}
	xref := len(b)
	tail := fmt.tprintf(
		"xref\n0 4\n0000000000 65535 f \n%010d 00000 n \n%010d 00000 n \n%010d 00000 n \ntrailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n",
		offs[0],
		offs[1],
		offs[2],
		xref,
	)
	append(&b, ..transmute([]u8)tail)
	return b[:]
}

@(test)
test_execute_inspect_validate_reports_one_line :: proc(t: ^testing.T) {
	pdf := tiny_pdf()
	defer delete(pdf)
	s := Script{bytes = pdf, agree = true, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	code := run_script(&s, {"validate", "x.pdf"})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, string(s.out[:]), "{\"schema\":\"noko.pdf.validate/1\",\"valid\":true,\"findings\":[],\"pageCount\":1}\n")
	testing.expect_value(t, len(s.err), 0)
	testing.expect_value(t, s.agrees, 1)
	code = run_script(&s, {"images", "x.pdf"})
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.has_suffix(string(s.out[:]), "{\"schema\":\"noko.pdf.images/1\",\"images\":[]}\n"))
}

@(test)
test_execute_inspect_native_disagreement_prints_nothing :: proc(t: ^testing.T) {
	pdf := tiny_pdf()
	defer delete(pdf)
	s := Script{bytes = pdf, agree = false, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate", "x.pdf"}), 4)
	testing.expect_value(t, len(s.out), 0)
	testing.expect_value(t, string(s.err[:]), "noko: error: the PDF is damaged (native-disagreement)\n")
}

@(test)
test_execute_inspect_refuses_before_native_open :: proc(t: ^testing.T) {
	bad := transmute([]u8)string("%PDF-1.7\nnot a document\n")
	s := Script{bytes = bad, agree = true, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate", "x.pdf"}), 4)
	testing.expect_value(t, s.agrees, 0)
	testing.expect_value(t, len(s.out), 0)
	testing.expect(t, strings.has_prefix(string(s.err[:]), "noko: error: the PDF is damaged ("))
}

@(test)
test_execute_inspect_maps_snapshot_and_usage_exits :: proc(t: ^testing.T) {
	cases := [?]struct {
		snap: Snapshot_Status,
		code: int,
	}{{.Open_Failed, 7}, {.Not_Regular, 3}, {.Empty, 4}, {.Too_Large, 5}, {.No_Memory, 1}, {.Read_Failed, 7}, {.Changed, 7}}
	for c in cases {
		sc := Script{snap = c.snap, agree = true, write_ok = true}
		testing.expect_value(t, run_script(&sc, {"validate", "x.pdf"}), c.code)
		testing.expect_value(t, len(sc.out), 0)
		delete(sc.out)
		delete(sc.err)
	}
	s := Script{agree = true, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate"}), 2)
	testing.expect_value(t, len(s.out), 0)
	testing.expect_value(t, run_script(&s, {"validate", "--help"}), 0)
	testing.expect_value(t, string(s.out[:]), HELP_TEXT)
}

@(test)
test_execute_inspect_failed_stdout_write_is_an_error :: proc(t: ^testing.T) {
	pdf := tiny_pdf()
	defer delete(pdf)
	s := Script{bytes = pdf, agree = true, write_ok = false}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate", "x.pdf"}), 1)
	testing.expect_value(t, string(s.err[:]), "noko: error: writing the result failed\n")
}

@(test)
test_help_lists_the_inspection_verbs :: proc(t: ^testing.T) {
	for needle in ([?]string {
			"noko pdf validate FILE",
			"noko pdf attachments FILE",
			"noko pdf images FILE",
			"noko pdf extract-attachments --output-dir DIR FILE",
			"noko pdf extract-images --output-dir DIR FILE",
			"--output-dir DIR",
		}) {
		testing.expect(t, strings.contains(HELP_TEXT, needle), needle)
	}
}
