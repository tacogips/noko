#+build darwin
package flowrun

// One closed adapter dispatch for both Darwin worker paths (the standalone
// Job path and the planhost/runhost Agent_Rec path). The route comes from the
// per-job Grant: Claude Code, Codex or Antigravity. Every route keeps
// Deny_All and NoTools, an explicit environment and exactly the projected
// prompt bytes. Provider protocols stay in Miko behind the adapter.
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
child_path :: proc(buf: []u8, root: string, t: Ticket) -> (path: string, ok: bool) {
	if len(root) == 0 || len(buf) < len(root) + MAX_CHILD_NAME + 1 {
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
remove_tree_at :: proc(parent: posix.FD, name: cstring, depth: int) -> bool {
	if depth > MAX_REMOVE_DEPTH {
		return false
	}
	if posix.unlinkat(parent, name, {}) == .OK {
		return true
	}
	fd := posix.openat(parent, name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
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
	posix.closedir(dir)
	if posix.unlinkat(parent, name, {.REMOVEDIR}) != .OK {
		ok = false
	}
	return ok
}

// Teardown of exactly the child this turn created.
remove_child :: proc(path: string) -> bool {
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
	defer posix.close(parent)
	mem.zero(raw_data(nbuf[:]), len(nbuf))
	copy(nbuf[:], path[slash + 1:])
	return remove_tree_at(parent, cstring(raw_data(nbuf[:])), 0)
}

// Run one authorized dispatch. The caller maps the outcome and frees it.
// On a refusal before launch the outcome carries the adapter reason, or
// `.Failed` status is derived by the caller through map_outcome; a local
// failure (child creation, path validation) returns launched = false.
run_grant_step :: proc(
	job: ^Job, g: ^Grant, eff: Effect, remaining: u64, cancel: agent.Cancel, a: mem.Allocator,
) -> (outcome: adapter.Step_Outcome, launched: bool) {
	// A standalone grant accepts exactly its bound node. Nothing is created
	// or launched for any other effect.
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
	// The protocol model is the operator's exact grant: the standalone model
	// when bound, otherwise the durable profile model. Never both, never authored.
	proto_model := g.standalone.model if g.standalone.active else g.model
	home := g.home
	cbuf: [posix.PATH_MAX]u8
	created := false
	if g.child_per_dispatch {
		p, pok := child_path(cbuf[:], g.home, eff.ticket)
		if !pok || !create_child(p) {
			return {}, false
		}
		created = true
		home = p
	}
	defer if created {
		remove_child(home)
	}
	step := adapter.Step {
		identity   = identity,
		route      = route,
		permission = .Deny_All,
		model      = g.model,
		prompt     = eff.input,
		tools      = .NoTools,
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
	#partial switch g.route {
	case .Claude_Code:
		auth := adapter.authorize(identity, .Claude_Code, .Deny_All)
		env := [2]agent.Env_Entry{{"HOME", home}, {"PATH", CHILD_PATH}}
		launch := adapter.Launch{executable = g.executable, working_dir = g.working_dir, env = env[:]}
		return adapter.run_claude_step(step, &auth, launch, limits, {}, cancel, a), true
	case .Codex:
		if !adapter.validate_codex_paths(g.executable, g.working_dir, home) {
			return {}, false
		}
		auth := adapter.authorize(identity, .Codex, .Deny_All)
		env := [2]agent.Env_Entry{{"HOME", home}, {"CODEX_HOME", home}}
		launch := adapter.Launch {
			trusted_profile = true,
			executable      = g.executable,
			working_dir     = g.working_dir,
			env             = env[:],
		}
		return adapter.run_codex_step(step, &auth, launch, limits, {}, cancel, a), true
	case .Antigravity:
		if g.standalone.active && !standalone_agy_paths_ok(g.executable, g.working_dir, home) {
			return {}, false
		}
		auth := adapter.authorize_antigravity(identity, g.model)
		launch := adapter.Launch{executable = g.executable, working_dir = g.working_dir, scratch_root = home}
		return adapter.run_antigravity_step(step, &auth, launch, limits, {}, cancel, a), true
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
		return adapter.run_protocol_step(step, &auth, limits, {}, cancel, a), true
	}
	return {}, false
}
