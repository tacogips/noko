#+test
#+build darwin
package appservice

import "core:encoding/json"
import "core:fmt"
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
ran :: proc(t: ^testing.T, p: ^Probe, times: int) {
	for _ in 0 ..< times {
		testing.expect(t, sync.sema_wait_with_timeout(&p.ran, LIMIT), "the service did not run")
	}
}

@(private = "file")
await_finished :: proc(t: ^testing.T, s: ^Supervisor, index: int) {
	start := time.tick_now()
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	for !s.slots[index].finished {
		left := LIMIT - time.tick_since(start)
		if left <= 0 {
			testing.fail_now(t, "the service did not finish")
		}
		sync.cond_wait_with_timeout(&s.done, &s.mutex, left)
	}
}

@(private = "file")
cstr :: proc(text: string) -> cstring {return strings.clone_to_cstring(text, context.temp_allocator)}

@(private = "file")
folder :: proc(t: ^testing.T, label: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" {base = "."}
	resolved: [4096]u8
	real := posix.realpath(cstr(base), raw_data(resolved[:]))
	testing.expect(t, real != nil)
	dir := fmt.aprintf("%s/appservice-%s-%d", string(real), label, posix.getpid(), allocator = context.temp_allocator)
	testing.expect(t, posix.mkdir(cstr(dir), transmute(posix.mode_t)u16(0o700)) == .OK)
	return dir
}

// The test removes the few files a supervisor can leave.
@(private = "file")
erase :: proc(dir: string) {
	for name in ([]string{"supervisor.jsonl", "supervisor.jsonl.1", "supervisor.lock", "target"}) {
		posix.unlink(cstr(fmt.tprintf("%s/%s", dir, name)))
	}
	posix.rmdir(cstr(dir))
}

@(private = "file")
log_fd :: proc(t: ^testing.T, dir: string) -> posix.FD {
	fd := posix.open(cstr(dir), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	testing.expect(t, fd >= 0)
	return fd
}

@(private = "file")
text_of :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {return ""}
	return string(data)
}

@(private = "file")
Line :: struct {
	event, detail, name: string, // detail "" stands for null
}

@(private = "file")
lines_of :: proc(t: ^testing.T, dir: string) -> []Line {
	out := make([dynamic]Line, context.temp_allocator)
	text := text_of(fmt.tprintf("%s/supervisor.jsonl", dir))
	for raw in strings.split_lines_iterator(&text) {
		value, err := json.parse(transmute([]u8)raw, .JSON, true, context.temp_allocator)
		testing.expectf(t, err == .None, "not a whole line: %q", raw)
		object, ok := value.(json.Object)
		testing.expect(t, ok && len(object) == 3, raw)
		line: Line
		line.event, _ = object["event"].(json.String)
		line.name, _ = object["name"].(json.String)
		#partial switch v in object["detail"] {
		case json.String:
			line.detail = v
		case json.Null:
		case:
			testing.expect(t, false, raw)
		}
		append(&out, line)
	}
	return out[:]
}

@(private = "file")
events_of :: proc(t: ^testing.T, dir: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for line in lines_of(t, dir) {
		if strings.builder_len(b) > 0 {strings.write_byte(&b, ' ')}
		strings.write_string(&b, line.event)
		if line.detail != "" {
			strings.write_byte(&b, ':')
			strings.write_string(&b, line.detail)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
file_mode :: proc(path: string) -> u32 {
	st: posix.stat_t
	if posix.lstat(cstr(path), &st) != .OK {return 0}
	return u32(transmute(posix._mode_t)st.st_mode) & 0o170777
}

@(test)
never_runs_once :: proc(t: ^testing.T) {
	dir := folder(t, "never")
	defer erase(dir)
	s, ok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, ok)
	p := Probe{results = {"boom"}, hold_from = -1}
	testing.expect_value(t, spawn(s, service(&p, "one", .Never)), Spawn_Error.None)
	await_finished(t, s, 0)
	testing.expect_value(t, sync.atomic_load(&p.runs), 1)
	testing.expect_value(t, events_of(t, dir), "started exited:boom")
	testing.expect(t, shutdown(s, 10_000))
}

@(test)
on_failure_restarts_only_failure :: proc(t: ^testing.T) {
	dir := folder(t, "onfail")
	defer erase(dir)
	s, ok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, ok)
	p := Probe{results = {"boom", "Bad Code", ""}, hold_from = -1}
	testing.expect_value(t, spawn(s, service(&p, "one", .On_Failure)), Spawn_Error.None)
	await_finished(t, s, 0)
	testing.expect_value(t, sync.atomic_load(&p.runs), 3)
	testing.expect_value(
		t,
		events_of(t, dir),
		"started exited:boom restarted started exited:invalid_failure restarted started exited",
	)
	testing.expect(t, shutdown(s, 10_000))
}

@(test)
always_restarts :: proc(t: ^testing.T) {
	dir := folder(t, "always")
	defer erase(dir)
	s, ok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, ok)
	p := Probe{hold_from = 3}
	testing.expect_value(t, spawn(s, service(&p, "one", .Always)), Spawn_Error.None)
	ran(t, &p, 4)
	testing.expect(t, shutdown(s, 10_000))
	testing.expect_value(t, sync.atomic_load(&p.runs), 4)
	testing.expect_value(
		t,
		events_of(t, dir),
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

@(test)
duplicate_and_full :: proc(t: ^testing.T) {
	s, ok := open(-1, {1, 4}, context.allocator)
	testing.expect(t, ok)
	names := [?]string {
		"s00", "s01", "s02", "s03", "s04", "s05", "s06", "s07",
		"s08", "s09", "s10", "s11", "s12", "s13", "s14", "s15",
	}
	probes: [MAX_SERVICES + 1]Probe
	for &p in probes {p.hold_from = 0}
	for name, i in names {
		testing.expect_value(t, spawn(s, service(&probes[i], name, .Never)), Spawn_Error.None)
	}
	last := &probes[MAX_SERVICES]
	testing.expect_value(t, spawn(s, service(last, "s03", .Never)), Spawn_Error.Duplicate)
	testing.expect_value(t, spawn(s, service(last, "s16", .Never)), Spawn_Error.Full)
	testing.expect_value(t, spawn(s, service(last, "Bad Name", .Never)), Spawn_Error.Bad_Service)
	testing.expect_value(t, spawn(s, service(last, "", .Never)), Spawn_Error.Bad_Service)
	testing.expect_value(t, spawn(s, Service{name = "norun", signal = &last.signal}), Spawn_Error.Bad_Service)
	for i in 0 ..< MAX_SERVICES {ran(t, &probes[i], 1)}
	testing.expect(t, log_failures(s) > 0) // no log: every event is counted
	testing.expect(t, shutdown(s, 10_000))
	testing.expect_value(t, sync.atomic_load(&last.runs), 0)
}

@(test)
disable_order :: proc(t: ^testing.T) {
	dir := folder(t, "disable")
	defer erase(dir)
	s, ok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, ok)
	p := Probe{hold_from = 0}
	testing.expect_value(t, spawn(s, service(&p, "one", .Always)), Spawn_Error.None)
	ran(t, &p, 1)
	testing.expect(t, !disable(s, "two"))
	testing.expect(t, disable(s, "one"))
	await_finished(t, s, 0)
	testing.expect(t, disable(s, "one")) // logged once only
	testing.expect_value(t, events_of(t, dir), "started disabled exited")
	testing.expect(t, shutdown(s, 10_000))
}

@(test)
shutdown_is_bounded :: proc(t: ^testing.T) {
	dir := folder(t, "bounded")
	defer erase(dir)
	s, ok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, ok)
	p := Probe{deaf = true, hold_from = -1}
	testing.expect_value(t, spawn(s, service(&p, "one", .Never)), Spawn_Error.None)
	ran(t, &p, 1)
	testing.expect(t, !shutdown(s, 20))
	testing.expect(t, !shutdown(s, 20))
	testing.expect_value(t, events_of(t, dir), "started aborted") // once
	testing.expect_value(t, spawn(s, service(&p, "two", .Never)), Spawn_Error.Closing)
	sync.sema_post(&p.gate)
	testing.expect(t, shutdown(s, 10_000))
	testing.expect_value(t, events_of(t, dir), "started aborted exited")
}

@(test)
log_lines :: proc(t: ^testing.T) {
	dir := folder(t, "lines")
	defer erase(dir)
	s, ok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, ok)
	p := Probe{results = {"boom"}, hold_from = -1}
	testing.expect_value(t, spawn(s, service(&p, "one", .Never)), Spawn_Error.None)
	await_finished(t, s, 0)
	testing.expect_value(t, log_failures(s), u64(0))
	testing.expect(t, shutdown(s, 10_000))
	got := lines_of(t, dir)
	testing.expect_value(t, len(got), 2)
	if len(got) == 2 {
		testing.expect_value(t, got[0], Line{event = "started", name = "one"})
		testing.expect_value(t, got[1], Line{event = "exited", detail = "boom", name = "one"})
	}
	testing.expect_value(
		t,
		text_of(fmt.tprintf("%s/supervisor.jsonl", dir)),
		"{\"detail\":null,\"event\":\"started\",\"name\":\"one\"}\n{\"detail\":\"boom\",\"event\":\"exited\",\"name\":\"one\"}\n",
	)
	testing.expect_value(t, file_mode(fmt.tprintf("%s/supervisor.jsonl", dir)), u32(0o100600))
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

@(private = "file")
run_one :: proc(t: ^testing.T, dir: string) -> (failures: u64) {
	s, ok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, ok)
	p := Probe{hold_from = -1}
	testing.expect_value(t, spawn(s, service(&p, "one", .Never)), Spawn_Error.None)
	await_finished(t, s, 0)
	failures = log_failures(s)
	testing.expect(t, shutdown(s, 10_000))
	return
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
}

@(private = "file")
fault_open :: proc(user: rawptr, dir: posix.FD, name: cstring, flags: posix.O_Flags, mode: posix.mode_t) -> posix.FD {
	f := (^Faults)(user)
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
	logs := log_fd(t, dir)
	defer posix.close(logs)
	line := "line\n"
	return write_line(logs, transmute([]u8)line, {user = f, open = fault_open, status = fault_status})
}

@(private = "file")
exists :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(cstr(path), &st) == .OK
}

@(test)
rotation :: proc(t: ^testing.T) {
	dir := folder(t, "rotate")
	defer erase(dir)
	path := fmt.tprintf("%s/supervisor.jsonl", dir)
	write_file(t, path, "keep\n", 0o600, MAX_LOG_BYTES + 1)
	testing.expect_value(t, run_one(t, dir), u64(0))
	old := fmt.tprintf("%s/supervisor.jsonl.1", dir)
	st: posix.stat_t
	testing.expect(t, posix.lstat(cstr(old), &st) == .OK)
	testing.expect_value(t, i64(st.st_size), i64(MAX_LOG_BYTES + 1))
	testing.expect(t, strings.has_prefix(text_of(old), "keep\n"))
	testing.expect_value(t, events_of(t, dir), "started exited")

	// A healthy log is not moved because an open failed for another reason.
	healthy := folder(t, "healthy")
	defer erase(healthy)
	log := fmt.tprintf("%s/supervisor.jsonl", healthy)
	backup := fmt.tprintf("%s/supervisor.jsonl.1", healthy)
	write_file(t, log, "old\n", 0o600)
	full := Faults{fail_open = 2, error = .EMFILE} // the open after "it exists"
	testing.expect(t, !write_faulty(t, healthy, &full))
	testing.expect_value(t, text_of(log), "old\n")
	testing.expect(t, !exists(backup))

	interrupted := Faults{fail_open = 1, error = .EINTR}
	testing.expect(t, write_faulty(t, healthy, &interrupted))
	testing.expect_value(t, text_of(log), "old\nline\n")
	testing.expect(t, !exists(backup))

	stuck := Faults{fail_open = 1, error = .EINTR, always = true}
	testing.expect(t, !write_faulty(t, healthy, &stuck))
	testing.expect_value(t, stuck.opens, EINTR_LIMIT)

	// An oversized log that becomes a healthy one before the rename stays.
	swapped := folder(t, "swapped")
	defer erase(swapped)
	big := fmt.tprintf("%s/supervisor.jsonl", swapped)
	spare := fmt.tprintf("%s/target", swapped)
	write_file(t, big, "big\n", 0o600, MAX_LOG_BYTES + 1)
	write_file(t, spare, "new\n", 0o600)
	replaced := Faults{swap_on_stat = 1, path = big, healthy = spare}
	testing.expect(t, !write_faulty(t, swapped, &replaced))
	testing.expect_value(t, text_of(big), "new\n")
	testing.expect(t, !exists(fmt.tprintf("%s/supervisor.jsonl.1", swapped)))
}

@(test)
insecure_and_link :: proc(t: ^testing.T) {
	dir := folder(t, "insecure")
	defer erase(dir)
	path := fmt.tprintf("%s/supervisor.jsonl", dir)
	write_file(t, path, "old\n", 0o644)
	testing.expect_value(t, run_one(t, dir), u64(0))
	testing.expect_value(t, text_of(fmt.tprintf("%s/supervisor.jsonl.1", dir)), "old\n")
	testing.expect_value(t, file_mode(path), u32(0o100600))
	testing.expect_value(t, events_of(t, dir), "started exited")

	other := folder(t, "link")
	defer erase(other)
	target := fmt.tprintf("%s/target", other)
	write_file(t, target, "target\n", 0o600)
	link := fmt.tprintf("%s/supervisor.jsonl", other)
	testing.expect(t, posix.symlink(cstr(target), cstr(link)) == .OK)
	testing.expect(t, run_one(t, other) > 0)
	testing.expect_value(t, text_of(target), "target\n")
	testing.expect_value(t, file_mode(link) & 0o170000, u32(0o120000))

	// A file that its own mode keeps from being written is moved aside.
	locked := folder(t, "readonly")
	defer erase(locked)
	readonly := fmt.tprintf("%s/supervisor.jsonl", locked)
	write_file(t, readonly, "ro\n", 0o400)
	testing.expect_value(t, run_one(t, locked), u64(0))
	testing.expect_value(t, text_of(fmt.tprintf("%s/supervisor.jsonl.1", locked)), "ro\n")

	// The opened file lost its name: nothing is written there or renamed.
	gone := folder(t, "detached")
	defer erase(gone)
	log := fmt.tprintf("%s/supervisor.jsonl", gone)
	spare := fmt.tprintf("%s/target", gone)
	write_file(t, log, "old\n", 0o600)
	write_file(t, spare, "new\n", 0o600)
	detached := Faults{swap_on_open = 2, path = log, healthy = spare}
	testing.expect(t, !write_faulty(t, gone, &detached))
	testing.expect_value(t, text_of(log), "new\n")
	testing.expect(t, !exists(fmt.tprintf("%s/supervisor.jsonl.1", gone)))
}

@(test)
two_writers :: proc(t: ^testing.T) {
	dir := folder(t, "two")
	defer erase(dir)
	a, aok := open(log_fd(t, dir), {1, 4}, context.allocator)
	b, bok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, aok && bok)
	names := [?]string {
		"s00", "s01", "s02", "s03", "s04", "s05", "s06", "s07",
		"s08", "s09", "s10", "s11", "s12", "s13", "s14", "s15",
	}
	probes: [2 * MAX_SERVICES]Probe
	for &p in probes {p.hold_from = -1}
	for name, i in names {
		testing.expect_value(t, spawn(a, service(&probes[i], name, .Never)), Spawn_Error.None)
		testing.expect_value(t, spawn(b, service(&probes[MAX_SERVICES + i], name, .Never)), Spawn_Error.None)
	}
	for i in 0 ..< MAX_SERVICES {
		await_finished(t, a, i)
		await_finished(t, b, i)
	}
	testing.expect_value(t, log_failures(a) + log_failures(b), u64(0))
	testing.expect(t, shutdown(a, 10_000))
	testing.expect(t, shutdown(b, 10_000))
	testing.expect_value(t, len(lines_of(t, dir)), 4 * MAX_SERVICES)

	// Contention: the lock of another writer bounds every wait.
	lock := posix.open(cstr(fmt.tprintf("%s/supervisor.lock", dir)), {.RDWR, .CLOEXEC})
	testing.expect(t, lock >= 0)
	testing.expect_value(t, log_flock(i32(lock), LOCK_EX), 0)
	c, cok := open(log_fd(t, dir), {1, 4}, context.allocator)
	testing.expect(t, cok)
	held := Probe{hold_from = 0}
	testing.expect_value(t, spawn(c, service(&held, "held", .Never)), Spawn_Error.None)
	ran(t, &held, 1)
	testing.expect(t, disable(c, "held"))
	await_finished(t, c, 0)
	testing.expect(t, log_failures(c) > 0)
	testing.expect(t, shutdown(c, 10_000))
	log_flock(i32(lock), LOCK_UN)
	posix.close(lock)
	testing.expect_value(t, len(lines_of(t, dir)), 4 * MAX_SERVICES)
}
