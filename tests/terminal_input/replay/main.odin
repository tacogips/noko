package main

// Replay of tests/terminal_input/Input.qnt. Every step runs the production
// session loop tui.run_session from the start over the scripted host: bytes,
// idle ticks, resizes and injected failures. The recording sink observes the
// final input and list state. Only the decoded inputs drive production.
// Expected fields are decoded apart and never copied into the actual state.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ui "../../../vendor/neko"
import host "../../../odin/runhost"
import rs "../../../odin/runstate"
import input "../../../odin/terminalinput"
import tui "../../../odin/tui"

COUNT :: 5
CHUNK :: 64
MAX_ACTIONS :: 128
MAX_DATA :: 32

Op :: enum u8 {Init, Bytes, Idle, Resize, Arm_Refresh, Fail_Read, Fail_Draw}

OP_NAMES := [Op]string {
	.Init        = "init",
	.Bytes       = "bytes",
	.Idle        = "idle",
	.Resize      = "resize",
	.Arm_Refresh = "armRefresh",
	.Fail_Read   = "failRead",
	.Fail_Draw   = "failDraw",
}

NOTICE_NAMES := [input.Notice]string {
	.None           = "none",
	.Rejected_Text  = "rejected",
	.Text_Full      = "full",
	.Paste_Ignored  = "pasteIgnored",
	.Paste_Rejected = "pasteRejected",
	.Empty_Find     = "emptyFind",
	.No_Receipts    = "noReceipts",
	.No_Match       = "noMatch",
	.Eof_Refused    = "eof",
}

Action :: struct {
	op:                       Op,
	data:                     [MAX_DATA]u8,
	n, times, ms, width, height: int,
}

Obs :: struct {
	state:           input.State,
	selected:        int,
	refreshes:       int,
	enables:         int,
	disables:        int,
	closes:          int,
	result:          bool,
	exhausted:       bool,
}

Replay_State :: struct {
	actions: [MAX_ACTIONS]Action,
	n:       int,
	obs:     Obs,
}

Script :: struct {
	actions:                  []Action,
	at, offset:               int,
	now:                      i64,
	width, height:            int,
	fail_refresh, fail_draw:  bool,
	obs:                      Obs,
}

script_open :: proc(user: rawptr) -> bool {return true}

script_close :: proc(user: rawptr) -> bool {
	(^Script)(user).obs.closes += 1
	return true
}

script_write :: proc(user: rawptr, data: []byte) -> (int, bool) {
	s := (^Script)(user)
	if string(data) == tui.PASTE_ON {s.obs.enables += 1}
	if string(data) == tui.PASTE_OFF {s.obs.disables += 1}
	return len(data), false
}

script_size :: proc(user: rawptr) -> (width, height: int, ok: bool) {
	s := (^Script)(user)
	return s.width, s.height, true
}

discard :: proc(user: rawptr, text: string) -> bool {return true}

script_draw :: proc(user: rawptr, screen: ^ui.Screen) -> bool {
	if (^Script)(user).fail_draw {return false}
	return ui.present(screen, {nil, discard}, true)
}

script_read :: proc(user: rawptr, dst: []byte) -> (int, bool) {
	s := (^Script)(user)
	if s.at == len(s.actions) {
		s.obs.exhausted = true
		return 0, false
	}
	a := &s.actions[s.at]
	if a.op == .Bytes {
		total := a.n * a.times
		count := min(min(len(dst), CHUNK), total - s.offset)
		for i in 0 ..< count {
			dst[i] = a.data[(s.offset + i) % a.n]
		}
		s.offset += count
		if s.offset == total {
			s.at += 1
			s.offset = 0
		}
		return count, true
	}
	s.at += 1
	#partial switch a.op {
	case .Idle:
		s.now += i64(a.ms)
	case .Resize:
		s.width, s.height = a.width, a.height
	case .Arm_Refresh:
		s.fail_refresh = true
	case .Fail_Read:
		return 0, false
	case .Fail_Draw:
		s.fail_draw = true
		s.width += 1
	}
	return 0, true
}

script_refresh :: proc(user: rawptr, report: ^host.Report) -> bool {
	s := (^Script)(user)
	s.obs.refreshes += 1
	return !s.fail_refresh
}

script_now :: proc(user: rawptr) -> i64 {return (^Script)(user).now}

script_observe :: proc(user: rawptr, state: ^input.State, list: ui.List) {
	s := (^Script)(user)
	s.obs.state = state^
	s.obs.selected = list.selected
}

run_prefix :: proc(state: ^Replay_State) {
	report := new(host.Report)
	defer free(report)
	report.view.identity.run_id = 1
	report.view.receipt_count = COUNT
	for i in 0 ..< COUNT {
		report.view.receipts[i] = rs.Receipt{attempt = u64(i + 1), disposition = .Success}
	}
	script := Script{actions = state.actions[:state.n], width = 80, height = 12}
	script.obs.result = tui.run_session(tui.Host{
		user = &script,
		open = script_open,
		write = script_write,
		size = script_size,
		read = script_read,
		draw = script_draw,
		refresh = script_refresh,
		now = script_now,
		close = script_close,
		observe = script_observe,
	}, report)
	state.obs = script.obs
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != .Init {return false}
	s.n = 0
	run_prefix(s)
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op == .Init || s.n == MAX_ACTIONS {return false}
	s.actions[s.n] = a
	s.n += 1
	run_prefix(s)
	return true
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {return 0, fault("number outside the model bounds")}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	name := q.expect_string(q.field_value(inp, "op")) or_return
	found := false
	for text, op in OP_NAMES {
		if text == name {
			out.op, found = op, true
		}
	}
	if !found {return out, fault("unknown op")}
	data := q.expect_list(q.field_value(inp, "data")) or_return
	if len(data) > MAX_DATA {return out, fault("too many bytes")}
	for item, i in data {
		b := ranged(item, 0, 255) or_return
		out.data[i] = u8(b)
	}
	out.n = len(data)
	out.times = int(ranged(q.field_value(inp, "times"), 0, 5000) or_return)
	out.ms = int(ranged(q.field_value(inp, "ms"), 0, 10000) or_return)
	out.width = int(ranged(q.field_value(inp, "width"), 0, 200) or_return)
	out.height = int(ranged(q.field_value(inp, "height"), 0, 100) or_return)
	if out.op == .Bytes && (out.n == 0 || out.times == 0) {return out, fault("empty bytes")}
	return out, nil
}

Expected :: struct {
	focus, draft, scalar, stage, notice, status: string,
	marker, endn, consumed, selected, refreshes: i64,
	pasting, poisoned:                           bool,
}

// Byte lists compare as text so a difference prints readably.
byte_text :: proc(v: q.Value, a: mem.Allocator) -> (out: string, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) > 1024 {return "", fault("list too long")}
	buf := make([]u8, len(list), a)
	for item, i in list {
		b := ranged(item, 0, 255) or_return
		buf[i] = u8(b)
	}
	return string(buf), nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	st := q.expect_record(q.field_value(row, "st")) or_return
	e.focus = q.expect_string(q.field_value(st, "focus")) or_return
	e.notice = q.expect_string(q.field_value(st, "notice")) or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	e.draft = byte_text(q.field_value(st, "draft"), a) or_return
	e.scalar = byte_text(q.field_value(st, "scalar"), a) or_return
	e.stage = byte_text(q.field_value(st, "stage"), a) or_return
	e.marker = ranged(q.field_value(st, "marker"), 0, 6) or_return
	e.endn = ranged(q.field_value(st, "endn"), 0, 6) or_return
	e.consumed = ranged(q.field_value(st, "consumed"), 0, 5000) or_return
	e.selected = ranged(q.field_value(st, "selected"), 0, COUNT - 1) or_return
	e.refreshes = ranged(q.field_value(st, "refreshes"), 0, 1000) or_return
	e.pasting = q.expect_bool(q.field_value(st, "pasting")) or_return
	e.poisoned = q.expect_bool(q.field_value(st, "poisoned")) or_return
	return
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	o := &s.obs
	t := &o.state
	status := "run"
	if !o.exhausted {status = "quit" if o.result else "fail"}
	pending := string(t.scalar[:t.scalar_used]) if t.scalar_need > 0 else ""
	ok := q.check_field(diffs, "focus", e.focus, "edit" if t.focus == .Edit else "browse")
	ok = q.check_field(diffs, "draft", e.draft, string(t.text[:t.used])) && ok
	ok = q.check_field(diffs, "scalar", e.scalar, pending) && ok
	ok = q.check_field(diffs, "stage", e.stage, string(t.stage[:t.staged])) && ok
	ok = q.check_field(diffs, "marker", e.marker, i64(t.marker_used)) && ok
	ok = q.check_field(diffs, "pasting", e.pasting, t.pasting) && ok
	ok = q.check_field(diffs, "poisoned", e.poisoned, t.poisoned) && ok
	ok = q.check_field(diffs, "endn", e.endn, i64(t.end_used)) && ok
	ok = q.check_field(diffs, "consumed", e.consumed, i64(t.consumed)) && ok
	ok = q.check_field(diffs, "selected", e.selected, i64(o.selected)) && ok
	ok = q.check_field(diffs, "notice", e.notice, NOTICE_NAMES[t.notice]) && ok
	ok = q.check_field(diffs, "refreshes", e.refreshes, i64(o.refreshes)) && ok
	ok = q.check_field(diffs, "status", e.status, status) && ok
	ok = q.check_field(diffs, "enables", 1, o.enables) && ok
	ok = q.check_field(diffs, "disables", 1, o.disables) && ok
	ok = q.check_field(diffs, "closes", 1, o.closes) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return OP_NAMES[a.op]
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name            = "terminalinput",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
