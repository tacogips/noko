// Replays Quint traces of odin/voice/model.qnt through the production parser,
// detector, frame decoder and release plan. The driver uses only the action
// inputs. Expected values come only from the trace and are compared after init
// and every step.
package main

import "core:fmt"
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
	attempts, frames, delivered:           u64,
	active, spawned, reaped, out_open:     bool,
	err_open:                              bool,
	pend, ring, seg, lengths, contents:    [dynamic]u64,
}

Replay_State :: struct {
	detector:          v.Detector,
	config:            v.Config,
	own:               v.Ownership,
	status:            string,
	lengths, contents: [dynamic]u64,
	attempts:          u64, // sink calls of the latest step
	frames, delivered: u64, // frames and samples the latest step decoded
	refuse:            bool, // the next sink call fails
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
	q.require_exact_fields(r, {"level", "maximum", "preRoll", "minimum", "hangover", "pend", "ring", "seg", "voiced", "silence", "active", "emitted", "own", "refuse", "attempts", "failed", "frames", "delivered"}) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	e.maximum = num(r, "maximum") or_return
	e.voiced = num(r, "voiced") or_return
	e.silence = num(r, "silence") or_return
	e.attempts = num(r, "attempts") or_return
	e.frames = num(r, "frames") or_return
	e.delivered = num(r, "delivered") or_return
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
	e.err_open = q.expect_bool(q.field_value(own, "errOpen")) or_return
	return e, nil
}

UNIT :: 80

amplitude :: proc(s: i16) -> u64 {
	return s == min(i16) ? 32768 : u64(s)
}

sample_of :: proc(a: u64) -> i16 {
	return a == 32768 ? min(i16) : i16(a)
}

// Appends one amplitude per unit. A unit must be constant. False when a unit
// could not be retained, so that a short list is never taken for an observation.
append_units :: proc(s: ^Replay_State, out: ^[dynamic]u64, pcm: []i16) -> bool {
	return append_ring_units(s, out, pcm, 0, len(pcm))
}

// The same over `length` samples of a wrapped buffer, oldest first from
// `start`, without copying them.
append_ring_units :: proc(s: ^Replay_State, out: ^[dynamic]u64, ring: []i16, start, length: int) -> bool {
	if length % UNIT != 0 {s.broken = true}
	for at := 0; at + UNIT <= length; at += UNIT {
		first := ring[(start + at) % len(ring)]
		for k in 1 ..< UNIT {
			if ring[(start + at + k) % len(ring)] != first {s.broken = true}
		}
		if _, err := append(out, amplitude(first)); err != nil {return false}
	}
	return true
}

sink :: proc(user: rawptr, pcm: []i16) -> bool {
	s := (^Replay_State)(user)
	s.attempts += 1
	if s.refuse {
		s.refuse = false
		return false
	}
	if _, err := append(&s.lengths, u64(len(pcm) / UNIT)); err != nil {s.broken = true}
	if !append_units(s, &s.contents, pcm) {s.broken = true}
	return true
}

rebuild :: proc(s: ^Replay_State, config: v.Config) -> bool {
	v.detector_destroy(&s.detector)
	s.refuse = false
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

// The value of sample k of a replayed frame.
sample_value :: proc(k: int) -> u16 {
	return u16(k * 31 + 1)
}

// Feeds a header and one whole frame of `length` bytes through the production
// stream, the prefix split at cut and the payload in bounded fragments. An
// admitted frame counts its Frame events and the samples read back from it.
frame :: proc(s: ^Replay_State, length: u32, cut: int) -> string {
	store: v.Stream
	stream := &store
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
	chunk: [4093]u8 // odd, so fragments split samples
	for at := 0; at < int(length); {
		size := min(len(chunk), int(length) - at)
		for i in 0 ..< size {
			value := sample_value((at + i) / 2)
			chunk[i] = (at + i) % 2 == 0 ? u8(value) : u8(value >> 8)
		}
		part := chunk[:size]
		for len(part) > 0 {
			n, ev := v.stream_feed(stream, part)
			if n <= 0 {return "Failed"}
			part = part[n:]
			at += n
			if ev == .Frame {
				if at != int(length) {return "Failed"} // early
				s.frames += 1
			} else if ev != .More {
				return "Failed"
			}
		}
	}
	if !v.stream_at_boundary(stream) {return "Failed"}
	if s.frames == 1 {
		samples: [v.READ_SAMPLES]i16
		from := 0
		for {
			count := v.stream_samples(stream, from, samples[:])
			if count == 0 {break}
			for k in 0 ..< count {
				if samples[k] != i16(sample_value(from + k)) {return "Failed"}
			}
			from += count
		}
		s.delivered = u64(from)
	}
	return "Accepted"
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	clear(&s.lengths)
	clear(&s.contents)
	s.attempts, s.frames, s.delivered = 0, 0, 0
	s.status = "Ok"
	switch a.op {
	case "config":
		if !rebuild(s, preset(a.arg)) {return false}
	case "push", "tail":
		if !push_units(s, a.arg, a.op == "push" ? 2 : 1) {
			s.status = "Failed"
		}
	case "flush":
		if !v.detector_flush(&s.detector, sink, s) {s.status = "Failed"}
	case "stop":
		if a.arg > u64(max(v.Stop)) {return false}
		flushes := v.stop_flushes(v.Stop(a.arg))
		failed := flushes && !v.detector_flush(&s.detector, sink, s)
		s.status = failed ? "Failed" : flushes ? "Flushed" : "Discarded"
		if !rebuild(s, s.config) {return false}
	case "frame":
		s.status = frame(s, u32(a.arg), int(a.cut))
	case "refuse":
		s.refuse = true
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
	// An empty ring may have no storage, and is then never indexed.
	observed := append_units(s, &pend, d.window[:d.pending]) &&
		append_ring_units(s, &ring, d.ring, d.ring_start, d.ring_len) &&
		append_units(s, &seg, d.segment[:d.used])

	ok := q.check_field(diffs, "observed", true, observed)
	ok = q.check_field(diffs, "status", e.status, s.status) && ok
	ok = q.check_field(diffs, "maximum", e.maximum, u64(d.maximum / UNIT)) && ok
	ok = q.check_field(diffs, "used", e.used, u64(d.used / UNIT)) && ok
	ok = q.check_field(diffs, "voiced", e.voiced, u64(d.voiced / UNIT)) && ok
	ok = q.check_field(diffs, "silence", e.silence, u64(d.silence / UNIT)) && ok
	ok = q.check_field(diffs, "active", e.active, d.active) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, s.attempts) && ok
	ok = q.check_field(diffs, "frames", e.frames, s.frames) && ok
	ok = q.check_field(diffs, "delivered", e.delivered, s.delivered) && ok
	ok = q.check_field(diffs, "spawned", e.spawned, s.own.spawned) && ok
	ok = q.check_field(diffs, "reaped", e.reaped, s.own.reaped) && ok
	ok = q.check_field(diffs, "outOpen", e.out_open, s.own.stdout_open) && ok
	ok = q.check_field(diffs, "errOpen", e.err_open, s.own.stderr_open) && ok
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

// Counts every request for memory and grants none.
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		(^int)(data)^ += 1
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

// The frame routine without its payload buffer, then with it. Returns the number
// of the first check that failed, or 0.
frame_control :: proc() -> int {
	refusals := 0
	s: Replay_State
	{
		context.allocator = mem.Allocator{refusing_proc, &refusals}
		if frame(&s, 4, 1) != "Failed" {return 1}
	}
	if refusals != 1 || s.frames != 0 || s.delivered != 0 {return 2}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)
	for length in ([]u32{4, v.MAX_FRAME_BYTES}) {
		s = {}
		// frame itself compares every sample and the final boundary.
		if frame(&s, length, 1) != "Accepted" {return 3}
		if s.frames != 1 || s.delivered != u64(length) / 2 {return 4}
	}
	for length in ([]u32{0, 3, v.MAX_FRAME_BYTES + 2}) {
		s = {}
		if frame(&s, length, 1) != "Refused" || s.frames != 0 {return 5}
	}
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {return 6}
	return 0
}

// The real comparison over a wrapped pre-roll ring, with and without memory for
// its observation. Returns the number of the first check that failed, or 0.
ring_control :: proc() -> int {
	s: Replay_State
	if !rebuild(&s, preset(4)) {return 1}
	defer v.detector_destroy(&s.detector)
	s.status = "Ok"
	// 160 zeros then 160 samples at 4 in a ring of 240: the newest 80 wrap.
	if !push_units(&s, 0, 2) || !push_units(&s, 4, 2) {return 2}
	if s.detector.active || s.detector.ring_len != 240 || s.detector.ring_start != 80 {return 3}

	refusals := 0
	refusing := mem.Allocator{refusing_proc, &refusals} // lifetime: this frame

	// Walking the ring in order needs no scratch of its own.
	units, made := make([dynamic]u64, 0, 3)
	if made != nil {return 4}
	defer delete(units)
	{
		context.allocator, context.temp_allocator = refusing, refusing
		if !append_ring_units(&s, &units, s.detector.ring, s.detector.ring_start, s.detector.ring_len) {return 5}
	}
	if refusals != 0 || len(units) != 3 || units[0] != 0 || units[1] != 4 || units[2] != 4 || s.broken {return 6}

	ring, ring_err := make([dynamic]u64, 0, 3)
	if ring_err != nil {return 7}
	defer delete(ring)
	diffs, diffs_err := make([dynamic]q.Field_Diff, 0, 32)
	if diffs_err != nil {return 8}
	defer delete(diffs)
	append(&ring, 0, 4, 4)
	e := Expected{status = "Ok", maximum = 4, ring = ring}
	{
		context.temp_allocator = refusing
		if compare(&s, e, &diffs) {return 9}
	}
	if refusals == 0 || len(diffs) == 0 || diffs[0].field != "observed" {return 10}
	clear(&diffs)
	if !compare(&s, e, &diffs) || len(diffs) != 0 {return 11}
	ring[0], ring[2] = 4, 0
	if compare(&s, e, &diffs) || len(diffs) != 1 || diffs[0].field != "ring" {return 12}
	return 0
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "--ring-control" {
		if failed := ring_control(); failed != 0 {
			fmt.eprintfln("ring control failed at check %d", failed)
			os.exit(1)
		}
		fmt.println("ring control passed")
		return
	}
	if len(os.args) == 2 && os.args[1] == "--frame-control" {
		if failed := frame_control(); failed != 0 {
			fmt.eprintfln("frame control failed at check %d", failed)
			os.exit(1)
		}
		fmt.println("frame control passed")
		return
	}
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "voice", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
