#+test
package pdfcli

// Package tests of `noko pdf outline` (impl-plans/noko-outline/design.md).
// `execute` is driven through a scripted Host: no process, no file, no PDF
// parser. Expected bytes are written by hand here, never produced by the code
// under test. A tracking allocator proves that every snapshot, row, title and
// writer buffer is returned, and a failing allocator proves that an allocation
// refusal at every step ends with exit 1, an empty stdout and no leak.

import "core:mem"
import "core:strings"
import "core:testing"
import "../cliargs"
import pdf "../../vendor/odin-pdf"

@(private = "file")
O_Row :: struct {
	title:    string,
	depth:    u16,
	has_page: bool,
	page:     u32,
}

@(private = "file")
O_Script :: struct {
	snap_status:        Snapshot_Status,
	load_status:        Load_Status,
	pages:              u64,
	rows:               []O_Row,
	has_rows:           bool, // return a (possibly empty) row slice even for a refusing status
	status:             Outline_Status,
	out_fail:           bool,
	out:                [dynamic]u8,
	err:                [dynamic]u8,
	snapshots:          int,
	loads:              int,
	outlines:           int,
	closes:             int,
	writes_out:         int,
	forbidden:          int, // geometry or text calls, or a text-enabled load
	outline_without_doc: bool,
	doc_live:           bool,
	doc_live_at_write:  bool,
	events:             [8]string,
	n_events:           int,
}

@(private = "file")
o_log :: proc(s: ^O_Script, what: string) {
	if s.n_events < len(s.events) {
		s.events[s.n_events] = what
		s.n_events += 1
	}
}

@(private = "file")
o_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	s := (^O_Script)(ctx)
	s.snapshots += 1
	o_log(s, "snapshot")
	if s.snap_status != .Ok {
		return Snapshot{status = s.snap_status}
	}
	buf, err := make([]u8, 2001, a)
	if err != nil {
		return Snapshot{status = .No_Memory}
	}
	copy(buf, "%PDF-1.7\n")
	return Snapshot{status = .Ok, bytes = buf[:2000], backing = buf}
}

@(private = "file")
o_load :: proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
	s := (^O_Script)(ctx)
	s.loads += 1
	o_log(s, "load")
	if want_text {
		s.forbidden += 1
	}
	if s.load_status != .Ok {
		return {}, Doc_Facts{status = s.load_status}
	}
	s.doc_live = true
	return Doc{data = rawptr(uintptr(1)), cg = rawptr(uintptr(1))},
		Doc_Facts{status = .Ok, page_count = s.pages, major = 1, minor = 7}
}

@(private = "file")
o_geometry :: proc(ctx: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
	(^O_Script)(ctx).forbidden += 1
	return {}, {}, 0, false
}

@(private = "file")
o_text :: proc(ctx: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
	(^O_Script)(ctx).forbidden += 1
	return Page_Units{status = .Missing}
}

// Behaves like the library: the result owns its rows through `a`.
@(private = "file")
o_outline :: proc(ctx: rawptr, doc: Doc, a: mem.Allocator) -> Outline_Result {
	s := (^O_Script)(ctx)
	s.outlines += 1
	o_log(s, "outline")
	if !s.doc_live {
		s.outline_without_doc = true
	}
	res := Outline_Result{status = s.status, allocator = a}
	if !s.has_rows || len(s.rows) == 0 {
		return res
	}
	items, err := make([]pdf.Outline_Item, len(s.rows), a)
	if err != nil {
		return Outline_Result{status = .No_Memory, allocator = a}
	}
	for r, k in s.rows {
		title, terr := strings.clone(r.title, a)
		if terr != nil {
			for j in 0 ..< k {
				delete(items[j].title, a)
			}
			delete(items, a)
			return Outline_Result{status = .No_Memory, allocator = a}
		}
		items[k] = pdf.Outline_Item{title = title, depth = r.depth, has_page = r.has_page, page = r.page}
	}
	res.items = items
	return res
}

@(private = "file")
o_close :: proc(ctx: rawptr, doc: ^Doc) {
	s := (^O_Script)(ctx)
	o_log(s, "close")
	s.closes += 1
	s.doc_live = false
	doc^ = {}
}

@(private = "file")
o_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	s := (^O_Script)(ctx)
	if stream == .Out {
		o_log(s, "write_out")
		s.writes_out += 1
		s.doc_live_at_write ||= s.doc_live
		if s.out_fail {
			return false
		}
		append(&s.out, ..transmute([]u8)data)
	} else {
		append(&s.err, ..transmute([]u8)data)
	}
	return true
}

@(private = "file")
o_fixture :: proc(rows: []O_Row = nil) -> O_Script {
	s := O_Script {
		snap_status = .Ok,
		load_status = .Ok,
		pages       = 4,
		rows        = rows,
		has_rows    = true,
		status      = .Ok,
	}
	s.out = make([dynamic]u8, context.allocator)
	s.err = make([dynamic]u8, context.allocator)
	return s
}

@(private = "file")
o_destroy :: proc(s: ^O_Script) {
	delete(s.out)
	delete(s.err)
}

@(private = "file")
o_run :: proc(s: ^O_Script, tail: []string, a: mem.Allocator) -> int {
	host := Host {
		ctx      = s,
		snapshot = o_snapshot,
		load     = o_load,
		geometry = o_geometry,
		text     = o_text,
		outline  = o_outline,
		close    = o_close,
		write    = o_write,
	}
	return execute(tail, host, a)
}

@(private = "file")
O_Harness :: struct {
	track: mem.Tracking_Allocator,
}

@(private = "file")
o_harness_init :: proc(h: ^O_Harness) -> mem.Allocator {
	mem.tracking_allocator_init(&h.track, context.allocator)
	return mem.tracking_allocator(&h.track)
}

@(private = "file")
o_harness_clean :: proc(t: ^testing.T, h: ^O_Harness, loc := #caller_location) {
	testing.expect_value(t, len(h.track.allocation_map), 0, loc)
	testing.expect_value(t, len(h.track.bad_free_array), 0, loc)
	mem.tracking_allocator_destroy(&h.track)
}

// Fails exactly the fail_at-th allocation, resize included. Zero never fails.
@(private = "file")
O_Failing :: struct {
	inner:   mem.Allocator,
	fail_at: int,
	count:   int,
	failed:  bool,
}

@(private = "file")
o_failing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^O_Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {
			f.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
GOLDEN_ROWS := [5]O_Row {
	{"概要 日本語", 0, true, 1},
	{`Q"q" B\S`, 1, true, 4},
	{"tab\there\x01\u2028", 1, false, 0},
	{"dup", 0, true, 2},
	{"dup", 15, false, 0},
}

@(private = "file")
GOLDEN_JSON :: `{"schema":"noko.pdf.outline/1","pageCount":4,"items":[` +
	`{"title":"概要 日本語","level":0,"page":1},` +
	`{"title":"Q\"q\" B\\S","level":1,"page":4},` +
	`{"title":"tab\there\u0001\u2028","level":1,"page":null},` +
	`{"title":"dup","level":0,"page":2},` +
	`{"title":"dup","level":15,"page":null}]}` + "\n"

// --- decide and machine -------------------------------------------------------------

@(test)
test_outline_decide :: proc(t: ^testing.T) {
	d := dec_for_outline({"outline", "f.pdf"})
	testing.expect_value(t, d.kind, Decision_Kind.Run)
	testing.expect_value(t, d.request.command, Command.Outline)
	testing.expect_value(t, d.request.path, "f.pdf")
	testing.expect(t, d.request.selection.all)
	testing.expect_value(t, d.request.selection.count, u8(0))

	d = dec_for_outline({"outline", "--", "-odd.pdf"})
	testing.expect_value(t, d.kind, Decision_Kind.Run)
	testing.expect_value(t, d.request.path, "-odd.pdf")

	d = dec_for_outline({"outline", "--help"})
	testing.expect_value(t, d.kind, Decision_Kind.Help)

	refused := [][]string {
		{"outline"},
		{"outline", "a", "b"},
		{"outline", "--pages", "1", "f"},
		{"outline", "--max-text-bytes", "5", "f"},
		{"outline", "--password", "x", "f"},
		{"outline", "--password-file", "x", "f"},
		{"outline", "--password-stdin", "f"},
		{"outline", "--output", "x", "f"},
		{"outline", "--repair", "f"},
		{"outline", "--remote=prod", "f"},
		{"outline", "-"},
		{"outline", "https://example.invalid/a.pdf"},
		{"outline", ""},
	}
	for tail in refused {
		d = dec_for_outline(tail)
		testing.expect_value(t, d.kind, Decision_Kind.Usage)
		testing.expect(t, usage_stop(d.stop))
	}
	d = dec_for_outline({"outline", "-"})
	testing.expect_value(t, d.stop, Stop.File_Stdin)
}

@(private = "file")
dec_for_outline :: proc(tail: []string) -> Decision {
	items: [PDF_ITEMS]cliargs.Item
	return decide(tail, items[:])
}

@(test)
test_outline_machine_guard :: proc(t: ^testing.T) {
	ok := Request{command = .Outline, path = "f", selection = Selection{all = true}, max_text_bytes = DEFAULT_TEXT_BYTES}
	m := machine_init()
	testing.expect(t, machine_decide(&m, Decision{kind = .Run, command = .Outline, request = ok}))
	testing.expect_value(t, m.phase, Phase.Need_Input)

	// A forged selection cannot reach the native call.
	for forged in ([]Selection{{all = false, count = 1}, {all = true, count = 1}, {all = false}}) {
		r := ok
		r.selection = forged
		m = machine_init()
		testing.expect(t, machine_decide(&m, Decision{kind = .Run, command = .Outline, request = r}))
		testing.expect_value(t, m.phase, Phase.Report)
		testing.expect_value(t, m.stop, Stop.Internal)
	}

	m = machine_init()
	_ = machine_decide(&m, Decision{kind = .Run, command = .Outline, request = ok})
	_ = machine_snapshot(&m, .Ok, 2000, true)
	_ = machine_loaded(&m, .Ok, 7)
	testing.expect_value(t, m.phase, Phase.Ready)
	testing.expect_value(t, m.page_count, u32(7))
	testing.expect_value(t, m.selected, u32(0))
	// Only Ok publishes; a limit stop publishes nothing and exits 5.
	_ = machine_rendered(&m, .Outline_Limit)
	testing.expect_value(t, m.stop, Stop.Outline_Limit)
	testing.expect_value(t, m.stdout, Stdout_Kind.None)
	testing.expect_value(t, exit_code(m.stop), 5)
}

@(test)
test_outline_status_mapping_is_total :: proc(t: ^testing.T) {
	testing.expect_value(t, outline_render_status(.Ok), Render_Status.Ok)
	testing.expect_value(t, outline_render_status(.Invalid), Render_Status.Native_Failed)
	testing.expect_value(t, outline_render_status(.Overflow), Render_Status.Native_Failed)
	testing.expect_value(t, outline_render_status(.No_Memory), Render_Status.No_Memory)
	testing.expect_value(t, outline_render_status(.Entry_Limit), Render_Status.Outline_Limit)
	testing.expect_value(t, outline_render_status(.Byte_Limit), Render_Status.Outline_Limit)
	testing.expect_value(t, outline_render_status(.Work_Limit), Render_Status.Outline_Limit)
}

// --- execute ------------------------------------------------------------------------

@(test)
test_outline_golden :: proc(t: ^testing.T) {
	h: O_Harness
	a := o_harness_init(&h)
	s := o_fixture(GOLDEN_ROWS[:])
	defer o_destroy(&s)
	code := o_run(&s, {"outline", "f.pdf"}, a)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, string(s.out[:]), GOLDEN_JSON)
	testing.expect_value(t, len(s.err), 0)
	testing.expect_value(t, s.snapshots, 1)
	testing.expect_value(t, s.loads, 1)
	testing.expect_value(t, s.outlines, 1)
	testing.expect_value(t, s.closes, 1)
	testing.expect_value(t, s.forbidden, 0)
	testing.expect(t, !s.outline_without_doc)
	testing.expect(t, !s.doc_live_at_write)
	testing.expect_value(t, s.n_events, 5)
	want := [5]string{"snapshot", "load", "outline", "close", "write_out"}
	for k in 0 ..< 5 {
		testing.expect_value(t, s.events[k], want[k])
	}
	o_harness_clean(t, &h)

	// A second run gives the same bytes.
	a = o_harness_init(&h)
	s2 := o_fixture(GOLDEN_ROWS[:])
	defer o_destroy(&s2)
	testing.expect_value(t, o_run(&s2, {"outline", "f.pdf"}, a), 0)
	testing.expect_value(t, string(s2.out[:]), string(s.out[:]))
	o_harness_clean(t, &h)
}

@(test)
test_outline_empty_is_ok :: proc(t: ^testing.T) {
	for has_rows in ([]bool{false, true}) {
		h: O_Harness
		a := o_harness_init(&h)
		s := o_fixture(nil)
		s.has_rows = has_rows
		defer o_destroy(&s)
		testing.expect_value(t, o_run(&s, {"outline", "f.pdf"}, a), 0)
		testing.expect_value(t, string(s.out[:]), `{"schema":"noko.pdf.outline/1","pageCount":4,"items":[]}` + "\n")
		o_harness_clean(t, &h)
	}
}

@(test)
test_outline_depth_and_page_bounds_survive :: proc(t: ^testing.T) {
	h: O_Harness
	a := o_harness_init(&h)
	rows := []O_Row{{"top", 0, true, 100000}, {"deep", 15, true, 1}}
	s := o_fixture(rows)
	s.pages = 100000
	defer o_destroy(&s)
	testing.expect_value(t, o_run(&s, {"outline", "f.pdf"}, a), 0)
	testing.expect_value(
		t,
		string(s.out[:]),
		`{"schema":"noko.pdf.outline/1","pageCount":100000,"items":[` +
		`{"title":"top","level":0,"page":100000},{"title":"deep","level":15,"page":1}]}` + "\n",
	)
	o_harness_clean(t, &h)
}

@(test)
test_outline_library_statuses :: proc(t: ^testing.T) {
	Case :: struct {
		status: Outline_Status,
		code:   int,
		text:   string,
	}
	cases := [?]Case {
		{.Invalid, 1, "noko: error: the system PDF library failed\n"},
		{.Overflow, 1, "noko: error: the system PDF library failed\n"},
		{.No_Memory, 1, "noko: error: out of memory\n"},
		{.Entry_Limit, 5, "noko: error: the outline is larger than the fixed outline limits\n"},
		{.Byte_Limit, 5, "noko: error: the outline is larger than the fixed outline limits\n"},
		{.Work_Limit, 5, "noko: error: the outline is larger than the fixed outline limits\n"},
	}
	for c in cases {
		// Even rows delivered with a refusing status are never published, and are freed.
		h: O_Harness
		a := o_harness_init(&h)
		s := o_fixture(GOLDEN_ROWS[:])
		s.status = c.status
		defer o_destroy(&s)
		testing.expect_value(t, o_run(&s, {"outline", "secret-name.pdf"}, a), c.code)
		testing.expect_value(t, len(s.out), 0)
		testing.expect_value(t, s.writes_out, 0)
		testing.expect_value(t, string(s.err[:]), c.text)
		testing.expect_value(t, s.outlines, 1)
		testing.expect_value(t, s.closes, 1)
		testing.expect_value(t, s.forbidden, 0)
		o_harness_clean(t, &h)
	}
}

@(test)
test_outline_refusals_never_reach_the_library :: proc(t: ^testing.T) {
	Case :: struct {
		snap:  Snapshot_Status,
		load:  Load_Status,
		pages: u64,
		code:  int,
		loads: int,
		closes: int,
	}
	cases := [?]Case {
		{.Open_Failed, .Ok, 4, 7, 0, 0},
		{.Not_Regular, .Ok, 4, 3, 0, 0},
		{.Empty, .Ok, 4, 4, 0, 0},
		{.Too_Large, .Ok, 4, 5, 0, 0},
		{.Read_Failed, .Ok, 4, 7, 0, 0},
		{.Changed, .Ok, 4, 7, 0, 0},
		{.No_Memory, .Ok, 4, 1, 0, 0},
		{.Ok, .Invalid, 4, 4, 1, 0},
		{.Ok, .Encrypted, 4, 6, 1, 0},
		{.Ok, .No_Memory, 4, 1, 1, 0},
		{.Ok, .Ok, 0, 4, 1, 1},
		{.Ok, .Ok, 100001, 5, 1, 1},
	}
	for c in cases {
		h: O_Harness
		a := o_harness_init(&h)
		s := o_fixture(GOLDEN_ROWS[:])
		s.snap_status = c.snap
		s.load_status = c.load
		s.pages = c.pages
		defer o_destroy(&s)
		testing.expect_value(t, o_run(&s, {"outline", "secret-name.pdf"}, a), c.code)
		testing.expect_value(t, s.outlines, 0)
		testing.expect_value(t, s.loads, c.loads)
		testing.expect_value(t, s.closes, c.closes)
		testing.expect_value(t, s.forbidden, 0)
		testing.expect_value(t, len(s.out), 0)
		testing.expect(t, !strings.contains(string(s.err[:]), "secret"))
		o_harness_clean(t, &h)
	}
}

@(test)
test_outline_page_count_edges :: proc(t: ^testing.T) {
	for pages in ([]u64{1, 10001, 100000}) {
		h: O_Harness
		a := o_harness_init(&h)
		s := o_fixture([]O_Row{{"x", 0, true, u32(pages)}})
		s.pages = pages
		defer o_destroy(&s)
		testing.expect_value(t, o_run(&s, {"outline", "f.pdf"}, a), 0)
		testing.expect(t, strings.contains(string(s.out[:]), `"page":`))
		testing.expect_value(t, s.outlines, 1)
		o_harness_clean(t, &h)
	}
}

@(test)
test_outline_rejects_inconsistent_rows :: proc(t: ^testing.T) {
	bad := [?]O_Row {
		{"x", 0, true, 0}, // resolved page zero
		{"x", 0, true, 5}, // beyond pageCount 4
		{"x", 0, false, 1}, // page without has_page
		{"x", 16, false, 0}, // level above 15
		{"x", 65535, true, 1},
		{"", 0, true, 1}, // empty title
		{"\xff", 0, true, 1}, // invalid UTF-8
		{"a\xc0\xaf", 0, true, 1}, // overlong
		{"\xed\xa0\x80", 0, true, 1}, // surrogate
		{"\xe2\x82", 0, true, 1}, // truncated
	}
	for r in bad {
		h: O_Harness
		a := o_harness_init(&h)
		rows := []O_Row{{"first", 0, true, 1}, r}
		s := o_fixture(rows)
		defer o_destroy(&s)
		testing.expect_value(t, o_run(&s, {"outline", "secret-name.pdf"}, a), 1)
		testing.expect_value(t, len(s.out), 0)
		testing.expect_value(t, s.writes_out, 0)
		testing.expect_value(t, string(s.err[:]), "noko: error: the system PDF library failed\n")
		testing.expect_value(t, s.closes, 1)
		o_harness_clean(t, &h)
	}
}

@(test)
test_outline_row_and_byte_budgets :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Exactly 20000 rows pass; one more is an inconsistent result.
	for n in ([]int{MAX_OUTLINE_ROWS, MAX_OUTLINE_ROWS + 1}) {
		h: O_Harness
		a := o_harness_init(&h)
		rows := make([]O_Row, n, context.temp_allocator)
		for k in 0 ..< n {
			rows[k] = O_Row{"a", u16(k % 16), false, 0}
		}
		s := o_fixture(rows)
		defer o_destroy(&s)
		code := o_run(&s, {"outline", "f.pdf"}, a)
		if n == MAX_OUTLINE_ROWS {
			testing.expect_value(t, code, 0)
			testing.expect(t, strings.has_suffix(string(s.out[:]), `"page":null}]}` + "\n"))
		} else {
			testing.expect_value(t, code, 1)
			testing.expect_value(t, len(s.out), 0)
		}
		o_harness_clean(t, &h)
	}
	// Exactly 16 MiB of title bytes pass (one row, and split over two rows); one more byte fails.
	big, _ := strings.repeat("a", MAX_OUTLINE_TITLES, context.temp_allocator)
	for bytes_over in ([]int{0, 1}) {
		h: O_Harness
		a := o_harness_init(&h)
		first := big[:MAX_OUTLINE_TITLES - 1]
		second := "b" if bytes_over == 0 else "bb"
		s := o_fixture([]O_Row{{first, 0, false, 0}, {second, 1, false, 0}})
		defer o_destroy(&s)
		code := o_run(&s, {"outline", "f.pdf"}, a)
		if bytes_over == 0 {
			testing.expect_value(t, code, 0)
			testing.expect(t, len(s.out) > MAX_OUTLINE_TITLES)
		} else {
			testing.expect_value(t, code, 1)
			testing.expect_value(t, len(s.out), 0)
		}
		o_harness_clean(t, &h)
	}
}

@(test)
test_outline_writer_bound_holds_for_worst_escapes :: proc(t: ^testing.T) {
	h: O_Harness
	a := o_harness_init(&h)
	worst := "\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f"
	rows := []O_Row{{worst, 15, true, 100000}, {worst, 15, true, 100000}, {worst, 15, true, 100000}}
	items := make([]pdf.Outline_Item, len(rows), a)
	for r, k in rows {
		items[k] = pdf.Outline_Item{title = r.title, depth = r.depth, has_page = r.has_page, page = r.page}
	}
	bytes, ok := outline_validate(items, 100000)
	testing.expect(t, ok)
	testing.expect_value(t, bytes, u64(30))
	limit := outline_output_limit(len(items), bytes)
	w: Writer
	testing.expect(t, writer_init(&w, limit, a))
	testing.expect_value(t, render_outline(&w, 100000, items), Render_Status.Ok)
	testing.expect(t, len(w.buf) <= limit)
	// Six bytes per DEL, three rows of ten.
	testing.expect(t, strings.count(string(w.buf[:]), `\u007f`) == 30)
	writer_destroy(&w)

	// A bound that is too small is an internal failure, never a truncated line.
	w = Writer{}
	testing.expect(t, writer_init(&w, 20, a))
	testing.expect_value(t, render_outline(&w, 100000, items), Render_Status.Native_Failed)
	writer_destroy(&w)
	delete(items, a)
	o_harness_clean(t, &h)
}

@(test)
test_outline_failed_write :: proc(t: ^testing.T) {
	h: O_Harness
	a := o_harness_init(&h)
	s := o_fixture(GOLDEN_ROWS[:])
	s.out_fail = true
	defer o_destroy(&s)
	testing.expect_value(t, o_run(&s, {"outline", "secret-name.pdf"}, a), 1)
	testing.expect_value(t, s.writes_out, 1) // attempted once, never republished
	testing.expect_value(t, len(s.out), 0)
	testing.expect_value(t, string(s.err[:]), "noko: error: writing the result failed\n")
	o_harness_clean(t, &h)
}

@(test)
test_outline_allocation_failure_at_every_step :: proc(t: ^testing.T) {
	step := 1
	for ; step < 200; step += 1 {
		h: O_Harness
		inner := o_harness_init(&h)
		f := O_Failing{inner = inner, fail_at = step}
		a := mem.Allocator{procedure = o_failing_proc, data = &f}
		s := o_fixture(GOLDEN_ROWS[:])
		code := o_run(&s, {"outline", "secret-name.pdf"}, a)
		if f.failed {
			testing.expect_value(t, code, 1)
			testing.expect_value(t, len(s.out), 0)
			testing.expect_value(t, s.writes_out, 0)
			testing.expect(t, !strings.contains(string(s.err[:]), "secret"))
			testing.expect_value(t, s.forbidden, 0)
			testing.expect_value(t, s.closes, s.loads) // every loaded document closed once
		} else {
			testing.expect_value(t, code, 0)
			testing.expect_value(t, string(s.out[:]), GOLDEN_JSON)
		}
		o_destroy(&s)
		o_harness_clean(t, &h)
		if !f.failed {
			break
		}
	}
	testing.expect(t, step > 3 && step < 200) // several allocations existed and the sweep ended
}

@(test)
test_outline_usage_and_help_do_no_io :: proc(t: ^testing.T) {
	for tail in ([][]string{
		{"outline"},
		{"outline", "a", "b"},
		{"outline", "--pages", "1", "secret-name.pdf"},
		{"outline", "--password", "x", "secret-name.pdf"},
		{"outline", "-"},
	}) {
		h: O_Harness
		a := o_harness_init(&h)
		s := o_fixture(GOLDEN_ROWS[:])
		defer o_destroy(&s)
		testing.expect_value(t, o_run(&s, tail, a), 2)
		testing.expect_value(t, s.snapshots, 0)
		testing.expect_value(t, s.loads, 0)
		testing.expect_value(t, len(s.out), 0)
		testing.expect(t, !strings.contains(string(s.err[:]), "secret"))
		o_harness_clean(t, &h)
	}
	for tail in ([][]string{{"outline", "--help"}, {"outline", "-h"}, {"--help"}}) {
		h: O_Harness
		a := o_harness_init(&h)
		s := o_fixture(GOLDEN_ROWS[:])
		defer o_destroy(&s)
		testing.expect_value(t, o_run(&s, tail, a), 0)
		testing.expect_value(t, string(s.out[:]), HELP_TEXT)
		testing.expect_value(t, s.snapshots, 0)
		testing.expect_value(t, s.outlines, 0)
		o_harness_clean(t, &h)
	}
	testing.expect(t, strings.contains(HELP_TEXT, "noko pdf outline FILE"))
}
