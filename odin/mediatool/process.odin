package mediatool

import "base:intrinsics"
import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

Outcome :: enum u8 {Refused, Ok, Failed, Stopped, Uncertain}
Capture :: struct {stdout, stderr: []u8, outcome: Outcome}
Product :: enum u8 {Frame, Segment}

// run borrows the exact staged snapshot until its guest and all mounts are
// joined or have been retained for recovery. Its allocator belongs to one call.
Run_Guest :: proc(ctx: rawptr, admitted: ^Admission, call: ^Call, snapshot: []u8,
                  deadline: time.Tick, alive: proc(rawptr) -> bool, live_ctx: rawptr, a: mem.Allocator) -> Capture

Worker :: struct {
	ctx: rawptr,
	run: Run_Guest,
	admitted: Admission,
	work_ctx: rawptr,
	alive: proc(rawptr) -> bool,
	emit: proc(rawptr, Product, u32, u32, []u8) -> bool,
	input: []u8,
	deadline: time.Tick,
	a: mem.Allocator,
}

Frames :: struct {interval, threshold: f64, width: int}
Segments :: struct {target, noise_db, silence_min: f64}

@(private)
live :: proc(w: ^Worker) -> bool {
	return w.alive != nil && time.tick_diff(time.tick_now(), w.deadline) > 0 && w.alive(w.work_ctx)
}

@(private)
invoke :: proc(w: ^Worker, op: Operation, selected: Options, a: mem.Allocator) -> Capture {
	if !live(w) {return {outcome = .Stopped}}
	buffer: [256]u8
	call, ok := build_call(op, selected, &buffer)
	if !ok {return {outcome = .Refused}}
	result := w.run(w.ctx, &w.admitted, &call, w.input, w.deadline, w.alive, w.work_ctx, a)
	if result.outcome != .Ok {return {outcome = result.outcome}}
	if !live(w) {return {outcome = .Stopped}}
	if len(result.stdout) > call.stdout_cap || len(result.stderr) > call.stderr_cap {return {outcome = .Failed}}
	return result
}

@(private)
Media_Info :: struct {
	streams: []struct {codec_type: string},
	format: struct {duration: string},
}

@(private)
duration :: proc(w: ^Worker, role: string) -> (f64, Outcome) {
	if w == nil || w.run == nil || w.emit == nil || w.admitted.identity.digest == {} ||
	   !valid_image_id(w.admitted.profile.target.image) ||
	   len(w.input) == 0 || len(w.input) > 64 * 1024 * 1024 {return 0, .Refused}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, w.a, w.a)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	result := invoke(w, .Probe, {}, a)
	if result.outcome != .Ok {return 0, result.outcome}
	info: Media_Info
	if !utf8.valid_string(string(result.stdout)) || json.unmarshal(result.stdout, &info, .JSON, a) != nil ||
	   len(info.streams) == 0 || len(info.streams) > 128 {return 0, .Failed}
	n, ok := strconv.parse_f64(info.format.duration)
	if !ok || !(0 < n && n <= MAX_DURATION) {return 0, .Failed}
	for stream in info.streams {
		if stream.codec_type == role {return n, .Ok}
	}
	return 0, .Failed
}

@(private)
frame_hash :: proc(frame: []u8) -> [4]u64 {
	code: [4]u64
	for y in 0 ..< 16 {
		for x in 0 ..< 16 {
			if frame[y * 17 + x] > frame[y * 17 + x + 1] {
				bit := y * 16 + x
				code[bit / 64] |= u64(1) << uint(bit % 64)
			}
		}
	}
	return code
}

@(private)
frame_distance :: proc(a, b: [4]u64) -> f64 {
	n := 0
	for v, i in a {n += int(intrinsics.count_ones(v ~ b[i]))}
	return f64(n) / 256
}

video_frames :: proc(w: ^Worker, options: Frames) -> Outcome {
	if !(1 <= options.interval && options.interval <= 600 && 0 <= options.threshold && options.threshold <= 1) ||
	   options.width < 2 || options.width > 7680 {return .Refused}
	length, ready := duration(w, "video")
	if ready != .Ok {return ready}
	count := int(math.ceil(length / options.interval)) + 1
	if count > MAX_VIDEO_SAMPLES {return .Failed}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, w.a, w.a)
	defer mem.dynamic_arena_destroy(&arena)
	gray := invoke(w, .Gray, {interval = options.interval, samples = count}, mem.dynamic_arena_allocator(&arena))
	if gray.outcome != .Ok {return gray.outcome}
	if len(gray.stdout) == 0 || len(gray.stdout) % FRAME_BYTES != 0 {return .Failed}
	selected: [MAX_PRODUCTS]f64
	total := 0
	previous: [4]u64
	for i in 0 ..< len(gray.stdout) / FRAME_BYTES {
		code := frame_hash(gray.stdout[i * FRAME_BYTES:][:FRAME_BYTES])
		if total != 0 && frame_distance(code, previous) <= options.threshold {continue}
		if total == len(selected) {return .Failed}
		at := f64(i) * options.interval
		if at >= length {break}
		selected[total] = at
		total += 1
		previous = code
	}
	if total == 0 {return .Failed}
	for at in selected[:total] {
		frame_arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&frame_arena, w.a, w.a)
		defer mem.dynamic_arena_destroy(&frame_arena)
		capture := invoke(w, .Frame, {at = at, width = options.width}, mem.dynamic_arena_allocator(&frame_arena))
		if capture.outcome != .Ok {return capture.outcome}
		if !jpeg_valid(capture.stdout, options.width) {return .Failed}
		ms := u32(at * 1000)
		if !live(w) {return .Stopped}
		if !w.emit(w.work_ctx, .Frame, ms, ms, capture.stdout) {return .Failed}
	}
	return .Ok
}

@(private)
Interval :: struct {start, end: f64}

@(private)
SILENCE_POINTS :: 100_000

@(private)
silence_midpoints :: proc(text: string, limit: f64, out: []f64) -> (int, bool) {
	if !utf8.valid_string(text) {return 0, false}
	rest := text
	count := 0
	start := -1.0
	previous := 0.0
	for len(rest) > 0 {
		line := receive_line(&rest)
		if !strings.has_prefix(line, "[silencedetect @ ") {continue}
		at := strings.index(line, "] ")
		if at < 0 {return 0, false}
		body := line[at + 2:]
		is_start := strings.has_prefix(body, "silence_start: ")
		is_end := strings.has_prefix(body, "silence_end: ")
		if !is_start && !is_end {continue}
		lead := len("silence_start: ") if is_start else len("silence_end: ")
		values := body[lead:]
		n, ok := strconv.parse_f64(first_word(&values))
		if !ok || !(n >= previous && n <= limit + 0.001) {return 0, false}
		n = min(n, limit)
		if is_start {
			if start >= 0 {return 0, false}
			start = n
		} else {
			if start < 0 || n < start || count == len(out) {return 0, false}
			out[count] = start + (n - start) / 2
			count += 1
			start = -1
		}
		previous = n
	}
	if start >= 0 {
		if count == len(out) {return 0, false}
		out[count] = start + (limit - start) / 2
		count += 1
	}
	return count, true
}

@(private)
segment_bounds :: proc(length, target: f64, points: []f64, out: ^[MAX_PRODUCTS]Interval) -> (int, bool) {
	start := 0.0
	count := 0
	for cursor := target; cursor < length; cursor += target {
		end, distance := cursor, target * 0.2 + 1
		for at in points {
			d := abs(at - cursor)
			if at > start && d <= target * 0.2 && d < distance {end, distance = at, d}
		}
		if end <= start || end > length || count == len(out) {return 0, false}
		out[count] = {start, end}
		count += 1
		start = end
	}
	if count > 0 && length - start < target * 0.25 {
		out[count - 1].end = length
		return count, true
	}
	if count == len(out) || length <= start {return 0, false}
	out[count] = {start, length}
	return count + 1, true
}

audio_segments :: proc(w: ^Worker, options: Segments) -> Outcome {
	if !(30 <= options.target && options.target <= 600 &&
	     -100 <= options.noise_db && options.noise_db <= 0 &&
	     0.05 <= options.silence_min && options.silence_min <= 10) {return .Refused}
	length, ready := duration(w, "audio")
	if ready != .Ok {return ready}
	if math.ceil(length / options.target) > MAX_PRODUCTS + 1 {return .Failed}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, w.a, w.a)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	silence := invoke(w, .Silence, {noise_db = options.noise_db, silence_min = options.silence_min}, a)
	if silence.outcome != .Ok {return silence.outcome}
	points, err := make([]f64, SILENCE_POINTS, a)
	if err != nil {return .Failed}
	count, read := silence_midpoints(string(silence.stderr), length, points)
	if !read {return .Failed}
	segments: [MAX_PRODUCTS]Interval
	n, bounded := segment_bounds(length, options.target, points[:count], &segments)
	if !bounded {return .Failed}
	for part in segments[:n] {
		clip_arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&clip_arena, w.a, w.a)
		defer mem.dynamic_arena_destroy(&clip_arena)
		clip := invoke(w, .Cut, {at = part.start, duration = part.end - part.start}, mem.dynamic_arena_allocator(&clip_arena))
		if clip.outcome != .Ok {return clip.outcome}
		if !mp3_valid(clip.stdout) {return .Failed}
		start, end := u32(part.start * 1000), u32(part.end * 1000)
		if start >= end {return .Failed}
		if !live(w) {return .Stopped}
		if !w.emit(w.work_ctx, .Segment, start, end, clip.stdout) {return .Failed}
	}
	return .Ok
}
