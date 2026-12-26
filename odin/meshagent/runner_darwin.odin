#+build darwin
package meshagent

// Mesh tasks run by drones of one drone folder. State is one heap object,
// because every worker holds a pointer into its slot.

import delegate "../delegate"
import delegatehost "../delegate/host"
import dstore "../delegate/store"
import "../meshserve"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
MESH_LOCK :: "mesh.lock"
@(private)
POLL :: 50 * time.Millisecond

State :: struct {
	a:      mem.Allocator,
	req:    Request, // the strings are owned copies
	lock:   dstore.Lock, // one agent server per drone folder
	host:   delegatehost.Host,
	slots:  [delegate.MAX_ACTIVE]delegatehost.Slot,
	stops:  [delegate.MAX_ACTIVE]bool, // a cancel was asked for the drone
	err_fd: i32,
}

// Owned copies of the strings. nil when memory runs out. args may then go.
create :: proc(req: Request, a: mem.Allocator) -> ^State {
	s, err := new(State, a)
	if err != nil {return nil}
	s.a = a
	s.req = req
	s.req.launch.text = ""
	s.req.launch.executable, s.req.launch.home, s.req.launch.model, s.req.launch.working_dir = "", "", "", ""
	from := [4]string{req.launch.executable, req.launch.home, req.launch.model, req.launch.working_dir}
	to := [4]^string{&s.req.launch.executable, &s.req.launch.home, &s.req.launch.model, &s.req.launch.working_dir}
	for text, i in from {
		copied, cerr := strings.clone(text, a)
		if cerr != nil {
			destroy(s)
			return nil
		}
		to[i]^ = copied
	}
	return s
}

// The runner must be closed.
destroy :: proc(s: ^State) {
	if s == nil {return}
	delete(s.req.launch.executable, s.a)
	delete(s.req.launch.home, s.a)
	delete(s.req.launch.model, s.a)
	delete(s.req.launch.working_dir, s.a)
	free(s, s.a)
}

agent_host :: proc(s: ^State) -> meshserve.Agent_Host {
	return {ctx = s, open = open_runner, close = close_runner}
}

@(private)
say :: proc(fd: i32, parts: ..string) {
	for part in parts {
		data := transmute([]u8)part
		done := 0
		for done < len(data) {
			remaining: int = len(data) - done
			n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(remaining))
			if n < 0 && posix.errno() == .EINTR {continue}
			if n <= 0 {return}
			done += int(n)
		}
	}
}

@(private)
open_runner :: proc(ctx: rawptr, root: string, err_fd: i32) -> (runner: meshserve.Runner, exit: int) {
	s := cast(^State)ctx
	s.err_fd = err_fd
	if delegatehost.open_root(&s.host, root, s.a) != .Ok {
		say(err_fd, "noko: error: drone store unavailable\n")
		return {}, 1
	}
	switch dstore.lock_acquire(&s.lock, s.host.fd, MESH_LOCK, true) {
	case .Free:
	case .Held:
		delegatehost.close(&s.host)
		say(err_fd, "noko: error: a mesh agent host is already running\n")
		return {}, 1
	case .Failed:
		delegatehost.close(&s.host)
		say(err_fd, "noko: error: drone store unavailable\n")
		return {}, 1
	}
	return {
		ctx = s, max_drones = s.req.max_drones, topic_ok = topic_ok, start = start_task,
		tick = tick_drones, cancel = cancel_drone, inspect = inspect_drone, witness = witness_drone,
	}, 0
}

@(private)
close_runner :: proc(ctx: rawptr) {
	s := cast(^State)ctx
	for {
		live, _ := tick_drones(s, true)
		if live == 0 {break}
		time.sleep(POLL)
	}
	dstore.lock_release(&s.lock)
	delegatehost.close(&s.host)
}

// Only the canonical topic:slug spelling.
@(private)
topic_ok :: proc(ctx: rawptr, topic: string) -> bool {
	if !strings.has_prefix(topic, "topic:") {return false}
	_, ok := delegate.topic_of(topic)
	return ok
}

@(private)
start_task :: proc(ctx: rawptr, task: meshserve.Run_Task) -> meshserve.Launch_Result {
	s := cast(^State)ctx
	for &slot, i in s.slots {
		if slot.used || delegatehost.slot_id(&slot) != "" {continue}
		spec := delegatehost.Spec {
			text        = task.payload,
			executable  = s.req.launch.executable,
			home        = s.req.launch.home,
			model       = s.req.launch.model,
			working_dir = s.req.launch.working_dir,
			topic       = task.topic,
			agent       = s.req.launch.agent,
			access      = s.req.launch.access,
			deadline_ms = i64(s.req.launch.deadline_ms),
		}
		switch delegatehost.start(&s.host, &slot, task.drone_id, spec) {
		case .Not_Recorded:
			return .Not_Recorded
		case .Failed:
			delegatehost.slot_release(&s.host, &slot)
			return .Recorded_Failure
		case .Started:
			s.stops[i] = false
			if slot.shared > 0 {
				say(s.err_fd, "noko: warning: another drone may also write to ", spec.working_dir, "\n")
			}
		}
		return .Started
	}
	return .Not_Recorded
}

@(private)
tick_drones :: proc(ctx: rawptr, stop: bool) -> (live: int, finished: bool) {
	s := cast(^State)ctx
	for &slot, i in s.slots {
		if !slot.used {continue}
		if delegatehost.tick(&s.host, &slot, stop || s.stops[i]) {
			finished = true
			delegatehost.slot_release(&s.host, &slot)
			s.stops[i] = false
		} else {
			live += 1
		}
	}
	return
}

@(private)
cancel_drone :: proc(ctx: rawptr, drone_id: string) {
	s := cast(^State)ctx
	for &slot, i in s.slots {
		if slot.used && delegatehost.slot_id(&slot) == drone_id {s.stops[i] = true}
	}
}

// Only a drone that one of our slots drives, whose row is active and whose run
// lock is held.
@(private)
witness_drone :: proc(ctx: rawptr, drone_id: string) -> bool {
	s := cast(^State)ctx
	for &slot in s.slots {
		if slot.used && delegatehost.slot_id(&slot) == drone_id {return delegatehost.running(&s.host, drone_id)}
	}
	return false
}

// A store failure proves nothing.
@(private)
inspect_drone :: proc(ctx: rawptr, drone_id: string, out: ^meshserve.Run_Result) -> meshserve.Drone_View {
	s := cast(^State)ctx
	view: delegatehost.View
	if delegatehost.inspect(&s.host, drone_id, &view) != .Ok {return .Unknown}
	if !view.found {return .Absent}
	if view.live {
		delegatehost.view_release(&s.host, &view)
		return .Live
	}
	state, err := strings.clone(delegate.state_name(view.state), s.a)
	if err != nil {
		delegatehost.view_release(&s.host, &view)
		return .Unknown
	}
	// The strings of the view move into the result; both use s.a.
	out^ = {state = state, reason = view.reason, answer = view.answer, total = view.total, allocator = s.a}
	return .Settled
}
