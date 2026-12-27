#+build darwin
package main

import approot "../../approot"
import delegate "../../delegate"
import delegateagent "../../delegate/agent"
import dstore "../../delegate/store"
import flowrun "../../flowrun"
import tp "../../topics"
import ts "../../topics/store"
import topiccli "../../topiccli"
import "base:intrinsics"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import "core:time"

@(private)
launch_topic_refusal :: proc(why: delegate.Topic_Reason) -> int {
	err_line("noko: send: ", delegate.topic_reason(why))
	return 1
}

@(private = "file")
topic_file :: proc(st: posix.stat_t) -> delegate.Topic_File {
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

@(private = "file")
topic_fd :: proc(fd: i32) -> (delegate.Topic_File, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return {}, false}
	return topic_file(st), true
}

@(private = "file")
launch_file :: proc(path: string) -> (delegate.Topic_File, bool) {
	if path == "" {return {}, true}
	buf: [posix.PATH_MAX]u8
	if len(path) >= len(buf) || strings.contains(path, "\x00") {return {}, false}
	copy(buf[:], path)
	st: posix.stat_t
	if posix.lstat(cstring(raw_data(buf[:])), &st) != .OK {return {}, false}
	return topic_file(st), true
}

@(private)
capture_launch_grant :: proc(l: dstore.Launch, work: string, route: u64, mode: dstore.Launch_Mode) -> (dstore.Launch_Grant, bool) {
	executable, ex_ok := launch_file(l.executable)
	home, home_ok := launch_file(l.home)
	folder, work_ok := launch_file(work)
	return {
		executable = executable, home = home, work = folder, generated_work = work == "",
		route = route, mode = mode, explicit = true,
	}, ex_ok && home_ok && work_ok && executable != {}
}

@(private = "file")
Local_Launch_Scope :: struct {
	h: Home,
	app, topics: delegate.Topic_File,
}

@(private = "file")
topic_path_reason :: proc() -> delegate.Topic_Reason {
	#partial switch posix.errno() {
	case .ENOENT: return .Missing
	case .ELOOP, .ENOTDIR, .EACCES, .EPERM: return .Unsafe
	case: return .Unavailable
	}
}

@(private = "file")
open_launch_scope :: proc(h: Home, create: bool, scope: ^Local_Launch_Scope) -> (i32, delegate.Topic_Reason) {
	root, app := approot.open(process_home(), .App, false)
	#partial switch app {
	case .Absent: return -1, .Missing
	case .Ready:
	case: return -1, .Unsafe
	}
	defer _ = posix.close(posix.FD(root))

	drone := posix.openat(posix.FD(root), "drones", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if drone < 0 {return -1, topic_path_reason()}
	defer _ = posix.close(drone)
	app_id, app_ok := topic_fd(root)
	actual, actual_ok := topic_fd(i32(drone))
	expected, expected_ok := topic_fd(h.fd)
	if !app_ok || !actual_ok || !expected_ok {return -1, .Unavailable}
	if actual != expected {return -1, .Wrong_Owner}
	if !ts.private_directory(root) || !ts.private_directory(i32(drone)) {return -1, .Unsafe}

	if create && posix.mkdirat(posix.FD(root), "topics", {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
		return -1, topic_path_reason()
	}
	dir := posix.openat(posix.FD(root), "topics", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return -1, topic_path_reason()}
	id, read := topic_fd(i32(dir))
	if !read || id == actual || id == app_id || !ts.private_directory(i32(dir)) {
		_ = posix.close(dir)
		return -1, .Unsafe
	}
	scope^ = {h, app_id, id}
	return i32(dir), .Allowed
}

@(private = "file")
launch_scope_names :: proc(data: rawptr) -> delegate.Topic_Reason {
	held := (^Local_Launch_Scope)(data)
	named: Local_Launch_Scope
	dir, why := open_launch_scope(held.h, false, &named)
	if why != .Allowed {return why}
	if posix.close(posix.FD(dir)) != .OK {return .Unavailable}
	if named.app != held.app || named.topics != held.topics {return .Wrong_Owner}
	return .Allowed
}

@(private = "file")
launch_scope_grant :: proc(data: rawptr, r: dstore.Record, l: dstore.Launch, grant: dstore.Launch_Grant) -> bool {
	route, routed := model_route(r.agent)
	if !routed || u64(route) != grant.route {return false}
	work := r.working_dir
	if grant.generated_work {
		held := (^Local_Launch_Scope)(data)
		if !strings.has_prefix(work, held.h.path) {return false}
		child := work[len(held.h.path):]
		if !strings.has_prefix(child, "/work-") || child[len("/work-"):] != r.id {return false}
		work = ""
	}
	if delegateagent.check(r.agent, r.access.level, l.executable, work, l.home) != .Ok {return false}
	current, ok := capture_launch_grant(l, work, u64(route), grant.mode)
	return ok && current.executable == grant.executable && current.home == grant.home && current.work == grant.work
}

@(private = "file")
launch_scope :: proc(h: Home, create: bool, storage: ^Local_Launch_Scope) -> (dstore.Topic_Scope, delegate.Topic_Reason) {
	bot, parsed := strconv.parse_u64(topiccli.LOCAL_BOT)
	if !parsed || bot == 0 {return {}, .Invalid_Grant}
	dir, why := open_launch_scope(h, create, storage)
	if why != .Allowed {return {}, why}
	return {dir, storage.app, storage.topics, tp.MainBot_ID(bot), storage, launch_scope_names, launch_scope_grant}, .Allowed
}

@(private)
admit_launch :: proc(s: ^dstore.Store, h: Home, r: dstore.Record, l: dstore.Launch, state: delegate.State, grant: dstore.Launch_Grant) -> ([]string, string, dstore.Topic_Result) {
	storage: Local_Launch_Scope
	scope, why := launch_scope(h, true, &storage)
	if why != .Allowed {return nil, "", {reason = why}}
	shared, raw, result := dstore.authorized_insert(s, scope, r, l, state, grant)
	if posix.close(posix.FD(scope.dir)) != .OK {
		result.status, result.reason = .Io, .Unavailable
	}
	return shared, raw, result
}

@(private = "file")
Claim_Launch :: proc(s: ^dstore.Store, h: Home, id: string) -> (dstore.Record, dstore.Launch, string, dstore.Topic_Result)

@(private)
claim_guarded :: proc(s: ^dstore.Store, h: Home, id: string) -> (dstore.Record, dstore.Launch, string, dstore.Topic_Result) {
	storage: Local_Launch_Scope
	scope, why := launch_scope(h, false, &storage)
	if why != .Allowed {
		result := dstore.Topic_Result{reason = why}
		if why == .Missing || why == .Wrong_Owner || why == .Unsafe {
			// Resolve legacy evidence even when the topics directory has
			// never existed. The store then settles under the Queued CAS.
			result = dstore.refuse_claim(s, id, why)
		}
		return {}, {}, "", result
	}
	r, l, evidence, result := dstore.authorized_claim(s, scope, id, now_ms())
	if posix.close(posix.FD(scope.dir)) != .OK {
		result.status, result.reason = .Io, .Unavailable
	}
	return r, l, evidence, result
}

@(private = "file")
Start_Context :: struct {
	slot: ^Slot,
	work: string,
	child_created: bool,
}

@(private = "file")
Start_Owner :: proc(s: ^dstore.Store, h: Home, ctx: ^Start_Context, r: dstore.Record, l: dstore.Launch, evidence: string) -> delegate.Topic_Reason

@(private = "file")
prepare_work :: proc(ctx: ^Start_Context, generated: bool) -> bool {
	if !generated {return true}
	ctx.child_created = flowrun.create_child(ctx.work)
	return ctx.child_created
}

@(private = "file")
spawn_turn :: proc(data: rawptr, grant: dstore.Launch_Grant) -> delegate.Topic_Reason {
	ctx := (^Start_Context)(data)
	slot := ctx.slot
	if slot.worker != nil || slot.used || !slot.lock.held {return .Invalid_Grant}
	if !prepare_work(ctx, grant.generated_work) {return .Paths_Refused}
	// lifetime: the owning fixed slot remains live until the worker joins.
	slot.worker = thread.create_and_start_with_poly_data(&slot.turn, work_turn)
	if slot.worker == nil {return .Thread_Unavailable}
	return .Allowed
}

@(private)
start_guarded :: proc(s: ^dstore.Store, h: Home, ctx: ^Start_Context, r: dstore.Record, l: dstore.Launch, evidence: string) -> delegate.Topic_Reason {
	storage: Local_Launch_Scope
	scope, why := launch_scope(h, false, &storage)
	if why != .Allowed {return why}
	turn := &ctx.slot.turn
	prepared := r
	prepared.id, prepared.model, prepared.working_dir = turn.id, turn.model, turn.working_dir
	prepared.agent, prepared.access.level, prepared.deadline_ms = turn.agent, turn.level, i64(turn.deadline_ms)
	prepared_launch := dstore.Launch{turn.text, turn.executable, turn.home}
	result := dstore.authorized_start(s, scope, prepared, prepared_launch, evidence, ctx, spawn_turn)
	if posix.close(posix.FD(scope.dir)) != .OK {return .Unavailable}
	return result.reason
}

@(private = "file")
refuse_start :: proc(s: ^dstore.Store, slot: ^Slot, id: string, why: delegate.Topic_Reason) -> Serve_Claim {
	reason := delegate.topic_reason(why)
	state: delegate.State = .Cancelled if why == .Cancelled else .Failed_Error
	recorded := settle(s, id, state, reason, reason, "", "", 0)
	free_turn(&slot.turn)
	dstore.lock_release(&slot.lock)
	return .Settled if recorded else .Unrecorded
}

@(private)
start_slot :: proc(s: ^dstore.Store, h: Home, slot: ^Slot, r: dstore.Record, l: dstore.Launch, evidence: string, start: Start_Owner) -> Serve_Claim {
	work, prepared := prepare_turn(&slot.turn, h, r, l)
	if !prepared {return refuse_start(s, slot, r.id, .Out_Of_Memory)}
	slot.started = time.tick_now()
	slot.written = {}
	slot.events = 0
	slot.running = false
	ctx := Start_Context{slot = slot, work = work}
	why := start(s, h, &ctx, r, l, evidence)
	if why != .Allowed {
		if slot.worker != nil {
			intrinsics.atomic_store(&slot.turn.stop, true)
			thread.destroy(slot.worker)
			slot.worker = nil
		}
		if ctx.child_created && !flowrun.remove_child(work) {err_line("noko: send: could not remove ", work)}
		return refuse_start(s, slot, r.id, why)
	}
	slot.used = true
	return .Started
}

// Takes the run lock, claims the queued drone and starts it.
@(private = "file")
claim_into_with :: proc(s: ^dstore.Store, h: Home, slot: ^Slot, id: string, claim: Claim_Launch, start: Start_Owner) -> Serve_Claim {
	buffer: [64]u8
	name, named := dstore.run_lock_name(&buffer, id)
	if !named {return .Failed}
	switch dstore.lock_acquire(&slot.lock, h.fd, name, false) {
	case .Free:
	case .Held: return .Contended
	case .Failed: return .Failed
	}
	r, l, evidence, claimed := claim(s, h, id)
	if claimed.reason == .Allowed && claimed.status == .Ok {
		return start_slot(s, h, slot, r, l, evidence, start)
	}
	if claimed.transitioned {return refuse_start(s, slot, id, claimed.reason)}
	dstore.lock_release(&slot.lock)
	if claimed.withdrawn {return .Settled}
	if claimed.reason == .Busy {
		err_line("noko: send: ", delegate.topic_reason(claimed.reason))
		return .Contended
	}
	#partial switch claimed.status {
	case .Stale, .Not_Found, .Busy: return .Contended
	}
	err_line("noko: send: ", delegate.topic_reason(claimed.reason))
	return .Failed
}

when ODIN_TEST {
	@(private = "file")
	claim_into_raw :: proc(s: ^dstore.Store, h: Home, slot: ^Slot, id: string) -> Serve_Claim {
		return claim_into_with(s, h, slot, id, proc(s: ^dstore.Store, h: Home, id: string) -> (dstore.Record, dstore.Launch, string, dstore.Topic_Result) {
			r, l, status := dstore.claim(s, id, now_ms())
			return r, l, "", {reason = .Allowed, status = status}
		}, proc(s: ^dstore.Store, h: Home, ctx: ^Start_Context, r: dstore.Record, l: dstore.Launch, evidence: string) -> delegate.Topic_Reason {
			if !prepare_work(ctx, r.working_dir == ctx.work) {return .Paths_Refused}
			return .Thread_Unavailable
		})
	}

	@(private)
	claim_into :: proc{claim_into_with, claim_into_raw}
} else {
	@(private)
	claim_into :: proc{claim_into_with}
}
