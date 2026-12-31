#+build darwin
// The production store: the profiles of ~/.noko/nokoapp, the instance store
// beside them and the engine's cancel path for one instance run.
package instances_screen

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"
import execution "../../instanceexecution"
import instances "../../instances"
import runhost "../../runhost"
import screenprofiles "../profiles"

@(private)
PATH_MAX :: approot.MAX_PATH + 64

// home + FOLDER + suffix, NUL terminated in buf.
@(private)
folder_path :: proc(buf: []u8, home, suffix: string) -> (string, bool) {
	n := len(home) + len(FOLDER) + len(suffix)
	if n + 1 > len(buf) {return "", false}
	at := copy(buf, home)
	at += copy(buf[at:], FOLDER)
	at += copy(buf[at:], suffix)
	buf[at] = 0
	return string(buf[:at]), true
}

@(private = "file")
observe_profile :: proc(user: rawptr, home: string, out: ^screenprofiles.Observed) {
	screenprofiles.observe(home, out, screenprofiles.release_of(user))
}

@(private = "file")
refuse :: proc(problem: ^appmodel.Problem, text: string) -> (Place, Stamp, instances.Root_Pin) {
	appmodel.problem_set(problem, text)
	return .Refused, {}, {}
}

@(private = "file")
place :: proc(user: rawptr, home: string, problem: ^appmodel.Problem) -> (Place, Stamp, instances.Root_Pin) {
	fd, status, why := approot.open_explained(home, .App, false)
	switch status {
	case .Ready:
		if !screenprofiles.release_folder(screenprofiles.release_of(user), fd) {
			return refuse(problem, "The instances folder could not be closed.")
		}
	case .Absent:
		return .Absent, {}, {}
	case .No_Home:
		return refuse(problem, "HOME is not set.")
	case .Unsafe, .IO:
		if why.cause == .None {return refuse(problem, "The instances folder cannot be read.")}
		text: [appmodel.MAX_PROBLEM]u8
		n := copy(text[:], "The instances folder cannot be used: ")
		n += copy(text[n:], why.part)
		n += copy(text[n:], " ")
		n += copy(text[n:], approot.cause_text(why.cause))
		n += copy(text[n:], ".")
		return refuse(problem, string(text[:n]))
	}
	buf: [PATH_MAX]u8
	_, ok := folder_path(buf[:], home, "")
	if !ok {return refuse(problem, "The instances folder cannot be read.")}
	st: posix.stat_t
	if posix.lstat(cstring(&buf[0]), &st) != .OK {
		if posix.errno() == .ENOENT {return .Absent, {}, {}}
		return refuse(problem, "The instances folder cannot be read.")
	}
	if !posix.S_ISDIR(st.st_mode) {return refuse(problem, "The instances folder must be a folder, not a link.")}
	// The widths of the store's own pin check.
	root := instances.Root_Pin{u64(u32(st.st_dev)), u64(st.st_ino)}
	_, ok = folder_path(buf[:], home, "/instances.img")
	if !ok {return refuse(problem, "The instances folder cannot be read.")}
	if posix.lstat(cstring(&buf[0]), &st) != .OK {
		if posix.errno() == .ENOENT {return .Ready, {}, root}
		return refuse(problem, "The instances folder cannot be read.")
	}
	return .Ready, {
		device      = u64(st.st_dev),
		inode       = u64(st.st_ino),
		size        = u64(st.st_size),
		seconds     = i64(st.st_mtim.tv_sec),
		nanoseconds = i64(st.st_mtim.tv_nsec),
	}, root
}

// Both scopes and the wanted detail from one image of the pinned folder.
@(private = "file")
view :: proc(user: rawptr, home, profile: string, want: instances.View_Want, pin: instances.Root_Pin, a: mem.Allocator) -> instances.View {
	buf: [PATH_MAX]u8
	root, ok := folder_path(buf[:], home, "")
	if !ok {return {error = .Invalid_Input}}
	// A zero pin would be filled by the read instead of checked.
	if pin.inode == 0 {return {error = .Unsafe}}
	// lifetime: borrowed by read_view, which keeps no pointer.
	held := pin
	return instances.read_view(root, profile, want, &held, a)
}

// The environment values of a result do not stay in freed memory.
@(private = "file")
release :: proc(result: ^instances.Result) {
	for &item in result.items {
		mem.zero_explicit(&item.env, size_of(item.env))
	}
	instances.result_release(result)
}

@(private = "file")
remove :: proc(user: rawptr, home: string, who: Who, revision: u64, a: mem.Allocator) -> instances.Error {
	buf: [PATH_MAX]u8
	root, ok := folder_path(buf[:], home, "")
	if !ok {return .Invalid_Input}
	if who.root.inode == 0 {return .Unsafe}
	// lifetime: borrowed by execute, which keeps no pointer.
	held := who.root
	result := instances.execute(
		{root = root, profile = who.profile, scope = who.scope},
		{verb = .Remove, identity = who.identity, expected = revision, pin = &held, remove_if_idle = true},
		a,
	)
	defer release(&result)
	return result.error
}

@(private = "file")
Runs_Call :: struct {
	detail: ^Detail, // lifetime: the caller's, for one transaction
	live:   bool,
}

// Copies the newest runs that are not retired. Changes nothing.
@(private = "file")
visit_runs :: proc(ctx: rawptr, p: ^instances.Key_View) -> instances.Change {
	call := (^Runs_Call)(ctx)
	call.live = p.live
	call.detail.run_count, call.detail.total, call.detail.has_active = 0, 0, false
	if !p.live {return {}}
	#reverse for &item in p.history {
		if item.retired {continue}
		call.detail.total += 1
		call.detail.has_active = call.detail.has_active || execution.active(item.record.phase)
		if call.detail.run_count == MAX_RUNS {continue}
		call.detail.runs[call.detail.run_count] = {
			session  = item.record.session,
			revision = item.record.revision,
			phase    = item.record.phase,
		}
		call.detail.run_count += 1
	}
	return {}
}

@(private = "file")
runs :: proc(user: rawptr, home: string, who: Who, detail: ^Detail, a: mem.Allocator) -> instances.Error {
	buf: [PATH_MAX]u8
	root, ok := folder_path(buf[:], home, "")
	if !ok {return .Invalid_Input}
	// A zero pin would be filled by the transaction instead of checked.
	if who.root.inode == 0 {return .Unsafe}
	// lifetime: borrowed by execution_transact, which keeps no pointer.
	held := who.root
	call := Runs_Call{detail = detail}
	target := instances.Target{root = root, profile = who.profile, scope = who.scope}
	why := instances.execution_transact(target, who.identity, false, &held, &call, visit_runs, a)
	if why != .None {return why}
	return .None if call.live else .Not_Found
}

@(private = "file")
Stop_Call :: struct {
	root:      string, // the store folder; lifetime: the caller's buffer
	run:       Run,
	code:      Code,
	allocator: mem.Allocator, // the scratch arena of the reader
}

@(private = "file")
end_phase :: proc(end: runhost.Pinned_End) -> (execution.Phase, bool) {
	switch end {
	case .Completed: return .Completed, true
	case .Failed: return .Failed, true
	case .Cancelled: return .Cancelled, true
	case .Unstarted, .Unconfirmed:
	}
	return .Starting, false
}

// visit_cancel of odin/cmd/noko/instance_execution_darwin.odin, step by step.
// Intent and settlement are serialized by the writer lock held here. No reason
// label is stored.
@(private = "file")
visit_stop :: proc(ctx: rawptr, p: ^instances.Key_View) -> instances.Change {
	call := (^Stop_Call)(ctx)
	// The engine paths were written for a process that ends: their allocations
	// live until the reader resets the scratch arena.
	context.allocator = call.allocator
	c := execution.Context{
		authorized = true,
		live = p.live,
		row = p.row.revision,
		selection = p.selection,
		next = p.next,
		birth = {p.row.binding.revision, p.row.binding.instance},
	}
	for &item in p.history {
		if execution.active(item.record.phase) {c.held = item.record}
		if item.record.session == call.run.session {c.target = item.record}
	}
	digits: [PATH_MAX]u8
	root, err := strings.clone(fmt.bprintf(digits[:], "%s/run-%d", call.root, call.run.session), call.allocator)
	if err != nil {
		call.code = .Failed
		return {}
	}
	request := execution.Request{op = .Cancel, expected = call.run.revision, session = call.run.session}
	request.journaled = c.target.session != 0 && runhost.pinned_journaled(root, call.run.session)
	decision := execution.decide(c, request)
	#partial switch decision.reason {
	case .None:
	case .Settled:
		call.code = .Settled
		return {}
	case .Not_Found, .Stale:
		call.code = .Stale
		return {}
	case .Unavailable:
		call.code = .Unreachable
		return {}
	case:
		call.code = .Failed
		return {}
	}
	change := instances.Change{effect = decision.effect, record = decision.record}
	switch runhost.pinned_cancel_checked(root, call.run.session, c.target.selected.revision, c.target.selected.instance, call.allocator) {
	case .Requested:
		call.code = .Done
		return change
	case .Settled:
		phase, confirmed := end_phase(runhost.pinned_observe(root, call.run.session, c.target.selected.revision, c.target.selected.instance))
		if !confirmed {
			call.code = .Uncertain
			return {}
		}
		change.effect, change.record.phase = .Update, phase
		call.code = .Settled
		return change
	case .Unavailable, .Failed:
		call.code = .Unreachable
	}
	return {}
}

// Holds the store's writer lock for about a second, as the CLI does.
@(private = "file")
stop :: proc(user: rawptr, home: string, who: Who, run: Run, a: mem.Allocator) -> Code {
	buf: [PATH_MAX]u8
	root, ok := folder_path(buf[:], home, "")
	if !ok {return .Failed}
	// A zero pin would be filled by the transaction instead of checked.
	if who.root.inode == 0 {return .Stale}
	// lifetime: borrowed by execution_transact, which keeps no pointer.
	held := who.root
	call := Stop_Call{root = root, run = run, code = .Failed, allocator = a}
	target := instances.Target{root = root, profile = who.profile, scope = who.scope}
	#partial switch instances.execution_transact(target, who.identity, true, &held, &call, visit_stop, a) {
	case .None: return call.code
	case .Busy: return .Busy
	case .Indeterminate: return .Uncertain
	}
	return .Failed
}

native_store :: proc() -> Store {
	return Store{
		profile = observe_profile,
		place = place,
		view = view,
		runs = runs,
		remove = remove,
		stop = stop,
	}
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	r, ok := reader_open(native_store(), env.home, a)
	if ok {r.desktop.runtime, r.desktop.hub = env.desktop, env.desktop_hub}
	return r, ok
}

@(private)
source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return reader_read((^Reader)(state), full, stop, draft, problem)
}

@(private)
source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	return reader_act((^Reader)(state), action)
}

@(private)
source_close :: proc(state: rawptr) {
	reader_close((^Reader)(state))
}
