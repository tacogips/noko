#+build darwin
package main

// The agent behind POST /api/v1/workflow-editor/drafts
// (docs/migration/noko-workflow-draft.md). HOME, the model default, the turn
// folders and the threads live here. The decisions are in odin/webeditor.

import approot "../../approot"
import "../../agentaccess"
import delegate "../../delegate"
import delegateagent "../../delegate/agent"
import flowrun "../../flowrun"
import mc "../../modelconfig"
import pdfcli "../../pdfcli"
import webcli "../../webcli"
import we "../../webeditor"
import webhost "../../webhost"
import "base:intrinsics"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:thread"

@(private = "file")
DRAFTS :: "drafts"

@(private)
DRAFT_UNAVAILABLE :: "the draft folder ~/.noko/nokoapp/drafts is unavailable"
@(private)
DRAFT_RETAINED :: "a draft folder under ~/.noko/nokoapp/drafts could not be removed"

// The zero value never means that folders were made.
@(private)
Draft_Folders :: enum u8 {
	Unavailable, // nothing was made, or what was made is gone again
	Ok,
	Retained, // a folder of ours is left behind
}

@(private)
Draft_Slot :: struct {
	turn:      delegateagent.Turn, // the strings are owned copies
	folder:    string, // owned; the turn's private folder
	worker:    ^thread.Thread, // nil when the slot is free
	allocator: mem.Allocator,
	remove:    proc(path: string) -> bool, // flowrun.remove_child, a test refuses it
	retained:  bool, // the folder is left; written by the worker before finished
	finished:  bool, // atomic, stored last by the worker
}

@(private)
Draft_Agent :: struct {
	slots:                              [we.DRAFTS]Draft_Slot,
	base, executable, home, model:      string, // owned
	agent:                              delegate.Agent,
	route:                              mc.Route,
	level:                              agentaccess.Level,
	deadline_ms:                        u64,
	allocator:                          mem.Allocator,
	create, remove:                     proc(path: string) -> bool,
}

@(private = "file")
draft_say :: proc(parts: ..string) {
	_ = pdfcli.write_all(.Err, "noko serve: error: ")
	for p in parts {_ = pdfcli.write_all(.Err, p)}
	_ = pdfcli.write_all(.Err, "\n")
}

// A turn's id is a random token, so the line names no private path.
@(private = "file")
draft_cleanup_say :: proc(id: string) {
	draft_say("draft folder ", id, " under ~/.noko/nokoapp/drafts could not be removed")
}

// Releases one descriptor of draft_base. False is a failed close; the descriptor
// is gone either way and is never closed again.
@(private)
draft_release :: proc(data: rawptr, fd: posix.FD) -> bool {
	return posix.close(fd) == .OK
}

// DRAFTS below root, made when missing and checked to be private. The caller
// releases fd whenever it is not negative, also when ok is false.
@(private = "file")
draft_dir :: proc(root: posix.FD) -> (fd: posix.FD, ok: bool) {
	if posix.mkdirat(root, DRAFTS, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return -1, false}
	fd = posix.openat(root, DRAFTS, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return -1, false}
	st: posix.stat_t
	ok = posix.fstat(fd, &st) == .OK &&
	     approot.component_private({mode = u32(transmute(posix._mode_t)st.st_mode), uid = u32(st.st_uid), euid = u32(posix.geteuid())})
	return fd, ok
}

// HOME/.noko/nokoapp/drafts, created private. The path is owned and published
// only when both folders were also released. release and its data are used
// before the return only.
@(private)
draft_base :: proc(home: string, a: mem.Allocator, release := draft_release, data: rawptr = nil) -> (path: string, ok: bool) {
	root, status := approot.open(home, .App, true)
	if status != .Ready {return "", false}
	fd, private := draft_dir(posix.FD(root))
	released := true
	if fd >= 0 {released = release(data, fd)}
	// Also after a failed release of the child.
	if !release(data, posix.FD(root)) {released = false}
	if !private || !released {return "", false}
	buf: [approot.MAX_PATH]u8
	app := approot.locate(home, .App, buf[:]) or_return
	out, err := strings.concatenate({app, "/", DRAFTS}, a)
	if err != nil {return "", false}
	return out, true
}

@(private)
draft_slot_free :: proc(s: ^Draft_Slot) {
	delegateagent.release(&s.turn.result, s.allocator)
	for text in ([]string{s.turn.id, s.turn.text, s.turn.executable, s.turn.home, s.turn.model, s.turn.working_dir, s.turn.scratch, s.folder}) {
		delete(text, s.allocator)
	}
	s^ = {}
}

// FOLDER, FOLDER/work and, for Codex, FOLDER/work/home. Fills the paths of the
// slot. A FOLDER that this call did not create is never removed.
@(private)
draft_folders :: proc(d: ^Draft_Agent, s: ^Draft_Slot, id: string) -> Draft_Folders {
	s.remove = d.remove
	e1, e2, e3, e4: mem.Allocator_Error
	s.folder, e1 = strings.concatenate({d.base, "/", id}, s.allocator)
	s.turn.working_dir, e2 = strings.concatenate({s.folder, "/work"}, s.allocator)
	s.turn.scratch, e3 = strings.concatenate({s.folder, "/scratch"}, s.allocator)
	if d.agent == .Codex {
		s.turn.home, e4 = strings.concatenate({s.turn.working_dir, "/home"}, s.allocator)
	} else {
		s.turn.home, e4 = strings.clone(d.home, s.allocator)
	}
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || !d.create(s.folder) {return .Unavailable}
	if !d.create(s.turn.working_dir) || (d.agent == .Codex && !d.create(s.turn.home)) {
		return .Unavailable if d.remove(s.folder) else .Retained
	}
	return .Ok
}

// A failed process cleanup may leave a process, so its folder is not touched.
@(private)
draft_settle :: proc(s: ^Draft_Slot) {
	s.retained = s.turn.result.facts.cleanup_failed || !s.remove(s.folder)
}

// The reply of one finished turn. A turn that left its folder never answers.
@(private)
draft_outcome :: proc(r: ^delegateagent.Result, retained: bool, allocator: mem.Allocator) -> (outcome: webhost.Draft_Outcome, answer: string, reason: string) {
	if retained {return .Failed, "", "cleanup_failed"}
	if r.facts.succeeded && r.facts.full_evidence {
		text, err := strings.clone(r.answer, allocator)
		if err != nil {return .Failed, "", "out_of_memory"}
		return .Answered, text, ""
	}
	reason = delegate.reason_of(r.facts, r.reason)
	// noko send stores a deadline after the prompt as "outcome_unknown". A draft
	// is never retried on its own, so the reply names the deadline.
	if r.reason == "timed_out" {reason = r.reason}
	if reason == "" {reason = "agent_failed"}
	return .Failed, "", reason
}

@(private = "file")
draft_work :: proc(s: ^Draft_Slot) {
	delegateagent.run(&s.turn, s.allocator)
	draft_settle(s)
	intrinsics.atomic_store(&s.finished, true)
}

@(private = "file")
draft_agent_start :: proc(user: rawptr, launch: ^webhost.Draft_Launch) -> we.Status {
	d := (^Draft_Agent)(user)
	model := launch.model if launch.model != "" else d.model
	if !mc.model_ok(d.route, model) {return .Invalid}
	s := &d.slots[launch.slot]
	if s.worker != nil {return .Unavailable}
	s^ = {allocator = d.allocator}
	s.turn.agent, s.turn.level, s.turn.deadline_ms = d.agent, d.level, d.deadline_ms
	e1, e2, e3, e4: mem.Allocator_Error
	s.turn.id, e1 = strings.clone(launch.id, s.allocator)
	s.turn.text, e2 = strings.clone(launch.prompt, s.allocator)
	s.turn.executable, e3 = strings.clone(d.executable, s.allocator)
	s.turn.model, e4 = strings.clone(model, s.allocator)
	made := Draft_Folders.Unavailable
	if e1 == nil && e2 == nil && e3 == nil && e4 == nil {made = draft_folders(d, s, launch.id)}
	if made != .Ok {
		if made == .Retained {draft_cleanup_say(launch.id)}
		draft_slot_free(s)
		return .Unavailable
	}
	// lifetime: slots is inside the heap object d; draft_join joins the worker before the slot or d is freed.
	s.worker = thread.create_and_start_with_poly_data(s, draft_work)
	if s.worker == nil {
		if !s.remove(s.folder) {draft_cleanup_say(launch.id)}
		draft_slot_free(s)
		return .Unavailable
	}
	return .Ok
}

@(private = "file")
draft_join :: proc(s: ^Draft_Slot) {
	thread.join(s.worker)
	thread.destroy(s.worker)
	s.worker = nil
	if s.retained {draft_cleanup_say(s.turn.id)}
}

@(private = "file")
draft_agent_poll :: proc(user: rawptr, slot: int, allocator := context.allocator) -> (outcome: webhost.Draft_Outcome, answer: string, reason: string) {
	s := &(^Draft_Agent)(user).slots[slot]
	if s.worker == nil {return .Failed, "", "agent_failed"}
	if !intrinsics.atomic_load(&s.finished) {return .Running, "", ""}
	draft_join(s)
	defer draft_slot_free(s)
	return draft_outcome(&s.turn.result, s.retained, allocator)
}

@(private = "file")
draft_agent_cancel :: proc(user: rawptr, slot: int) {
	intrinsics.atomic_store(&(^Draft_Agent)(user).slots[slot].turn.stop, true)
}

@(private = "file")
draft_agent_stop :: proc(user: rawptr) {
	d := (^Draft_Agent)(user)
	for &s in d.slots {
		if s.worker != nil {intrinsics.atomic_store(&s.turn.stop, true)}
	}
	for &s in d.slots {
		if s.worker == nil {continue}
		draft_join(&s)
		draft_slot_free(&s)
	}
}

@(private = "file")
draft_agent_close :: proc(drafter: ^webhost.Drafter) {
	d := (^Draft_Agent)(drafter.user)
	if d == nil {return}
	draft_agent_stop(d)
	for text in ([]string{d.base, d.executable, d.home, d.model}) {delete(text, d.allocator)}
	free(d, d.allocator)
	drafter^ = {}
}

// Validates the whole grant before the listener exists. Writes its own error.
@(private = "file")
draft_agent_open :: proc(config: webcli.Draft_Config, allocator: mem.Allocator) -> (drafter: webhost.Drafter, exit: int) {
	agent, known := delegate.agent_parse(config.agent)
	if !known {
		draft_say("unknown --editor-agent")
		return {}, 2
	}
	route, routed := mc.route_parse(config.agent)
	if !routed {
		draft_say("this agent cannot write a draft")
		return {}, 2
	}
	access, stated := agentaccess.resolve(config.access, config.access != "")
	if !stated {
		draft_say("--editor-agent-access is read-only, workspace-write or danger-full-access")
		return {}, 2
	}
	if config.home != "" && agent != .Claude_Code {
		draft_say("--editor-agent-home is only used by claude-code")
		return {}, 2
	}
	d, err := new(Draft_Agent, allocator)
	if err != nil {return {}, 1}
	drafter = {user = d, start = draft_agent_start, poll = draft_agent_poll, cancel = draft_agent_cancel, stop = draft_agent_stop}
	d.allocator, d.agent, d.route, d.level, d.deadline_ms = allocator, agent, route, access.level, config.deadline_ms
	d.create, d.remove = flowrun.create_child, flowrun.remove_child
	if config.model != "" {
		model, model_err := strings.clone(config.model, allocator)
		if model_err != nil {
			draft_agent_close(&drafter)
			return {}, 1
		}
		d.model = model
	} else {
		d.model, exit = configured_model(route, allocator)
		if exit != 0 {
			draft_agent_close(&drafter)
			return {}, exit
		}
	}
	if !mc.model_ok(route, d.model) {
		draft_say("invalid model for ", config.agent, ": ", mc.model_rule_text(route))
		draft_agent_close(&drafter)
		return {}, 2
	}
	executable, executable_err := strings.clone(config.executable, allocator)
	d.executable = executable
	home_text := config.home if config.home != "" else process_home()
	home, home_err := strings.clone(home_text if agent == .Claude_Code else "", allocator)
	d.home = home
	if executable_err != nil || home_err != nil {
		draft_agent_close(&drafter)
		return {}, 1
	}
	based: bool
	d.base, based = draft_base(process_home(), allocator)
	if !based {
		draft_say(DRAFT_UNAVAILABLE)
		draft_agent_close(&drafter)
		return {}, 1
	}
	token, minted := webhost.draft_token()
	message, code := DRAFT_UNAVAILABLE, 1
	if minted {message, code = draft_probe(d, string(token[:]))}
	if code == 0 {return drafter, 0}
	draft_say(message)
	draft_agent_close(&drafter)
	return {}, code
}

// Tries the launch rules once on folders like those of a turn, then removes
// them. A nonzero exit comes with its message.
@(private)
draft_probe :: proc(d: ^Draft_Agent, id: string) -> (message: string, exit: int) {
	probe := Draft_Slot{allocator = d.allocator}
	defer draft_slot_free(&probe)
	switch draft_folders(d, &probe, id) {
	case .Unavailable: return DRAFT_UNAVAILABLE, 1
	case .Retained: return DRAFT_RETAINED, 1
	case .Ok:
	}
	checked := delegateagent.check(d.agent, d.level, d.executable, probe.turn.working_dir, probe.turn.home)
	if !d.remove(probe.folder) {return DRAFT_RETAINED, 1}
	switch checked {
	case .Ok: return "", 0
	case .Access_Unsupported: return "this agent does not support this access level", 2
	case .Executable: return "--editor-agent-executable is not a usable executable for this agent", 2
	case .Working_Dir: return DRAFT_UNAVAILABLE, 1
	case .Home: return "the agent home is not a usable directory", 2
	}
	return DRAFT_UNAVAILABLE, 1
}

// Installed before main, so main.odin needs no change.
@(init)
draft_agent_install :: proc "contextless" () {
	webcli.draft_install({open = draft_agent_open, close = draft_agent_close})
}
