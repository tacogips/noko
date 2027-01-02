// One adapter turn of one drone (docs/migration/noko-delegate-agents.md,
// section 8). No new adapter: it calls the same adapter.run_*_step procedures
// that the other routes call, with their environment and launch rules.
package delegateagent

import delegate "../"
import "../../adapter"
import "../../agentaccess"
import "../../agentusage"
import "../../flowrun"
import miko "../../../vendor/miko/agent"
import "base:intrinsics"
import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private)
CHILD_PATH :: "/usr/bin:/bin"

Turn :: struct {
	id, text, executable, home, model, working_dir, scratch: string, // owned by the caller's slot
	agent:       delegate.Agent,
	level:       agentaccess.Level,
	deadline_ms: u64,
	stop:        bool, // atomic, set by the coordinator
	events:      u64, // atomic, counted by the event sink
	done:        bool, // atomic, stored last by the worker
	result:      Result,
}

Result :: struct {
	facts:  delegate.Turn_Facts,
	answer: string, // whole text, owned, "" unless succeeded
	reason: string, // static snake case name
	usage:  string, // owned rendered line, "" when unavailable
}

Check :: enum u8 {
	Ok,
	Access_Unsupported,
	Executable,
	Working_Dir,
	Home,
}

route_of :: proc "contextless" (a: delegate.Agent) -> adapter.Route {
	switch a {
	case .Claude_Code:  return .Claude_Code
	case .Codex:        return .Codex
	case .Antigravity:  return .Antigravity
	case .Cursor:       return .Cursor
	case .Pi_Rpc:       return .Pi_Rpc
	case .Cursor_Acp:   return .Cursor_Acp
	case .Kiro_Acp:     return .Kiro_Acp
	case .OpenCode_Acp: return .OpenCode_Acp
	case .Muse_Acp:     return .Muse_Acp
	}
	return .Unspecified
}

@(private)
vendor_of :: proc "contextless" (a: delegate.Agent) -> miko.Vendor {
	switch a {
	case .Claude_Code:  return .ClaudeCode
	case .Codex:        return .Codex
	case .Antigravity:  return .Antigravity
	case .Cursor:       return .Cursor
	case .Pi_Rpc:       return .PiRpc
	case .Cursor_Acp:   return .CursorAcp
	case .Kiro_Acp:     return .KiroAcp
	case .OpenCode_Acp: return .OpenCodeAcp
	case .Muse_Acp:     return .MuseAcp
	}
	return .ClaudeCode
}

// True for the agents that work only in an empty private folder.
needs_empty_folder :: proc "contextless" (a: delegate.Agent) -> bool {
	switch a {
	case .Claude_Code, .Codex, .Antigravity: return false
	case .Cursor, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp: return true
	}
	return true
}

// An absolute path that realpath maps to itself.
@(private)
canonical_stat :: proc(path: string) -> (st: posix.stat_t, ok: bool) {
	if len(path) < 2 || path[0] != '/' || len(path) >= posix.PATH_MAX {return st, false}
	buf, resolved: [posix.PATH_MAX]u8
	copy(buf[:], path)
	name := cstring(raw_data(buf[:]))
	real := posix.realpath(name, raw_data(resolved[:]))
	if real == nil || string(real) != path {return st, false}
	return st, posix.stat(name, &st) == .OK
}

@(private)
mode_of :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private)
executable_ok :: proc(agent: delegate.Agent, path: string) -> bool {
	st, ok := canonical_stat(path)
	if !ok || mode_of(st) & 0o170000 != 0o100000 || mode_of(st) & 0o111 == 0 {return false}
	switch agent {
	case .Claude_Code, .Codex:
	case .Antigravity:
		if !strings.has_suffix(path, "/agy") {return false}
	case .Cursor, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		return st.st_uid == posix.geteuid() && mode_of(st) & 0o022 == 0
	}
	return true
}

@(private)
private_dir :: proc(st: posix.stat_t) -> bool {
	return st.st_uid == posix.geteuid() && mode_of(st) & 0o170077 == 0o040000 && mode_of(st) & 0o700 == 0o700
}

@(private)
empty_dir :: proc(path: string) -> bool {
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	dir := posix.opendir(cstring(raw_data(buf[:])))
	if dir == nil {return false}
	defer posix.closedir(dir)
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {return posix.errno() == .NONE}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name != "." && name != ".." {return false}
	}
}

// Runs before the drone is recorded. It only reads. An empty working_dir means
// that Noko makes a fresh folder, which only the empty-folder agents do.
check :: proc(
	agent: delegate.Agent,
	level: agentaccess.Level,
	executable, working_dir, home: string,
) -> Check {
	if !adapter.access_supported(route_of(agent), flowrun.miko_access(level)) {return .Access_Unsupported}
	if !executable_ok(agent, executable) {return .Executable}
	if working_dir == "" {
		if !needs_empty_folder(agent) {return .Working_Dir}
	} else {
		st, ok := canonical_stat(working_dir)
		if !ok || mode_of(st) & 0o170000 != 0o040000 {return .Working_Dir}
		switch agent {
		case .Claude_Code:
		case .Codex, .Antigravity:
			if !private_dir(st) {return .Working_Dir}
		case .Cursor, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
			if !private_dir(st) || !empty_dir(working_dir) {return .Working_Dir}
		}
	}
	switch agent {
	case .Claude_Code:
		st, ok := canonical_stat(home)
		if !ok || mode_of(st) & 0o170000 != 0o040000 {return .Home}
	case .Codex:
		st, ok := canonical_stat(home)
		if !ok || !private_dir(st) || !delegate.overlaps(working_dir, home) || len(home) <= len(working_dir) {
			return .Home
		}
	case .Antigravity, .Cursor, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		if home != "" {return .Home}
	}
	return .Ok
}

@(private)
reason_names := [adapter.Reason]string {
	.None                    = "",
	.Duplicate_Dispatch      = "duplicate_dispatch",
	.Authorization_Mismatch  = "authorization_mismatch",
	.Unsupported_Route       = "unsupported_route",
	.Permission_Required     = "permission_required",
	.Permission_Escalation   = "permission_escalation",
	.Tools_Unavailable       = "tools_unavailable",
	.Unsupported_Feature     = "unsupported_feature",
	.Environment_Not_Allowed = "environment_not_allowed",
	.Invalid_Driver          = "invalid_driver",
	.Invalid_Identity        = "invalid_identity",
	.Invalid_Prompt          = "invalid_prompt",
	.Invalid_Model           = "invalid_model",
	.Invalid_Executable      = "invalid_executable",
	.Invalid_Working_Dir     = "invalid_working_dir",
	.Invalid_Environment     = "invalid_environment",
	.Invalid_Limits          = "invalid_limits",
	.Cancelled               = "cancelled",
	.Sink_Closed             = "sink_closed",
	.Timed_Out               = "timed_out",
	.Output_Exceeded         = "output_exceeded",
	.Permission_Denied       = "permission_denied",
	.Driver_Rejected         = "driver_rejected",
	.Capability_Blocked      = "capability_blocked",
	.Process_Failed          = "process_failed",
	.Transport_Failed        = "transport_failed",
	.Driver_Cancelled        = "driver_cancelled",
	.Driver_Internal         = "driver_internal",
	.Protocol_Failed         = "protocol_failed",
	.Empty_Response          = "empty_response",
	.Out_Of_Memory           = "out_of_memory",
	.Cleanup_Failed          = "cleanup_failed",
	.Truncated               = "truncated",
	.Refused                 = "refused",
	.Tool_Stop               = "tool_stop",
	.Unverified              = "unverified",
	.Invalid_Result          = "invalid_result",
	.Contract_Violation      = "contract_violation",
	.Access_Unsupported      = "access_unsupported",
}

// The reason of a launch that was refused here, with nothing started.
@(private)
refused :: proc(t: ^Turn, reason: string) {
	t.result = {reason = reason}
}

@(private)
on_event :: proc(ctx: rawptr, _: miko.Event) -> bool {
	t := (^Turn)(ctx)
	_ = intrinsics.atomic_add(&t.events, 1)
	return true
}

@(private)
cancel_requested :: proc(ctx: rawptr) -> bool {
	t := (^Turn)(ctx)
	return intrinsics.atomic_load(&t.stop)
}

// The usage line of a successful turn, in the existing format, owned by a. ""
// when the agent reported nothing, the report does not apply or a did not have
// the memory; it is never estimated.
usage_line :: proc(agent: delegate.Agent, usage: miko.Usage, a: mem.Allocator) -> string {
	if usage.present == {} {return ""}
	ledger, lerr := new(agentusage.Ledger, a)
	if lerr != nil {return ""}
	defer free(ledger, a)
	key, bound := agentusage.bind(vendor_of(agent), 1, u64(route_of(agent)), {serial = 1})
	if !bound || agentusage.init(ledger, 1) != .Applied || agentusage.settle_success(ledger, key, usage) != .Applied {
		return ""
	}
	buf: [512]u8
	line, status := agentusage.render(buf[:], ledger, 1)
	if status != .Applied {return ""}
	owned, cerr := strings.clone(strings.trim_right_space(line), a)
	return cerr == nil ? owned : ""
}

// Takes the answer out of outcome, which a also allocated, and releases the
// rest. Nothing is copied, so a successful turn cannot lose its answer.
@(private)
settle_outcome :: proc(t: ^Turn, outcome: ^adapter.Step_Outcome, a: mem.Allocator) {
	succeeded := outcome.reason == .None
	t.result.facts = {
		succeeded       = succeeded,
		full_evidence   = outcome.evidence == adapter.ALL_EVIDENCE,
		cancelled       = outcome.reason == .Cancelled,
		unknown_outcome = outcome.unknown_outcome,
		cleanup_failed  = outcome.cleanup_failed,
		answer_bytes    = len(outcome.result_text),
	}
	t.result.reason = reason_names[outcome.reason]
	if succeeded {
		t.result.answer = outcome.result_text
		outcome.result_text = ""
		t.result.usage = usage_line(t.agent, outcome.usage, a)
	}
	adapter.free_step_outcome(outcome, a)
}

// Blocking. One adapter call, or none when the launch paths are refused.
run :: proc(t: ^Turn, a: mem.Allocator) {
	defer intrinsics.atomic_store(&t.done, true)
	t.result = {}
	route := route_of(t.agent)
	level := flowrun.miko_access(t.level)
	identity := adapter.Step_Identity {
		workflow_execution_id = t.id,
		step_id               = "drone",
		node_id               = "drone",
		execution_index       = 1,
	}
	step := adapter.Step {
		identity   = identity,
		route      = route,
		permission = .Node_Access,
		access     = level,
		model      = t.model,
		prompt     = t.text,
		tools      = .NoTools,
	}
	if level == .Locked {step.permission = .Deny_All}
	limits := adapter.Limits {
		deadline_ms      = t.deadline_ms,
		max_result_bytes = adapter.MAX_RESULT_BYTES,
		max_stream_bytes = adapter.MAX_STREAM_BYTES,
		max_events       = adapter.DEFAULT_EVENTS,
	}
	sink := miko.Event_Sink{ctx = t, emit = on_event}
	cancel := miko.Cancel{ctx = t, requested = cancel_requested}

	switch t.agent {
	case .Claude_Code:
		auth := adapter.authorize(identity, .Claude_Code, .Deny_All)
		if level != .Locked && !adapter.authorize_access(&auth, level) {
			refused(t, "access_unsupported")
			return
		}
		env := [2]miko.Env_Entry{{"HOME", t.home}, {"PATH", CHILD_PATH}}
		launch := adapter.Launch{executable = t.executable, working_dir = t.working_dir, env = env[:]}
		outcome := adapter.run_claude_step(step, &auth, launch, limits, sink, cancel, a)
		settle_outcome(t, &outcome, a)
	case .Codex:
		child := strings.concatenate({t.home, "/noko-", t.id}, a)
		defer delete(child, a)
		if !flowrun.create_child(child) {
			refused(t, "launch_paths_refused")
			return
		}
		step.effort = .Medium
		if !adapter.validate_codex_paths(t.executable, t.working_dir, child) {
			_ = flowrun.remove_child(child)
			refused(t, "launch_paths_refused")
			return
		}
		auth := adapter.authorize(identity, .Codex, .Deny_All)
		if level != .Locked && !adapter.authorize_access(&auth, level) {
			_ = flowrun.remove_child(child)
			refused(t, "access_unsupported")
			return
		}
		env := [2]miko.Env_Entry{{"HOME", child}, {"CODEX_HOME", child}}
		launch := adapter.Launch {
			trusted_profile = true,
			executable      = t.executable,
			working_dir     = t.working_dir,
			env             = env[:],
		}
		outcome := adapter.run_codex_step(step, &auth, launch, limits, sink, cancel, a)
		keep := outcome.cleanup_failed
		settle_outcome(t, &outcome, a)
		if !keep {_ = flowrun.remove_child(child)}
	case .Antigravity, .Cursor, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		if !flowrun.create_child(t.scratch) {
			refused(t, "launch_paths_refused")
			return
		}
		keep := run_scratched(t, step, limits, sink, cancel, a)
		if !keep {_ = flowrun.remove_child(t.scratch)}
	}
}

// The agents that get a fresh scratch folder. Returns true when cleanup failed
// and the folder must stay.
@(private)
run_scratched :: proc(
	t: ^Turn,
	step: adapter.Step,
	limits: adapter.Limits,
	sink: miko.Event_Sink,
	cancel: miko.Cancel,
	a: mem.Allocator,
) -> (keep: bool) {
	level := step.access
	outcome: adapter.Step_Outcome
	switch t.agent {
	case .Claude_Code, .Codex:
		return false
	case .Antigravity:
		auth := adapter.authorize_antigravity(step.identity, t.model)
		if level != .Locked && !adapter.authorize_access(&auth, level) {
			refused(t, "access_unsupported")
			return false
		}
		launch := adapter.Launch{executable = t.executable, working_dir = t.working_dir, scratch_root = t.scratch}
		outcome = adapter.run_antigravity_step(step, &auth, launch, limits, sink, cancel, a)
	case .Cursor:
		home := strings.concatenate({t.scratch, "/home"}, a)
		defer delete(home, a)
		tmp := strings.concatenate({t.scratch, "/tmp"}, a)
		defer delete(tmp, a)
		if !flowrun.create_child(home) || !flowrun.create_child(tmp) ||
		   !adapter.validate_cursor_paths(t.executable, t.working_dir, home, tmp) {
			refused(t, "launch_paths_refused")
			return false
		}
		auth, ok := adapter.authorize_cursor(step.identity, t.executable, t.working_dir, home, tmp, t.model, a)
		if !ok {
			refused(t, "out_of_memory")
			return false
		}
		defer adapter.free_cursor_authorization(&auth, a)
		if level != .Locked && !adapter.authorize_access(&auth, level) {
			refused(t, "access_unsupported")
			return false
		}
		launch := adapter.Launch {
			executable      = t.executable,
			working_dir     = t.working_dir,
			home            = home,
			tmp_dir         = tmp,
			trusted_profile = true,
		}
		outcome = adapter.run_cursor_step(step, &auth, launch, limits, sink, cancel, a)
	case .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		if !adapter.validate_protocol_paths(t.executable, t.working_dir, t.scratch) {
			refused(t, "launch_paths_refused")
			return false
		}
		auth, ok := adapter.authorize_protocol(
			step.identity, step.route, t.executable, t.working_dir, t.scratch, t.model, a,
		)
		if !ok {
			refused(t, "out_of_memory")
			return false
		}
		defer adapter.free_protocol_authorization(&auth, a)
		if level != .Locked && !adapter.authorize_access(&auth, level) {
			refused(t, "access_unsupported")
			return false
		}
		outcome = adapter.run_protocol_step(step, &auth, limits, sink, cancel, a)
	}
	keep = outcome.cleanup_failed
	settle_outcome(t, &outcome, a)
	return
}

release :: proc(r: ^Result, a: mem.Allocator) {
	if len(r.answer) > 0 {delete(r.answer, a)}
	if len(r.usage) > 0 {delete(r.usage, a)}
	r^ = {}
}
