package telemetry

// The bounded recorder of one run trace. One thread owns a Recorder; there is
// no lock. A nil recorder accepts every call and records nothing.

import "core:crypto"
import "core:mem"
import "core:time"

MAX_OPEN :: 8
NAME_BYTES :: 160 // "step " and 128 bytes, with room
SHORT_BYTES :: 80
COMPONENT_BYTES :: 16

// Identifies one attempt of one step.
Key :: struct {
	serial, step: u32,
	attempt:      u64,
}

// Unix nanoseconds. A nil now reads the wall clock.
Clock :: struct {
	ctx: rawptr,
	now: proc(ctx: rawptr) -> u64,
}

// Random identifiers. A nil fill uses the system source.
Ids :: struct {
	ctx:  rawptr,
	fill: proc(ctx: rawptr, dst: []u8),
}

Text :: struct($N: int) {
	b: [N]u8,
	n: int,
}

Span :: struct {
	id, parent:        [8]u8,
	root:              bool,
	start, end, count: u64,
	name:              Text(NAME_BYTES),
	operation, error:  Text(SHORT_BYTES),
	component:         Text(COMPONENT_BYTES),
	status:            string, // lifetime: a constant of the program, never freed
}

Open :: struct {
	used: bool,
	key:  Key,
	span: Span,
}

Recorder :: struct {
	allocator: mem.Allocator,
	capacity:  int,
	spans:     [dynamic]Span, // owned; a ring once len == capacity
	head:      int, // index of the oldest span
	dropped:   u64,
	begun:     u64,
	trace:     [16]u8,
	root:      Span,
	running:   bool,
	open:      [MAX_OPEN]Open,
	clock:     Clock,
	ids:       Ids,
}

// Starts the root span "noko workflow <verb>". Allocates nothing. False for a
// capacity below one, leaving r zero.
recorder_open :: proc(r: ^Recorder, capacity: int, verb: string, run_id: u64, a: mem.Allocator, clock := Clock{}, ids := Ids{}) -> bool {
	r^ = {}
	if capacity < 1 {return false}
	spans, err := make([dynamic]Span, 0, 0, a)
	if err != nil {return false}
	r.spans = spans
	r.allocator = a
	r.capacity = capacity
	r.clock = clock
	r.ids = ids
	fill_id(r, r.trace[:])
	fill_id(r, r.root.id[:])
	r.root.root = true
	r.root.start = now(r)
	text_append(&r.root.name, "noko workflow ")
	text_append(&r.root.name, verb)
	digits: [20]u8
	text_set(&r.root.operation, verb)
	text_append(&r.root.operation, " ")
	text_append(&r.root.operation, decimal(digits[:], run_id))
	text_set(&r.root.component, "workflow")
	r.running = true
	return true
}

// Opens the span of one attempt. A key that is open already changes nothing.
step_begin :: proc(r: ^Recorder, key: Key, step_id, component: string) {
	if r == nil || !r.running {return}
	free := -1
	for &entry, i in r.open {
		if entry.used && entry.key == key {return}
		if !entry.used && free < 0 {free = i}
	}
	saturate(&r.begun, 1)
	if free < 0 {
		saturate(&r.dropped, 1)
		return
	}
	span: Span
	fill_id(r, span.id[:])
	span.parent = r.root.id
	span.start = now(r)
	span.count = key.attempt
	text_append(&span.name, "step ")
	span.name.n += scrub(span.name.b[span.name.n:], step_id)
	text_set(&span.operation, "step")
	lower_set(&span.component, component)
	r.open[free] = {used = true, key = key, span = span}
}

// Ends the span of an open attempt. error is copied and is empty on success.
// status must be a constant of the program.
step_end :: proc(r: ^Recorder, key: Key, status, error: string) {
	if r == nil || !r.running {return}
	for &entry in r.open {
		if entry.used && entry.key == key {
			finish(r, &entry, status, error)
			return
		}
	}
}

// Ends every open step with the same status.
steps_end :: proc(r: ^Recorder, status, error: string) {
	if r == nil || !r.running {return}
	for &entry in r.open {
		if entry.used {finish(r, &entry, status, error)}
	}
}

// Ends the steps still open as unknown, stores the root last and stops
// recording. A second call changes nothing.
run_end :: proc(r: ^Recorder, status, error: string) {
	if r == nil || !r.running {return}
	steps_end(r, "unknown", "unknown")
	r.root.count = r.begun
	r.root.end = max(now(r), r.root.start)
	r.root.status = status
	text_set(&r.root.error, error)
	store(r, r.root)
	r.running = false
}

recorder_len :: proc(r: ^Recorder) -> int {
	return 0 if r == nil else len(r.spans)
}

// The i-th stored span, 0 being the oldest. Valid until the next change. nil
// outside the range.
recorder_at :: proc(r: ^Recorder, i: int) -> ^Span {
	if r == nil || i < 0 || i >= len(r.spans) {return nil}
	return &r.spans[(r.head + i) % len(r.spans)]
}

// Safe on a zero value and twice.
recorder_destroy :: proc(r: ^Recorder) {
	if r == nil {return}
	delete(r.spans)
	r^ = {}
}

@(private)
finish :: proc(r: ^Recorder, entry: ^Open, status, error: string) {
	span := entry.span
	entry^ = {}
	span.end = max(now(r), span.start)
	span.status = status
	text_set(&span.error, error)
	store(r, span)
}

// A full ring overwrites its oldest span. A failed growth loses the new one.
@(private)
store :: proc(r: ^Recorder, span: Span) {
	if len(r.spans) < r.capacity {
		if _, err := append(&r.spans, span); err != nil {
			saturate(&r.dropped, 1)
		}
		return
	}
	r.spans[r.head] = span
	r.head = (r.head + 1) % r.capacity
	saturate(&r.dropped, 1)
}

@(private)
saturate :: proc "contextless" (value: ^u64, add: u64) {
	value^ = max(u64) if value^ > max(u64) - add else value^ + add
}

@(private)
now :: proc(r: ^Recorder) -> u64 {
	if r.clock.now != nil {return r.clock.now(r.clock.ctx)}
	return u64(max(time.time_to_unix_nano(time.now()), 0))
}

// An identifier of only zero bytes is invalid in OTLP.
@(private)
fill_id :: proc(r: ^Recorder, dst: []u8) {
	if r.ids.fill != nil {
		r.ids.fill(r.ids.ctx, dst)
	} else {
		crypto.rand_bytes(dst)
	}
	for b in dst {
		if b != 0 {return}
	}
	dst[len(dst) - 1] = 1
}

@(private)
text_set :: proc "contextless" (t: ^Text($N), s: string) {
	t.n = copy(t.b[:], s)
}

@(private)
text_append :: proc "contextless" (t: ^Text($N), s: string) {
	t.n += copy(t.b[t.n:], s)
}

// ASCII lower case, cut to the size of t.
@(private)
lower_set :: proc "contextless" (t: ^Text($N), s: string) {
	text_set(t, s)
	for i in 0 ..< t.n {
		if t.b[i] >= 'A' && t.b[i] <= 'Z' {t.b[i] += 32}
	}
}

// Borrows buf, which holds at least 20 bytes.
@(private)
decimal :: proc "contextless" (buf: []u8, value: u64) -> string {
	v := value
	at := len(buf)
	for {
		at -= 1
		buf[at] = '0' + u8(v % 10)
		v /= 10
		if v == 0 {break}
	}
	return string(buf[at:])
}

// Borrows the text of t.
text_of :: proc "contextless" (t: ^Text($N)) -> string {
	return string(t.b[:t.n])
}
