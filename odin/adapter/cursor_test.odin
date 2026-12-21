package adapter

// Pure admission, grant ownership and route identity of the standalone Cursor
// route. No process is started and no filesystem is read.

import "core:mem"
import "core:testing"
import agent "../../vendor/miko/agent"

@(private = "file")
open_stub :: proc(ctx: rawptr, c: agent.Session_Config, cancel: agent.Cancel, s: mem.Allocator) -> (rawptr, agent.Agent_Error) {
	return nil, {}
}

@(private = "file")
prompt_stub :: proc(h: rawptr, i: agent.Turn_Input, n: u32, sink: agent.Event_Sink, c: agent.Cancel, s: mem.Allocator) -> (agent.Turn_Result, agent.Agent_Error) {
	return {}, {}
}

@(private = "file")
close_stub :: proc(h: rawptr, s: mem.Allocator) -> agent.Agent_Error {
	return {}
}

@(private = "file")
stub :: proc() -> agent.Driver {
	return {open = open_stub, prompt = prompt_stub, close = close_stub}
}

@(private = "file")
CID :: Step_Identity{"run", "step", "node", 1}

@(private = "file")
cursor_fixture :: proc() -> (Step, Launch) {
	step := Step{identity = CID, route = .Cursor, permission = .Deny_All, model = "composer-1", prompt = "hello"}
	launch := Launch {
		executable = "/x/bin/launcher", working_dir = "/x/work", home = "/x/home", tmp_dir = "/x/tmp",
		trusted_profile = true,
	}
	return step, launch
}

@(private = "file")
admit_reason :: proc(step: Step, auth: ^Authorization, launch: Launch, limits := Limits{}, cancel := agent.Cancel{}) -> Reason {
	return admission_reason(stub(), step, auth, launch, limits, cancel, false, false, true)
}

@(test)
route_values_are_frozen :: proc(t: ^testing.T) {
	testing.expect_value(t, int(Route.Unspecified), 0)
	testing.expect_value(t, int(Route.Claude_Code), 1)
	testing.expect_value(t, int(Route.Codex), 2)
	testing.expect_value(t, int(Route.Antigravity), 3)
	testing.expect_value(t, int(Route.Pi_Rpc), 4)
	testing.expect_value(t, int(Route.Cursor_Acp), 5)
	testing.expect_value(t, int(Route.Kiro_Acp), 6)
	testing.expect_value(t, int(Route.OpenCode_Acp), 7)
	testing.expect_value(t, int(Route.Muse_Acp), 8)
	testing.expect_value(t, int(Route.Cursor), 9)
	testing.expect(t, !is_protocol_route(.Cursor))
	testing.expect_value(t, protocol_profile_name(.Cursor_Acp), "cursor-acp")
	_, known := parse_protocol_profile("cursor")
	testing.expect(t, !known)
	_, wf := parse_route("cursor")
	testing.expect(t, !wf)
}

@(test)
cursor_model_grammar :: proc(t: ^testing.T) {
	for ok in ([?]string{"a", "composer-1.5", "gpt_5.5-fast", "A1._-"}) {
		testing.expect(t, cursor_model_valid(ok), ok)
	}
	for bad in ([?]string{"", "-a", ".a", "_a", "a:b", "a/b", "a b", "é", "a\x00", "a\n"}) {
		testing.expect(t, !cursor_model_valid(bad), bad)
	}
	long: [129]u8
	for &c in long { c = 'a' }
	testing.expect(t, cursor_model_valid(string(long[:128])))
	testing.expect(t, !cursor_model_valid(string(long[:129])))
}

@(test)
cursor_path_rules :: proc(t: ^testing.T) {
	testing.expect(t, cursor_paths_clean("/x/bin/l", "/x/w", "/x/h", "/x/t"))
	testing.expect(t, !cursor_paths_clean("l", "/x/w", "/x/h", "/x/t"))
	testing.expect(t, !cursor_paths_clean("/x/bin/l", "/x/w/", "/x/h", "/x/t"))
	testing.expect(t, !cursor_paths_clean("/x/bin/l", "/x/w", "/x/h/../h", "/x/t"))
	testing.expect(t, !cursor_paths_clean("/x/bin/l", "/x/w", "/x/w", "/x/t"))
	testing.expect(t, !cursor_paths_clean("/x/bin/l", "/x/w", "/x/w/h", "/x/t"))
	testing.expect(t, !cursor_paths_clean("/x/bin/l", "/x/w", "/x/h", "/x/h"))
	testing.expect(t, !cursor_paths_clean("/x/w/l", "/x/w", "/x/h", "/x/t"))
	testing.expect(t, !cursor_paths_clean("/x/w", "/x/w", "/x/h", "/x/t"))
	long: [1023]u8
	for &c in long { c = 'a' }
	long[0] = '/'
	testing.expect(t, cursor_paths_clean(string(long[:1023]), "/x/w", "/x/h", "/x/t"))
	big: [1024]u8
	for &c in big { c = 'a' }
	big[0] = '/'
	testing.expect(t, !cursor_paths_clean(string(big[:]), "/x/w", "/x/h", "/x/t"))
}

@(test)
cursor_admission_rows :: proc(t: ^testing.T) {
	a := context.allocator
	step, launch := cursor_fixture()
	auth, ok := authorize_cursor(CID, launch.executable, launch.working_dir, launch.home, launch.tmp_dir, "composer-1", a)
	testing.expect(t, ok && auth.state == .Fresh)
	defer free_cursor_authorization(&auth, a)
	testing.expect_value(t, admit_reason(step, &auth, launch), Reason.None)

	check :: proc(t: ^testing.T, step: Step, auth: ^Authorization, launch: Launch, want: Reason, loc := #caller_location) {
		testing.expect_value(t, admit_reason(step, auth, launch), want, loc)
	}
	{ s := step; s.route = .Cursor_Acp; check(t, s, &auth, launch, .Authorization_Mismatch) }
	{ s := step; s.model = "composer-2"; check(t, s, &auth, launch, .Authorization_Mismatch) }
	{ s := step; s.model = "a:b"; check(t, s, &auth, launch, .Invalid_Model) }
	{ s := step; s.model = ""; check(t, s, &auth, launch, .Invalid_Model) }
	{ s := step; s.permission = .Unspecified; check(t, s, &auth, launch, .Permission_Required) }
	{ s := step; s.tools = .WebSearch; check(t, s, &auth, launch, .Tools_Unavailable) }
	{ s := step; s.effort = .None; check(t, s, &auth, launch, .Unsupported_Feature) }
	{ s := step; s.system_prompt = "x"; check(t, s, &auth, launch, .Unsupported_Feature) }
	{ s := step; s.requested = {.Mcp}; check(t, s, &auth, launch, .Unsupported_Feature) }
	{ s := step; s.prompt = " \n"; check(t, s, &auth, launch, .Invalid_Prompt) }
	{ l := launch; l.trusted_profile = false; check(t, step, &auth, l, .Unsupported_Feature) }
	{ l := launch; l.scratch_root = "/x/s"; check(t, step, &auth, l, .Unsupported_Feature) }
	{ l := launch; l.home = "/x/other"; check(t, step, &auth, l, .Authorization_Mismatch) }
	{ l := launch; l.tmp_dir = "/x/other"; check(t, step, &auth, l, .Authorization_Mismatch) }
	{ l := launch; l.executable = "/x/bin/other"; check(t, step, &auth, l, .Authorization_Mismatch) }
	{ l := launch; env := [1]agent.Env_Entry{{"HOME", "/x/home"}}; l.env = env[:]; check(t, step, &auth, l, .Environment_Not_Allowed) }
	testing.expect_value(t, admit_reason(step, &auth, launch, Limits{deadline_ms = MAX_DEADLINE_MS + 1}), Reason.Invalid_Limits)
	cancel := agent.Cancel{ctx = nil, requested = proc(_: rawptr) -> bool { return true }}
	testing.expect_value(t, admit_reason(step, &auth, launch, {}, cancel), Reason.Cancelled)

	// Every other entry refuses the Cursor route or the Cursor grant.
	testing.expect_value(t, admission_reason(stub(), step, &auth, launch, {}, {}), Reason.Unsupported_Route)
	testing.expect_value(t, admission_reason(stub(), step, &auth, launch, {}, {}, true, false, false), Reason.Unsupported_Route)
	testing.expect_value(t, admission_reason(stub(), step, &auth, launch, {}, {}, false, true, false), Reason.Unsupported_Route)
	other := step
	other.route = .Codex
	testing.expect_value(t, admission_reason(stub(), other, &auth, launch, {}, {}), Reason.Authorization_Mismatch)
	// A Cursor grant presented to a protocol or Codex route stays foreign.
	foreign_route := auth
	foreign_route.route = .Codex
	testing.expect_value(t, admission_reason(stub(), other, &foreign_route, Launch{trusted_profile = true, executable = "/x/c", working_dir = "/x/w"}, {}, {}), Reason.Authorization_Mismatch)
}

@(test)
cursor_launch_fields_are_foreign_elsewhere :: proc(t: ^testing.T) {
	step := Step{identity = CID, route = .Codex, permission = .Deny_All, model = "m", prompt = "hello"}
	auth := authorize(CID, .Codex, .Deny_All)
	env := [2]agent.Env_Entry{{"HOME", "/x/h"}, {"CODEX_HOME", "/x/h"}}
	launch := Launch{executable = "/x/c", working_dir = "/x/w", env = env[:], trusted_profile = true}
	testing.expect_value(t, admission_reason(stub(), step, &auth, launch, {}, {}), Reason.None)
	launch.home = "/x/h"
	testing.expect_value(t, admission_reason(stub(), step, &auth, launch, {}, {}), Reason.Unsupported_Feature)
	launch.home, launch.tmp_dir = "", "/x/t"
	testing.expect_value(t, admission_reason(stub(), step, &auth, launch, {}, {}), Reason.Unsupported_Feature)
}

@(test)
cursor_grant_owns_its_strings :: proc(t: ^testing.T) {
	a := context.allocator
	src := make([]u8, 8, a)
	defer delete(src, a)
	copy(src, "composer")
	auth, ok := authorize_cursor(CID, "/x/l", "/x/w", "/x/h", "/x/t", string(src), a)
	testing.expect(t, ok)
	for &c in src { c = 'X' }
	testing.expect_value(t, auth.cursor.model, "composer")
	free_cursor_authorization(&auth, a)
	testing.expect_value(t, auth.cursor, Cursor_Grant{})
	free_cursor_authorization(&auth, a) // safe on a value that owns nothing
}

@(test)
cursor_grant_allocation_faults :: proc(t: ^testing.T) {
	for k in 0 ..< 6 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		failing := FailAfter{left = k, backing = mem.tracking_allocator(&track)}
		fa := mem.Allocator{procedure = fail_after_proc, data = &failing}
		auth, ok := authorize_cursor(CID, "/x/l", "/x/w", "/x/h", "/x/t", "composer-1", fa)
		if ok {
			testing.expect(t, k >= 5 && auth.state == .Fresh)
			free_cursor_authorization(&auth, fa)
		} else {
			testing.expect_value(t, auth.state, Auth_State.Spent)
			testing.expect_value(t, auth.cursor, Cursor_Grant{})
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		mem.tracking_allocator_destroy(&track)
	}
}

@(private = "file")
FailAfter :: struct {
	left:    int,
	backing: mem.Allocator,
}

@(private = "file")
fail_after_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^FailAfter)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left <= 0 {
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
