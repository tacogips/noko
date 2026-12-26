#+test
package voice

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
Captured :: struct {
	lengths: [dynamic]int,
	first:   [dynamic]i16,
	all:     [dynamic]i16,
}

@(private = "file")
capture_sink :: proc(user: rawptr, pcm: []i16) -> bool {
	c := (^Captured)(user)
	append(&c.lengths, len(pcm))
	append(&c.first, pcm[0])
	append(&c.all, ..pcm)
	return true
}

@(private = "file")
captured_destroy :: proc(c: ^Captured) {
	delete(c.lengths)
	delete(c.first)
	delete(c.all)
}

@(private = "file")
test_config :: proc() -> Config {
	return Config{threshold_db = -45, pre_roll_ms = 10, min_speech_ms = 10, silence_ms = 10, max_ms = 2000}
}

// Pushes each window of one amplitude and returns the emitted segments.
@(private = "file")
run_windows :: proc(t: ^testing.T, config: Config, amplitudes: []i16, c: ^Captured, flush: bool) {
	d: Detector
	testing.expect(t, detector_init(&d, config))
	defer detector_destroy(&d)
	window: [WINDOW]i16
	for a in amplitudes {
		for &s in window {s = a}
		testing.expect(t, detector_push(&d, window[:], capture_sink, c))
	}
	if flush {testing.expect(t, detector_flush(&d, capture_sink, c))}
}

@(test)
threshold_and_hysteresis_boundaries :: proc(t: ^testing.T) {
	a, b, full: Captured
	defer captured_destroy(&a)
	defer captured_destroy(&b)
	defer captured_destroy(&full)
	run_windows(t, test_config(), {184, 0}, &a, true)
	testing.expect_value(t, len(a.lengths), 0)
	run_windows(t, test_config(), {185, 0}, &a, true)
	testing.expect_value(t, len(a.lengths), 1)
	// Release is 6 dB lower while active. The same level never starts speech.
	run_windows(t, test_config(), {200, 110, 0}, &b, true)
	testing.expect_value(t, len(b.lengths), 1)
	testing.expect_value(t, b.lengths[0], 480)
	run_windows(t, test_config(), {110}, &b, true)
	testing.expect_value(t, len(b.lengths), 1)
	at_zero := test_config()
	at_zero.threshold_db = 0
	run_windows(t, at_zero, {min(i16)}, &full, true)
	testing.expect_value(t, len(full.lengths), 1)
}

@(test)
pre_roll_order_split_and_minimum :: proc(t: ^testing.T) {
	ordered, split, short: Captured
	defer captured_destroy(&ordered)
	defer captured_destroy(&split)
	defer captured_destroy(&short)
	wide := test_config()
	wide.pre_roll_ms = 20
	run_windows(t, wide, {3, 4, 200, 0}, &ordered, false)
	testing.expect_value(t, len(ordered.lengths), 1)
	testing.expect_value(t, ordered.all[0], i16(3))
	testing.expect_value(t, ordered.all[160], i16(4))
	testing.expect_value(t, ordered.all[320], i16(200))

	c := test_config()
	c.pre_roll_ms = 0
	c.max_ms = 15
	run_windows(t, c, {200, 200, 200}, &split, false)
	testing.expect_value(t, len(split.lengths), 2)
	testing.expect_value(t, split.lengths[0], 240)
	testing.expect_value(t, split.lengths[1], 240)

	c.max_ms = 1000
	c.min_speech_ms = 20
	run_windows(t, c, {200, 0}, &short, true)
	testing.expect_value(t, len(short.lengths), 0)
}

@(test)
pre_roll_suffix_is_clamped_below_maximum :: proc(t: ^testing.T) {
	c := test_config()
	c.pre_roll_ms = 40
	c.max_ms = 20
	c.min_speech_ms = 0
	got: Captured
	defer captured_destroy(&got)
	// 320 idle samples leave the newest 319. Onset takes one sample to reach 320.
	run_windows(t, c, {3, 4, 200}, &got, true)
	testing.expect_value(t, len(got.lengths), 2)
	if len(got.lengths) != 2 {return}
	testing.expect_value(t, got.lengths[0], 320)
	testing.expect_value(t, got.lengths[1], 159)
	testing.expect_value(t, got.all[0], i16(3))
	testing.expect_value(t, got.all[158], i16(3))
	testing.expect_value(t, got.all[159], i16(4))
	testing.expect_value(t, got.all[318], i16(4))
	testing.expect_value(t, got.all[319], i16(200))
}

// Grants `left` allocations and growths from the tracked backing allocator,
// then fails. It also checks that every release names the size it was given.
@(private)
Limited :: struct {
	backing:          mem.Allocator,
	left:             int,
	live, mismatched: int,
	blocks:           [64]struct {
		ptr:  rawptr,
		size: int,
	},
}

@(private = "file")
limited_note :: proc(l: ^Limited, ptr: rawptr, size: int) {
	if ptr == nil {return}
	for &b in l.blocks {
		if b.ptr == nil {
			b.ptr, b.size = ptr, size
			l.live += 1
			return
		}
	}
	l.mismatched += 1
}

@(private = "file")
limited_forget :: proc(l: ^Limited, ptr: rawptr, size: int) {
	if ptr == nil {return}
	for &b in l.blocks {
		if b.ptr == ptr {
			if b.size != size {l.mismatched += 1}
			b = {}
			l.live -= 1
			return
		}
	}
	l.mismatched += 1
}

@(private)
limited_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	l := (^Limited)(data)
	grows := mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed
	if grows {
		if l.left == 0 {return nil, .Out_Of_Memory}
		l.left -= 1
	}
	out, err := l.backing.procedure(l.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if mode == .Free {
		limited_forget(l, old_memory, old_size)
	} else if grows && err == nil {
		limited_forget(l, old_memory, old_size)
		limited_note(l, raw_data(out), size)
	}
	return out, err
}

@(private = "file")
LONG_NAME :: "a-long-device-name-that-makes-every-buffer-grow-more-than-once-0123456789"

// Every input growth, decoded field, output growth and the final copy can fail.
// None of them may hand out a partial or empty inventory.
@(test)
inventory_allocation_faults_refuse :: proc(t: ^testing.T) {
	Source :: struct {
		input, want: string,
	}
	for source in ([]Source{
		{"[]", "\n"},
		{
			`[{"uid":"a\"b\\c","default":false,"name":"` + LONG_NAME + `\n\u00e9"},{"name":"m","uid":"u\t2","default":true}]`,
			`{"isDefault":false,"name":"` + LONG_NAME + `\né","uid":"a\"b\\c"}` + "\n" + `{"isDefault":true,"name":"m","uid":"u\t2"}` + "\n",
		},
	}) {
		succeeded := false
		for granted in 0 ..< 200 {
			l := Limited{backing = context.allocator, left = granted}
			a := mem.Allocator{limited_proc, &l}
			text, ok := render_inventory(transmute([]u8)source.input, a)
			if ok {
				testing.expect_value(t, text, source.want)
				delete(text, a)
			} else {
				testing.expect_value(t, text, "")
			}
			testing.expect_value(t, l.live, 0)
			testing.expect_value(t, l.mismatched, 0)
			if ok {
				testing.expect(t, granted > 0, "succeeded without memory")
				succeeded = true
				break
			}
		}
		testing.expect(t, succeeded)
	}
}

// The test runner reports any buffer that a failed construction leaves behind.
@(test)
partial_construction_releases_buffers :: proc(t: ^testing.T) {
	for granted in 0 ..< 2 {
		l := Limited{backing = context.allocator, left = granted}
		d: Detector
		testing.expect(t, !detector_init(&d, test_config(), mem.Allocator{limited_proc, &l}))
		testing.expect(t, d.segment == nil && d.ring == nil)
		testing.expect_value(t, l.left, 0)
	}
	l := Limited{backing = context.allocator}
	s: Stream
	testing.expect(t, !stream_init(&s, mem.Allocator{limited_proc, &l}))
	testing.expect(t, s.payload == nil)
}

@(test)
partition_independence_and_single_flush :: proc(t: ^testing.T) {
	pcm: [1000]i16
	for &s, i in pcm {
		s = i < 500 ? i16(300) : i16(0)
	}
	whole, parts: Captured
	defer captured_destroy(&whole)
	defer captured_destroy(&parts)
	for step, round in ([]int{1000, 7}) {
		target := round == 0 ? &whole : &parts
		d: Detector
		testing.expect(t, detector_init(&d, test_config()))
		for at := 0; at < len(pcm); at += step {
			testing.expect(t, detector_push(&d, pcm[at:min(at + step, len(pcm))], capture_sink, target))
		}
		testing.expect(t, detector_flush(&d, capture_sink, target))
		testing.expect(t, detector_flush(&d, capture_sink, target))
		detector_destroy(&d)
	}
	testing.expect_value(t, len(whole.lengths), 1)
	testing.expect_value(t, len(parts.lengths), 1)
	testing.expect(t, string_of(whole.all[:]) == string_of(parts.all[:]))
}

@(private = "file")
string_of :: proc(v: []i16) -> string {
	return string((cast([^]u8)raw_data(v))[:len(v) * 2])
}

@(test)
argument_admission :: proc(t: ^testing.T) {
	req, err := parse({"listen", "--inbox", "a", "--inbox=b", "--threshold-db", "-40", "--retain-seconds", "0"})
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.inbox, "b")
	testing.expect_value(t, req.config.threshold_db, f64(-40))
	testing.expect_value(t, req.config.pre_roll_ms, u64(400))
	testing.expect_value(t, req.voice_processing, true)
	testing.expect_value(t, req.retain_seconds, u64(0))

	refused := []struct {
		args: []string,
		want: Parse_Error,
	} {
		{{}, .Operation},
		{{"play"}, .Operation},
		{{"devices", "--inbox", "x"}, .Unknown_Option},
		{{"devices", "extra"}, .Extra_Operand},
		{{"listen"}, .Missing_Inbox},
		{{"listen", "--inbox"}, .Missing_Value},
		{{"listen", "--inbox="}, .Missing_Value},
		{{"listen", "--device", "-x"}, .Missing_Value},
		{{"listen", "--bogus", "1"}, .Unknown_Option},
		{{"listen", "--threshold-db", "NaN"}, .Invalid_Threshold},
		{{"listen", "--threshold-db", "inf"}, .Invalid_Threshold},
		{{"listen", "--threshold-db", "0.5"}, .Invalid_Threshold},
		{{"listen", "--threshold-db=-120.1"}, .Invalid_Threshold},
		{{"listen", "--voice-processing", "yes"}, .Invalid_Processing},
		{{"listen", "--silence-ms", "bad"}, .Invalid_Number},
		{{"listen", "--silence-ms", "18446744073709551616"}, .Invalid_Number},
		{{"listen", "--max-utterance-ms", "0"}, .Zero_Maximum},
		{{"listen", "--max-utterance-ms", "600001"}, .Maximum_Too_Long},
	}
	for c in refused {
		_, got := parse(c.args)
		testing.expect_value(t, got, c.want)
	}
	_, at_limit := parse({"listen", "--inbox", "x", "--max-utterance-ms", "600000", "--silence-ms", "18446744073709551615"})
	testing.expect_value(t, at_limit, Parse_Error.None)
	many: [MAX_TAIL_TOKENS + 1]string
	for &m in many {m = "--help"}
	many[0] = "listen"
	_, over := parse(many[:])
	testing.expect_value(t, over, Parse_Error.Too_Many_Arguments)
	_, exact := parse(many[:MAX_TAIL_TOKENS])
	testing.expect_value(t, exact, Parse_Error.None)
	long := strings.repeat("x", MAX_TOKEN_BYTES + 1)
	defer delete(long)
	_, too_long := parse({"listen", "--inbox", long})
	testing.expect_value(t, too_long, Parse_Error.Argument_Too_Long)
	_, fits := parse({"listen", "--inbox", long[:MAX_TOKEN_BYTES]})
	testing.expect_value(t, fits, Parse_Error.None)
}

@(test)
platform_decision_for_both_operations :: proc(t: ^testing.T) {
	testing.expect_value(t, unavailable_reason(.Darwin), "")
	testing.expect_value(t, unavailable_reason(.Linux), "microphone capture is not available on Linux")
	testing.expect_value(t, unavailable_reason(.Other), "microphone capture is not available on this platform")
	testing.expect_value(t, operation_name(.Devices), "devices")
	testing.expect_value(t, operation_name(.Listen), "listen")
}

@(test)
frame_lengths_and_fragmentation :: proc(t: ^testing.T) {
	for n in ([]u32{2, 4, MAX_FRAME_BYTES}) {testing.expect(t, frame_length_ok(n))}
	for n in ([]u32{0, 1, 3, MAX_FRAME_BYTES + 1, MAX_FRAME_BYTES + 2, max(u32)}) {testing.expect(t, !frame_length_ok(n))}
	wire := "{\"protocol\":1,\"sampleRate\":16000,\"channels\":1,\"format\":\"s16le\"}\n\x04\x00\x00\x00\x01\x00\xff\xff"
	data := transmute([]u8)string(wire)
	for step in 1 ..= len(data) {
		s: Stream
		testing.expect(t, stream_init(&s))
		admitted, frames := 0, 0
		samples: [4]i16
		for at := 0; at < len(data); {
			used, ev := stream_feed(&s, data[at:min(at + step, len(data))])
			at += used
			#partial switch ev {
			case .Admitted: admitted += 1
			case .Frame:
				frames += 1
				testing.expect_value(t, stream_samples(&s, 0, samples[:]), 2)
				testing.expect_value(t, samples[0], i16(1))
				testing.expect_value(t, samples[1], i16(-1))
			case .Bad_Header, .Bad_Length: testing.fail_now(t, "refused a valid stream")
			}
		}
		testing.expect_value(t, admitted, 1)
		testing.expect_value(t, frames, 1)
		testing.expect(t, stream_at_boundary(&s))
		stream_destroy(&s)
	}
}

@(test)
header_and_inventory_validation :: proc(t: ^testing.T) {
	good := `{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le","extra":[1,{"a":null}]}`
	testing.expect(t, header_ok(transmute([]u8)string(good)))
	bad := []string {
		`{"protocol":2,"sampleRate":16000,"channels":1,"format":"s16le"}`,
		`{"protocol":1.0,"sampleRate":16000,"channels":1,"format":"s16le"}`,
		`{"protocol":"1","sampleRate":16000,"channels":1,"format":"s16le"}`,
		`{"protocol":1,"sampleRate":16000,"channels":2,"format":"s16le"}`,
		`{"protocol":1,"sampleRate":16000,"channels":1}`,
		`{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"} x`,
		`[]`,
	}
	for b in bad {testing.expect(t, !header_ok(transmute([]u8)b))}

	input := `[{"uid":"a\"b","default":false,"name":"日本","z":1},{"name":"m","uid":"u","default":true}]`
	text, ok := render_inventory(transmute([]u8)string(input))
	testing.expect(t, ok)
	defer delete(text)
	testing.expect_value(t, text, "{\"isDefault\":false,\"name\":\"日本\",\"uid\":\"a\\\"b\"}\n{\"isDefault\":true,\"name\":\"m\",\"uid\":\"u\"}\n")
	empty, empty_ok := render_inventory(transmute([]u8)string("[]"))
	testing.expect(t, empty_ok)
	testing.expect_value(t, empty, "\n")
	delete(empty)
	for b in ([]string{`{}`, `[{}]`, `[{"uid":1,"name":"n","default":true}]`, `[{"uid":"u","name":"n","default":1}]`, `[] []`, `[`}) {
		_, refused_ok := render_inventory(transmute([]u8)b)
		testing.expect(t, !refused_ok)
	}
}

@(test)
wav_and_announcement_bytes :: proc(t: ^testing.T) {
	bytes, ok := wav_bytes({1, -1})
	testing.expect(t, ok)
	defer delete(bytes)
	want := "RIFF\x28\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data\x04\x00\x00\x00\x01\x00\xff\xff"
	testing.expect_value(t, string(bytes), want)
	_, over := wav_header(MAX_WAV_SAMPLES + 1)
	testing.expect(t, !over)
	testing.expect_value(t, peak_db({0, 0}), f64(-120))
	testing.expect_value(t, peak_db({min(i16)}), f64(0))
	WANT :: "{\"durationMs\":30,\"path\":\"/a\\nb\",\"peakDb\":-120.0}\n"
	line := render_line(480, "/a\nb", -120)
	defer delete(line)
	testing.expect_value(t, line, WANT)
	checked, checked_ok := render_line_checked(480, "/a\nb", -120, context.allocator)
	testing.expect(t, checked_ok)
	defer delete(checked)
	testing.expect_value(t, checked, WANT)

	// Without memory the checked path says so and the public one is empty.
	denied := Limited{backing = context.allocator}
	a := mem.Allocator{limited_proc, &denied}
	refused, refused_ok := render_line_checked(480, "/a\nb", -120, a)
	testing.expect(t, !refused_ok)
	testing.expect_value(t, refused, "")
	testing.expect_value(t, render_line(480, "/a\nb", -120, a), "")
	testing.expect_value(t, denied.live, 0)
}

@(test)
retention_selection :: proc(t: ^testing.T) {
	second := i128(1_000_000_000)
	entries := []Entry {
		{name = "voice-b.wav", mtime_ns = 10 * second},
		{name = "voice-a.wav", mtime_ns = 10 * second},
		{name = "voice-old.wav", mtime_ns = 9 * second},
		{name = "voice-new.wav", mtime_ns = 11 * second},
	}
	// Age equal to the limit is kept. Ties break by name.
	prune_select(entries, 70 * second, Retention{max_age_ns = 60 * second, max_count = 2})
	testing.expect_value(t, entries[0].name, "voice-old.wav")
	testing.expect(t, entries[0].remove)
	testing.expect_value(t, entries[1].name, "voice-a.wav")
	testing.expect(t, entries[1].remove)
	testing.expect(t, !entries[2].remove && !entries[3].remove)
	prune_select(entries, 1000 * second, retention_of(0))
	for e in entries {testing.expect(t, !e.remove)}
	testing.expect_value(t, retention_of(600).max_count, MAX_INBOX_FILES)
	testing.expect(t, segment_name_ok("voice-1.wav"))
	for n in ([]string{"voice-1.txt", "x.wav", "voice-/a.wav"}) {testing.expect(t, !segment_name_ok(n))}
}

@(test)
teardown_and_flush_decisions :: proc(t: ^testing.T) {
	live := Ownership{spawned = true, stdout_open = true, stderr_open = true}
	testing.expect(t, release_plan(live) == bit_set[Release]{.Close_Stdout, .Close_Stderr, .Reap})
	testing.expect(t, release_plan(Ownership{spawned = true, reaped = true}) == bit_set[Release]{})
	// Partly closed: only what is still owed.
	testing.expect(t, release_plan(Ownership{spawned = true, stderr_open = true}) == bit_set[Release]{.Close_Stderr, .Reap})
	for stop in Stop {testing.expect_value(t, stop_flushes(stop), stop == .Clean_End || stop == .Cancelled)}
}
