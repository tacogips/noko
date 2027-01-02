#+test
#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

import appservice "../../appservice"

// The releases of one test, in order. The tests run on one thread.
@(private = "file")
closed: [8]posix.FD
@(private = "file")
closed_n: int
// The release, counted from 0, that reports a failure; -1 none. The descriptor
// is closed all the same.
@(private = "file")
refused_release: int
@(private = "file")
close_errors: int // releases that really failed

@(private = "file")
watched_close :: proc(fd: posix.FD) -> bool {
	refuse := closed_n == refused_release
	if closed_n < len(closed) {closed[closed_n] = fd}
	closed_n += 1
	if !appservice.close_descriptor(fd) {
		close_errors += 1
		return false
	}
	return !refuse
}

@(private = "file")
watch :: proc(refused: int) {
	closed_n, refused_release, close_errors = 0, refused, 0
}

@(private = "file")
is_open :: proc(fd: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) == .OK
}

// A new private folder under TMPDIR, canonical as approot asks.
@(private)
private_home :: proc(t: ^testing.T) -> (string, bool) {
	base := posix.getenv("TMPDIR")
	resolved: [posix.PATH_MAX]u8
	if !testing.expect(t, base != nil && posix.realpath(base, raw_data(resolved[:])) != nil, "TMPDIR is unusable") {return "", false}
	buf: [posix.PATH_MAX]u8
	spelled := fmt.bprintf(buf[:len(buf) - 1], "%s/nokoapp.XXXXXX", string(cstring(raw_data(resolved[:]))))
	if !testing.expect(t, len(spelled) < len(buf) - 1 && posix.mkdtemp(raw_data(buf[:])) != nil, "no private folder") {return "", false}
	home, err := strings.clone(string(cstring(raw_data(buf[:]))), context.temp_allocator)
	return home, testing.expect(t, err == nil && home != "")
}

// The parent is released before the log folder is handed on. When that release
// fails the folder is released once and none is handed on.
@(test)
log_parent_release_is_reported :: proc(t: ^testing.T) {
	home, made := private_home(t)
	if !made {return}

	watch(-1)
	fd, why, unreleased := open_logs(home, watched_close)
	testing.expect_value(t, why, "")
	testing.expect(t, !unreleased)
	if !testing.expect(t, fd >= 0) {return}
	testing.expect_value(t, closed_n, 1)
	testing.expect(t, closed[0] != fd && is_open(fd), "the handed folder was released")
	testing.expect(t, appservice.close_descriptor(fd))

	watch(0)
	fd, why, unreleased = open_logs(home, watched_close)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, why, "its parent folder could not be closed")
	testing.expect(t, unreleased)
	testing.expect_value(t, closed_n, 2)
	testing.expect(t, closed[0] != closed[1])
	testing.expect(t, !is_open(closed[0]) && !is_open(closed[1]))
	testing.expect_value(t, close_errors, 0)
}

// A refused folder keeps its own reason, and both releases are still told.
@(test)
refused_log_folder_releases_both :: proc(t: ^testing.T) {
	home, made := private_home(t)
	if !made {return}
	watch(-1)
	fd, why, unreleased := open_logs(home, watched_close)
	if !testing.expect(t, fd >= 0 && why == "" && !unreleased) {return}
	wide := transmute(posix.mode_t)u16(0o755)
	testing.expect(t, posix.fchmod(fd, wide) == .OK)
	testing.expect(t, appservice.close_descriptor(fd))
	for refused in ([3]int{-1, 0, 1}) {
		watch(refused)
		fd, why, unreleased = open_logs(home, watched_close)
		testing.expect_value(t, fd, posix.FD(-1))
		testing.expect_value(t, why, "must be a private folder of this user (mode 0700)")
		testing.expect_value(t, unreleased, refused >= 0)
		testing.expect_value(t, closed_n, 2)
		testing.expect(t, closed[0] != closed[1])
		testing.expect_value(t, close_errors, 0)
	}
}

@(private = "file")
no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// A supervisor that cannot be made releases the folder once and says whether
// that worked.
@(test)
failed_construction_releases_the_folder :: proc(t: ^testing.T) {
	for refused in ([2]int{-1, 0}) {
		fd := posix.open(".", {.DIRECTORY, .CLOEXEC})
		if !testing.expect(t, fd >= 0) {return}
		watch(refused)
		s, ok, released := appservice.open_reported(fd, appservice.DEFAULT_TIMING, {procedure = no_memory}, watched_close)
		testing.expect(t, s == nil && !ok)
		testing.expect_value(t, released, refused < 0)
		testing.expect_value(t, closed_n, 1)
		testing.expect_value(t, closed[0], fd)
		testing.expect_value(t, close_errors, 0)
	}
}

@(private = "file")
LIMIT :: 10 * time.Second

@(private = "file")
STUCK_REPORT :: "noko-app fixture: a service thread did not stop, exiting before its owners end"

// Printed by terminal_timeout_exits once its worker has entered, so that
// verify:app-shell cannot take a timeout of another kind for the held one.
@(private = "file")
WORKER_HELD :: "noko-app fixture: the worker is held"

@(private = "file")
Held_Service :: struct {
	arrive, entered, release: sync.Sema,
	late:                     bool, // wait for arrive before saying entered
}

// Ignores its stop signal until the test lets it go.
@(private = "file")
held_run :: proc(data: rawptr, signal: ^appservice.Signal) -> string {
	held := (^Held_Service)(data)
	if held.late {sync.sema_wait(&held.arrive)}
	sync.sema_post(&held.entered)
	sync.sema_wait(&held.release)
	return ""
}

// The owners that one command test holds: HOME, the supervisor and the permit
// that lets a held worker go. The test defers settle in the scope that owns
// held and signal.
@(private = "file")
Fixture :: struct {
	s:       ^appservice.Supervisor, // nil once joined or handed to leave
	home:    string, // owned; "" once freed or handed to leave
	held:    ^Held_Service, // lifetime: the caller's, borrowed until settle joined
	started: bool, // a worker borrows held and its signal
	waits:   int, // waits for a worker to enter
	permits: int,
	joins:   int, // joins made here, not by leave
	// For the controls.
	refuse_clone: bool,
	refuse_spawn: bool,
	grace_ms:     int, // of settle; 0 is LIMIT
	stuck:        bool, // settle releases no worker
}

// HOME first, then the log folder and the supervisor over it. False leaves
// nothing owned. The descriptor belongs to open_reported from the call on, also
// when it fails.
@(private = "file")
prepare :: proc(t: ^testing.T, f: ^Fixture, folder: string) -> bool {
	refusing := mem.Allocator{procedure = no_memory}
	home, err := strings.clone("/nowhere", refusing if f.refuse_clone else context.allocator)
	if err != nil {
		testing.expect(t, f.refuse_clone, "no memory for HOME")
		return false
	}
	spelled, serr := strings.clone_to_cstring(folder, context.temp_allocator)
	fd := posix.FD(-1)
	if serr == nil {fd = posix.open(spelled, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})}
	if !testing.expect(t, fd >= 0, "no log folder") {
		delete(home)
		return false
	}
	s, ok, released := appservice.open_reported(fd, appservice.DEFAULT_TIMING, context.allocator, watched_close)
	if !testing.expect(t, ok && released) {
		delete(home)
		return false
	}
	f.s, f.home = s, home
	return true
}

// An injected refusal answers as spawn does when no thread can be made: nothing
// is started and nothing may be waited for.
@(private = "file")
start :: proc(t: ^testing.T, f: ^Fixture, held: ^Held_Service, signal: ^appservice.Signal) -> bool {
	f.held = held
	if f.refuse_spawn {return false}
	service := appservice.Service{name = "held", run = held_run, data = held, signal = signal}
	if !testing.expect_value(t, appservice.spawn(f.s, service), appservice.Spawn_Error.None) {return false}
	f.started = true
	return true
}

// A stop before the service runs would end the thread without running it.
@(private = "file")
entered :: proc(f: ^Fixture, limit: time.Duration) -> bool {
	if !f.started {return false}
	f.waits += 1
	return sync.sema_wait_with_timeout(&f.held.entered, limit)
}

// Lets the worker go on, once, also one that arrives later.
@(private = "file")
permit :: proc(f: ^Fixture) {
	if !f.started || f.permits > 0 || f.stuck {return}
	f.permits += 1
	sync.sema_post(&f.held.arrive)
	sync.sema_post(&f.held.release)
}

// Ends what is still owned. When the join fails a thread still borrows the
// caller's stack, so the process exits before anything unwinds.
@(private = "file")
settle :: proc(t: ^testing.T, f: ^Fixture) {
	if f.s != nil {
		permit(f)
		grace := f.grace_ms
		if grace == 0 {grace = int(LIMIT / time.Millisecond)}
		joined, released := appservice.shutdown_reported(f.s, grace)
		if !joined {
			// Each marker starts a line of its own, whatever the runner wrote.
			fmt.eprint("\n" + STUCK_REPORT + "\n")
			posix._exit(1)
		}
		f.s = nil
		f.joins += 1
		testing.expect(t, released, "the log folder was not released")
	}
	delete(f.home)
	f.home = ""
}

// Both owners were consumed by a leave that joined; nothing of them is used again.
@(private = "file")
consumed :: proc(f: ^Fixture) {
	f.s, f.home = nil, ""
}

// Joined services free their owners once. A failed release of the log folder is
// told apart from the join and fails the exit.
@(test)
joined_owners_are_freed_once :: proc(t: ^testing.T) {
	folder, made := private_home(t)
	if !made {return}
	cases := [?]struct {
		refused, status, exit: int,
		said:                  string,
	}{{-1, 0, 0, ""}, {-1, 1, 1, ""}, {0, 0, 1, LOG_UNCLOSED}, {0, 1, 1, LOG_UNCLOSED}}
	for c in cases {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		context.allocator = mem.tracking_allocator(&track)
		watch(c.refused)
		f: Fixture
		defer settle(t, &f)
		if !prepare(t, &f, folder) {return}
		fd := f.s.logs
		exit, said := leave(f.s, nil, nil, f.home, c.status, 1000)
		if said == NOT_STOPPED {
			testing.expect(t, false, "an empty supervisor did not join")
			return // settle joins it
		}
		consumed(&f)
		testing.expect_value(t, exit, c.exit)
		testing.expect_value(t, said, c.said)
		testing.expect_value(t, closed_n, 1)
		testing.expect_value(t, closed[0], fd)
		testing.expect_value(t, close_errors, 0)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	// A refused HOME takes no descriptor, and a refused start is joined without
	// a wait for a worker that never ran.
	for refuse_clone in ([2]bool{true, false}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		context.allocator = mem.tracking_allocator(&track)
		watch(-1)
		f := Fixture{refuse_clone = refuse_clone, refuse_spawn = !refuse_clone}
		// lifetime: no thread is started; they end after settle below.
		held: Held_Service
		signal: appservice.Signal
		fd := posix.FD(-1)
		{
			defer settle(t, &f)
			if prepare(t, &f, folder) {
				fd = f.s.logs
				testing.expect(t, !start(t, &f, &held, &signal))
				testing.expect(t, !entered(&f, LIMIT))
			}
		}
		testing.expect_value(t, fd >= 0, !refuse_clone)
		testing.expect_value(t, f.waits, 0)
		testing.expect_value(t, f.permits, 0)
		testing.expect_value(t, f.joins, 0 if refuse_clone else 1)
		testing.expect_value(t, closed_n, 0 if refuse_clone else 1)
		if !refuse_clone {testing.expect_value(t, closed[0], fd)}
		testing.expect_value(t, close_errors, 0)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

// A service that does not stop keeps every owner: nothing is freed and the log
// folder stays open. late: the worker had not entered when the wait for it ended.
@(test)
timeout_keeps_the_live_owner :: proc(t: ^testing.T) {
	folder, made := private_home(t)
	if !made {return}
	for late in ([2]bool{false, true}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		context.allocator = mem.tracking_allocator(&track)
		watch(-1)
		f: Fixture
		// lifetime: both outlive the service thread, which settle joins before
		// this iteration ends, or the process exits.
		held := Held_Service{late = late}
		signal: appservice.Signal
		fd := posix.FD(-1)
		{
			defer settle(t, &f)
			if !prepare(t, &f, folder) {return}
			fd = f.s.logs
			if !start(t, &f, &held, &signal) {return}
			arrived := entered(&f, 20 * time.Millisecond if late else LIMIT)
			testing.expect_value(t, arrived, !late)
			// A late worker is left to settle, which permits it and joins.
			if arrived {
				exit, said := leave(f.s, nil, nil, f.home, 0, 20)
				if said != NOT_STOPPED {
					consumed(&f)
					testing.expect(t, false, "leave did not wait for the held worker")
					return
				}
				testing.expect_value(t, exit, 1)
				testing.expect_value(t, closed_n, 0)
				testing.expect(t, is_open(fd))
				testing.expect_value(t, f.home, "/nowhere")
			}
		}
		testing.expect_value(t, f.permits, 1)
		testing.expect_value(t, f.joins, 1)
		testing.expect_value(t, closed_n, 1)
		testing.expect_value(t, closed[0], fd)
		testing.expect_value(t, close_errors, 0)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

when #config(NOKO_MANAGED_LAUNCH_TESTS, false) {
	@(test)
	managed_app_timeout_keeps_launch_custody :: proc(t: ^testing.T) {
		folder, made := private_home(t)
		if !made {return}
		pair: [2]posix.FD
		if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &pair) == .OK) do return
		defer testing.expect(t, posix.close(pair[1]) == .OK)
		host, allocated := new(Generation_Host)
		if !testing.expect(t, allocated == nil && host != nil) {
			testing.expect(t, posix.close(pair[0]) == .OK)
			return
		}
		host.allocator = context.allocator
		host.nodes, host.home = {pair[0], -1, -1, -1, -1}, -1
		defer testing.expect(t, generation_close(&host))

		watch(-1)
		f: Fixture
		// lifetime: settle releases and joins the held worker before closing the
		// generation host or unwinding the service data.
		held: Held_Service
		signal: appservice.Signal
		defer settle(t, &f)
		if !prepare(t, &f, folder) || !start(t, &f, &held, &signal) {return}
		if !testing.expect(t, entered(&f, LIMIT)) do return
		exit, said := leave(f.s, nil, nil, f.home, 0, 20)
		if !testing.expect_value(t, said, NOT_STOPPED) {
			consumed(&f)
			return
		}
		testing.expect_value(t, settle_generation(&host, .None, exit, said == NOT_STOPPED), 1)
		testing.expect(t, host != nil && is_open(pair[0]))
	}
}

// The negative control of settle. It does nothing in a normal run: verify:
// app-shell runs it alone with NOKO_APP_STUCK set and requires the held marker,
// then the report, exit 1 and no line from the deferred cleanup.
@(test)
terminal_timeout_exits :: proc(t: ^testing.T) {
	if posix.getenv("NOKO_APP_STUCK") == nil {return}
	folder, made := private_home(t)
	if !made {return}
	watch(-1)
	f := Fixture{grace_ms = 20, stuck = true}
	// lifetime: borrowed by the worker when settle exits the process.
	held: Held_Service
	signal: appservice.Signal
	defer fmt.eprintln("cleanup ran after a failed join")
	defer settle(t, &f) // lifetime: exits the process while held and signal are still borrowed
	if !prepare(t, &f, folder) {return}
	if !start(t, &f, &held, &signal) {return}
	if !testing.expect(t, entered(&f, LIMIT), "the worker did not start") {return}
	fmt.eprint("\n" + WORKER_HELD + "\n")
}
