#+build darwin
package flowrun

// One closed adapter dispatch for both Darwin worker paths (the standalone
// Job path and the planhost/runhost Agent_Rec path). The route comes from the
// per-job Grant: Claude Code, Codex or Antigravity. Every route runs at the
// effect's access level (Deny_All when Locked) with NoTools policy, an explicit
// environment and exactly the projected prompt bytes. Provider protocols stay in Miko behind the adapter.
//
// Profile-mode grants (child_per_dispatch) name a validated stable
// PRIVATE_ROOT in `home`. Each dispatch creates a fresh exclusive child there,
// named by run, step and attempt key, and removes only that child when the
// turn ends. Pre-existing names are never reused, inspected or deleted.

import "core:mem"
import "core:sys/posix"
import "../adapter"
import agent "../../vendor/miko/agent"

MAX_CHILD_NAME :: 96
@(private)
MAX_REMOVE_DEPTH :: 16

@(private)
append_decimal :: proc(buf: []u8, n: ^int, v: u64) {
	tmp: [20]u8
	s := decimal(tmp[:], v)
	for i in 0 ..< len(s) {
		if n^ < len(buf) {
			buf[n^] = s[i]
			n^ += 1
		}
	}
}

// child path = root + "/c-<run>-<step>-<serial>-<wave>-<item>"
child_path :: proc(buf: []u8, root: string, t: Ticket, watch_epoch: u64 = 0) -> (path: string, ok: bool) {
	extra := 23 if watch_epoch != 0 else 0
	if len(root) == 0 || len(root) > len(buf) || len(buf) - len(root) < MAX_CHILD_NAME + 1 + extra {
		return "", false
	}
	n := copy(buf, root)
	n += copy(buf[n:], "/c-")
	append_decimal(buf, &n, t.run_id)
	buf[n] = '-'
	n += 1
	append_decimal(buf, &n, u64(t.step))
	buf[n] = '-'
	n += 1
	append_decimal(buf, &n, u64(t.serial))
	buf[n] = '-'
	n += 1
	append_decimal(buf, &n, u64(t.wave))
	buf[n] = '-'
	n += 1
	append_decimal(buf, &n, u64(t.item))
	if watch_epoch != 0 {
		n += copy(buf[n:], "-w-")
		append_decimal(buf, &n, watch_epoch)
	}
	return string(buf[:n]), true
}

// Create the exclusive child (mode 0700). An existing name is a failure and
// is left untouched: crash leftovers are never reused.
create_child :: proc(path: string) -> bool {
	nbuf: [posix.PATH_MAX]u8
	if len(path) == 0 || len(path) >= len(nbuf) {
		return false
	}
	copy(nbuf[:], path)
	return posix.mkdir(cstring(raw_data(nbuf[:])), transmute(posix.mode_t)u16(0o700)) == .OK
}

@(private)
remove_tree_at :: proc(parent: posix.FD, name: cstring, depth: int, expected: ^posix.stat_t = nil) -> bool {
	if depth > MAX_REMOVE_DEPTH {
		return false
	}
	if expected == nil && posix.unlinkat(parent, name, {}) == .OK {
		return true
	}
	fd := posix.openat(parent, name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	if expected != nil {
		held: posix.stat_t
		if posix.fstat(fd, &held) != .OK || held.st_dev != expected.st_dev || held.st_ino != expected.st_ino {
			posix.close(fd)
			return false
		}
	}
	dir := posix.fdopendir(fd)
	if dir == nil {
		posix.close(fd)
		return false
	}
	ok := true
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			if posix.get_errno() != .NONE {ok = false}
			break
		}
		entry_name := cstring(raw_data(entry.d_name[:]))
		s := string(entry_name)
		if s == "." || s == ".." {
			continue
		}
		if !remove_tree_at(fd, entry_name, depth + 1) {
			ok = false
		}
	}
	if posix.closedir(dir) != .OK {ok = false}
	if expected != nil {
		named: posix.stat_t
		if posix.fstatat(parent, name, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
		   named.st_dev != expected.st_dev || named.st_ino != expected.st_ino {return false}
	}
	if posix.unlinkat(parent, name, {.REMOVEDIR}) != .OK {
		ok = false
	}
	return ok
}

// Teardown of exactly the child this turn created.
remove_child :: proc(path: string) -> bool {
	return remove_dispatch_home(path, nil)
}

@(private)
remove_dispatch_home :: proc(path: string, expected: ^posix.stat_t) -> bool {
	nbuf: [posix.PATH_MAX]u8
	if len(path) == 0 || len(path) >= len(nbuf) {
		return false
	}
	// Remove relative to an opened parent so a path swap cannot redirect it.
	slash := -1
	for i := len(path) - 1; i > 0; i -= 1 {
		if path[i] == '/' {
			slash = i
			break
		}
	}
	if slash <= 0 {
		return false
	}
	copy(nbuf[:], path[:slash])
	parent := posix.open(cstring(raw_data(nbuf[:])), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if parent < 0 {
		return false
	}
	mem.zero(raw_data(nbuf[:]), len(nbuf))
	copy(nbuf[:], path[slash + 1:])
	removed := remove_tree_at(parent, cstring(raw_data(nbuf[:])), 0, expected)
	closed := posix.close(parent)
	return removed && closed == .OK
}

// Authenticates one adapter callback. The bind lives on the worker stack and
// carries the token the worker began with, so a callback after slot reuse or
// retirement is rejected by job_start_accept.
@(private)
Start_Bind :: struct {
	job:   ^Job,
	token: u64,
}

@(private)
start_accepted :: proc(ctx: rawptr) {
	b := (^Start_Bind)(ctx)
	if b != nil {
		_ = job_start_accept(b.job, b.token)
	}
}

// The pump borrows this stack binding through the synchronous adapter call.
// Its token must still match before any callback can reach the slot context.
@(private)
steer_job :: proc(ctx: rawptr) -> ^Job {
	bind := (^Start_Bind)(ctx)
	if bind == nil || bind.job == nil || bind.token == 0 || job_token(bind.job) != bind.token {return nil}
	return bind.job
}

@(private)
steer_observed :: proc(ctx: rawptr, binding: adapter.Codex_Steer_Binding) {
	job := steer_job(ctx)
	if job == nil || job.steer.observe == nil {return}
	// A live binding is published only after the peer has acknowledged both
	// thread/start and turn/start. A quiet turn may never send a text event.
	// Share the same once-only start latch with the first event callback.
	if binding != 0 {
		switch job_start_accept(job, (^Start_Bind)(ctx).token) {
		case .Emitted, .Repeated:
		case .Stale, .Not_Armed: return
		}
	}
	job.steer.observe(job.steer.ctx, binding)
}

@(private)
steer_command :: proc(ctx: rawptr, binding: adapter.Codex_Steer_Binding) -> (adapter.Codex_Steer_Command, bool) {
	job := steer_job(ctx)
	if job == nil || job.steer.poll == nil || !job_started(job) || job_stop_requested(job) {
		return {}, false
	}
	return job.steer.poll(job.steer.ctx, binding)
}

@(private)
steer_result :: proc(ctx: rawptr, binding: adapter.Codex_Steer_Binding, ordinal: u32, result: adapter.Codex_Steer_Result) {
	job := steer_job(ctx)
	if job != nil && job.steer.result != nil {job.steer.result(job.steer.ctx, binding, ordinal, result)}
}

// Authenticates one adapter event for the typed evidence sink. The bind lives on
// the worker stack with the token the worker began with. Only the class and the
// text length leave this procedure, and the event is always accepted so that
// observing it never changes the turn.
@(private)
evidence_emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
	b := (^Start_Bind)(ctx)
	if b == nil || b.job == nil || b.job.evidence.emit == nil || b.token == 0 || job_token(b.job) != b.token {
		return true
	}
	class := Event_Class.Other
	switch event.kind {
	case .TextDelta: class = .Output
	case .ResponseSnapshot: class = .Snapshot
	case .Warning: class = .Warning
	case .Usage: class = .Usage
	case .ThinkingDelta, .PermissionDenied: class = .Other
	}
	b.job.evidence.emit(b.job.evidence.ctx, b.token, class, u64(len(event.text)))
	return true
}

// A locked step keeps the Deny_All authorization; a tool level raises it.
@(private)
grant_level :: proc(auth: ^adapter.Authorization, level: agent.Access_Level) -> bool {
	return level == .Locked || adapter.authorize_access(auth, level)
}

// Run one authorized dispatch. The caller maps the outcome and frees it.
// On a refusal before launch the outcome carries the adapter reason, or
// `.Failed` status is derived by the caller through map_outcome; a local
// failure (child creation, path validation) returns launched = false.
run_grant_step :: proc(
	job: ^Job, g: ^Grant, eff: Effect, remaining: u64, cancel: agent.Cancel, a: mem.Allocator,
	call: ^Agent_Rec = nil,
) -> (outcome: adapter.Step_Outcome, launched: bool) {
	// A typed HTTP turn job settles in turn_job and never reaches a local
	// launcher. Refuse it here, before any child or path exists.
	if job == nil || job.turn != nil {
		return {}, false
	}
	// A standalone grant accepts exactly its bound node. Nothing is created
	// or launched for any other effect.
	if call != nil && call.persistent && (g.route != .Claude_Code || eff.kind != .Agent ||
	   eff.ticket != job.eff.ticket || eff.ticket.run_id != job.owner.run_id) {
		return {}, false
	}
	if !standalone_effect_ok(g, eff) {
		return {}, false
	}
	idbuf: [20]u8
	identity := adapter.Step_Identity {
		workflow_execution_id = decimal(idbuf[:], job.owner.run_id),
		step_id               = eff.step_id,
		node_id               = eff.node_id,
		execution_index       = eff.ticket.serial,
	}
	route: adapter.Route
	proto_route, is_protocol := grant_adapter_route(g.route)
	#partial switch g.route {
	case .Claude_Code: route = .Claude_Code
	case .Codex: route = .Codex
	case .Antigravity: route = .Antigravity
	case .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		route = proto_route
	}
	if is_protocol && (!g.child_per_dispatch || g.effort_medium) {
		return {}, false
	}
	// A protocol step cannot report start or evidence, so a monitored job refuses it.
	if is_protocol && (job.start_sink.emit != nil || job.evidence.emit != nil) {
		return {}, false
	}
	// The protocol model is the operator's exact grant: the standalone model
	// when bound, otherwise the durable profile model. Never both, never authored.
	proto_model := g.standalone.model if g.standalone.active else g.model
	// lifetime: the driver borrows the worker's bind only through synchronous close.
	// Legacy jobs have no sink and keep a nil callback.
	bind := Start_Bind{job = job, token = job_token(job)}
	start: adapter.Start_Sink
	if job.start_sink.emit != nil {
		start = adapter.Start_Sink{ctx = &bind, started = start_accepted}
	}
	// Legacy jobs keep the empty event sink.
	events: agent.Event_Sink
	if job.evidence.emit != nil {
		events = agent.Event_Sink{ctx = &bind, emit = evidence_emit}
	}
	home := g.home
	cbuf: [posix.PATH_MAX]u8
	created := false
	if g.child_per_dispatch {
		p, pok := child_path(cbuf[:], g.home, eff.ticket, job.watch_epoch)
		if !pok || !create_child(p) {
			return {}, false
		}
		created = true
		home = p
	}
	defer if created { _ = remove_child(home) }
	step := adapter.Step {
		identity   = identity,
		route      = route,
		permission = .Deny_All,
		access     = miko_access(eff.access),
		model      = g.model,
		prompt     = eff.input,
		tools      = .NoTools,
	}
	if step.access != .Locked {
		step.permission = .Node_Access
	}
	if g.effort_medium {
		step.effort = .Medium
	}
	limits := adapter.Limits {
		deadline_ms      = remaining,
		max_result_bytes = MAX_TEXT_BYTES,
		max_stream_bytes = MAX_STREAM_BYTES,
		max_events       = MAX_EVENTS,
	}
	// A tool turn emits far more events than a locked answer. A prompt repair
	// (turn_ms != 0) keeps the sealed agentpolicy ceiling.
	if step.access != .Locked && job.turn_ms == 0 {
		limits.max_events = adapter.DEFAULT_EVENTS
		limits.max_stream_bytes = adapter.DEFAULT_STREAM_BYTES
	}
	// The grant could not express the level. Earlier checks refuse first.
	unsupported := adapter.Step_Outcome{reason = .Access_Unsupported, category = .Policy_Blocked}
	#partial switch g.route {
	case .Claude_Code:
		auth := adapter.authorize(identity, .Claude_Code, .Deny_All)
		if !grant_level(&auth, step.access) {
			return unsupported, true
		}
		env := [2]agent.Env_Entry{{"HOME", home}, {"PATH", CHILD_PATH}}
		launch := adapter.Launch{on_start = start, executable = g.executable, working_dir = g.working_dir, env = env[:]}
		if call != nil && call.persistent {
			return adapter.run_claude_call(step,&auth,launch,limits,cancel,a,call.resume_id,&call.event),true
		}
		return adapter.run_claude_step(step, &auth, launch, limits, events, cancel, a), true
	case .Codex:
		if !adapter.validate_codex_paths(g.executable, g.working_dir, home) {
			return {}, false
		}
		auth := adapter.authorize(identity, .Codex, .Deny_All)
		if !grant_level(&auth, step.access) {
			return unsupported, true
		}
		env := [2]agent.Env_Entry{{"HOME", home}, {"CODEX_HOME", home}}
		launch := adapter.Launch {
			on_start        = start,
			trusted_profile = true,
			executable      = g.executable,
			working_dir     = g.working_dir,
			env             = env[:],
		}
		control: Codex_Steer
		if job.steer.observe != nil {
			control = {&bind, steer_observed, steer_command, steer_result}
		}
		epoch := job.watch_epoch
		watched := call == nil && job.grant == g && g.effort_medium && !g.standalone.active &&
		           eff.kind == .Agent && eff.ticket == job.eff.ticket &&
		           epoch != 0 && created && job.steer.observe != nil && job.steer.poll != nil && job.steer.result != nil &&
		           start.started != nil && events.emit != nil && steer_job(&bind) == job
		original_home: posix.stat_t
		home_identity: ^posix.stat_t
		if watched {
			// child_path left a zero after the path in cbuf. Remember what
			// was created so removing a substituted name proves nothing.
			if posix.lstat(cstring(raw_data(cbuf[:])), &original_home) != .OK {return {}, false}
			home_identity = &original_home
		}
		out: adapter.Step_Outcome
		receipt: adapter.Watch_Interruption
		if watched {
			out, receipt = adapter.run_codex_watched_step(step, &auth, launch, limits, events, cancel, a, control)
		} else {
			out = adapter.run_codex_step(step, &auth, launch, limits, events, cancel, a, control)
		}
		if job.watch_epoch != 0 && created {
			if !remove_dispatch_home(home, home_identity) {
				out.cleanup = .Failed
				out.unknown_outcome = true
				receipt = .Unavailable
			}
			created = false
		}
		if watched && receipt == .Interrupted_No_Tools && job.watch_epoch == epoch && steer_job(&bind) == job {
			job.interruption = {receipt, bind.token, epoch, eff.ticket, .Codex}
		}
		return out, true
	case .Antigravity:
		if g.standalone.active && !standalone_agy_paths_ok(g.executable, g.working_dir, home) {
			return {}, false
		}
		auth := adapter.authorize_antigravity(identity, g.model)
		if !grant_level(&auth, step.access) {
			return unsupported, true
		}
		launch := adapter.Launch{on_start = start, executable = g.executable, working_dir = g.working_dir, scratch_root = home}
		return adapter.run_antigravity_step(step, &auth, launch, limits, events, cancel, a), true
	case .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		// The exclusive child must be a private empty directory before launch.
		if !adapter.validate_protocol_paths(g.executable, g.working_dir, home) {
			return {}, false
		}
		step.model = proto_model
		auth, aok := adapter.authorize_protocol(identity, route, g.executable, g.working_dir, home, proto_model, a)
		if !aok {
			// Copy failure is an allocation failure, not a refusal. Nothing launched.
			return adapter.Step_Outcome{reason = .Out_Of_Memory}, true
		}
		defer adapter.free_protocol_authorization(&auth, a)
		if !grant_level(&auth, step.access) {
			return unsupported, true
		}
		return adapter.run_protocol_step(step, &auth, limits, {}, cancel, a), true
	}
	return {}, false
}
