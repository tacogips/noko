#+build darwin
package main

// `noko send` and `noko drone` with a real agent
// (docs/migration/noko-delegate-agents.md). HOME, signals, the model default,
// the loops and the printing live here; the decisions are in odin/delegate.
//
// One Slot per owned drone, used by the direct send and by `send --serve`, so
// there is one start path and one settle path. Nothing from the temporary
// allocator is kept across a pass of a polling loop.

import adapter "../../adapter"
import approot "../../approot"
import delegate "../../delegate"
import delegateagent "../../delegate/agent"
import dstore "../../delegate/store"
import flowrun "../../flowrun"
import mc "../../modelconfig"
import pdfcli "../../pdfcli"
import wb "../../workboard"
import "base:intrinsics"
import "core:crypto"
import "core:encoding/uuid"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import "core:time"

@(private = "file")
DRONES :: "drones"
@(private = "file")
POLL :: 100 * time.Millisecond
@(private = "file")
CANCEL_WAIT :: 15 * time.Second

@(private)
Home :: struct {
	fd:   i32, // the drone folder
	path: string, // heap
}

@(private)
Slot :: struct {
	used:     bool,
	turn:     delegateagent.Turn, // the strings are heap copies
	worker:   ^thread.Thread,
	lock:     dstore.Lock,
	started:  time.Tick,
	written:  time.Tick,
	events:   u64,
	running:  bool,
}

@(private = "file")
out_line :: proc(text: string) -> bool {
	return pdfcli.write_all(.Out, text)
}

@(private = "file")
err_line :: proc(parts: ..string) {
	for p in parts {_ = pdfcli.write_all(.Err, p)}
	_ = pdfcli.write_all(.Err, "\n")
}

@(private = "file")
emit :: proc(out, err: ^strings.Builder) -> bool {
	ok := true
	if strings.builder_len(out^) > 0 {ok = pdfcli.write_all(.Out, strings.to_string(out^))}
	if strings.builder_len(err^) > 0 {ok = pdfcli.write_all(.Err, strings.to_string(err^)) && ok}
	return ok
}

// --- The drone folder, HOME/.noko/nokoapp/drones ---

// .Absent when create is false and the folder does not exist.
@(private = "file")
open_home :: proc(create: bool) -> (h: Home, status: dstore.Status) {
	home := process_home()
	root, app := approot.open(home, .App, create)
	#partial switch app {
	case .Absent: return {}, .Absent
	case .Ready:
	case: return {}, .Unsafe
	}
	defer posix.close(posix.FD(root))
	if create && posix.mkdirat(posix.FD(root), DRONES, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
		return {}, .Io
	}
	fd := posix.openat(posix.FD(root), DRONES, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		return {}, posix.errno() == .ENOENT ? .Absent : .Unsafe
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK ||
	   !approot.component_private(
		   {mode = u32(transmute(posix._mode_t)st.st_mode), uid = u32(st.st_uid), euid = u32(posix.geteuid())},
	   ) {
		_ = posix.close(fd)
		return {}, .Unsafe
	}
	buf: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .App, buf[:])
	if !located {
		_ = posix.close(fd)
		return {}, .Unsafe
	}
	return Home{i32(fd), strings.concatenate({path, "/", DRONES})}, .Ok
}

@(private = "file")
close_home :: proc(h: ^Home) {
	_ = posix.close(posix.FD(h.fd))
	delete(h.path)
	h^ = {}
}

@(private = "file")
unavailable :: proc(command: string) -> int {
	err_line("noko: ", command, ": drone store unavailable")
	return 1
}

// --- Observing ---

// An active drone whose owner no longer holds its lock is settled as lost.
// "Cannot tell" leaves it as it is.
@(private = "file")
observe :: proc(s: ^dstore.Store, h: Home, id: string) {
	buffer: [64]u8
	name, ok := dstore.run_lock_name(&buffer, id)
	if !ok || dstore.lock_probe(h.fd, name) != .Free {return}
	lock: dstore.Lock
	if dstore.lock_acquire(&lock, h.fd, name, false) != .Free {return}
	defer dstore.lock_release(&lock)
	r, got := dstore.get(s, id)
	if got == .Ok && (r.state == .Starting || r.state == .Running) {
		_ = dstore.lost(s, id)
	}
}

@(private = "file")
is_active :: proc(s: delegate.State) -> bool {
	return s == .Starting || s == .Running
}

// The record after a lost owner has been accounted for.
@(private = "file")
look :: proc(s: ^dstore.Store, h: Home, id: string) -> (dstore.Record, dstore.Status) {
	r, status := dstore.get(s, id)
	if status == .Ok && is_active(r.state) {
		observe(s, h, id)
		r, status = dstore.get(s, id)
	}
	return r, status
}

// The stored answer and the result text, and the exit code.
@(private = "file")
print_result :: proc(s: ^dstore.Store, r: dstore.Record, format: delegate.Format) -> int {
	text: string
	if r.state == .Completed || r.state == .Truncated {
		got: dstore.Status
		text, got = dstore.answer(s, r.id)
		if got != .Ok {
			err_line("noko: drone ", r.id, ": the answer could not be read")
			return 1
		}
	}
	out := strings.builder_make(context.temp_allocator)
	err := strings.builder_make(context.temp_allocator)
	delegate.render_result(&out, &err, r, text, format)
	if !emit(&out, &err) {
		err_line("noko: error: writing the result failed")
		return 1
	}
	return delegate.exit_of(r.state)
}

@(private = "file")
print_progress :: proc(r: dstore.Record, format: delegate.Format) {
	b := strings.builder_make(context.temp_allocator)
	switch format {
	case .Text:
		delegate.render_progress_text(&b, r.state)
		_ = pdfcli.write_all(.Err, strings.to_string(b))
	case .Jsonl:
		delegate.render_progress_frame(&b, r)
		_ = out_line(strings.to_string(b))
	case .Json:
	}
}

// --- Owning a drone ---

@(private = "file")
work_turn :: proc(t: ^delegateagent.Turn) {
	delegateagent.run(t, context.allocator)
}

// Settles with three tries; the row later becomes Unknown if all fail. True when
// an outcome is recorded, by this call or earlier by someone else.
@(private = "file")
settle :: proc(
	s: ^dstore.Store,
	id: string,
	state: delegate.State,
	reason, detail, usage, answer: string,
	total: i64,
) -> bool {
	for attempt in 0 ..< 3 {
		if attempt > 0 {time.sleep(200 * time.Millisecond)}
		status := dstore.settle(s, id, state, reason, detail, usage, answer, total)
		// Stale: someone else settled it, so there is nothing to repeat.
		if status == .Ok || status == .Stale {return true}
	}
	err_line("noko: send: drone ", id, ": the outcome could not be recorded")
	return false
}

@(private = "file")
free_turn :: proc(t: ^delegateagent.Turn) {
	delegateagent.release(&t.result, context.allocator)
	for text in ([]string{t.id, t.text, t.executable, t.home, t.model, t.working_dir, t.scratch}) {
		delete(text)
	}
	t^ = {}
}

// The row is already Starting and the run lock is held. On failure the drone is
// settled and the lock released: .Settled when that was recorded, else .Unrecorded.
@(private = "file")
start_slot :: proc(s: ^dstore.Store, h: Home, slot: ^Slot, r: dstore.Record, l: dstore.Launch) -> Serve_Claim {
	slot.turn = {
		id          = strings.clone(r.id),
		text        = strings.clone(l.text),
		executable  = strings.clone(l.executable),
		home        = strings.clone(l.home),
		model       = strings.clone(r.model),
		working_dir = strings.clone(r.working_dir),
		scratch     = strings.concatenate({h.path, "/scratch-", r.id}),
		agent       = r.agent,
		level       = r.access.level,
		deadline_ms = u64(r.deadline_ms),
	}
	slot.started = time.tick_now()
	slot.written = {}
	slot.events = 0
	slot.running = false
	// The folder that Noko makes for an empty-folder agent, after the record.
	work := strings.concatenate({h.path, "/work-", r.id}, context.temp_allocator)
	failure := ""
	if r.working_dir == work && !flowrun.create_child(work) {
		failure = "launch_paths_refused"
	}
	if failure == "" {
		// lifetime: slots is a fixed array; tick_slot joins the worker before it frees the turn.
		slot.worker = thread.create_and_start_with_poly_data(&slot.turn, work_turn)
		if slot.worker == nil {failure = "thread_unavailable"}
	}
	if failure != "" {
		recorded := settle(s, slot.turn.id, .Failed_Error, failure, failure, "", "", 0)
		free_turn(&slot.turn)
		dstore.lock_release(&slot.lock)
		return .Settled if recorded else .Unrecorded
	}
	slot.used = true
	return .Started
}

// Writes the counters and, at the end of the turn, settles it. finished is true
// once the slot is free again, and recorded is false when the outcome of that
// turn could not be written. `stop` asks the turn to end.
@(private = "file")
tick_slot :: proc(s: ^dstore.Store, slot: ^Slot, stop: bool) -> (finished, recorded: bool) {
	t := &slot.turn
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
	if !done {return false, true}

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
	total := state == .Completed || state == .Truncated ? i64(len(result.answer)) : 0
	recorded = settle(s, t.id, state, reason, result.reason, result.usage, kept, total)
	free_turn(&slot.turn)
	dstore.lock_release(&slot.lock)
	slot.used = false
	return true, recorded
}

// --- send ---

// Also the usage text of `noko tui --topics` and `--topic`.
usage_message :: proc(u: delegate.Usage) -> string {
	switch u {
	case .None, .Invalid: return "invalid send arguments"
	case .Authorize_Required: return "--authorize-launch is required"
	case .Agent_Required: return "--agent and --executable are required"
	case .Unsupported_Agent: return "this agent runs no tools and cannot take a task"
	case .Home_Required: return "--home is required for this agent"
	case .Home_Refused: return "--home is not used by this agent"
	}
	return "invalid send arguments"
}

@(private = "file")
usage_failure :: proc(message: string) -> int {
	err_line("noko: usage: ", message)
	err_line("Try: noko send --help")
	return 2
}

delegate_send_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	command, usage, unsupported := delegate.parse_send(args)
	if usage != .None {return usage_failure(usage_message(usage))}
	switch unsupported {
	case .None:
	case .Node:
		err_line("noko: send: --node is not supported: only local agents can be launched")
		return 1
	case .Workflow:
		err_line("noko: send: --workflow is not supported: send runs one agent turn")
		return 1
	case .After:
		err_line("noko: send: --after is not supported")
		return 1
	}
	#partial switch c in command {
	case delegate.Serve_Request: return serve(c.once)
	case delegate.Launch_Request: return launch(c)
	}
	return usage_failure("invalid send arguments")
}

@(private = "file")
model_route :: proc(agent: delegate.Agent) -> (mc.Route, bool) {
	for r in mc.Route {
		if mc.route_name(r) == delegate.agent_name(agent) {return r, true}
	}
	return {}, false
}

@(private = "file")
current_dir :: proc() -> (string, bool) {
	buf: [posix.PATH_MAX]u8
	cwd := posix.getcwd(raw_data(buf[:]), len(buf))
	if cwd == nil {return "", false}
	real_buf: [posix.PATH_MAX]u8
	real := posix.realpath(cwd, raw_data(real_buf[:]))
	if real == nil {return "", false}
	return strings.clone(string(real)), true
}

@(private = "file")
refusal :: proc(q: delegate.Launch_Request, check: delegateagent.Check) -> int {
	switch check {
	case .Ok:
	case .Access_Unsupported:
		err_line(
			"noko: send: access_unsupported route=",
			delegate.agent_name(q.agent),
			" agentSandbox=",
			level_name(q),
		)
	case .Executable:
		err_line("noko: send: the executable is not usable for this agent (absolute canonical path required)")
	case .Working_Dir:
		err_line("noko: send: the working directory is not usable for this agent")
	case .Home:
		err_line("noko: send: the --home folder is not usable for this agent")
	}
	return 1
}

@(private = "file")
level_name :: proc(q: delegate.Launch_Request) -> string {
	switch q.access.level {
	case .Locked: return "no-tools"
	case .Read_Only: return "read-only"
	case .Workspace_Write: return "workspace-write"
	case .Danger_Full_Access: return "danger-full-access"
	}
	return ""
}

@(private = "file")
now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private = "file")
launch :: proc(q: delegate.Launch_Request) -> int {
	if !adapter.prompt_valid(q.text, "") {return usage_failure("the task text is empty or too long")}
	route, routed := model_route(q.agent)
	if !routed {return usage_failure(usage_message(.Unsupported_Agent))}
	model := q.model
	if model != "" {
		if !mc.model_ok(route, model) {
			model_refused(route)
			return 2
		}
	} else {
		configured, code := configured_model(route, context.allocator)
		if code != 0 {return code}
		model = configured
	}
	working_dir := q.working_dir
	if working_dir == "" && !delegateagent.needs_empty_folder(q.agent) {
		cwd, ok := current_dir()
		if !ok {
			err_line("noko: send: the current directory cannot be read")
			return 1
		}
		working_dir = cwd
	}
	checked := delegateagent.check(q.agent, q.access.level, q.executable, working_dir, q.home)
	if checked != .Ok {return refusal(q, checked)}

	// Who owns the drone. Nothing is created for --detach without a host.
	hosted := false
	if q.detach {
		h, found := open_home(false)
		if found == .Ok {
			defer close_home(&h)
			switch dstore.lock_probe(h.fd, dstore.HOST_LOCK) {
			case .Held: hosted = true
			case .Free:
			case .Failed: return unavailable("send")
			}
		} else if found != .Absent {
			return unavailable("send")
		}
		if !hosted {
			err_line("detach requires a persistent host")
			return 1
		}
	}
	h, opened := open_home(true)
	if opened != .Ok {return unavailable("send")}
	defer close_home(&h)
	if !q.detach && !q.local {
		switch dstore.lock_probe(h.fd, dstore.HOST_LOCK) {
		case .Held: hosted = true
		case .Free:
		case .Failed: return unavailable("send")
		}
	}
	s, stored := dstore.open(h.fd, h.path, .Create)
	if stored != .Ok {return unavailable("send")}
	defer dstore.close(&s)

	context.random_generator = crypto.random_generator()
	identifier := uuid.generate_v7()
	id_text := uuid.to_string(identifier, context.allocator)
	defer delete(id_text)
	topic := q.topic
	folder := working_dir
	if folder == "" {folder = strings.concatenate({h.path, "/work-", id_text}, context.temp_allocator)}
	folder = strings.clone(folder)
	defer delete(folder)
	record := dstore.Record {
		id          = id_text,
		topic       = strings.clone(wb.topic_string(&topic)),
		working_dir = folder,
		model       = model,
		agent       = q.agent,
		access      = q.access,
		started_ms  = now_ms(),
		deadline_ms = i64(q.deadline_ms),
	}
	defer delete(record.topic)
	launch_data := dstore.Launch{q.text, q.executable, q.home}
	if hosted {
		return send_hosted(&s, h, q, record, launch_data)
	}
	return send_direct(&s, h, q, record, launch_data)
}

@(private = "file")
warn_shared :: proc(shared: []string, folder: string) {
	for other in shared {
		err_line("noko: warning: drone ", other, " may also write to ", folder)
	}
}

// The line or frame that names the new drone, before anything is waited for.
@(private = "file")
announce :: proc(r: dstore.Record, format: delegate.Format) {
	b := strings.builder_make(context.temp_allocator)
	if format == .Jsonl {
		delegate.render_routing_frame(&b, r)
		_ = out_line(strings.to_string(b))
		return
	}
	delegate.render_drone_line(&b, r.id)
	_ = pdfcli.write_all(.Err, strings.to_string(b))
}

@(private = "file")
interrupted :: proc(id: string, format: delegate.Format) -> int {
	if format == .Jsonl {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"message":"interrupted; drone `)
		strings.write_string(&b, id)
		strings.write_string(&b, `","type":"error"}`)
		strings.write_byte(&b, '\n')
		_ = out_line(strings.to_string(b))
	}
	err_line("interrupted; drone ", id)
	return 1
}

@(private = "file")
send_direct :: proc(
	s: ^dstore.Store,
	h: Home,
	q: delegate.Launch_Request,
	record: dstore.Record,
	l: dstore.Launch,
) -> int {
	slot: Slot
	buffer: [64]u8
	name, named := dstore.run_lock_name(&buffer, record.id)
	if !named || dstore.lock_acquire(&slot.lock, h.fd, name, false) != .Free {return unavailable("send")}
	// Record first: the row is committed before anything is launched.
	shared, inserted := dstore.insert(s, record, l, .Starting)
	if inserted != .Ok {
		dstore.lock_release(&slot.lock)
		return unavailable("send")
	}
	announce(record, q.format)
	warn_shared(shared, record.working_dir)
	if !flowrun.darwin_arm(nil) {
		_ = dstore.settle(s, record.id, .Failed_Error, "signals_unavailable", "", "", "", 0)
		dstore.lock_release(&slot.lock)
		err_line("noko: send: signals cannot be handled")
		return 1
	}
	defer flowrun.darwin_disarm(nil)
	id := strings.clone(record.id)
	defer delete(id)

	previous: delegate.State = .Queued
	if r, got := dstore.get(s, id); got == .Ok {
		print_progress(r, q.format)
		previous = r.state
	}
	started := start_slot(s, h, &slot, record, l) == .Started
	signalled := false
	for started {
		signalled = signalled || flowrun.darwin_cancelled(nil)
		// The row read below shows whether the outcome was recorded.
		finished, _ := tick_slot(s, &slot, signalled)
		if r, got := dstore.get(s, id); got == .Ok && r.state != previous {
			print_progress(r, q.format)
			previous = r.state
		}
		if finished {break}
		free_all(context.temp_allocator)
		time.sleep(POLL)
	}
	r, got := dstore.get(s, id)
	if got != .Ok || !delegate.terminal(r.state) {
		err_line("noko: send: drone ", id, ": the outcome could not be recorded")
		return 1
	}
	if r.state != previous {print_progress(r, q.format)}
	if signalled {return interrupted(id, q.format)}
	return print_result(s, r, q.format)
}

@(private = "file")
receipt :: proc(r: dstore.Record, format: delegate.Format) -> int {
	b := strings.builder_make(context.temp_allocator)
	delegate.render_receipt(&b, r, format)
	return out_line(strings.to_string(b)) ? 0 : 1
}

@(private = "file")
send_hosted :: proc(
	s: ^dstore.Store,
	h: Home,
	q: delegate.Launch_Request,
	record: dstore.Record,
	l: dstore.Launch,
) -> int {
	// The signals are armed before the row exists, so an interrupt is never lost.
	if !flowrun.darwin_arm(nil) {
		err_line("noko: send: signals cannot be handled")
		return 1
	}
	defer flowrun.darwin_disarm(nil)
	shared, inserted := dstore.insert(s, record, l, .Queued)
	if inserted != .Ok {return unavailable("send")}
	id := strings.clone(record.id)
	defer delete(id)
	warn_shared(shared, record.working_dir)
	if q.detach {
		r, got := dstore.get(s, id)
		if got != .Ok {return unavailable("send")}
		return receipt(r, q.format)
	}
	announce(record, q.format)

	previous := -1
	for {
		if flowrun.darwin_cancelled(nil) {
			r, got := dstore.get(s, id)
			if got != .Ok {return unavailable("send")}
			return receipt(r, q.format)
		}
		r, got := look(s, h, id)
		if got != .Ok {return unavailable("send")}
		if r.state == .Queued && dstore.lock_probe(h.fd, dstore.HOST_LOCK) == .Free {
			if dstore.withdraw(s, id, "host_stopped") == .Ok {
				r, got = dstore.get(s, id)
				if got != .Ok {return unavailable("send")}
			}
		}
		if int(r.state) != previous {
			print_progress(r, q.format)
			previous = int(r.state)
		}
		if delegate.terminal(r.state) {return print_result(s, r, q.format)}
		free_all(context.temp_allocator)
		time.sleep(POLL)
	}
}

// --- send --serve ---

// The foreground host. It owns every drone it claims; a signal cancels them.
@(private = "file")
serve :: proc(once: bool) -> int {
	h, opened := open_home(true)
	if opened != .Ok {return unavailable("send")}
	defer close_home(&h)
	host: dstore.Lock
	switch dstore.lock_acquire(&host, h.fd, dstore.HOST_LOCK, true) {
	case .Free:
	case .Held:
		err_line("noko: send: a send host is already running")
		return 1
	case .Failed:
		return unavailable("send")
	}
	defer dstore.lock_release(&host)
	s, stored := dstore.open(h.fd, h.path, .Create)
	if stored != .Ok {return unavailable("send")}
	defer dstore.close(&s)
	if !flowrun.darwin_arm(nil) {
		err_line("noko: send: signals cannot be handled")
		return 1
	}
	defer flowrun.darwin_disarm(nil)
	err_line("noko: send: host ready")

	// lifetime: worker threads point into slots; serve_loop returns only when every slot is free.
	slots: [delegate.MAX_ACTIVE]Slot
	real := Serve_Real{&s, h, &slots}
	end := serve_loop(serve_real_ops(&real), once)
	if end.gave_up {err_line("noko: send: host gave up: ", serve_cause(end.cause))}
	return 1 if end.gave_up || end.unrecorded else 0
}

// What one attempt on a queued drone did.
@(private)
Serve_Claim :: enum u8 {
	Started, // a slot owns it
	Settled, // the launch failed and that is recorded
	Unrecorded, // the launch failed and could not be recorded
	Contended, // another process holds it or has already moved it
	Failed, // its lock or the store cannot be used
}

// A one-shot host makes this many passes in a row without progress, POLL apart,
// before it gives up. A continuous host keeps trying.
@(private)
SERVE_RETRIES :: 50

// Everything the host loop touches, so that a test can script it.
@(private)
Serve_Ops :: struct {
	data:      rawptr, // lifetime: borrowed for the call of serve_loop
	cancelled: proc(data: rawptr) -> bool,
	observe:   proc(data: rawptr),
	queued:    proc(data: rawptr) -> (string, dstore.Status),
	claim:     proc(data: rawptr, slot: int, id: string) -> Serve_Claim,
	tick:      proc(data: rawptr, slot: int, stop: bool) -> (finished, recorded: bool),
	pause:     proc(data: rawptr),
}

@(private)
Serve_Cause :: enum u8 {
	None,
	Queue_Unreadable,
	Held_Elsewhere,
	Unclaimable,
}

@(private)
Serve_End :: struct {
	gave_up:    bool,
	cause:      Serve_Cause, // of the last attempt that made no progress
	unrecorded: bool, // some outcome could not be written
}

@(private = "file")
serve_cause :: proc(c: Serve_Cause) -> string {
	switch c {
	case .None: return "no progress"
	case .Queue_Unreadable: return "the queue cannot be read"
	case .Held_Elsewhere: return "a queued drone stays held by another process"
	case .Unclaimable: return "a queued drone cannot be claimed"
	}
	return "no progress"
}

// Returns only when it owns no drone: after a signal, or, once, when the queue is
// empty or no progress is possible.
@(private)
serve_loop :: proc(ops: Serve_Ops, once: bool) -> (end: Serve_End) {
	held: [delegate.MAX_ACTIVE]bool
	stopping := false
	misses := 0
	for {
		stopping = stopping || ops.cancelled(ops.data)
		ops.observe(ops.data)
		busy := 0
		for &owned, i in held {
			if !owned {continue}
			finished, recorded := ops.tick(ops.data, i, stopping)
			if !recorded {end.unrecorded = true}
			if finished {owned = false} else {busy += 1}
		}
		// Whether a drone may still wait in the queue.
		queued := false
		if !stopping && !end.gave_up {
			cause := Serve_Cause.None
			for &owned, i in held {
				if owned {continue}
				id, status := ops.queued(ops.data)
				if status == .Not_Found {
					misses, queued = 0, false
					break
				}
				queued = true
				if status != .Ok {
					cause = .Queue_Unreadable
					break
				}
				switch ops.claim(ops.data, i, id) {
				case .Started:
					owned = true
					busy += 1
					misses, queued = 0, false
				case .Settled:
					misses = 0
				case .Unrecorded:
					misses = 0
					end.unrecorded = true
				case .Contended:
					cause = .Held_Elsewhere
				case .Failed:
					cause = .Unclaimable
				}
				if cause != .None {break}
			}
			if cause != .None {
				end.cause = cause
				misses += 1
				// Claim nothing more; the owned drones still run to their end.
				end.gave_up = once && misses >= SERVE_RETRIES
			}
		}
		if busy == 0 && (stopping || end.gave_up || (once && !queued)) {return}
		ops.pause(ops.data)
	}
}

@(private = "file")
Serve_Real :: struct {
	// lifetime: the store and the slots belong to serve, which outlives the loop.
	s:     ^dstore.Store,
	h:     Home,
	slots: ^[delegate.MAX_ACTIVE]Slot,
}

@(private = "file")
serve_real_ops :: proc(real: ^Serve_Real) -> Serve_Ops {
	return {
		data = real,
		cancelled = proc(data: rawptr) -> bool {return flowrun.darwin_cancelled(nil)},
		observe = proc(data: rawptr) {
			real := (^Serve_Real)(data)
			if ids, listed := dstore.active(real.s); listed == .Ok {
				for id in ids {observe(real.s, real.h, id)}
			}
		},
		queued = proc(data: rawptr) -> (string, dstore.Status) {
			return dstore.oldest_queued((^Serve_Real)(data).s)
		},
		claim = proc(data: rawptr, slot: int, id: string) -> Serve_Claim {
			real := (^Serve_Real)(data)
			return claim_into(real.s, real.h, &real.slots[slot], id)
		},
		tick = proc(data: rawptr, slot: int, stop: bool) -> (bool, bool) {
			real := (^Serve_Real)(data)
			return tick_slot(real.s, &real.slots[slot], stop)
		},
		pause = proc(data: rawptr) {
			free_all(context.temp_allocator)
			time.sleep(POLL)
		},
	}
}

// Takes the run lock, claims the queued drone and starts it.
@(private)
claim_into :: proc(s: ^dstore.Store, h: Home, slot: ^Slot, id: string) -> Serve_Claim {
	buffer: [64]u8
	name, named := dstore.run_lock_name(&buffer, id)
	if !named {return .Failed}
	switch dstore.lock_acquire(&slot.lock, h.fd, name, false) {
	case .Free:
	case .Held: return .Contended
	case .Failed: return .Failed
	}
	r, l, claimed := dstore.claim(s, id, now_ms())
	if claimed != .Ok {
		dstore.lock_release(&slot.lock)
		// Withdrawn, cancelled or claimed meanwhile, or another writer is at work.
		#partial switch claimed {
		case .Stale, .Not_Found, .Busy: return .Contended
		}
		return .Failed
	}
	return start_slot(s, h, slot, r, l)
}

// --- drone ---

delegate_drone_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	command, usage := delegate.parse_drone(args)
	if usage != .None {
		err_line("noko: usage: invalid drone arguments")
		err_line("Try: noko drone --help")
		return 2
	}
	#partial switch c in command {
	case delegate.List_Request: return drone_list(c)
	case delegate.Status_Request: return drone_status(c)
	case delegate.Cancel_Request: return drone_cancel(c)
	}
	return 2
}

// Reads create nothing: a missing store is an empty list or an unknown drone.
@(private = "file")
open_read :: proc() -> (h: Home, s: dstore.Store, status: dstore.Status) {
	h, status = open_home(false)
	if status != .Ok {return}
	s, status = dstore.open(h.fd, h.path, .Read)
	if status != .Ok {close_home(&h)}
	return
}

@(private = "file")
not_found :: proc() -> int {
	err_line("drone not found")
	return 1
}

@(private = "file")
drone_list :: proc(q: delegate.List_Request) -> int {
	records: []dstore.Record
	h, s, status := open_read()
	if status != .Ok && status != .Absent {return unavailable("drone")}
	if status == .Ok {
		defer close_home(&h)
		defer dstore.close(&s)
		topic := q.topic
		name := q.has_topic ? wb.topic_string(&topic) : ""
		if ids, listed := dstore.active(&s); listed == .Ok {
			for id in ids {observe(&s, h, id)}
		}
		all, listed := dstore.list(&s, name)
		if listed != .Ok {return unavailable("drone")}
		kept := make([dynamic]dstore.Record, context.temp_allocator)
		for r in all {
			if q.status == "" || delegate.status_matches(q.status, r.state) {append(&kept, r)}
		}
		records = kept[:]
	}
	b := strings.builder_make(context.temp_allocator)
	if q.format == .Json {
		delegate.render_list_json(&b, records)
	} else {
		delegate.render_list_text(&b, records)
	}
	return strings.builder_len(b) == 0 || out_line(strings.to_string(b)) ? 0 : 1
}

@(private = "file")
drone_status :: proc(q: delegate.Status_Request) -> int {
	h, s, status := open_read()
	if status == .Absent {return not_found()}
	if status != .Ok {return unavailable("drone")}
	defer close_home(&h)
	defer dstore.close(&s)
	r, got := look(&s, h, q.id)
	if got == .Not_Found {return not_found()}
	if got != .Ok {return unavailable("drone")}
	if !q.follow {
		b := strings.builder_make(context.temp_allocator)
		if q.format == .Json {
			text: string
			has := r.state == .Completed || r.state == .Truncated
			if has {
				text, got = dstore.answer(&s, q.id)
				if got != .Ok {return unavailable("drone")}
			}
			delegate.render_status_json(&b, r, text, has)
		} else {
			delegate.render_status_text(&b, r)
		}
		return out_line(strings.to_string(b)) ? 0 : 1
	}
	if !flowrun.darwin_arm(nil) {
		err_line("noko: drone: signals cannot be handled")
		return 1
	}
	defer flowrun.darwin_disarm(nil)
	previous := -1
	for {
		r, got = look(&s, h, q.id)
		if got != .Ok {return unavailable("drone")}
		if int(r.state) != previous {
			print_progress(r, .Text)
			previous = int(r.state)
		}
		if delegate.terminal(r.state) {return print_result(&s, r, q.format)}
		if flowrun.darwin_cancelled(nil) {
			err_line("cancelled")
			return 1
		}
		free_all(context.temp_allocator)
		time.sleep(POLL)
	}
}

@(private = "file")
drone_cancel :: proc(q: delegate.Cancel_Request) -> int {
	h, s, status := open_read()
	if status == .Absent {return not_found()}
	if status != .Ok {return unavailable("drone")}
	defer close_home(&h)
	defer dstore.close(&s)
	r, got := look(&s, h, q.id)
	if got == .Not_Found {return not_found()}
	if got != .Ok {return unavailable("drone")}
	state := r.state
	if !delegate.terminal(state) {
		requested: dstore.Status
		state, requested = dstore.request_cancel(&s, q.id)
		if requested != .Ok {return unavailable("drone")}
		until := time.tick_now()
		for !delegate.terminal(state) && time.tick_since(until) < CANCEL_WAIT {
			free_all(context.temp_allocator)
			time.sleep(POLL)
			r, got = look(&s, h, q.id)
			if got != .Ok {return unavailable("drone")}
			state = r.state
		}
	}
	b := strings.builder_make(context.temp_allocator)
	if q.format == .Json {
		strings.write_string(&b, `{"drone_id":"`)
		strings.write_string(&b, q.id)
		strings.write_string(&b, `","state":"`)
		strings.write_string(&b, delegate.state_name(state))
		strings.write_string(&b, "\"}\n")
	} else {
		strings.write_string(&b, "Status: ")
		strings.write_string(&b, delegate.state_name(state))
		strings.write_byte(&b, '\n')
	}
	if !out_line(strings.to_string(b)) {return 1}
	return state == .Cancelled ? 0 : 1
}

// --- For tui_desk_darwin.odin ---
// Each call opens and closes the store, so nothing is held between two keys.
// Results are temporary memory. A missing store gives .Absent.

delegate_timeline :: proc(topic: string, limit: int) -> (rows: []dstore.Timeline_Row, more: bool, status: dstore.Status) {
	h, s, opened := open_read()
	if opened != .Ok {return nil, false, opened}
	defer close_home(&h)
	defer dstore.close(&s)
	if ids, listed := dstore.active(&s); listed == .Ok {
		for id in ids {observe(&s, h, id)}
	}
	return dstore.timeline(&s, topic, limit)
}

delegate_topics :: proc(limit: int) -> (rows: []dstore.Topic_Row, status: dstore.Status) {
	h, s, opened := open_read()
	if opened != .Ok {return nil, opened}
	defer close_home(&h)
	defer dstore.close(&s)
	if ids, listed := dstore.active(&s); listed == .Ok {
		for id in ids {observe(&s, h, id)}
	}
	return dstore.topics(&s, limit)
}

// The record, its message and, once the turn has one, the stored answer.
delegate_turn :: proc(id: string) -> (r: dstore.Record, message, answer: string, status: dstore.Status) {
	h, s, opened := open_read()
	if opened != .Ok {return {}, "", "", opened}
	defer close_home(&h)
	defer dstore.close(&s)
	record, got := look(&s, h, id)
	if got != .Ok {return {}, "", "", got}
	text: string
	text, got = dstore.message(&s, id)
	if got != .Ok {return {}, "", "", got}
	kept: string
	if record.state == .Completed || record.state == .Truncated {
		kept, got = dstore.answer(&s, id)
		if got != .Ok {return {}, "", "", got}
	}
	return record, text, kept, .Ok
}

// `noko drone cancel` without its wait. .Stale: the turn had already ended.
delegate_request_cancel :: proc(id: string) -> (state: delegate.State, status: dstore.Status) {
	h, s, opened := open_read()
	if opened != .Ok {return .Unknown, opened}
	defer close_home(&h)
	defer dstore.close(&s)
	r, got := look(&s, h, id)
	if got != .Ok {return .Unknown, got}
	if delegate.terminal(r.state) {return r.state, .Stale}
	state, status = dstore.request_cancel(&s, id)
	if status == .Ok && delegate.terminal(state) && state != .Cancelled {status = .Stale}
	return
}
