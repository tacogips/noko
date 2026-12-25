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

@(private = "file")
Draft_Slot :: struct {
	turn:      delegateagent.Turn, // the strings are owned copies
	folder:    string, // owned; the turn's private folder
	worker:    ^thread.Thread, // nil when the slot is free
	allocator: mem.Allocator,
	finished:  bool, // atomic, stored last by the worker
}

@(private = "file")
Draft_Agent :: struct {
	slots:                              [we.DRAFTS]Draft_Slot,
	base, executable, home, model:      string, // owned
	agent:                              delegate.Agent,
	route:                              mc.Route,
	level:                              agentaccess.Level,
	deadline_ms:                        u64,
	allocator:                          mem.Allocator,
}

@(private = "file")
draft_say :: proc(parts: ..string) {
	_ = pdfcli.write_all(.Err, "noko serve: error: ")
	for p in parts {_ = pdfcli.write_all(.Err, p)}
	_ = pdfcli.write_all(.Err, "\n")
}

// HOME/.noko/nokoapp/drafts, created private. The path is owned.
@(private = "file")
draft_base :: proc(home: string, a: mem.Allocator) -> (path: string, ok: bool) {
	root, status := approot.open(home, .App, true)
	if status != .Ready {return "", false}
	defer posix.close(posix.FD(root))
	if posix.mkdirat(posix.FD(root), DRAFTS, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return "", false}
	fd := posix.openat(posix.FD(root), DRAFTS, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return "", false}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK ||
	   !approot.component_private({mode = u32(transmute(posix._mode_t)st.st_mode), uid = u32(st.st_uid), euid = u32(posix.geteuid())}) {
		return "", false
	}
	buf: [approot.MAX_PATH]u8
	app := approot.locate(home, .App, buf[:]) or_return
	out, err := strings.concatenate({app, "/", DRAFTS}, a)
	return out, err == nil
}

@(private = "file")
draft_slot_free :: proc(s: ^Draft_Slot) {
	delegateagent.release(&s.turn.result, s.allocator)
	for text in ([]string{s.turn.id, s.turn.text, s.turn.executable, s.turn.home, s.turn.model, s.turn.working_dir, s.turn.scratch, s.folder}) {
		delete(text, s.allocator)
	}
	s^ = {}
}

// FOLDER, FOLDER/work and, for Codex, FOLDER/work/home. Fills the paths of the
// slot. On false nothing is left on disk.
@(private = "file")
draft_folders :: proc(d: ^Draft_Agent, s: ^Draft_Slot, id: string) -> bool {
	e1, e2, e3, e4: mem.Allocator_Error
	s.folder, e1 = strings.concatenate({d.base, "/", id}, s.allocator)
	s.turn.working_dir, e2 = strings.concatenate({s.folder, "/work"}, s.allocator)
	s.turn.scratch, e3 = strings.concatenate({s.folder, "/scratch"}, s.allocator)
	if d.agent == .Codex {
		s.turn.home, e4 = strings.concatenate({s.turn.working_dir, "/home"}, s.allocator)
	} else {
		s.turn.home, e4 = strings.clone(d.home, s.allocator)
	}
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || !flowrun.create_child(s.folder) {return false}
	if !flowrun.create_child(s.turn.working_dir) || (d.agent == .Codex && !flowrun.create_child(s.turn.home)) {
		_ = flowrun.remove_child(s.folder)
		return false
	}
	return true
}

@(private = "file")
draft_work :: proc(s: ^Draft_Slot) {
	delegateagent.run(&s.turn, s.allocator)
	// A failed cleanup may leave a process, so its folder stays.
	if !s.turn.result.facts.cleanup_failed {_ = flowrun.remove_child(s.folder)}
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
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || !draft_folders(d, s, launch.id) {
		draft_slot_free(s)
		return .Unavailable
	}
	// lifetime: slots is inside the heap object d; draft_join joins the worker before the slot or d is freed.
	s.worker = thread.create_and_start_with_poly_data(s, draft_work)
	if s.worker == nil {
		_ = flowrun.remove_child(s.folder)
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
}

@(private = "file")
draft_agent_poll :: proc(user: rawptr, slot: int, allocator := context.allocator) -> (outcome: webhost.Draft_Outcome, answer: string, reason: string) {
	s := &(^Draft_Agent)(user).slots[slot]
	if s.worker == nil {return .Failed, "", "agent_failed"}
	if !intrinsics.atomic_load(&s.finished) {return .Running, "", ""}
	draft_join(s)
	defer draft_slot_free(s)
	r := &s.turn.result
	if r.facts.succeeded && r.facts.full_evidence && !r.facts.cleanup_failed {
		text, err := strings.clone(r.answer, allocator)
		if err != nil {return .Failed, "", "out_of_memory"}
		return .Answered, text, ""
	}
	reason = delegate.reason_of(r.facts, r.reason)
	// noko send stores a deadline after the prompt as "outcome_unknown". A draft
	// is never retried on its own, so the reply names the deadline.
	if r.reason == "timed_out" && !r.facts.cleanup_failed {reason = r.reason}
	if reason == "" {reason = "agent_failed"}
	return .Failed, "", reason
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
		draft_say("the draft folder ~/.noko/nokoapp/drafts is unavailable")
		draft_agent_close(&drafter)
		return {}, 1
	}
	// Try the launch rules once on folders like those of a turn.
	probe := Draft_Slot{allocator = allocator}
	defer draft_slot_free(&probe)
	token, minted := webhost.draft_token()
	if !minted || !draft_folders(d, &probe, string(token[:])) {
		draft_say("the draft folder ~/.noko/nokoapp/drafts is unavailable")
		draft_agent_close(&drafter)
		return {}, 1
	}
	checked := delegateagent.check(agent, access.level, d.executable, probe.turn.working_dir, probe.turn.home)
	_ = flowrun.remove_child(probe.folder)
	message := ""
	switch checked {
	case .Ok: return drafter, 0
	case .Access_Unsupported: message = "this agent does not support this access level"
	case .Executable: message = "--editor-agent-executable is not a usable executable for this agent"
	case .Working_Dir: message = "the draft folder ~/.noko/nokoapp/drafts is unavailable"
	case .Home: message = "the agent home is not a usable directory"
	}
	draft_say(message)
	draft_agent_close(&drafter)
	return {}, 2 if checked != .Working_Dir else 1
}

// Installed before main, so main.odin needs no change.
@(init)
draft_agent_install :: proc "contextless" () {
	webcli.draft_install({open = draft_agent_open, close = draft_agent_close})
}
