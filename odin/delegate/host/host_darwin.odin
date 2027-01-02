#+build darwin
// Running drones of one drone folder (docs/migration/noko-research-mesh.md,
// section 7). The row is stored before anything is launched, one worker thread
// runs one adapter turn and only the calling thread uses SQLite. Nothing is
// printed. Every procedure guards the temporary allocator, so a caller that
// polls for a long time does not grow and its own temporary strings survive.
package delegatehost

import delegate "../"
import delegateagent "../agent"
import dstore "../store"
import "../../agentaccess"
import approot "../../approot"
import "../../flowrun"
import "base:intrinsics"
import "base:runtime"
import "core:crypto"
import "core:encoding/uuid"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import "core:time"

@(private)
DRONES :: "drones"
@(private)
SETTLE_TRIES :: 3

Host :: struct {
	fd:    i32, // the drone folder
	path:  string, // owned
	store: dstore.Store,
	a:     mem.Allocator,
	ready: bool,
}

// Borrowed for the call of start. An empty working_dir makes work-ID.
Spec :: struct {
	text, executable, home, model, working_dir, topic: string,
	agent:       delegate.Agent,
	access:      agentaccess.Access,
	deadline_ms: i64,
}

Outcome :: struct {
	state:  delegate.State,
	reason: string, // static
	answer: string, // owned, already cut to delegate.MAX_ANSWER_BYTES
	total:  int,
	stored: bool, // false: the outcome could not be recorded
}

// A slot's address is given to its worker, so a used slot never moves.
Slot :: struct {
	used:    bool,
	shared:  int, // other drones that may write to the same folder
	outcome: Outcome,
	// private
	id:      string, // owned until slot_release
	turn:    delegateagent.Turn, // the strings are owned copies
	worker:  ^thread.Thread,
	lock:    dstore.Lock,
	started: time.Tick,
	written: time.Tick,
	events:  u64,
	running: bool,
}

// .Failed: the drone is recorded and settled and was never run.
Start :: enum u8 {
	Not_Recorded,
	Failed,
	Started,
}

View :: struct {
	found, live:    bool,
	state:          delegate.State,
	reason, answer: string, // owned
	total:          i64,
}

// --- The drone folder ---

// HOME/.noko/nokoapp/drones, made when missing, with its database.
open_home :: proc(h: ^Host, home: string, a: mem.Allocator) -> dstore.Status {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	h^ = {}
	root, app := approot.open(home, .App, true)
	if app != .Ready {return .Unsafe}
	defer posix.close(posix.FD(root))
	buf: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .App, buf[:])
	if !located {return .Unsafe}
	return open_at(h, root, path, a)
}

// ROOT/drones for an explicit root, with the same rules.
open_root :: proc(h: ^Host, root: string, a: mem.Allocator) -> dstore.Status {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	h^ = {}
	croot, cerr := strings.clone_to_cstring(root, context.temp_allocator)
	if cerr != nil {return .Io}
	fd := posix.open(croot, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return .Unsafe}
	defer posix.close(fd)
	if !private_folder(i32(fd)) {return .Unsafe}
	// Agents need a canonical working folder below this one.
	real_buf: [posix.PATH_MAX]u8
	real := posix.realpath(croot, raw_data(real_buf[:]))
	if real == nil {return .Unsafe}
	return open_at(h, i32(fd), string(real), a)
}

@(private)
private_folder :: proc(fd: i32) -> bool {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return false}
	return approot.component_private(
		{mode = u32(transmute(posix._mode_t)st.st_mode), uid = u32(st.st_uid), euid = u32(posix.geteuid())},
	)
}

// root_fd and root_path name the same private folder.
@(private)
open_at :: proc(h: ^Host, root_fd: i32, root_path: string, a: mem.Allocator) -> dstore.Status {
	if posix.mkdirat(posix.FD(root_fd), DRONES, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
		return .Io
	}
	fd := posix.openat(posix.FD(root_fd), DRONES, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return .Unsafe}
	if !private_folder(i32(fd)) {
		_ = posix.close(fd)
		return .Unsafe
	}
	path, perr := strings.concatenate({root_path, "/", DRONES}, a)
	if perr != nil {
		_ = posix.close(fd)
		return .Io
	}
	store, status := dstore.open(i32(fd), path, .Create)
	if status != .Ok {
		delete(path, a)
		_ = posix.close(fd)
		return status
	}
	h^ = {fd = i32(fd), path = path, store = store, a = a, ready = true}
	return .Ok
}

// No slot of this host may be in use.
close :: proc(h: ^Host) {
	if !h.ready {return}
	dstore.close(&h.store)
	_ = posix.close(posix.FD(h.fd))
	delete(h.path, h.a)
	h^ = {}
}

new_id :: proc(buffer: ^[36]u8) -> string {
	context.random_generator = crypto.random_generator()
	return uuid.to_string(uuid.generate_v7(), buffer[:])
}

// --- Owning a drone ---

@(private)
work_turn :: proc(t: ^delegateagent.Turn) {
	// The result is released by another thread, so it is on the shared heap.
	delegateagent.run(t, runtime.heap_allocator())
}

@(private)
free_turn :: proc(t: ^delegateagent.Turn, a: mem.Allocator) {
	delegateagent.release(&t.result, runtime.heap_allocator())
	for text in ([]string{t.id, t.text, t.executable, t.home, t.model, t.working_dir, t.scratch}) {
		delete(text, a)
	}
	t^ = {}
}

// Settles with a few tries; the row later becomes Unknown if all fail.
@(private)
settle :: proc(
	s: ^dstore.Store,
	id: string,
	state: delegate.State,
	reason, detail, usage, answer: string,
	total: i64,
) -> bool {
	for attempt in 0 ..< SETTLE_TRIES {
		if attempt > 0 {time.sleep(200 * time.Millisecond)}
		status := dstore.settle(s, id, state, reason, detail, usage, answer, total)
		if status == .Ok {return true}
		// Someone else settled it: nothing to repeat.
		if status == .Stale {break}
	}
	return false
}

// Owned copies of everything the worker reads. On failure nothing is held.
@(private)
copy_turn :: proc(h: ^Host, id: string, spec: Spec) -> (turn: delegateagent.Turn, slot_copy: string, ok: bool) {
	building: delegateagent.Turn
	own: string
	done := false
	defer if !done {
		free_turn(&building, h.a)
		delete(own, h.a)
	}
	err: mem.Allocator_Error
	if own, err = strings.clone(id, h.a); err != nil {return}
	if building.id, err = strings.clone(id, h.a); err != nil {return}
	if building.text, err = strings.clone(spec.text, h.a); err != nil {return}
	if building.executable, err = strings.clone(spec.executable, h.a); err != nil {return}
	if building.home, err = strings.clone(spec.home, h.a); err != nil {return}
	if building.model, err = strings.clone(spec.model, h.a); err != nil {return}
	if spec.working_dir == "" {
		building.working_dir, err = strings.concatenate({h.path, "/work-", id}, h.a)
	} else {
		building.working_dir, err = strings.clone(spec.working_dir, h.a)
	}
	if err != nil {return}
	if building.scratch, err = strings.concatenate({h.path, "/scratch-", id}, h.a); err != nil {return}
	building.agent = spec.agent
	building.level = spec.access.level
	building.deadline_ms = u64(max(spec.deadline_ms, 0))
	done = true
	return building, own, true
}

// Takes the run lock, records the drone as Starting and launches it. The slot
// must be released, when it was used before.
start :: proc(h: ^Host, slot: ^Slot, id: string, spec: Spec) -> Start {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !h.ready || slot.used || slot.id != "" {return .Not_Recorded}
	turn, own, copied := copy_turn(h, id, spec)
	if !copied {return .Not_Recorded}
	lock: dstore.Lock
	buffer: [64]u8
	name, named := dstore.run_lock_name(&buffer, id)
	if !named || dstore.lock_acquire(&lock, h.fd, name, false) != .Free {
		free_turn(&turn, h.a)
		delete(own, h.a)
		return .Not_Recorded
	}
	// The row is committed before anything is launched.
	record := dstore.Record {
		id          = turn.id,
		topic       = spec.topic,
		working_dir = turn.working_dir,
		model       = turn.model,
		agent       = spec.agent,
		access      = spec.access,
		started_ms  = time.to_unix_nanoseconds(time.now()) / 1_000_000,
		deadline_ms = spec.deadline_ms,
	}
	shared, inserted := dstore.insert(&h.store, record, {turn.text, turn.executable, turn.home}, .Starting)
	if inserted != .Ok {
		dstore.lock_release(&lock)
		free_turn(&turn, h.a)
		delete(own, h.a)
		return .Not_Recorded
	}
	slot^ = {shared = len(shared), id = own, turn = turn, lock = lock, started = time.tick_now()}
	failure := ""
	if spec.working_dir == "" && !flowrun.create_child(slot.turn.working_dir) {
		failure = "launch_paths_refused"
	}
	if failure == "" {
		// lifetime: the slot stays in place; tick joins the worker before it frees the turn
		slot.worker = thread.create_and_start_with_poly_data(&slot.turn, work_turn)
		if slot.worker == nil {failure = "thread_unavailable"}
	}
	if failure != "" {
		stored := settle(&h.store, slot.turn.id, .Failed_Error, failure, failure, "", "", 0)
		slot.outcome = {state = .Failed_Error, reason = failure, stored = stored}
		free_turn(&slot.turn, h.a)
		dstore.lock_release(&slot.lock)
		return .Failed
	}
	slot.used = true
	return .Started
}

// Writes the counters and, at the end of the turn, settles it and publishes
// slot.outcome. True when the slot runs nothing. `stop` asks the turn to end.
tick :: proc(h: ^Host, slot: ^Slot, stop: bool) -> (finished: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !slot.used {return true}
	t := &slot.turn
	s := &h.store
	done := intrinsics.atomic_load(&t.done)
	cancel := stop
	if !done && !cancel {
		if r, got := dstore.get(s, t.id); got == .Ok && r.cancel_requested {cancel = true}
	}
	if cancel {intrinsics.atomic_store(&t.stop, true)}
	events := intrinsics.atomic_load(&t.events)
	elapsed := i64(time.duration_milliseconds(time.tick_since(slot.started)))
	first := !slot.running && events > 0
	due := events != slot.events && time.tick_since(slot.written) >= time.Second
	if first || due || done {
		if events > 0 || done {
			if dstore.progress(s, t.id, i64(events), elapsed) == .Ok {
				slot.events, slot.written = events, time.tick_now()
				slot.running ||= events > 0
			}
		}
	}
	if !done {return false}

	thread.join(slot.worker)
	thread.destroy(slot.worker)
	slot.worker = nil
	result := t.result
	state := delegate.result_of(result.facts)
	reason := delegate.reason_of(result.facts, result.reason)
	kept: string
	if state == .Completed || state == .Truncated {
		kept, _ = delegate.cut_answer(result.answer, delegate.MAX_ANSWER_BYTES)
	}
	total := state == .Completed || state == .Truncated ? len(result.answer) : 0
	stored := settle(s, t.id, state, reason, result.reason, result.usage, kept, i64(total))
	answer, err := strings.clone(kept, h.a)
	if err != nil {
		// The stored row still holds the answer; the caller must not use an empty one.
		answer, state, reason = "", .Unknown, "out_of_memory"
	}
	slot.outcome = {state = state, reason = reason, answer = answer, total = total, stored = stored}
	free_turn(&slot.turn, h.a)
	dstore.lock_release(&slot.lock)
	slot.used = false
	return true
}

// The drone of the slot, borrowed until slot_release.
slot_id :: proc(slot: ^Slot) -> string {
	return slot.id
}

// Frees the outcome and the ID of a finished slot.
slot_release :: proc(h: ^Host, slot: ^Slot) {
	if slot.used {return}
	delete(slot.outcome.answer, h.a)
	delete(slot.id, h.a)
	slot^ = {}
}

// --- Observing ---

@(private)
active :: proc(s: delegate.State) -> bool {
	return s == .Starting || s == .Running
}

// Whether the drone still runs: an active stored row whose run lock is held. It
// reads only and settles nothing, so false proves nothing.
running :: proc(h: ^Host, id: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !h.ready {return false}
	r, status := dstore.get(&h.store, id)
	if status != .Ok || !active(r.state) {return false}
	buffer: [64]u8
	name, named := dstore.run_lock_name(&buffer, id)
	return named && dstore.lock_probe(h.fd, name) == .Held
}

// An active row whose owner no longer holds its lock is settled as lost first.
// A held lock is a live drone. "Cannot tell" is a failure with an empty view,
// never a live or an ended drone. A missing row is .Ok with found false.
inspect :: proc(h: ^Host, id: string, out: ^View) -> dstore.Status {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	out^ = {}
	if !h.ready {return .Io}
	s := &h.store
	r, status := dstore.get(s, id)
	if status == .Not_Found {return .Ok}
	if status != .Ok {return status}
	if active(r.state) {
		buffer: [64]u8
		name, named := dstore.run_lock_name(&buffer, id)
		if !named {return .Io}
		lock: dstore.Lock
		owner := dstore.lock_probe(h.fd, name)
		if owner == .Free {owner = dstore.lock_acquire(&lock, h.fd, name, false)}
		defer dstore.lock_release(&lock)
		switch owner {
		case .Held:
		case .Failed: return .Io
		case .Free:
			r, status = dstore.get(s, id)
			if status != .Ok {return status}
			if active(r.state) {
				if lost := dstore.lost(s, id); lost != .Ok {return lost}
				r, status = dstore.get(s, id)
				if status != .Ok {return status}
			}
		}
	}
	built := View{found = true, live = active(r.state), state = r.state, total = r.answer_total}
	err: mem.Allocator_Error
	if built.reason, err = strings.clone(r.reason, h.a); err != nil {return .Io}
	if r.state == .Completed || r.state == .Truncated {
		text, got := dstore.answer(s, id)
		// The kept bytes must be all the row holds. answer_total also counts what
		// was cut off before it was stored.
		if got == .Ok && i64(len(text)) != r.answer_bytes {got = .Io}
		if got != .Ok {
			delete(built.reason, h.a)
			return got
		}
		if built.answer, err = strings.clone(text, h.a); err != nil {
			delete(built.reason, h.a)
			return .Io
		}
	}
	out^ = built
	return .Ok
}

view_release :: proc(h: ^Host, v: ^View) {
	delete(v.reason, h.a)
	delete(v.answer, h.a)
	v^ = {}
}
