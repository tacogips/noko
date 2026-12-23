// Replays Quint traces of odin/voice/model.qnt through the production parser,
// detector, frame decoder and release plan. The driver uses only the action
// inputs. Expected values come only from the trace and are compared after init
// and every step.
package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import v ".."

Action :: struct {
	op:       string,
	arg, cut: u64,
}

Expected :: struct {
	status:                                string,
	maximum, used, voiced, silence:        u64,
	active, spawned, reaped, out_open:     bool,
	pend, ring, seg, lengths, contents:    [dynamic]u64,
}

Replay_State :: struct {
	detector:          v.Detector,
	config:            v.Config,
	own:               v.Ownership,
	status:            string,
	lengths, contents: [dynamic]u64,
	started, broken:   bool,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

nums :: proc(r: q.Record, field: string, a: mem.Allocator) -> (out: [dynamic]u64, err: q.Decode_Error) {
	out = make([dynamic]u64, a)
	list := q.expect_list(q.field_value(r, field)) or_return
	for x in list {append(&out, q.expect_int(x, u64) or_return)}
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "arg", "cut"}) or_return
	act.op = q.expect_string(q.field_value(r, "op")) or_return
	act.arg = num(r, "arg") or_return
	act.cut = num(r, "cut") or_return
	if act.arg > 1048578 || act.cut > 4 {return {}, bad("input outside model")}
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"level", "maximum", "preRoll", "minimum", "hangover", "pend", "ring", "seg", "voiced", "silence", "active", "emitted", "own"}) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	e.maximum = num(r, "maximum") or_return
	e.voiced = num(r, "voiced") or_return
	e.silence = num(r, "silence") or_return
	e.active = q.expect_bool(q.field_value(r, "active")) or_return
	e.pend = nums(r, "pend", a) or_return
	e.ring = nums(r, "ring", a) or_return
	e.seg = nums(r, "seg", a) or_return
	e.used = u64(len(e.seg))
	e.lengths = make([dynamic]u64, a)
	e.contents = make([dynamic]u64, a)
	emitted := q.expect_list(q.field_value(r, "emitted")) or_return
	for segment in emitted {
		units := q.expect_list(segment) or_return
		append(&e.lengths, u64(len(units)))
		for x in units {append(&e.contents, q.expect_int(x, u64) or_return)}
	}
	own := q.expect_record(q.field_value(r, "own")) or_return
	q.require_exact_fields(own, {"spawned", "reaped", "outOpen", "errOpen"}) or_return
	e.spawned = q.expect_bool(q.field_value(own, "spawned")) or_return
	e.reaped = q.expect_bool(q.field_value(own, "reaped")) or_return
	e.out_open = q.expect_bool(q.field_value(own, "outOpen")) or_return
	return e, nil
}

UNIT :: 80

amplitude :: proc(s: i16) -> u64 {
	return s == min(i16) ? 32768 : u64(s)
}

sample_of :: proc(a: u64) -> i16 {
	return a == 32768 ? min(i16) : i16(a)
}

// Appends one amplitude per unit. A unit must be constant.
append_units :: proc(s: ^Replay_State, out: ^[dynamic]u64, pcm: []i16) {
	if len(pcm) % UNIT != 0 {s.broken = true}
	for at := 0; at + UNIT <= len(pcm); at += UNIT {
		for x in pcm[at:at + UNIT] {
			if x != pcm[at] {s.broken = true}
		}
		append(out, amplitude(pcm[at]))
	}
}

sink :: proc(user: rawptr, pcm: []i16) -> bool {
	s := (^Replay_State)(user)
	append(&s.lengths, u64(len(pcm) / UNIT))
	append_units(s, &s.contents, pcm)
	return true
}

rebuild :: proc(s: ^Replay_State, config: v.Config) -> bool {
	v.detector_destroy(&s.detector)
	s.config = config
	return v.detector_init(&s.detector, config)
}

preset :: proc(k: u64) -> v.Config {
	// Milliseconds are five times the unit count.
	c := v.Config{threshold_db = -45, max_ms = 2000, pre_roll_ms = 10, min_speech_ms = 10, silence_ms = 10}
	switch k {
	case 1: c.max_ms, c.pre_roll_ms = 15, 0
	case 2: c.threshold_db = 0
	case 3: c.pre_roll_ms, c.min_speech_ms = 20, 20
	// The model counts whole units, so this pre-roll stays below the L-1 sample clamp.
	// The unit test pre_roll_suffix_is_clamped_below_maximum covers the clamp.
	case 4: c.max_ms, c.pre_roll_ms, c.min_speech_ms, c.silence_ms = 20, 15, 5, 5
	}
	return c
}

release_all :: proc(s: ^Replay_State) {
	v.detector_destroy(&s.detector)
	delete(s.lengths)
	delete(s.contents)
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	if s.started {release_all(s)}
	s^ = {}
	s.started = true
	s.status = "Ok"
	return rebuild(s, preset(0))
}

push_units :: proc(s: ^Replay_State, amp: u64, units: int) -> bool {
	pcm: [2 * UNIT]i16
	for &x in pcm {x = sample_of(amp)}
	return v.detector_push(&s.detector, pcm[:units * UNIT], sink, s)
}

admission :: proc(k: u64) -> string {
	argv := [][]string {
		{"listen", "--inbox", "x"},
		{"listen"},
		{"devices", "--help"},
		{"listen", "--inbox", "x", "--max-utterance-ms", "600000"},
		{"listen", "--inbox", "x", "--max-utterance-ms", "600001"},
		{"listen", "--inbox", "x", "--threshold-db", "-121"},
		{"devices", "--device", "d"},
	}
	if k >= u64(len(argv)) {return "Unknown"}
	req, err := v.parse(argv[k])
	if err != .None {return "Usage"}
	return req.help ? "Help" : "Ok"
}

// Feeds a header and one frame of `length` bytes, splitting the prefix at cut.
frame :: proc(length: u32, cut: int) -> string {
	stream := new(v.Stream)
	defer free(stream)
	if !v.stream_init(stream) {return "Failed"}
	defer v.stream_destroy(stream)
	header := "{\"protocol\":1,\"sampleRate\":16000,\"channels\":1,\"format\":\"s16le\"}\n"
	used, event := v.stream_feed(stream, transmute([]u8)header)
	if used != len(header) || event != .Admitted {return "Failed"}
	prefix := [4]u8{u8(length), u8(length >> 8), u8(length >> 16), u8(length >> 24)}
	for part in ([][]u8{prefix[:cut], prefix[cut:]}) {
		if len(part) == 0 {continue}
		n, ev := v.stream_feed(stream, part)
		if ev == .Bad_Length {return "Refused"}
		if n != len(part) || ev != .More {return "Failed"}
	}
	if length <= 8 {
		payload := [8]u8{1, 0, 2, 0, 3, 0, 4, 0}
		done := false
		for at := 0; at < int(length); {
			n, ev := v.stream_feed(stream, payload[at:min(at + 3, int(length))])
			at += n
			if ev == .Frame {done = true}
			if n == 0 {break}
		}
		samples: [4]i16
		if !done || v.stream_samples(stream, 0, samples[:]) != int(length) / 2 {return "Accepted"}
		for k in 0 ..< int(length) / 2 {
			if samples[k] != i16(k + 1) {return "Failed"}
		}
	}
	return "Accepted"
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	clear(&s.lengths)
	clear(&s.contents)
	s.status = "Ok"
	switch a.op {
	case "config":
		if !rebuild(s, preset(a.arg)) {return false}
	case "push", "tail":
		if s.detector.pending > 0 {
			s.status = "Unavailable"
		} else if !push_units(s, a.arg, a.op == "push" ? 2 : 1) {
			s.status = "Failed"
		}
	case "flush":
		if !v.detector_flush(&s.detector, sink, s) {s.status = "Failed"}
	case "stop":
		if a.arg > u64(max(v.Stop)) {return false}
		flushes := v.stop_flushes(v.Stop(a.arg))
		if flushes && !v.detector_flush(&s.detector, sink, s) {return false}
		s.status = flushes ? "Flushed" : "Discarded"
		if !rebuild(s, s.config) {return false}
	case "frame":
		s.status = frame(u32(a.arg), int(a.cut))
	case "spawn":
		s.own = v.Ownership{spawned = true, stdout_open = true, stderr_open = true}
	case "release":
		plan := v.release_plan(s.own)
		if .Close_Stdout in plan {s.own.stdout_open = false}
		if .Close_Stderr in plan {s.own.stderr_open = false}
		if .Reap in plan {s.own.reaped = true}
	case "admit":
		s.status = admission(a.arg)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	d := &s.detector
	pend := make([dynamic]u64, context.temp_allocator)
	ring := make([dynamic]u64, context.temp_allocator)
	seg := make([dynamic]u64, context.temp_allocator)
	append_units(s, &pend, d.window[:d.pending])
	linear := make([]i16, d.ring_len, context.temp_allocator)
	for k in 0 ..< d.ring_len {linear[k] = d.ring[(d.ring_start + k) % len(d.ring)]}
	append_units(s, &ring, linear)
	append_units(s, &seg, d.segment[:d.used])

	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "maximum", e.maximum, u64(d.maximum / UNIT)) && ok
	ok = q.check_field(diffs, "used", e.used, u64(d.used / UNIT)) && ok
	ok = q.check_field(diffs, "voiced", e.voiced, u64(d.voiced / UNIT)) && ok
	ok = q.check_field(diffs, "silence", e.silence, u64(d.silence / UNIT)) && ok
	ok = q.check_field(diffs, "active", e.active, d.active) && ok
	ok = q.check_field(diffs, "spawned", e.spawned, s.own.spawned) && ok
	ok = q.check_field(diffs, "reaped", e.reaped, s.own.reaped) && ok
	ok = q.check_field(diffs, "outOpen", e.out_open, s.own.stdout_open) && ok
	ok = q.check_list(diffs, "pend", e.pend[:], pend[:]) && ok
	ok = q.check_list(diffs, "ring", e.ring[:], ring[:]) && ok
	ok = q.check_list(diffs, "seg", e.seg[:], seg[:]) && ok
	ok = q.check_list(diffs, "emittedLengths", e.lengths[:], s.lengths[:]) && ok
	ok = q.check_list(diffs, "emitted", e.contents[:], s.contents[:]) && ok
	ok = q.check_field(diffs, "broken", false, s.broken) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.started {release_all(s)}
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "voice", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
