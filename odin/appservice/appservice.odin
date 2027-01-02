// A small supervisor for the long running services of a process: one thread per
// service, restart with doubling back-off, bounded shutdown and a private event
// log. docs/migration/noko-app-shell.md, section 6.1.
package appservice

import "core:mem"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

MAX_SERVICES :: 16
MAX_NAME :: 64
MAX_LOG_BYTES :: 16 * 1024 * 1024
LOG_LOCK_MS :: 250
ABORT_LOCK_MS :: 10

Policy :: enum u8 {
	Never,
	On_Failure,
	Always,
}

// name and every returned failure are static literals of [a-z0-9_-]{1,64}. An
// empty failure is success.
Service :: struct {
	name:   string,
	policy: Policy,
	run:    proc(data: rawptr, signal: ^Signal) -> (failure: string),
	// lifetime: the caller owns data and signal and keeps both until shutdown
	// returned true, or for ever when it returned false.
	data:   rawptr,
	signal: ^Signal,
}

Timing :: struct {
	first_ms, last_ms: int,
}

DEFAULT_TIMING :: Timing{1000, 60000}

@(private)
Slot :: struct {
	service:        Service,
	thread:         ^thread.Thread,
	finished:       bool, // guarded by Supervisor.mutex
	disabled:       bool, // guarded by Supervisor.mutex
	disabled_noted: bool, // guarded by Supervisor.mutex: "disabled" is logged once
	aborted_noted:  bool, // guarded by Supervisor.mutex
}

// Heap allocated and never moved: the service threads point at it.
Supervisor :: struct {
	mutex:     sync.Mutex,
	done:      sync.Cond, // a service thread finished
	slots:     [MAX_SERVICES]Slot,
	count:     int, // guarded by mutex
	closing:   bool, // guarded by mutex
	logs:      posix.FD, // owned; -1 without a log
	close:     Close, // releases logs
	log_mutex: sync.Mutex, // one append at a time on this supervisor
	log_released: sync.Futex, // atomic release counter for log_mutex
	failures:  u64, // atomic
	timing:    Timing,
	allocator: mem.Allocator,
	// Test builds only: called by a service thread before it finishes. Set
	// before spawn. lifetime: gate_data outlives the thread.
	gate:      proc(data: rawptr),
	gate_data: rawptr,
}

Spawn_Error :: enum u8 {
	None,
	Bad_Service,
	Duplicate,
	Full,
	Closing,
	Thread,
}

@(private)
Start :: struct {
	s:     ^Supervisor, // lifetime: owned by the caller of shutdown, which joins before freeing
	index: int,
}

valid_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_NAME {return false}
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'a' ..= 'z', '0' ..= '9', '_', '-':
		case:
			return false
		}
	}
	return true
}

next_delay_ms :: proc "contextless" (ms, last_ms: int) -> int {
	if ms >= last_ms - ms {return last_ms}
	return min(2 * ms, last_ms)
}

wants_restart :: proc "contextless" (policy: Policy, failed: bool) -> bool {
	switch policy {
	case .Never:
		return false
	case .On_Failure:
		return failed
	case .Always:
		return true
	}
	return false
}

// One release of a descriptor, false when it reports an error. It is never asked
// twice for one descriptor.
Close :: proc(fd: posix.FD) -> bool

close_descriptor :: proc(fd: posix.FD) -> bool {
	return posix.close(fd) == .OK
}

// logs is an open private directory whose ownership moves here, also on failure,
// or -1 for no log. Without a log every event counts as a failure.
open :: proc(logs: posix.FD, timing: Timing, a: mem.Allocator) -> (^Supervisor, bool) {
	s, ok, _ := open_reported(logs, timing, a)
	return s, ok
}

// open that also tells whether the release of logs after a failure worked.
// released is true when nothing had to be released.
open_reported :: proc(logs: posix.FD, timing: Timing, a: mem.Allocator, close := close_descriptor) -> (supervisor: ^Supervisor, ok, released: bool) {
	s, err := new(Supervisor, a)
	if err != nil {
		unreleased := logs >= 0 && !close(logs)
		return nil, false, !unreleased
	}
	s.logs = logs
	s.close = close
	s.timing = timing
	s.timing.first_ms = max(timing.first_ms, 1)
	s.timing.last_ms = max(timing.last_ms, s.timing.first_ms)
	s.allocator = a
	return s, true, true
}

log_failures :: proc(s: ^Supervisor) -> u64 {
	return sync.atomic_load(&s.failures)
}

spawn :: proc(s: ^Supervisor, service: Service) -> Spawn_Error {
	if !valid_name(service.name) || service.run == nil || service.signal == nil {return .Bad_Service}
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	if s.closing {return .Closing}
	for i in 0 ..< s.count {
		if s.slots[i].service.name == service.name {return .Duplicate}
	}
	if s.count >= MAX_SERVICES {return .Full}
	index := s.count
	s.slots[index] = {service = service}
	// safety: the thread gets a pointer to the supervisor, which shutdown frees
	// only after it joined this thread.
	handle := thread.create_and_start_with_poly_data(Start{s, index}, service_main)
	if handle == nil {
		s.slots[index] = {}
		return .Thread
	}
	s.slots[index].thread = handle
	s.count += 1
	return .None
}

// Stops one service and logs "disabled" once. False for an unknown name.
disable :: proc(s: ^Supervisor, name: string) -> bool {
	note := false
	found := false
	static_name := ""
	{
		sync.mutex_lock(&s.mutex)
		defer sync.mutex_unlock(&s.mutex)
		for i in 0 ..< s.count {
			slot := &s.slots[i]
			if slot.service.name != name {continue}
			found = true
			static_name = slot.service.name
			slot.disabled = true
			signal_stop(slot.service.signal)
			if slot.finished && !slot.disabled_noted {
				slot.disabled_noted = true
				note = true
			}
			break
		}
	}
	if note {log_event(s, static_name, "disabled", "", LOG_LOCK_MS)}
	return found
}

@(private)
note_disabled :: proc(s: ^Supervisor, index: int) {
	note := false
	sync.mutex_lock(&s.mutex)
	slot := &s.slots[index]
	if slot.disabled && !slot.disabled_noted {
		slot.disabled_noted = true
		note = true
	}
	name := slot.service.name
	sync.mutex_unlock(&s.mutex)
	if note {log_event(s, name, "disabled", "", LOG_LOCK_MS)}
}

// False when the service was stopped during the delay.
@(private)
wait_delay :: proc(signal: ^Signal, delay_ms: int) -> bool {
	start := time.tick_now()
	total := time.Duration(delay_ms) * time.Millisecond
	for {
		left := total - time.tick_since(start)
		if left <= 0 {return !signal_stopped(signal)}
		// A notification does not shorten the delay.
		if signal_wait(signal, int((left + time.Millisecond - 1) / time.Millisecond)) == .Stopped {
			return false
		}
	}
}

@(private)
service_main :: proc(start: Start) {
	s := start.s
	service := s.slots[start.index].service
	delay := s.timing.first_ms
	for !signal_stopped(service.signal) {
		log_event(s, service.name, "started", "", LOG_LOCK_MS)
		failure := service.run(service.data, service.signal)
		if signal_stopped(service.signal) {
			note_disabled(s, start.index)
			log_event(s, service.name, "exited", "", LOG_LOCK_MS)
			break
		}
		code := failure
		if code != "" && !valid_name(code) {code = "invalid_failure"}
		log_event(s, service.name, "exited", code, LOG_LOCK_MS)
		if !wants_restart(service.policy, failure != "") {break}
		if !wait_delay(service.signal, delay) {
			note_disabled(s, start.index)
			break
		}
		log_event(s, service.name, "restarted", "", LOG_LOCK_MS)
		delay = next_delay_ms(delay, s.timing.last_ms)
	}
	when ODIN_TEST {if s.gate != nil {s.gate(s.gate_data)}}
	finish(s, start.index)
}

// Ends a service thread. Under one lock it either takes over a "disabled" that
// nobody logged or marks the slot finished, so that disable, which logs only for
// a finished slot, cannot fall between the two. The log call is made outside the
// lock and the slot finishes after it, so shutdown waits for it within its grace.
// The unlock that follows "finished" is the last access to the supervisor.
@(private)
finish :: proc(s: ^Supervisor, index: int) {
	for {
		sync.mutex_lock(&s.mutex)
		slot := &s.slots[index]
		name := slot.service.name
		note := slot.disabled && !slot.disabled_noted
		if note {
			slot.disabled_noted = true
		} else {
			slot.finished = true
			sync.cond_broadcast(&s.done)
		}
		sync.mutex_unlock(&s.mutex)
		if !note {return}
		log_event(s, name, "disabled", "", LOG_LOCK_MS)
	}
}

// Caller holds s.mutex.
@(private)
all_finished :: proc(s: ^Supervisor) -> bool {
	for i in 0 ..< s.count {
		if !s.slots[i].finished {return false}
	}
	return true
}

// True: every thread was joined and s is freed. False: a service did not stop
// within the grace time; s, data and signal must stay valid and the call may be
// repeated.
shutdown :: proc(s: ^Supervisor, grace_ms: int) -> bool {
	joined, _ := shutdown_reported(s, grace_ms)
	return joined
}

// shutdown that also tells whether the log folder was released. joined is the
// answer of shutdown; released is false only for a release that reported an
// error, after which s is freed all the same.
shutdown_reported :: proc(s: ^Supervisor, grace_ms: int) -> (joined, released: bool) {
	start := time.tick_now()
	grace := time.Duration(max(grace_ms, 0)) * time.Millisecond
	sync.mutex_lock(&s.mutex)
	s.closing = true
	for i in 0 ..< s.count {
		signal_stop(s.slots[i].service.signal)
	}
	for !all_finished(s) {
		left := grace - time.tick_since(start)
		if left <= 0 {break}
		sync.cond_wait_with_timeout(&s.done, &s.mutex, left)
	}
	if all_finished(s) {
		count := s.count
		sync.mutex_unlock(&s.mutex)
		for i in 0 ..< count {
			thread.destroy(s.slots[i].thread)
		}
		released = s.logs < 0 || s.close(s.logs)
		a := s.allocator
		free(s, a)
		return true, released
	}
	names: [MAX_SERVICES]string
	n := 0
	for i in 0 ..< s.count {
		slot := &s.slots[i]
		if !slot.finished && !slot.aborted_noted {
			slot.aborted_noted = true
			names[n] = slot.service.name
			n += 1
		}
	}
	sync.mutex_unlock(&s.mutex)
	for i in 0 ..< n {
		log_event(s, names[i], "aborted", "", ABORT_LOCK_MS)
	}
	return false, true
}
