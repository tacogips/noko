package main

// ITF replay runner for odin/pdfcli/pdfcli.qnt (design.md section 15).
//
// Trace text is untrusted data. Every name is decoded to an enum or to an
// index into a static table, every integer is range-checked, and an unknown
// name is a decode fault with a fixed message. Nothing from a trace is printed
// or retained, and nothing from a trace reaches production code as text.
//
// Applying an action uses production code only: the replay builds a real argv
// from the decoded facts out of its own static strings, calls pdfcli.decide on
// it and pdfcli.machine_decide with the result, or runs the matching machine
// procedure on the decoded inputs. The inputs are decoded before, and
// independently of, the expected state. Actual observables are read only from
// the Machine, the last Decision and production procedures (machine_exit,
// selected_page). No expected field is ever written into `State`, and no
// expected value selects an actual one. It never opens a PDF and calls no host
// procedure.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import pdfcli ".."
import cliargs "../../cliargs"

STATE_VARS := [?]string {
	"inp", "phase", "stop", "exitCode", "stdout", "command", "opens", "loads", "publications",
	"faults", "pageCount", "selected", "selFirst", "selSum", "code", "dcode", "reqOk",
	"maxTextBytes", "hist",
}
INP_FIELDS := [?]string{"op", "cmd", "status", "bytes", "header", "pages", "ok"}
CMD_FIELDS := [?]string{"route", "fault", "help", "file", "hasPages", "spec", "specForm", "maxText"}
ITEM_FIELDS := [?]string{"lo", "hi"}

MAX_SPEC_ITEMS_IN :: 33
MAX_NUMBER_IN :: 999_999

// The replay's own static argument strings.
FILE_OK :: "/tmp/a.pdf"
FILE_B :: "/tmp/b.pdf"
FILE_MARKER :: "/tmp/SYNTHETIC-CLI-MARKER.pdf"
FILE_URL :: "https://example.invalid/a.pdf"
FILE_AFTER :: "-odd.pdf"

Op :: enum u8 {
	Init,
	Reset,
	Check,
	Decide,
	Snapshot,
	Loaded,
	Rendered,
	Written,
}

Route :: enum u8 {
	info,
	pages,
	text,
	top,
	other,
}

Fault :: enum u8 {
	None,
	unknown,
	output,
	duplicate,
	remote,
	allRemotes,
	missingValue,
	flagLike,
	helpValue,
	stray,
	pagesOnInfo,
}

File_Fact :: enum u8 {
	ok,
	missing,
	two,
	empty,
	dash,
	long,
	url,
	marker,
	afterTerm,
}

Spec_Form :: enum u8 {
	ok,
	leadingZero,
	empty,
	trailingComma,
	space,
	sevenDigits,
}

Item_In :: struct {
	lo, hi: int,
}

Cmd_In :: struct {
	route:     Route,
	fault:     Fault,
	help:      bool,
	file:      File_Fact,
	has_pages: bool,
	spec:      [MAX_SPEC_ITEMS_IN]Item_In,
	spec_n:    int,
	spec_form: Spec_Form,
	max_text:  int,
}

// Decoded from `inp` only. `status` is decoded per operation.
Action :: struct {
	op:       Op,
	cmd:      Cmd_In,
	snapshot: pdfcli.Snapshot_Status,
	load:     pdfcli.Load_Status,
	render:   pdfcli.Render_Status,
	bytes:    i64,
	header:   bool,
	pages:    i64,
	ok:       bool,
}

Expected :: struct {
	phase, stop, stdout, command, code:                      string,
	exit_code, opens, loads, publications, faults:           i64,
	page_count, selected, sel_first, sel_sum, max_text_bytes: i64,
	req_ok:                                                  bool,
}

State :: struct {
	m:        pdfcli.Machine,
	items:    [pdfcli.PDF_ITEMS]cliargs.Item,
	argv:     [24]string, // static strings and slices of the two buffers below
	argc:     int,
	spec_buf: [512]u8,
	long_buf: [1024]u8,
	last:     pdfcli.Decision, // the accepted decision of this process
	last_cmd: Cmd_In,
}

// --- decoding ---------------------------------------------------------------------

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

// Decode a trace name to an enum without echoing it.
enum_of :: proc($E: typeid, s: string, detail: string) -> (E, q.Decode_Error) {
	v, ok := reflect.enum_from_name(E, s)
	if !ok {
		return {}, fault(detail)
	}
	return v, nil
}

op_of :: proc(s: string) -> (Op, q.Decode_Error) {
	switch s {
	case "init":     return .Init, nil
	case "reset":    return .Reset, nil
	case "check":    return .Check, nil
	case "decide":   return .Decide, nil
	case "snapshot": return .Snapshot, nil
	case "loaded":   return .Loaded, nil
	case "rendered": return .Rendered, nil
	case "written":  return .Written, nil
	}
	return .Check, fault("unknown operation")
}

decode_spec :: proc(r: q.Record, c: ^Cmd_In) -> q.Decode_Error {
	list, e := q.expect_list(q.field_value(r, "spec"))
	if e != nil {
		return q.in_field(e, "spec")
	}
	if len(list) > MAX_SPEC_ITEMS_IN {
		return fault("too many spec items")
	}
	for v, k in list {
		rec, re := q.expect_record(v)
		if re != nil {
			return q.in_index(re, k)
		}
		q.require_exact_fields(rec, ITEM_FIELDS[:]) or_return
		c.spec[k].lo = get_small(rec, "lo", MAX_NUMBER_IN) or_return
		c.spec[k].hi = get_small(rec, "hi", MAX_NUMBER_IN) or_return
	}
	c.spec_n = len(list)
	return nil
}

decode_cmd :: proc(r: q.Record) -> (c: Cmd_In, err: q.Decode_Error) {
	q.require_exact_fields(r, CMD_FIELDS[:]) or_return
	route := get_str(r, "route") or_return
	c.route = enum_of(Route, route, "unknown route") or_return
	flt := get_str(r, "fault") or_return
	c.fault = enum_of(Fault, flt, "unknown fault") or_return
	c.help = get_bool(r, "help") or_return
	file := get_str(r, "file") or_return
	c.file = enum_of(File_Fact, file, "unknown file fact") or_return
	c.has_pages = get_bool(r, "hasPages") or_return
	decode_spec(r, &c) or_return
	form := get_str(r, "specForm") or_return
	c.spec_form = enum_of(Spec_Form, form, "unknown spec form") or_return
	c.max_text = get_small(r, "maxText", 2) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op := get_str(inp, "op") or_return
	act.op = op_of(op) or_return
	cmd := get_record(inp, "cmd") or_return
	act.cmd = decode_cmd(cmd) or_return
	status := get_str(inp, "status") or_return
	#partial switch act.op {
	case .Snapshot:
		act.snapshot = enum_of(pdfcli.Snapshot_Status, status, "unknown snapshot status") or_return
	case .Loaded:
		act.load = enum_of(pdfcli.Load_Status, status, "unknown load status") or_return
	case .Rendered:
		act.render = enum_of(pdfcli.Render_Status, status, "unknown render status") or_return
	}
	act.bytes = get_int(inp, "bytes") or_return
	act.header = get_bool(inp, "header") or_return
	act.pages = get_int(inp, "pages") or_return
	act.ok = get_bool(inp, "ok") or_return
	if act.bytes < 0 || act.pages < 0 {
		return act, fault("negative input number")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	// Expected names are validated against the production enums so that an
	// arbitrary trace string can never reach a diagnostic.
	e.phase = get_str(row, "phase") or_return
	_ = enum_of(pdfcli.Phase, e.phase, "unknown expected phase") or_return
	e.stop = get_str(row, "stop") or_return
	_ = enum_of(pdfcli.Stop, e.stop, "unknown expected stop") or_return
	e.exit_code = get_int(row, "exitCode") or_return
	e.stdout = get_str(row, "stdout") or_return
	_ = enum_of(pdfcli.Stdout_Kind, e.stdout, "unknown expected stdout") or_return
	e.command = get_str(row, "command") or_return
	_ = enum_of(pdfcli.Command, e.command, "unknown expected command") or_return
	e.opens = get_int(row, "opens") or_return
	e.loads = get_int(row, "loads") or_return
	e.publications = get_int(row, "publications") or_return
	e.faults = get_int(row, "faults") or_return
	e.page_count = get_int(row, "pageCount") or_return
	e.selected = get_int(row, "selected") or_return
	e.sel_first = get_int(row, "selFirst") or_return
	e.sel_sum = get_int(row, "selSum") or_return
	e.code = get_str(row, "code") or_return
	if e.code != "None" {
		_ = enum_of(cliargs.Code, e.code, "unknown expected code") or_return
	}
	dcode := get_str(row, "dcode") or_return
	if dcode != "None" {
		_ = enum_of(cliargs.Code, dcode, "unknown expected decision code") or_return
	}
	e.req_ok = get_bool(row, "reqOk") or_return
	e.max_text_bytes = get_int(row, "maxTextBytes") or_return
	if e.opens < 0 || e.loads < 0 || e.publications < 0 || e.faults < 0 || e.page_count < 0 ||
	   e.selected < 0 || e.sel_first < 0 || e.sel_sum < 0 || e.max_text_bytes < 0 {
		return e, fault("negative expected number")
	}
	if e.exit_code < -1 || e.exit_code > 255 {
		return e, fault("expected exit code out of range")
	}
	return
}

// --- building argv from facts -------------------------------------------------------

push :: proc(s: ^State, words: ..string) {
	for w in words {
		if s.argc < len(s.argv) {
			s.argv[s.argc] = w
			s.argc += 1
		}
	}
}

// Appends the decimal digits of v to buf at n; returns the new length.
put_number :: proc(buf: []u8, n: int, v: int) -> int {
	digits: [20]u8
	k := len(digits)
	x := v
	for {
		k -= 1
		digits[k] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	at := n
	for d in digits[k:] {
		if at < len(buf) {
			buf[at] = d
			at += 1
		}
	}
	return at
}

put_byte :: proc(buf: []u8, n: int, b: u8) -> int {
	if n < len(buf) {
		buf[n] = b
		return n + 1
	}
	return n
}

// The --pages text: fixed strings for a malformed form, otherwise the items
// rendered from the decoded integers ("lo-hi", "lo-" for hi == 0, "lo" for lo == hi).
render_spec :: proc(s: ^State, c: Cmd_In) -> string {
	switch c.spec_form {
	case .leadingZero:   return "01"
	case .empty:         return ""
	case .trailingComma: return "1,"
	case .space:         return " 1"
	case .sevenDigits:   return "1000000"
	case .ok:
	}
	n := 0
	for k in 0 ..< c.spec_n {
		if k > 0 {
			n = put_byte(s.spec_buf[:], n, ',')
		}
		it := c.spec[k]
		n = put_number(s.spec_buf[:], n, it.lo)
		if it.hi == 0 && it.lo != 0 {
			n = put_byte(s.spec_buf[:], n, '-')
		} else if it.hi != it.lo {
			n = put_byte(s.spec_buf[:], n, '-')
			n = put_number(s.spec_buf[:], n, it.hi)
		}
	}
	return string(s.spec_buf[:n])
}

file_string :: proc(s: ^State, f: File_Fact) -> string {
	#partial switch f {
	case .ok:        return FILE_OK
	case .marker:    return FILE_MARKER
	case .afterTerm: return FILE_AFTER
	case .url:       return FILE_URL
	case .dash:      return "-"
	case .long:
		for k in 0 ..< len(s.long_buf) {
			s.long_buf[k] = 'a'
		}
		return string(s.long_buf[:])
	}
	return ""
}

// The fault's tokens come first so that it is the first error the scanner sees.
// missingValue is a trailing --pages (the hasPages fact is false).
build_argv :: proc(s: ^State, c: Cmd_In) -> []string {
	s.argc = 0
	switch c.route {
	case .other:
		push(s, "merge")
		if c.help {
			push(s, "--help")
		} else {
			push(s, "a", "b")
		}
		return s.argv[:s.argc]
	case .info:
		push(s, "info")
	case .pages:
		push(s, "pages")
	case .text:
		push(s, "text")
	case .top:
	}
	switch c.fault {
	case .None, .missingValue:
	case .unknown:
		push(s, "--bogus")
	case .output:
		push(s, "--output", "x")
	case .duplicate:
		push(s, "--pages", "1", "--pages", "2")
	case .remote:
		push(s, "--remote=prod")
	case .allRemotes:
		push(s, "--all-remotes")
	case .flagLike:
		push(s, "--pages", "-x")
	case .helpValue:
		push(s, "--help=1")
	case .stray:
		push(s, "word")
	case .pagesOnInfo:
		push(s, "--pages", "1")
	}
	if c.help {
		push(s, "--help")
	}
	if c.route == .top {
		return s.argv[:s.argc]
	}
	if c.has_pages {
		push(s, "--pages", render_spec(s, c))
	}
	switch c.max_text {
	case 1: push(s, "--max-text-bytes", "4096")
	case 2: push(s, "--max-text-bytes", "0")
	}
	switch c.file {
	case .missing:
	case .two:
		push(s, "--", FILE_OK, FILE_B)
	case .empty:
		push(s, "")
	case .afterTerm:
		push(s, "--", FILE_AFTER)
	case .ok, .dash, .long, .url, .marker:
		push(s, file_string(s, c.file))
	}
	if c.fault == .missingValue {
		push(s, "--pages")
	}
	return s.argv[:s.argc]
}

// --- applying operations ------------------------------------------------------------

do_reset :: proc(s: ^State) {
	s^ = State{}
	s.m = pdfcli.machine_init()
}

apply_decide :: proc(s: ^State, c: Cmd_In) {
	argv := build_argv(s, c)
	d := pdfcli.decide(argv, s.items[:])
	if pdfcli.machine_decide(&s.m, d) {
		s.last = d
		s.last_cmd = c
	}
}

apply :: proc(s: ^State, a: Action) -> bool {
	if a.bytes < 0 || a.pages < 0 {
		return false
	}
	switch a.op {
	case .Init, .Reset:
		do_reset(s)
	case .Check:
	case .Decide:
		apply_decide(s, a.cmd)
	case .Snapshot:
		_ = pdfcli.machine_snapshot(&s.m, a.snapshot, u64(a.bytes), a.header)
	case .Loaded:
		_ = pdfcli.machine_loaded(&s.m, a.load, u64(a.pages))
	case .Rendered:
		_ = pdfcli.machine_rendered(&s.m, a.render)
	case .Written:
		_ = pdfcli.machine_written(&s.m, a.ok)
	}
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	do_reset(s)
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	return apply(s, a)
}

// --- comparison -------------------------------------------------------------------

name :: proc(v: $T) -> string {
	return fmt.tprintf("%v", v)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := &s.m
	exit_actual: i64 = -1
	if code, done := pdfcli.machine_exit(m); done {
		exit_actual = i64(code)
	}
	code_name := "None"
	if m.stop == .Syntax {
		code_name = name(s.last.diag.code)
	}

	// The selection, walked with the production iterator.
	sel_first: i64 = 0
	sel_sum: i64 = 0
	for k in 0 ..< m.selected {
		page, ok := pdfcli.selected_page(m.resolved, k)
		if !ok {
			break
		}
		if k == 0 {
			sel_first = i64(page)
		}
		sel_sum += i64(page)
	}

	// The accepted request, compared with the replay's own static strings.
	req_ok := m.command != .None
	file_equal := false
	max_text: i64 = 0
	if req_ok {
		file_equal = s.last.request.path == file_string(s, s.last_cmd.file)
		max_text = i64(s.last.request.max_text_bytes)
	}

	ok := q.check_field(diffs, "phase", e.phase, name(m.phase))
	ok = q.check_field(diffs, "stop", e.stop, name(m.stop)) && ok
	ok = q.check_field(diffs, "exitCode", e.exit_code, exit_actual) && ok
	ok = q.check_field(diffs, "stdout", e.stdout, name(m.stdout)) && ok
	ok = q.check_field(diffs, "command", e.command, name(m.command)) && ok
	ok = q.check_field(diffs, "opens", e.opens, i64(m.opens)) && ok
	ok = q.check_field(diffs, "loads", e.loads, i64(m.loads)) && ok
	ok = q.check_field(diffs, "publications", e.publications, i64(m.publications)) && ok
	ok = q.check_field(diffs, "faults", e.faults, i64(m.faults)) && ok
	ok = q.check_field(diffs, "pageCount", e.page_count, i64(m.page_count)) && ok
	ok = q.check_field(diffs, "selected", e.selected, i64(m.selected)) && ok
	ok = q.check_field(diffs, "selFirst", e.sel_first, sel_first) && ok
	ok = q.check_field(diffs, "selSum", e.sel_sum, sel_sum) && ok
	ok = q.check_field(diffs, "code", e.code, code_name) && ok
	ok = q.check_field(diffs, "reqOk", e.req_ok, req_ok) && ok
	ok = q.check_field(diffs, "maxTextBytes", e.max_text_bytes, max_text) && ok
	ok = q.check_field(diffs, "file_equal", e.req_ok, file_equal) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return name(a.op)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "pdfcli",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
