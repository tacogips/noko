package main

// ITF replay runner for odin/pdfcli/outline.qnt.
//
// Trace text is untrusted. Every name is decoded to an enum or an index into a
// static table, every integer is range-checked, and nothing from a trace is
// printed or reaches production as text.
//
// Applying a step runs the production `pdfcli.execute` on a scripted Host
// built from the decoded inputs alone (snapshot status, load status, page
// count, outline status and rows, write result) and observes only what the
// process shows: the exit code, the Host call counts and the bytes written to
// stdout, which are decoded as JSON into rows. No expected field is read
// before the comparison. The initial state is read from `machine_init`.
//
// A build with -define:OUTLINE_SEED_DEFECT=true makes the scripted library
// hand production every resolved page minus one. The replay must then reject
// the fixed first-page trace; verify:pdf-outline requires it.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import pdf "../../../vendor/odin-pdf"
import pdfcli ".."

SEED_DEFECT :: #config(OUTLINE_SEED_DEFECT, false)

STATE_VARS := [?]string{"inp", "phase", "exitCode", "loads", "outlines", "closes", "writes", "published", "rows"}
INP_FIELDS := [?]string{"op", "snap", "load", "pages", "ost", "rows", "writeOk"}
ROW_FIELDS := [?]string{"title", "level", "hasPage", "page"}

MAX_ROWS_IN :: 8
MAX_NUMBER_IN :: 999_999

// The replay's own title table. Index 0 is empty and index 5 is invalid UTF-8.
TITLES := [6]string{"", "概要", "a\"b\\c\n", "dup", "日本語", "\xff"}

Op :: enum u8 {
	Init,
	Run,
}

Row_Obs :: struct {
	title:    int, // index into TITLES, or -1 when the decoded text matches none
	level:    int,
	has_page: bool,
	page:     int,
}

Action :: struct {
	op:       Op,
	snap:     pdfcli.Snapshot_Status,
	load:     pdfcli.Load_Status,
	pages:    i64,
	ost:      pdfcli.Outline_Status,
	rows:     [MAX_ROWS_IN]Row_Obs,
	n_rows:   int,
	write_ok: bool,
}

Expected :: struct {
	phase:                                               string,
	exit_code, loads, outlines, closes, writes:          i64,
	published:                                           bool,
	rows:                                                [MAX_ROWS_IN]Row_Obs,
	n_rows:                                              int,
}

State :: struct {
	phase:      string,
	exit_code:  i64,
	loads:      i64,
	outlines:   i64,
	closes:     i64,
	writes:     i64,
	forbidden:  i64,
	published:  bool,
	decoded:    bool, // the line was valid JSON of the documented shape, or there was none
	rows:       [MAX_ROWS_IN]Row_Obs,
	n_rows:     int,
}

// --- decoding -----------------------------------------------------------------------

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

get_small :: proc(r: q.Record, name: string, hi: int) -> (v: int, err: q.Decode_Error) {
	n := get_int(r, name) or_return
	if n < 0 || n > i64(hi) {
		return 0, fault("number out of range")
	}
	return int(n), nil
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil {
		return nil, q.in_field(e, name)
	}
	return rec, nil
}

enum_of :: proc($E: typeid, s: string, detail: string) -> (E, q.Decode_Error) {
	v, ok := reflect.enum_from_name(E, s)
	if !ok {
		return {}, fault(detail)
	}
	return v, nil
}

decode_rows :: proc(r: q.Record, out: ^[MAX_ROWS_IN]Row_Obs, n: ^int) -> q.Decode_Error {
	list, e := q.expect_list(q.field_value(r, "rows"))
	if e != nil {
		return q.in_field(e, "rows")
	}
	if len(list) > MAX_ROWS_IN {
		return fault("too many rows")
	}
	for v, k in list {
		rec, re := q.expect_record(v)
		if re != nil {
			return q.in_index(re, k)
		}
		q.require_exact_fields(rec, ROW_FIELDS[:]) or_return
		out[k].title = get_small(rec, "title", len(TITLES) - 1) or_return
		out[k].level = get_small(rec, "level", 99) or_return
		out[k].has_page = get_bool(rec, "hasPage") or_return
		out[k].page = get_small(rec, "page", MAX_NUMBER_IN) or_return
	}
	n^ = len(list)
	return nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	switch get_str(inp, "op") or_return {
	case "init":
		act.op = .Init
	case "run":
		act.op = .Run
	case:
		return act, fault("unknown operation")
	}
	act.snap = enum_of(pdfcli.Snapshot_Status, get_str(inp, "snap") or_return, "unknown snapshot status") or_return
	act.load = enum_of(pdfcli.Load_Status, get_str(inp, "load") or_return, "unknown load status") or_return
	act.ost = enum_of(pdfcli.Outline_Status, get_str(inp, "ost") or_return, "unknown outline status") or_return
	act.pages = get_int(inp, "pages") or_return
	if act.pages < 0 || act.pages > MAX_NUMBER_IN {
		return act, fault("page count out of range")
	}
	act.write_ok = get_bool(inp, "writeOk") or_return
	decode_rows(inp, &act.rows, &act.n_rows) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.phase = get_str(row, "phase") or_return
	if e.phase != "Start" && e.phase != "Done" {
		return e, fault("unknown expected phase")
	}
	e.exit_code = get_int(row, "exitCode") or_return
	e.loads = get_int(row, "loads") or_return
	e.outlines = get_int(row, "outlines") or_return
	e.closes = get_int(row, "closes") or_return
	e.writes = get_int(row, "writes") or_return
	e.published = get_bool(row, "published") or_return
	if e.exit_code < -1 || e.exit_code > 255 || e.loads < 0 || e.outlines < 0 || e.closes < 0 || e.writes < 0 {
		return e, fault("expected number out of range")
	}
	decode_rows(row, &e.rows, &e.n_rows) or_return
	return
}

// --- the scripted host ----------------------------------------------------------------

Script :: struct {
	act:    Action,
	st:     ^State,
	out:    [dynamic]u8,
	doc_up: bool,
}

h_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> pdfcli.Snapshot {
	s := (^Script)(ctx)
	if s.act.snap != .Ok {
		return pdfcli.Snapshot{status = s.act.snap}
	}
	buf, err := make([]u8, 2001, a)
	if err != nil {
		return pdfcli.Snapshot{status = .No_Memory}
	}
	copy(buf, "%PDF-1.7\n")
	return pdfcli.Snapshot{status = .Ok, bytes = buf[:2000], backing = buf}
}

h_load :: proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (pdfcli.Doc, pdfcli.Doc_Facts) {
	s := (^Script)(ctx)
	s.st.loads += 1
	if want_text {
		s.st.forbidden += 1
	}
	if s.act.load != .Ok {
		return {}, pdfcli.Doc_Facts{status = s.act.load}
	}
	s.doc_up = true
	return pdfcli.Doc{data = rawptr(uintptr(1)), cg = rawptr(uintptr(1))},
		pdfcli.Doc_Facts{status = .Ok, page_count = u64(s.act.pages), major = 1, minor = 7}
}

h_geometry :: proc(ctx: rawptr, doc: pdfcli.Doc, page: u32) -> (crop, media: pdfcli.Rect, angle: i32, ok: bool) {
	(^Script)(ctx).st.forbidden += 1
	return {}, {}, 0, false
}

h_text :: proc(ctx: rawptr, doc: pdfcli.Doc, page: u32, max_units: u64, a: mem.Allocator) -> pdfcli.Page_Units {
	(^Script)(ctx).st.forbidden += 1
	return pdfcli.Page_Units{status = .Missing}
}

h_outline :: proc(ctx: rawptr, doc: pdfcli.Doc, a: mem.Allocator) -> pdfcli.Outline_Result {
	s := (^Script)(ctx)
	s.st.outlines += 1
	res := pdfcli.Outline_Result{status = s.act.ost, allocator = a}
	if s.act.n_rows == 0 {
		return res
	}
	items, err := make([]pdf.Outline_Item, s.act.n_rows, a)
	if err != nil {
		return pdfcli.Outline_Result{status = .No_Memory, allocator = a}
	}
	for k in 0 ..< s.act.n_rows {
		r := s.act.rows[k]
		page := u32(r.page)
		when SEED_DEFECT {
			if r.has_page && page > 0 {
				page -= 1
			}
		}
		title, terr := strings.clone(TITLES[r.title], a)
		if terr != nil {
			for j in 0 ..< k {
				delete(items[j].title, a)
			}
			delete(items, a)
			return pdfcli.Outline_Result{status = .No_Memory, allocator = a}
		}
		items[k] = pdf.Outline_Item{title = title, depth = u16(r.level), has_page = r.has_page, page = page}
	}
	res.items = items
	return res
}

h_close :: proc(ctx: rawptr, doc: ^pdfcli.Doc) {
	s := (^Script)(ctx)
	s.st.closes += 1
	s.doc_up = false
	doc^ = {}
}

h_write :: proc(ctx: rawptr, stream: pdfcli.Stream, data: string) -> bool {
	s := (^Script)(ctx)
	if stream != .Out {
		return true
	}
	s.st.writes += 1
	if !s.act.write_ok {
		return false
	}
	append(&s.out, ..transmute([]u8)data)
	return true
}

// --- observing the line ---------------------------------------------------------------

title_index :: proc(text: string) -> int {
	for k in 1 ..< len(TITLES) {
		if TITLES[k] == text && k != 5 {
			return k
		}
	}
	return -1
}

// Decodes the published line with an independent JSON parser. Fills the rows and
// reports whether schema, pageCount and every row had the documented shape.
observe_line :: proc(s: ^State, line: []u8, pages: i64) -> bool {
	if len(line) == 0 || line[len(line) - 1] != '\n' {
		return false
	}
	value, err := json.parse(line[:len(line) - 1], json.DEFAULT_SPECIFICATION, true)
	if err != .None {
		return false
	}
	defer json.destroy_value(value)
	obj, is_obj := value.(json.Object)
	if !is_obj || len(obj) != 3 {
		return false
	}
	schema, has_schema := obj["schema"].(json.String)
	count, has_count := obj["pageCount"].(json.Integer)
	items, has_items := obj["items"].(json.Array)
	if !has_schema || !has_count || !has_items || schema != "noko.pdf.outline/1" || i64(count) != pages {
		return false
	}
	if len(items) > MAX_ROWS_IN {
		return false
	}
	for it, k in items {
		row, is_row := it.(json.Object)
		if !is_row || len(row) != 3 {
			return false
		}
		title, has_title := row["title"].(json.String)
		level, has_level := row["level"].(json.Integer)
		if !has_title || !has_level {
			return false
		}
		s.rows[k].title = title_index(string(title))
		s.rows[k].level = int(level)
		switch page in row["page"] {
		case json.Integer:
			s.rows[k].has_page = true
			s.rows[k].page = int(page)
		case json.Null:
			s.rows[k].has_page = false
			s.rows[k].page = 0
		case nil, json.Float, json.Boolean, json.String, json.Array, json.Object:
			return false
		}
	}
	s.n_rows = len(items)
	return true
}

// --- applying operations ----------------------------------------------------------------

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{}
	m := pdfcli.machine_init()
	s.phase = fmt.tprintf("%v", m.phase)
	s.exit_code = -1
	if code, done := pdfcli.machine_exit(&m); done {
		s.exit_code = i64(code)
	}
	s.decoded = true
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Run {
		return false
	}
	s^ = State{}
	script := Script{act = a, st = s}
	script.out = make([dynamic]u8, context.allocator)
	defer delete(script.out)
	host := pdfcli.Host {
		ctx      = &script,
		snapshot = h_snapshot,
		load     = h_load,
		geometry = h_geometry,
		text     = h_text,
		outline  = h_outline,
		close    = h_close,
		write    = h_write,
	}
	s.exit_code = i64(pdfcli.execute({"outline", "f.pdf"}, host, context.allocator))
	s.phase = "Done"
	s.published = len(script.out) > 0
	s.decoded = true
	if s.published {
		s.decoded = observe_line(s, script.out[:], a.pages)
	}
	return true
}

// --- comparison -------------------------------------------------------------------------

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "phase", e.phase, s.phase)
	ok = q.check_field(diffs, "exitCode", e.exit_code, s.exit_code) && ok
	ok = q.check_field(diffs, "loads", e.loads, s.loads) && ok
	ok = q.check_field(diffs, "outlines", e.outlines, s.outlines) && ok
	ok = q.check_field(diffs, "closes", e.closes, s.closes) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "forbidden", i64(0), s.forbidden) && ok
	ok = q.check_field(diffs, "decoded", true, s.decoded) && ok
	ok = q.check_field(diffs, "rowCount", i64(e.n_rows), i64(s.n_rows)) && ok
	if e.n_rows == s.n_rows {
		for k in 0 ..< e.n_rows {
			ok = q.check_field(diffs, "rowTitle", i64(e.rows[k].title), i64(s.rows[k].title)) && ok
			ok = q.check_field(diffs, "rowLevel", i64(e.rows[k].level), i64(s.rows[k].level)) && ok
			ok = q.check_field(diffs, "rowHasPage", e.rows[k].has_page, s.rows[k].has_page) && ok
			ok = q.check_field(diffs, "rowPage", i64(e.rows[k].page), i64(s.rows[k].page)) && ok
		}
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return "init" if a.op == .Init else "run"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "pdfoutline",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
