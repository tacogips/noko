#+test
#+build darwin
package appservice

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
LIMIT :: 10 * time.Second

@(private = "file")
Probe :: struct {
	signal:    Signal,
	ran:       sync.Sema, // one post per run
	gate:      sync.Sema, // for a service that ignores its signal
	runs:      int, // atomic
	results:   []string, // result of run n, the last one repeats
	hold_from: int, // runs from this one on wait for the stop; -1 never
	deaf:      bool, // wait on gate instead of the signal
}

@(private = "file")
probe_run :: proc(data: rawptr, signal: ^Signal) -> string {
	p := (^Probe)(data)
	n := sync.atomic_add(&p.runs, 1)
	sync.sema_post(&p.ran)
	if p.deaf {
		sync.sema_wait_with_timeout(&p.gate, LIMIT)
		return ""
	}
	if p.hold_from >= 0 && n >= p.hold_from {
		for signal_wait(signal, 10_000) == .Notified {}
		return ""
	}
	if len(p.results) == 0 {return ""}
	return p.results[min(n, len(p.results) - 1)]
}

@(private = "file")
service :: proc(p: ^Probe, name: string, policy: Policy) -> Service {
	return Service{name = name, policy = policy, run = probe_run, data = p, signal = &p.signal}
}

@(private = "file")
ran :: proc(t: ^testing.T, p: ^Probe, times: int) -> bool {
	for _ in 0 ..< times {
		if !testing.expect(t, sync.sema_wait_with_timeout(&p.ran, LIMIT), "the service did not run") {return false}
	}
	return true
}

// False when the thread of the slot did not finish within LIMIT.
@(private = "file")
finished_in_time :: proc(s: ^Supervisor, index: int) -> bool {
	start := time.tick_now()
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	for !s.slots[index].finished {
		left := LIMIT - time.tick_since(start)
		if left <= 0 {return false}
		sync.cond_wait_with_timeout(&s.done, &s.mutex, left)
	}
	return true
}

@(private = "file")
cstr :: proc(text: string) -> cstring {return strings.clone_to_cstring(text, context.temp_allocator)}

// A private folder made by this call. False, with nothing for the caller to
// remove, when TMPDIR cannot be resolved or the folder is already there.
@(private = "file")
folder :: proc(label: string) -> (string, bool) {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" {base = "."}
	spelled, serr := strings.clone_to_cstring(base, context.temp_allocator)
	if serr != nil {return "", false}
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(spelled, raw_data(resolved[:]))
	if real == nil {return "", false}
	dir := fmt.aprintf("%s/appservice-%s-%d", string(real), label, posix.getpid(), allocator = context.temp_allocator)
	made, derr := strings.clone_to_cstring(dir, context.temp_allocator)
	if derr != nil || posix.mkdir(made, transmute(posix.mode_t)u16(0o700)) != .OK {return "", false}
	return dir, true
}

// The test removes the few files a supervisor can leave.
@(private = "file")
erase :: proc(dir: string) {
	for name in ([]string{"supervisor.jsonl", "supervisor.jsonl.1", "supervisor.lock", "target"}) {
		posix.unlink(cstr(fmt.tprintf("%s/%s", dir, name)))
	}
	posix.rmdir(cstr(dir))
}

// The caller owns the descriptor until it gives it to open, which consumes it
// also when it fails.
@(private = "file")
log_fd :: proc(dir: string) -> (posix.FD, bool) {
	fd := posix.open(cstr(dir), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	return fd, fd >= 0
}

// A supervisor that logs into dir; false with no descriptor left open.
@(private = "file")
logging :: proc(dir: string, timing: Timing) -> (^Supervisor, bool) {
	fd, ok := log_fd(dir)
	if !ok {return nil, false}
	return open(fd, timing, context.allocator)
}

// How much of a file or log was observed. Only .Whole carries a result; .Absent
// is a file that was never made.
@(private = "file")
Seen :: enum u8 {
	Whole,
	Absent,
	Unread,
	Malformed,
	Refused,
}

@(private = "file")
read_text :: proc(path: string) -> (string, Seen) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err == os.General_Error.Not_Exist {return "", .Absent}
	if err != nil {return "", .Unread}
	return string(data), .Whole
}

// The text of a file that must be there and readable.
@(private = "file")
text_of :: proc(t: ^testing.T, path: string, loc := #caller_location) -> string {
	text, seen := read_text(path)
	testing.expect_value(t, seen, Seen.Whole, loc = loc)
	return text
}

@(private = "file")
log_path :: proc(dir: string) -> string {return fmt.tprintf("%s/supervisor.jsonl", dir)}

@(private = "file")
Line :: struct {
	event, detail, name: string, // detail "" stands for null
}

// Holds a service thread just before it finishes.
@(private = "file")
Gate :: struct {
	reached, release: sync.Sema,
	expired:          bool, // atomic: the thread went on without a release
}

@(private = "file")
gate_wait :: proc(data: rawptr) {
	g := (^Gate)(data)
	sync.sema_post(&g.reached)
	if !sync.sema_wait_with_timeout(&g.release, LIMIT) {sync.atomic_store(&g.expired, true)}
}

@(private = "file")
STUCK_REPORT :: "appservice fixture: a service thread did not stop, exiting before its owners end"

// Printed by terminal_timeout_exits once its thread has reached the gate, so
// that verify:app-shell cannot take a timeout of another kind for the held one.
@(private = "file")
WORKER_HELD :: "appservice fixture: the worker is held"

// One supervisor of a test with what its threads borrow. Every test defers
// settle in the scope that owns the probes and the gate, after erase.
@(private = "file")
Rig :: struct {
	s:        ^Supervisor, // nil once a shutdown returned true, which freed it
	gate:     ^Gate, // lifetime: nil, or borrowed by the threads until settle joined them
	deaf:     ^Probe, // lifetime: as gate
	single:   Probe,  // lifetime: borrowed until settle joins the worker
	started:  int,
	released: bool,
	waits:    int, // waits for a slot to finish
	joined:   int, // shutdowns that returned true
	// For the controls.
	refuse_at: int, // the spawn with this number, from 1, is refused; 0 none
	grace_ms:  int, // of settle; 0 is LIMIT
	stuck:     bool, // settle releases nothing
}

// Opens the supervisor, logging into dir or without a log for "". False leaves
// nothing open.
@(private = "file")
rigged :: proc(t: ^testing.T, r: ^Rig, dir: string, timing: Timing = {1, 4}) -> bool {
	ok: bool
	if dir == "" {
		r.s, ok = open(-1, timing, context.allocator)
	} else {
		r.s, ok = logging(dir, timing)
	}
	return testing.expect(t, ok)
}

// An injected refusal answers as spawn does when no thread can be made: nothing
// is started and nothing may be waited for.
@(private = "file")
start_in :: proc(t: ^testing.T, r: ^Rig, service: Service) -> bool {
	if r.refuse_at == r.started + 1 {return false}
	if !testing.expect_value(t, spawn(r.s, service), Spawn_Error.None) {return false}
	r.started += 1
	return true
}

@(private = "file")
await_slot :: proc(t: ^testing.T, r: ^Rig, index: int) -> bool {
	r.waits += 1
	return testing.expect(t, finished_in_time(r.s, index), "the service did not finish")
}

// Lets a held thread go on. One permit, also for a thread that arrives later.
@(private = "file")
release_held :: proc(r: ^Rig) {
	if r.released || r.started == 0 || r.stuck {return}
	r.released = true
	if r.gate != nil {sync.sema_post(&r.gate.release)}
	if r.deaf != nil {sync.sema_post(&r.deaf.gate)}
}

// The only way a supervisor ends. One bounded shutdown joins every thread. When
// it fails a thread still borrows the caller's stack, so the process exits
// before anything unwinds or is erased.
@(private = "file")
settle :: proc(r: ^Rig) {
	if r.s == nil {return}
	release_held(r)
	grace := r.grace_ms
	if grace == 0 {grace = int(LIMIT / time.Millisecond)}
	if !shutdown(r.s, grace) {
		// Each marker starts a line of its own, whatever the runner wrote.
		fmt.eprint("\n" + STUCK_REPORT + "\n")
		posix._exit(1)
	}
	r.s = nil
	r.joined += 1
}

// A shutdown that must give up because a thread is held. An unexpected true
// freed the supervisor, which is recorded so that nothing touches it again.
@(private = "file")
gives_up :: proc(t: ^testing.T, r: ^Rig) -> bool {
	if !shutdown(r.s, 20) {return true}
	r.s = nil
	r.joined += 1
	return testing.expect(t, false, "the shutdown did not wait for the held thread")
}

// The records of a log. Every record ends with a newline, so a cut tail is
// refused, as is a zero byte, which the parser would take as the end of the
// text, and any record the supervisor would not write. Nothing is returned
// unless all of it was taken. a is an arena of the caller.
@(private = "file")
parse_lines :: proc(text: string, a: mem.Allocator) -> ([dynamic]Line, Seen) {
	if text != "" && !strings.has_suffix(text, "\n") {return nil, .Malformed}
	if strings.index_byte(text, 0) >= 0 {return nil, .Malformed}
	out, made := make([dynamic]Line, a)
	if made != nil {return nil, .Refused}
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		if !json.is_valid(transmute([]u8)raw) {return nil, .Malformed}
		value, err := json.parse(transmute([]u8)raw, .JSON, true, context.temp_allocator)
		object, is_object := value.(json.Object)
		if err != .None || !is_object || len(object) != 3 {return nil, .Malformed}
		line: Line
		has_event, has_name: bool
		line.event, has_event = object["event"].(json.String)
		line.name, has_name = object["name"].(json.String)
		if !has_event || !has_name {return nil, .Malformed}
		#partial switch v in object["detail"] {
		case json.String:
			line.detail = v
		case json.Null:
		case:
			return nil, .Malformed
		}
		added, grew := append(&out, line)
		if grew != nil || added != 1 {return nil, .Refused}
	}
	return out, .Whole
}

@(private = "file")
lines_of :: proc(dir: string) -> ([dynamic]Line, Seen) {
	text, seen := read_text(log_path(dir))
	if seen != .Whole {return nil, seen}
	return parse_lines(text, context.temp_allocator)
}

// "event" or "event:detail" for each record, in order. a is an arena of the
// caller; a short write gives no text.
@(private = "file")
render :: proc(lines: []Line, a: mem.Allocator) -> (string, Seen) {
	b, made := strings.builder_make(a)
	if made != nil {return "", .Refused}
	for line, i in lines {
		parts := [?]string{" " if i > 0 else "", line.event, ":" if line.detail != "" else "", line.detail}
		for part in parts {
			if strings.write_string(&b, part) != len(part) {return "", .Refused}
		}
	}
	return strings.to_string(b), .Whole
}

@(private = "file")
events_of :: proc(dir: string) -> (string, Seen) {
	lines, seen := lines_of(dir)
	if seen != .Whole {return "", seen}
	return render(lines[:], context.temp_allocator)
}

// Fails unless the whole log was read and holds exactly these events.
@(private = "file")
expect_events :: proc(t: ^testing.T, dir, want: string, loc := #caller_location) {
	got, seen := events_of(dir)
	testing.expect_value(t, seen, Seen.Whole, loc = loc)
	testing.expect_value(t, got, want, loc = loc)
}

// Grants `left` requests for memory and refuses every later one.
@(private = "file")
Budget :: struct {
	left:    int,
	backing: mem.Allocator, // lifetime: outlives the budget's users
}

@(private = "file")
budget_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left <= 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
file_mode :: proc(path: string) -> u32 {
	st: posix.stat_t
	if posix.lstat(cstr(path), &st) != .OK {return 0}
	return u32(transmute(posix._mode_t)st.st_mode) & 0o170777
}

@(test)
never_runs_once :: proc(t: ^testing.T) {
	dir, made := folder("never")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	p := Probe{results = {"boom"}, hold_from = -1}
	r: Rig
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: joins the thread that borrows p
	if !start_in(t, &r, service(&p, "one", .Never)) {return}
	if !await_slot(t, &r, 0) {return}
	testing.expect_value(t, sync.atomic_load(&p.runs), 1)
	expect_events(t, dir, "started exited:boom")
}

@(test)
on_failure_restarts_only_failure :: proc(t: ^testing.T) {
	dir, made := folder("onfail")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	p := Probe{results = {"boom", "Bad Code", ""}, hold_from = -1}
	r: Rig
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: joins the thread that borrows p
	if !start_in(t, &r, service(&p, "one", .On_Failure)) {return}
	if !await_slot(t, &r, 0) {return}
	testing.expect_value(t, sync.atomic_load(&p.runs), 3)
	expect_events(
		t,
		dir,
		"started exited:boom restarted started exited:invalid_failure restarted started exited",
	)
}

@(test)
always_restarts :: proc(t: ^testing.T) {
	dir, made := folder("always")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	p := Probe{hold_from = 3}
	r: Rig
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: joins the thread that borrows p
	if !start_in(t, &r, service(&p, "one", .Always)) {return}
	if !ran(t, &p, 4) {return}
	settle(&r)
	testing.expect_value(t, sync.atomic_load(&p.runs), 4)
	expect_events(
		t,
		dir,
		"started exited restarted started exited restarted started exited restarted started exited",
	)
}

@(test)
delays :: proc(t: ^testing.T) {
	want := [?]int{1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000}
	got := DEFAULT_TIMING.first_ms
	for expected in want {
		testing.expect_value(t, got, expected)
		got = next_delay_ms(got, DEFAULT_TIMING.last_ms)
	}
	testing.expect_value(t, next_delay_ms(max(int) - 1, max(int)), max(int))
	testing.expect(t, wants_restart(.Always, false) && wants_restart(.Always, true))
	testing.expect(t, wants_restart(.On_Failure, true) && !wants_restart(.On_Failure, false))
	testing.expect(t, !wants_restart(.Never, true) && !wants_restart(.Never, false))
}

@(private = "file")
NAMES := [MAX_SERVICES]string {
	"s00", "s01", "s02", "s03", "s04", "s05", "s06", "s07",
	"s08", "s09", "s10", "s11", "s12", "s13", "s14", "s15",
}

// One Never service per name. False at the first refusal.
@(private = "file")
start_all :: proc(t: ^testing.T, r: ^Rig, probes: []Probe) -> bool {
	for name, i in NAMES {
		if !start_in(t, r, service(&probes[i], name, .Never)) {return false}
	}
	return true
}

@(test)
duplicate_and_full :: proc(t: ^testing.T) {
	probes: [MAX_SERVICES + 1]Probe
	for &p in probes {p.hold_from = 0}
	r: Rig
	if !rigged(t, &r, "") {return}
	defer settle(&r) // lifetime: joins the threads that borrow probes
	if !start_all(t, &r, probes[:]) {return}
	s := r.s
	last := &probes[MAX_SERVICES]
	testing.expect_value(t, spawn(s, service(last, "s03", .Never)), Spawn_Error.Duplicate)
	testing.expect_value(t, spawn(s, service(last, "s16", .Never)), Spawn_Error.Full)
	testing.expect_value(t, spawn(s, service(last, "Bad Name", .Never)), Spawn_Error.Bad_Service)
	testing.expect_value(t, spawn(s, service(last, "", .Never)), Spawn_Error.Bad_Service)
	testing.expect_value(t, spawn(s, Service{name = "norun", signal = &last.signal}), Spawn_Error.Bad_Service)
	for i in 0 ..< MAX_SERVICES {
		if !ran(t, &probes[i], 1) {return}
	}
	testing.expect(t, log_failures(s) > 0) // no log: every event is counted
	settle(&r)
	testing.expect_value(t, sync.atomic_load(&last.runs), 0)
}

@(test)
disable_order :: proc(t: ^testing.T) {
	dir, made := folder("disable")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	p := Probe{hold_from = 0}
	r: Rig
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: joins the thread that borrows p
	if !start_in(t, &r, service(&p, "one", .Always)) {return}
	if !ran(t, &p, 1) {return}
	testing.expect(t, !disable(r.s, "two"))
	testing.expect(t, disable(r.s, "one"))
	if !await_slot(t, &r, 0) {return}
	testing.expect(t, disable(r.s, "one")) // logged once only
	expect_events(t, dir, "started disabled exited")
}

@(private = "file")
await_exit :: proc(dir: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < LIMIT {
		text, seen := read_text(log_path(dir))
		if seen == .Unread {return false}
		if strings.contains(text, "exited") {return true}
		time.sleep(time.Millisecond)
	}
	return false
}

// A service that ends by itself, or leaves its back-off, is disabled on either
// side of its end: the event is logged once each time. Every result is read
// before disable is asked again, which would log a lost event itself.
@(test)
disable_at_the_end_is_logged_once :: proc(t: ^testing.T) {
	Case :: struct {
		policy: Policy,
		after:  bool,
	}
	cases := [?]Case{{.Never, false}, {.Never, true}, {.On_Failure, false}, {.On_Failure, true}}
	for c, i in cases {
		dir, made := folder(fmt.tprintf("end%d", i))
		if !testing.expect(t, made) {return}
		defer erase(dir)
		gate: Gate
		p := Probe{results = {"boom"}, hold_from = -1}
		r: Rig
		if !rigged(t, &r, dir, {60_000, 60_000}) {return}
		// lifetime: the thread borrows gate and p until this settle joined it,
		// which is before erase and before the next case.
		defer settle(&r)
		r.gate = &gate
		r.s.gate, r.s.gate_data = gate_wait, &gate
		if !start_in(t, &r, service(&p, "one", c.policy)) {return}
		if c.policy == .On_Failure {
			// The delay is a minute: the stop finds the thread in it, or on the way.
			testing.expect(t, await_exit(dir))
			signal_stop(&p.signal)
		}
		if !testing.expect(t, sync.sema_wait_with_timeout(&gate.reached, LIMIT), "the thread did not reach its end") {
			return
		}
		if !c.after {testing.expect(t, disable(r.s, "one"))}
		release_held(&r)
		if !await_slot(t, &r, 0) {return}
		if c.after {
			expect_events(t, dir, "started exited:boom")
			testing.expect(t, disable(r.s, "one"))
		}
		expect_events(t, dir, "started exited:boom disabled")
		testing.expect_value(t, log_failures(r.s), u64(0))
		testing.expect(t, disable(r.s, "one"))
		expect_events(t, dir, "started exited:boom disabled")
		testing.expect_value(t, log_failures(r.s), u64(0))
		testing.expect(t, !sync.atomic_load(&gate.expired), "the gate gave up before its release")
	}
	// Without a log every event counts: started, exited and disabled.
	gate: Gate
	p := Probe{hold_from = -1}
	r: Rig
	if !rigged(t, &r, "") {return}
	defer settle(&r) // lifetime: joins the thread that borrows gate and p
	r.gate = &gate
	r.s.gate, r.s.gate_data = gate_wait, &gate
	if !start_in(t, &r, service(&p, "one", .Never)) {return}
	if !testing.expect(t, sync.sema_wait_with_timeout(&gate.reached, LIMIT), "the thread did not reach its end") {
		return
	}
	testing.expect(t, disable(r.s, "one"))
	release_held(&r)
	if !await_slot(t, &r, 0) {return}
	testing.expect_value(t, log_failures(r.s), u64(3))
	testing.expect(t, disable(r.s, "one"))
	testing.expect_value(t, log_failures(r.s), u64(3))
	testing.expect(t, !sync.atomic_load(&gate.expired), "the gate gave up before its release")
}

// A thread held across a shutdown's grace keeps every owner; the release and
// the final join come before anything of this scope ends.
@(test)
held_thread_is_joined_before_cleanup :: proc(t: ^testing.T) {
	dir, made := folder("held-end")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	gate: Gate
	p := Probe{hold_from = -1}
	r: Rig
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: joins the thread that borrows gate and p
	r.gate = &gate
	r.s.gate, r.s.gate_data = gate_wait, &gate
	if !start_in(t, &r, service(&p, "one", .Never)) {return}
	if !testing.expect(t, sync.sema_wait_with_timeout(&gate.reached, LIMIT), "the thread did not reach its end") {
		return
	}
	if !gives_up(t, &r) {return}
	testing.expect_value(t, r.joined, 0)
	testing.expect(t, !r.released)
	settle(&r)
	testing.expect_value(t, r.joined, 1)
	testing.expect(t, r.released && r.s == nil)
	testing.expect(t, !sync.atomic_load(&gate.expired), "the gate gave up before its release")
	expect_events(t, dir, "started exited aborted")
}

// The negative control of settle. It does nothing in a normal run: verify:
// app-shell runs it alone with NOKO_APPSERVICE_STUCK set and requires the held
// marker, then the report, exit 1 and no line from the deferred cleanup.
@(test)
terminal_timeout_exits :: proc(t: ^testing.T) {
	if os.get_env("NOKO_APPSERVICE_STUCK", context.temp_allocator) == "" {return}
	gate: Gate
	p := Probe{hold_from = -1}
	r := Rig{grace_ms = 20, stuck = true}
	if !rigged(t, &r, "") {return}
	defer fmt.eprintln("cleanup ran after a failed join")
	defer settle(&r) // lifetime: exits the process while gate and p are still borrowed
	r.gate = &gate
	r.s.gate, r.s.gate_data = gate_wait, &gate
	if !start_in(t, &r, service(&p, "one", .Never)) {return}
	if !testing.expect(t, sync.sema_wait_with_timeout(&gate.reached, LIMIT), "the thread did not reach its end") {return}
	fmt.eprint("\n" + WORKER_HELD + "\n")
}

// A folder that is already there belongs to someone else: the fixture refuses
// it and leaves it alone.
@(test)
occupied_folder_is_refused :: proc(t: ^testing.T) {
	first, made := folder("occupied")
	if !testing.expect(t, made) {return}
	defer erase(first)
	// erase removes "target", so the sentinel goes with the folder that owns it.
	sentinel := fmt.tprintf("%s/target", first)
	write_file(t, sentinel, "theirs\n", 0o600)
	second, again := folder("occupied")
	testing.expect(t, !again)
	testing.expect_value(t, second, "")
	testing.expect_value(t, text_of(t, sentinel), "theirs\n")
	fresh, ok := folder("occupied-after")
	if !testing.expect(t, ok) {return}
	defer erase(fresh)
	expect_clean_run(t, fresh)
}

@(test)
shutdown_is_bounded :: proc(t: ^testing.T) {
	dir, made := folder("bounded")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	p := Probe{deaf = true, hold_from = -1}
	r: Rig
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: releases and joins the thread that borrows p
	r.deaf = &p
	if !start_in(t, &r, service(&p, "one", .Never)) {return}
	if !ran(t, &p, 1) {return}
	if !gives_up(t, &r) {return}
	if !gives_up(t, &r) {return}
	expect_events(t, dir, "started aborted") // once
	testing.expect_value(t, spawn(r.s, service(&p, "two", .Never)), Spawn_Error.Closing)
	settle(&r)
	expect_events(t, dir, "started aborted exited")
}

@(test)
log_lines :: proc(t: ^testing.T) {
	dir, made := folder("lines")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	p := Probe{results = {"boom"}, hold_from = -1}
	r: Rig
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: joins the thread that borrows p
	if !start_in(t, &r, service(&p, "one", .Never)) {return}
	if !await_slot(t, &r, 0) {return}
	testing.expect_value(t, log_failures(r.s), u64(0))
	settle(&r)
	got, seen := lines_of(dir)
	testing.expect_value(t, seen, Seen.Whole)
	testing.expect_value(t, len(got), 2)
	if len(got) == 2 {
		testing.expect_value(t, got[0], Line{event = "started", name = "one"})
		testing.expect_value(t, got[1], Line{event = "exited", detail = "boom", name = "one"})
	}
	testing.expect_value(
		t,
		text_of(t, log_path(dir)),
		"{\"detail\":null,\"event\":\"started\",\"name\":\"one\"}\n{\"detail\":\"boom\",\"event\":\"exited\",\"name\":\"one\"}\n",
	)
	testing.expect_value(t, file_mode(fmt.tprintf("%s/supervisor.jsonl", dir)), u32(0o100600))
	refused_observations(t)
}

// An observation that is not whole gives nothing to compare.
@(private = "file")
refused_observations :: proc(t: ^testing.T) {
	record := "{\"detail\":null,\"event\":\"started\",\"name\":\"one\"}\n"
	bad := [?]string {
		record[:len(record) - 1], // no newline
		strings.concatenate({record[:len(record) - 3], "\n"}, context.temp_allocator),
		"not json\n",
		"\n",
		"[]\n",
		"{\"event\":\"started\",\"name\":\"one\"}\n",
		"{\"detail\":1,\"event\":\"started\",\"name\":\"one\"}\n",
		"{\"detail\":null,\"event\":1,\"name\":\"one\"}\n",
		"{\"detail\":null,\"event\":\"started\",\"name\":null}\n",
		// A zero byte after the record, where a parser would stop reading.
		strings.concatenate({record[:len(record) - 1], "\x00\n"}, context.temp_allocator),
	}
	clean, taken := parse_lines(record, context.temp_allocator)
	testing.expect_value(t, taken, Seen.Whole)
	testing.expect_value(t, len(clean), 1)
	for text in bad {
		for input in ([]string{text, strings.concatenate({record, text}, context.temp_allocator)}) {
			lines, seen := parse_lines(input, context.temp_allocator)
			testing.expectf(t, seen == .Malformed && lines == nil, "accepted %q", input)
		}
	}
	// Nine records: the second growth of the list is for the last one.
	nine := strings.repeat(record, 9, context.temp_allocator)
	budget := Budget{1, context.temp_allocator}
	lines, seen := parse_lines(nine, mem.Allocator{budget_proc, &budget})
	testing.expect_value(t, seen, Seen.Refused)
	testing.expect(t, lines == nil)
	whole, all := parse_lines(nine, context.temp_allocator)
	testing.expect_value(t, all, Seen.Whole)
	testing.expect_value(t, len(whole), 9)
	// No room at all, then room for the first event only.
	two := [?]Line{{event = "started"}, {event = "exited", detail = "boom"}}
	for grants in 0 ..< 2 {
		short := Budget{grants, context.temp_allocator}
		text, rendered := render(two[:], mem.Allocator{budget_proc, &short})
		testing.expect_value(t, rendered, Seen.Refused)
		testing.expect_value(t, text, "")
	}
	text, rendered := render(two[:], context.temp_allocator)
	testing.expect_value(t, rendered, Seen.Whole)
	testing.expect_value(t, text, "started exited:boom")
}

@(private = "file")
write_file :: proc(t: ^testing.T, path, text: string, mode: u16, size: i64 = -1) {
	fd := posix.open(cstr(path), {.CREAT, .WRONLY, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0, path)
	bytes := transmute([]u8)text
	testing.expect(t, posix.write(fd, raw_data(bytes), uint(len(bytes))) == len(bytes))
	if size >= 0 {testing.expect(t, posix.ftruncate(fd, posix.off_t(size)) == .OK)}
	posix.fchmod(fd, transmute(posix.mode_t)mode)
	posix.close(fd)
}

// One service run by the rig's own supervisor, which is joined before the
// return. False when it could not be set up: failures then says nothing.
@(private = "file")
run_one :: proc(t: ^testing.T, r: ^Rig, dir: string) -> (failures: u64, done: bool) {
	r.single.hold_from = -1
	if !rigged(t, r, dir) {return 0, false}
	defer settle(r) // lifetime: joins the thread that borrows r.single
	if !start_in(t, r, service(&r.single, "one", .Never)) {return 0, false}
	if !await_slot(t, r, 0) {return 0, false}
	return log_failures(r.s), true
}

// A run that logs without a failure.
@(private = "file")
expect_clean_run :: proc(t: ^testing.T, dir: string) {
	r: Rig
	failures, done := run_one(t, &r, dir)
	if testing.expect(t, done) {testing.expect_value(t, failures, u64(0))}
}

// No thread for the first service, or for the third: nothing is waited for, and
// the supervisor and its descriptor are released once after the started threads.
@(test)
refused_spawn_waits_for_nothing :: proc(t: ^testing.T) {
	dir, made := folder("refused")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	first := Rig{refuse_at = 1}
	_, done := run_one(t, &first, dir)
	testing.expect(t, !done)
	testing.expect_value(t, first.started, 0)
	testing.expect_value(t, first.waits, 0)
	testing.expect_value(t, first.joined, 1)
	_, seen := events_of(dir)
	testing.expect_value(t, seen, Seen.Absent)
	// A log that cannot be read is not an empty one: a link to itself.
	path := cstr(log_path(dir))
	if !testing.expect(t, posix.symlink(path, path) == .OK) {return}
	unread, failed := events_of(dir)
	testing.expect_value(t, failed, Seen.Unread)
	testing.expect_value(t, unread, "")
	if !testing.expect(t, posix.unlink(path) == .OK) {return}

	probes: [MAX_SERVICES]Probe
	for &p in probes {p.hold_from = 0}
	r := Rig{refuse_at = 3}
	if !rigged(t, &r, dir) {return}
	defer settle(&r) // lifetime: joins the threads that borrow probes
	logs := r.s.logs
	testing.expect(t, !start_all(t, &r, probes[:]))
	testing.expect_value(t, r.started, 2)
	for i in 0 ..< r.started {
		if !ran(t, &probes[i], 1) {return}
	}
	settle(&r)
	testing.expect_value(t, r.waits, 0)
	testing.expect_value(t, r.joined, 1)
	testing.expect_value(t, posix.fcntl(logs, .GETFD), -1)
	testing.expect_value(t, sync.atomic_load(&probes[2].runs), 0)
}

// A log whose opens fail once with `error`, or whose name is replaced by a
// healthy file at the chosen call.
@(private = "file")
Faults :: struct {
	opens, stats:  int,
	fail_open:     int, // from 1; 0 none
	error:         posix.Errno,
	always:        bool, // every open from fail_open on
	swap_on_open:  int, // after this open returned
	swap_on_stat:  int, // before this status is read
	path, healthy: string,
	lock_errors:   []posix.Errno, // then use the native open
	lock_opens:    int,
	lock_flags:    [EINTR_LIMIT]posix.O_Flags,
	lock_fd:       posix.FD,
	// Releases: each is made for real and then reported as refused.
	closes, unlocks: int,
	fail_close:      int, // from 1; 0 none
	fail_unlock:     bool,
	closed_fds:     [2]posix.FD,
	unlocked_fd:    posix.FD,
	wait_probe:     ^Log_Wait_Probe,
}

@(private = "file")
fault_unlock :: proc(user: rawptr, fd: posix.FD) -> bool {
	f := (^Faults)(user)
	f.unlocks += 1
	f.unlocked_fd = fd
	return native_unlock(nil, fd) && !f.fail_unlock
}

@(private = "file")
fault_close :: proc(user: rawptr, fd: posix.FD) -> bool {
	f := (^Faults)(user)
	if f.closes < len(f.closed_fds) {f.closed_fds[f.closes] = fd}
	f.closes += 1
	return native_close(nil, fd) && f.closes != f.fail_close
}

@(private = "file")
faulty_files :: proc(f: ^Faults) -> Log_Files {
	return {user = f, open = fault_open, status = fault_status, unlock = fault_unlock, close = fault_close}
}

@(private = "file")
fault_open :: proc(user: rawptr, dir: posix.FD, name: cstring, flags: posix.O_Flags, mode: posix.mode_t) -> posix.FD {
	f := (^Faults)(user)
	if string(name) == string(LOCK_NAME) {
		attempt := f.lock_opens
		f.lock_opens += 1
		if attempt < len(f.lock_flags) {f.lock_flags[attempt] = flags}
		if attempt < len(f.lock_errors) {
			posix.set_errno(f.lock_errors[attempt])
			return -1
		}
		f.lock_fd = native_open(nil, dir, name, flags, mode)
		return f.lock_fd
	}
	f.opens += 1
	if f.fail_open != 0 && (f.opens == f.fail_open || (f.always && f.opens > f.fail_open)) {
		posix.set_errno(f.error)
		return -1
	}
	fd := posix.openat(dir, name, flags, mode)
	if f.opens == f.swap_on_open {_ = posix.rename(cstr(f.healthy), cstr(f.path))}
	return fd
}

@(private = "file")
fault_status :: proc(user: rawptr, dir: posix.FD, name: cstring, out: ^posix.stat_t) -> posix.result {
	f := (^Faults)(user)
	f.stats += 1
	if f.stats == f.swap_on_stat {_ = posix.rename(cstr(f.healthy), cstr(f.path))}
	return posix.fstatat(dir, name, out, {.SYMLINK_NOFOLLOW})
}

// One line written into dir with these faults.
@(private = "file")
write_faulty :: proc(t: ^testing.T, dir: string, f: ^Faults) -> bool {
	logs, ok := log_fd(dir)
	if !testing.expect(t, ok) {return false}
	defer posix.close(logs)
	line := "line\n"
	return write_line(logs, transmute([]u8)line, faulty_files(f))
}

@(private = "file")
exists :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(cstr(path), &st) == .OK
}

@(private = "file")
Log_Wait_Scenario :: enum {Local_Release, File_Release, Local_Deadline, Shared_Deadline}

@(private = "file")
Log_Wait_Probe :: struct {
	t: ^testing.T,
	s: ^Supervisor,
	file_released: sync.Futex,
	probe_fd, rival_fd, releasing_fd: posix.FD,
	local_held: bool,
	scenario: Log_Wait_Scenario,
	elapsed, limit: time.Duration,
	local_waits, file_waits, notifications: int,
	order: [3]^sync.Futex,
}

@(private = "file")
log_wait_files :: proc(f: ^Faults, p: ^Log_Wait_Probe) -> Log_Files {
	f.wait_probe = p
	files := faulty_files(f)
	files.file_released = &p.file_released
	files.elapsed = proc(user: rawptr) -> time.Duration {
		return (^Faults)(user).wait_probe.elapsed
	}
	files.wait = scripted_log_wait
	files.notified = observe_log_release
	return files
}

@(private = "file")
observe_log_release :: proc(user: rawptr, released: ^sync.Futex) {
	f := (^Faults)(user)
	p := f.wait_probe
	if testing.expect(p.t, p.notifications < len(p.order)) {
		p.order[p.notifications] = released
	}
	p.notifications += 1
	if released == &p.s.log_released {
		if testing.expect(p.t, sync.mutex_try_lock(&p.s.log_mutex), "mutex free at notification") {
			sync.mutex_unlock(&p.s.log_mutex)
		}
		return
	}
	testing.expect(p.t, released == &p.file_released)
	fd := p.releasing_fd
	if fd < 0 {fd = f.lock_fd}
	testing.expect_value(p.t, posix.fcntl(fd, .GETFD), -1)
	if testing.expect_value(p.t, log_flock(i32(p.probe_fd), LOCK_EX | LOCK_NB), 0) {
		testing.expect(p.t, native_unlock(nil, p.probe_fd))
	}
}

@(private = "file")
release_log_rival :: proc(p: ^Log_Wait_Probe, local: bool, files: Log_Files) {
	if local {
		p.local_held = false
		release_log_mutex(p.s, files)
	} else {
		p.releasing_fd = p.rival_fd
		p.rival_fd = -1
		// Use real release operations without charging them to the append.
		rival_files := files
		rival_files.unlock = native_unlock
		rival_files.close = native_close
		testing.expect(p.t, release_log_file(p.releasing_fd, &p.file_released, rival_files))
		p.releasing_fd = -1
	}
}

@(private = "file")
scripted_log_wait :: proc(user: rawptr, released: ^sync.Futex, sample: u32, duration: time.Duration) {
	f := (^Faults)(user)
	p := f.wait_probe
	local := released == &p.s.log_released
	if local {p.local_waits += 1} else {p.file_waits += 1}
	if !testing.expect(p.t, local || released == &p.file_released) ||
	   !testing.expect(p.t, duration > 0) ||
	   !testing.expect_value(p.t, duration, min(RETRY, p.limit - p.elapsed)) {
		p.elapsed = p.limit
		return
	}
	if p.scenario == .Local_Release || p.scenario == .File_Release {
		if p.local_waits + p.file_waits == 1 {
			release_log_rival(p, local, log_wait_files(f, p))
			changed := u32(sync.atomic_load_explicit(released, .Acquire)) != sample
			testing.expect(p.t, changed, "release invalidates the pre-try sample")
			if testing.expect(p.t, sync.futex_wait_with_timeout(released, sample, duration), "stale sample returns without timeout") && changed {
				return
			}
			// A blind sleep misses the free interval. The rival takes the
			// actual lock again and holds it until the attempt expires.
			if local {
				p.local_held = sync.mutex_try_lock(&p.s.log_mutex)
				testing.expect(p.t, p.local_held)
			} else {
				// The probe descriptor will release this lock on close.
				testing.expect_value(p.t, log_flock(i32(p.probe_fd), LOCK_EX | LOCK_NB), 0)
			}
		}
	} else if local {
		if p.local_waits == 1 {return} // spurious wake while still held
		if p.scenario == .Shared_Deadline && p.local_waits == 3 {
			release_log_rival(p, true, log_wait_files(f, p))
			return
		}
	}
	p.elapsed += duration
}

@(private = "file")
expect_log_wait :: proc(t: ^testing.T, scenario: Log_Wait_Scenario, lock_ms: int) {
	dir, made := folder(fmt.tprintf("wait-%v-%d", scenario, lock_ms))
	if !testing.expect(t, made) {return}
	defer erase(dir)
	s, opened := logging(dir, {1, 4})
	if !testing.expect(t, opened) {return}
	defer testing.expect(t, shutdown(s, 10_000))
	p := Log_Wait_Probe{t = t, s = s, scenario = scenario, limit = time.Duration(lock_ms) * time.Millisecond,
		rival_fd = -1, probe_fd = -1, releasing_fd = -1}
	f: Faults
	files := log_wait_files(&f, &p)
	defer {
		if p.local_held {sync.mutex_unlock(&s.log_mutex)}
		if p.rival_fd >= 0 {testing.expect(t, native_close(nil, p.rival_fd))}
		if p.probe_fd >= 0 {testing.expect(t, native_close(nil, p.probe_fd))}
	}
	p.probe_fd = native_open(nil, s.logs, LOCK_NAME, {.CREAT, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, p.probe_fd >= 0) {return}
	if scenario == .File_Release || scenario == .Shared_Deadline {
		p.rival_fd = native_open(nil, s.logs, LOCK_NAME, {.RDWR, .CLOEXEC}, {})
		if !testing.expect(t, p.rival_fd >= 0) {return}
		if !testing.expect_value(t, log_flock(i32(p.rival_fd), LOCK_EX | LOCK_NB), 0) {return}
	}
	if scenario != .File_Release {
		p.local_held = sync.mutex_try_lock(&s.log_mutex)
		if !testing.expect(t, p.local_held) {return}
	}
	deadline := scenario == .Local_Deadline || scenario == .Shared_Deadline
	if deadline {p.elapsed = time.Millisecond} // force a partial final slice
	log_event(s, "feed", "started", "", lock_ms, files)
	path := fmt.tprintf("%s/supervisor.jsonl", dir)
	started :: `{"detail":null,"event":"started","name":"feed"}` + "\n"
	local_word, file_word := &s.log_released, &p.file_released
	switch scenario {
	case .Local_Release, .File_Release:
		testing.expect_value(t, p.local_waits, int(scenario == .Local_Release))
		testing.expect_value(t, p.file_waits, int(scenario == .File_Release))
		testing.expect_value(t, p.elapsed, time.Duration(0))
		testing.expect_value(t, log_failures(s), u64(0))
		testing.expect_value(t, f.opens, 1)
		testing.expect_value(t, f.lock_opens, 1)
		testing.expect_value(t, f.unlocks, 1)
		testing.expect_value(t, f.closes, 2)
		testing.expect_value(t, f.unlocked_fd, f.lock_fd)
		testing.expect_value(t, f.closed_fds[1], f.lock_fd)
		testing.expect_value(t, text_of(t, path), started)
		testing.expect_value(t, p.notifications, 3)
		if scenario == .Local_Release {
			testing.expect(t, p.order == {local_word, file_word, local_word})
			testing.expect_value(t, sync.atomic_load(local_word), sync.Futex(2))
			testing.expect_value(t, sync.atomic_load(file_word), sync.Futex(1))
		} else {
			testing.expect(t, p.order == {file_word, file_word, local_word})
			testing.expect_value(t, sync.atomic_load(local_word), sync.Futex(1))
			testing.expect_value(t, sync.atomic_load(file_word), sync.Futex(2))
		}
	case .Local_Deadline, .Shared_Deadline:
		testing.expect_value(t, p.elapsed, p.limit)
		testing.expect_value(t, log_failures(s), u64(1))
		testing.expect_value(t, f.opens, 0)
		testing.expect_value(t, f.unlocks, 0)
		testing.expect(t, !exists(path))
		testing.expect_value(t, sync.atomic_load(file_word), sync.Futex(0))
		if scenario == .Local_Deadline {
			testing.expect_value(t, p.local_waits, 1 + lock_ms / 5)
			testing.expect_value(t, p.file_waits, 0)
			testing.expect_value(t, f.lock_opens, 0)
			testing.expect_value(t, f.closes, 0)
			testing.expect_value(t, p.notifications, 0)
			testing.expect_value(t, sync.atomic_load(local_word), sync.Futex(0))
		} else {
			testing.expect_value(t, p.local_waits, 3)
			testing.expect_value(t, p.file_waits, lock_ms / 5 - 1)
			testing.expect_value(t, f.lock_opens, 1)
			testing.expect_value(t, f.closes, 1)
			testing.expect_value(t, f.closed_fds[0], f.lock_fd)
			testing.expect_value(t, posix.fcntl(f.lock_fd, .GETFD), -1)
			testing.expect_value(t, p.notifications, 2)
			testing.expect(t, p.order == {local_word, local_word, nil})
			testing.expect_value(t, sync.atomic_load(local_word), sync.Futex(2))
		}
		release_log_rival(&p, scenario == .Local_Deadline, LOG_FILES)
		log_event(s, "feed", "started", "", LOG_LOCK_MS)
		testing.expect_value(t, log_failures(s), u64(1))
		testing.expect_value(t, text_of(t, path), started)
	}
}

@(test)
rotation :: proc(t: ^testing.T) {
	dir, made := folder("rotate")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	path := fmt.tprintf("%s/supervisor.jsonl", dir)
	write_file(t, path, "keep\n", 0o600, MAX_LOG_BYTES + 1)
	expect_clean_run(t, dir)
	old := fmt.tprintf("%s/supervisor.jsonl.1", dir)
	st: posix.stat_t
	testing.expect(t, posix.lstat(cstr(old), &st) == .OK)
	testing.expect_value(t, i64(st.st_size), i64(MAX_LOG_BYTES + 1))
	testing.expect(t, strings.has_prefix(text_of(t, old), "keep\n"))
	expect_events(t, dir, "started exited")

	// A healthy log is not moved because an open failed for another reason.
	healthy, healthy_made := folder("healthy")
	if !testing.expect(t, healthy_made) {return}
	defer erase(healthy)
	log := fmt.tprintf("%s/supervisor.jsonl", healthy)
	backup := fmt.tprintf("%s/supervisor.jsonl.1", healthy)
	write_file(t, log, "old\n", 0o600)
	full := Faults{fail_open = 2, error = .EMFILE} // the open after "it exists"
	testing.expect(t, !write_faulty(t, healthy, &full))
	testing.expect_value(t, text_of(t, log), "old\n")
	testing.expect(t, !exists(backup))

	interrupted := Faults{fail_open = 1, error = .EINTR}
	testing.expect(t, write_faulty(t, healthy, &interrupted))
	testing.expect_value(t, text_of(t, log), "old\nline\n")
	testing.expect(t, !exists(backup))

	stuck := Faults{fail_open = 1, error = .EINTR, always = true}
	testing.expect(t, !write_faulty(t, healthy, &stuck))
	testing.expect_value(t, stuck.opens, EINTR_LIMIT)

	// An oversized log that becomes a healthy one before the rename stays.
	swapped, swapped_made := folder("swapped")
	if !testing.expect(t, swapped_made) {return}
	defer erase(swapped)
	big := fmt.tprintf("%s/supervisor.jsonl", swapped)
	spare := fmt.tprintf("%s/target", swapped)
	write_file(t, big, "big\n", 0o600, MAX_LOG_BYTES + 1)
	write_file(t, spare, "new\n", 0o600)
	replaced := Faults{swap_on_stat = 1, path = big, healthy = spare}
	testing.expect(t, !write_faulty(t, swapped, &replaced))
	testing.expect_value(t, text_of(t, big), "new\n")
	testing.expect(t, !exists(fmt.tprintf("%s/supervisor.jsonl.1", swapped)))
}

// Force the cold-open race and verify that only an existing lock can recover it.
@(private = "file")
expect_lock_open_recovery :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		errors: []posix.Errno,
		attempts, create_attempts: int,
		lock_exists: bool,
		fail_unlock: bool,
		fail_close: int,
		failures: u64,
	}
	interrupted: [EINTR_LIMIT]posix.Errno
	for &err in interrupted {err = .EINTR}
	cases := [?]Case{
		{name = "race", errors = {.ENOENT}, attempts = 2, create_attempts = 1, lock_exists = true},
		{name = "interrupted-race", errors = {.EINTR, .ENOENT, .EINTR}, attempts = 4, create_attempts = 2, lock_exists = true},
		{name = "missing", errors = {.ENOENT}, attempts = 2, create_attempts = 1, failures = 1},
		{name = "descriptors", errors = {.EMFILE}, attempts = 1, create_attempts = 1, failures = 1},
		{name = "interrupted", errors = interrupted[:], attempts = EINTR_LIMIT, create_attempts = EINTR_LIMIT, failures = 1},
		{name = "race-unlock", errors = {.ENOENT}, attempts = 2, create_attempts = 1, lock_exists = true, fail_unlock = true, failures = 1},
		{name = "race-close", errors = {.ENOENT}, attempts = 2, create_attempts = 1, lock_exists = true, fail_close = 2, failures = 1},
	}
	for c in cases {
		dir, made := folder(c.name)
		if !testing.expect(t, made) {return}
		defer erase(dir)
		s, opened := logging(dir, {1, 4})
		if !testing.expect(t, opened) {return}
		defer testing.expect(t, shutdown(s, 10_000))
		if c.lock_exists {
			// An independent open supplies the lock that the losing creator can use.
			fd := posix.open(cstr(fmt.tprintf("%s/supervisor.lock", dir)), {.CREAT, .EXCL, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
			if !testing.expect(t, fd >= 0) {return}
			if !testing.expect_value(t, posix.close(fd), posix.result.OK) {return}
		}

		faults := Faults{lock_errors = c.errors, fail_unlock = c.fail_unlock, fail_close = c.fail_close}
		p := Log_Wait_Probe{t = t, s = s, probe_fd = -1, releasing_fd = -1}
		if c.lock_exists {
			p.probe_fd = native_open(nil, s.logs, LOCK_NAME, {.RDWR, .CLOEXEC}, {})
			if !testing.expect(t, p.probe_fd >= 0) {return}
		}
		defer if p.probe_fd >= 0 {testing.expect(t, native_close(nil, p.probe_fd))}
		files := log_wait_files(&faults, &p)
		log_event(s, "feed", "started", "", LOG_LOCK_MS, files)
		testing.expect_value(t, p.local_waits + p.file_waits, 0)
		testing.expect_value(t, sync.atomic_load(&s.log_released), sync.Futex(1))
		testing.expect_value(t, sync.atomic_load(&p.file_released), sync.Futex(u32(c.lock_exists)))
		testing.expectf(t, faults.lock_opens == c.attempts, "%s: got %d lock opens, expected %d", c.name, faults.lock_opens, c.attempts)
		for flags, i in faults.lock_flags[:min(faults.lock_opens, c.attempts)] {
			want: posix.O_Flags = {.RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC}
			if i < c.create_attempts {want += {.CREAT}}
			testing.expect_value(t, flags, want)
		}
		testing.expectf(t, log_failures(s) == c.failures, "%s: got %d failures, expected %d", c.name, log_failures(s), c.failures)
		path := fmt.tprintf("%s/supervisor.jsonl", dir)
		if !c.lock_exists {
			testing.expect_value(t, p.notifications, 1)
			testing.expect(t, p.order == {&s.log_released, nil, nil})
			_, lock_seen := read_text(fmt.tprintf("%s/supervisor.lock", dir))
			_, log_seen := read_text(path)
			testing.expect_value(t, lock_seen, Seen.Absent)
			testing.expect_value(t, log_seen, Seen.Absent)
			testing.expect_value(t, faults.opens, 0)
			testing.expect_value(t, faults.unlocks, 0)
			testing.expect_value(t, faults.closes, 0)
			continue
		}
		testing.expect_value(t, p.notifications, 2)
		testing.expect(t, p.order == {&p.file_released, &s.log_released, nil})
		testing.expect_value(t, faults.unlocks, 1)
		testing.expect_value(t, faults.closes, 2)
		testing.expect_value(t, faults.unlocked_fd, faults.lock_fd)
		testing.expect(t, faults.closed_fds[0] >= 0 && faults.closed_fds[0] != faults.lock_fd)
		testing.expect_value(t, faults.closed_fds[1], faults.lock_fd)
		started :: `{"detail":null,"event":"started","name":"feed"}` + "\n"
		testing.expect_value(t, text_of(t, path), started)
		log_event(s, "feed", "exited", "", LOG_LOCK_MS)
		testing.expect_value(t, log_failures(s), c.failures)
		testing.expect_value(t, text_of(t, path), started + `{"detail":null,"event":"exited","name":"feed"}` + "\n")
	}
}

// A refused release of the lock or of the data file is one failure of the
// event, whose line is written once, and nothing is released twice. A refused
// close before a rotation renames nothing.
@(test)
refused_releases :: proc(t: ^testing.T) {
	expect_log_wait(t, .Local_Release, LOG_LOCK_MS)
	expect_log_wait(t, .File_Release, LOG_LOCK_MS)
	for limit in ([?]int{ABORT_LOCK_MS, LOG_LOCK_MS}) {
		expect_log_wait(t, .Local_Deadline, limit)
		expect_log_wait(t, .Shared_Deadline, limit)
	}
	expect_lock_open_recovery(t)

	Case :: struct {
		fail_close:  int,
		fail_unlock: bool,
		failures:    u64,
	}
	// The data file is closed first, then the lock.
	cases := [?]Case{{}, {fail_unlock = true, failures = 1}, {fail_close = 2, failures = 1},
		{fail_close = 2, fail_unlock = true, failures = 1}, {fail_close = 1, failures = 1}}
	for c, i in cases {
		dir, made := folder(fmt.tprintf("release%d", i))
		if !testing.expect(t, made) {return}
		defer erase(dir)
		logs, ok := log_fd(dir)
		if !testing.expect(t, ok) {return}
		s, opened := open(logs, {1, 4}, context.allocator) // owns logs
		if !testing.expect(t, opened) {return}
		defer testing.expect(t, shutdown(s, 10_000))
		faults := Faults{fail_close = c.fail_close, fail_unlock = c.fail_unlock}
		log_event(s, "feed", "started", "", LOG_LOCK_MS, faulty_files(&faults))
		testing.expectf(t, log_failures(s) == c.failures, "case %d: %d failures", i, log_failures(s))
		testing.expect_value(t, faults.closes, 2)
		testing.expect_value(t, faults.unlocks, 1)
		testing.expect_value(t, text_of(t, fmt.tprintf("%s/supervisor.jsonl", dir)), `{"detail":null,"event":"started","name":"feed"}` + "\n")
		// The lock is free again, whatever was reported.
		log_event(s, "feed", "exited", "", LOG_LOCK_MS)
		testing.expect_value(t, log_failures(s), c.failures)
	}

	dir, made := folder("release-rotate")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	path := fmt.tprintf("%s/supervisor.jsonl", dir)
	backup := fmt.tprintf("%s/supervisor.jsonl.1", dir)
	write_file(t, path, "full\n", 0o600, MAX_LOG_BYTES + 1)
	write_file(t, backup, "backup\n", 0o600)
	faults := Faults{fail_close = 1}
	testing.expect(t, !write_faulty(t, dir, &faults))
	testing.expect_value(t, faults.closes, 1)
	testing.expect_value(t, text_of(t, backup), "backup\n")
	testing.expect(t, strings.has_prefix(text_of(t, path), "full\n"))
	again: Faults
	testing.expect(t, write_faulty(t, dir, &again))
	testing.expect_value(t, again.closes, 2)
	testing.expect_value(t, text_of(t, path), "line\n")
	testing.expect(t, strings.has_prefix(text_of(t, backup), "full\n"))
}

@(test)
insecure_and_link :: proc(t: ^testing.T) {
	dir, made := folder("insecure")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	path := fmt.tprintf("%s/supervisor.jsonl", dir)
	write_file(t, path, "old\n", 0o644)
	expect_clean_run(t, dir)
	testing.expect_value(t, text_of(t, fmt.tprintf("%s/supervisor.jsonl.1", dir)), "old\n")
	testing.expect_value(t, file_mode(path), u32(0o100600))
	expect_events(t, dir, "started exited")

	other, other_made := folder("link")
	if !testing.expect(t, other_made) {return}
	defer erase(other)
	target := fmt.tprintf("%s/target", other)
	write_file(t, target, "target\n", 0o600)
	link := fmt.tprintf("%s/supervisor.jsonl", other)
	testing.expect(t, posix.symlink(cstr(target), cstr(link)) == .OK)
	linked: Rig
	failures, done := run_one(t, &linked, other)
	testing.expect(t, done && failures > 0)
	testing.expect_value(t, text_of(t, target), "target\n")
	testing.expect_value(t, file_mode(link) & 0o170000, u32(0o120000))

	// A file that its own mode keeps from being written is moved aside.
	locked, locked_made := folder("readonly")
	if !testing.expect(t, locked_made) {return}
	defer erase(locked)
	readonly := fmt.tprintf("%s/supervisor.jsonl", locked)
	write_file(t, readonly, "ro\n", 0o400)
	expect_clean_run(t, locked)
	testing.expect_value(t, text_of(t, fmt.tprintf("%s/supervisor.jsonl.1", locked)), "ro\n")

	// The opened file lost its name: nothing is written there or renamed.
	gone, gone_made := folder("detached")
	if !testing.expect(t, gone_made) {return}
	defer erase(gone)
	log := fmt.tprintf("%s/supervisor.jsonl", gone)
	spare := fmt.tprintf("%s/target", gone)
	write_file(t, log, "old\n", 0o600)
	write_file(t, spare, "new\n", 0o600)
	detached := Faults{swap_on_open = 2, path = log, healthy = spare}
	testing.expect(t, !write_faulty(t, gone, &detached))
	testing.expect_value(t, text_of(t, log), "new\n")
	testing.expect(t, !exists(fmt.tprintf("%s/supervisor.jsonl.1", gone)))
}

// Who released what of a contended lock, and what was refused on the way.
@(private = "file")
Contention :: struct {
	refuse_open, refuse_lock, refuse_logging: bool,
	released:                                 [4]string,
	count:                                    int,
	rig:                                      Rig,
}

@(private = "file")
note_release :: proc(c: ^Contention, what: string) {
	if c.count < len(c.released) {c.released[c.count] = what}
	c.count += 1
}

// Holds the lock of the log in dir while a supervisor tries to write: the lock
// of another writer bounds every wait. The thread is joined before the unlock.
@(private = "file")
contend :: proc(t: ^testing.T, dir: string, c: ^Contention) {
	lock: posix.FD = -1
	if !c.refuse_open {
		lock = posix.open(cstr(fmt.tprintf("%s/supervisor.lock", dir)), {.RDWR, .CLOEXEC})
		testing.expect(t, lock >= 0)
	}
	if lock < 0 {return}
	defer {
		testing.expect(t, posix.close(lock) == .OK)
		note_release(c, "close")
	}
	if c.refuse_lock {return}
	// Nonblocking: a lock that somebody kept fails the test instead of hanging it.
	if !testing.expect_value(t, log_flock(i32(lock), LOCK_EX | LOCK_NB), 0) {return}
	defer {
		testing.expect_value(t, log_flock(i32(lock), LOCK_UN), 0)
		note_release(c, "unlock")
	}
	if c.refuse_logging {return}
	c.rig.single.hold_from = 0
	if !rigged(t, &c.rig, dir) {return}
	defer settle(&c.rig) // lifetime: joins the thread that borrows c.rig.single
	if !start_in(t, &c.rig, service(&c.rig.single, "held", .Never)) {return}
	if !ran(t, &c.rig.single, 1) {return}
	testing.expect(t, disable(c.rig.s, "held"))
	if !await_slot(t, &c.rig, 0) {return}
	testing.expect(t, log_failures(c.rig.s) > 0)
}

@(test)
refused_contention_releases_the_lock :: proc(t: ^testing.T) {
	Case :: struct {
		seam:     Contention,
		released: [4]string,
		count:    int,
	}
	cases := [?]Case {
		{seam = {refuse_open = true}},
		{seam = {refuse_lock = true}, released = {"close", "", "", ""}, count = 1},
		{seam = {refuse_logging = true}, released = {"unlock", "close", "", ""}, count = 2},
	}
	dir, made := folder("contention")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	write_file(t, fmt.tprintf("%s/supervisor.lock", dir), "", 0o600)
	for &c in cases {
		contend(t, dir, &c.seam)
		testing.expect_value(t, c.seam.count, c.count)
		testing.expect_value(t, c.seam.released, c.released)
		testing.expect_value(t, c.seam.rig.started, 0)
	}
}

@(test)
two_writers :: proc(t: ^testing.T) {
	dir, made := folder("two")
	if !testing.expect(t, made) {return}
	defer erase(dir)
	probes: [2 * MAX_SERVICES]Probe
	for &p in probes {p.hold_from = -1}
	a, b: Rig
	if !rigged(t, &a, dir) {return}
	defer settle(&a) // lifetime: joins the threads that borrow probes
	if !rigged(t, &b, dir) {return}
	defer settle(&b) // lifetime: as above
	if !start_all(t, &a, probes[:MAX_SERVICES]) {return}
	if !start_all(t, &b, probes[MAX_SERVICES:]) {return}
	for i in 0 ..< MAX_SERVICES {
		if !await_slot(t, &a, i) {return}
		if !await_slot(t, &b, i) {return}
	}
	testing.expect_value(t, log_failures(a.s) + log_failures(b.s), u64(0))
	settle(&a)
	settle(&b)
	written, seen := lines_of(dir)
	testing.expect_value(t, seen, Seen.Whole)
	testing.expect_value(t, len(written), 4 * MAX_SERVICES)

	contention: Contention
	contend(t, dir, &contention)
	testing.expect_value(t, contention.rig.joined, 1)
	testing.expect_value(t, contention.count, 2)
	after, again := lines_of(dir)
	testing.expect_value(t, again, Seen.Whole)
	testing.expect_value(t, len(after), 4 * MAX_SERVICES)
}
