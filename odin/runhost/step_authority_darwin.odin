#+build darwin
package runhost

// The one place where the machine is checked before a step may start, where the
// grant of a session is sealed and where a start is allowed
// (docs/migration/noko-step-union.md sections 5.1 and 7).

import "core:slice"
import crun "../containerrun"
import fpl "../flowplan"
import fr "../flowrun"
import sg "../stepgrant"

// Every check of the machine that must hold before a step of s.plan may start.
// Creates nothing. Sets the report on refusal. images is false for a stop: then
// only what a removal of leftovers needs is prepared.
@(private)
step_preflight :: proc(s: ^Session, out: ^Report, images: bool) -> bool {
	plan := s.plan
	if plan == nil {return true}
	// Secrets are read before anything durable exists, so a missing one leaves
	// no run behind.
	if images && !command_secrets(s, out) {return false}
	// A root resolves the engine also when only a callee has a container step:
	// the seal covers it. A child takes the root's only for a step of its own.
	root_needs := s.calls.frame == nil && .Container in tree_need(s)
	if (root_needs || plan.containers > 0) && !container_endpoint(s, out) {return false}
	if !container_preflight(s, out, images) {return false}
	if images && plan.records > 0 && !state_dir_ok(s, out) {return false}
	if images && plan.gits > 0 && !git_preflight(s, out) {return false}
	if images && !plugin_resolve(s, out) {return false}
	return true
}

// Appends the target value of every resolved plugin node of from to into.targets.
@(private)
add_own_targets :: proc(into: ^Session, out: ^Report, from: ^Session) -> bool {
	for target, i in from.plugin.targets {
		if target == nil {continue}
		view, known := fpl.plugin(&from.admitted.handle, fpl.Node_Index(i))
		if !known {
			report_error(out, "internal")
			return false
		}
		if into.targets.allocator.procedure == nil {
			list, err := make([dynamic][32]u8, into.a)
			if err != nil {
				report_error(out, "out_of_memory")
				return false
			}
			into.targets = list
		}
		if _, err := append(&into.targets, sg.target_value(view.id, target.digest)); err != nil {
			report_error(out, "out_of_memory")
			return false
		}
	}
	return true
}

// Fills s.targets, sorted: the target values of s.plan and, for a root, of all
// callees (appended before by calls_preflight or calls_targets). A child looks
// at its own plan only and refuses a value that is not in Call_Tree.targets.
@(private)
step_targets :: proc(s: ^Session, out: ^Report) -> bool {
	if !add_own_targets(s, out, s) {return false}
	n := sg.sort_targets(s.targets[:])
	if n < len(s.targets) {resize(&s.targets, n)}
	if frame := s.calls.frame; frame != nil {
		for value in s.targets {
			if !slice.contains(frame.tree.targets, value) {
				report_error(out, "corrupt_validate")
				return false
			}
		}
	}
	return true
}

// False only for a child with calls: its binding holds Call_Tree.digest.
@(private)
own_seal :: proc(s: ^Session) -> bool {
	return s.calls.frame == nil || s.plan.calls == 0
}

// The seal of the supplied grant with the resolved endpoint and targets. False
// when the value is not canonical.
@(private)
session_seal :: proc(s: ^Session, given: sg.Needs) -> ([32]u8, bool) {
	scratch: Grant_Scratch
	grant := request_grant(&s.req, given, s.container.endpoint, s.targets[:], &scratch)
	legacy, ok := sg.seal(&grant)
	if ok && s.is_native {return native_seal(s, legacy), true}
	return legacy, ok
}

// May a step of this kind start now? agent_ok is the coordinator's own check of
// the agent grant. No default, so a new kind does not compile until decided.
@(private)
step_authority :: proc(s: ^Session, kind: fr.Node_Kind, step: u32, agent_ok: bool) -> bool {
	if kind == .Plugin && s.media.selected {return media_dispatch_allowed(s, step)}
	if kind == .Plugin && s.is_native {return native_dispatch_allowed(s, step)}
	switch kind {
	case .Literal, .Pass, .Fail, .Sleep, .Data: return true
	case .Agent: return agent_ok
	case .Command: return .Command in s.authority
	case .Records: return .Records in s.authority
	case .Plugin: return .Plugin in s.authority
	case .Container: return .Container in s.authority
	case .Git:
		if .Git not_in s.authority {return false}
		view, known := git_view_of(s, step)
		return known && (view.op != .Push || .Git_Push in s.authority)
	case .Workflow: return s.calls.granted
	}
	return false
}

// Tree selection and exact grant admission precede all host work.
@(private)
admit_step_tree :: proc(s: ^Session, out: ^Report, typed: bool) -> (need, given: sg.Needs, ok: bool) {
	if !calls_open(s, out) {return {}, {}, false}
	need = tree_need(s)
	given = request_given(&s.req, typed)
	if verdict := sg.admit_run(need, given); verdict != .Granted {
		report_error(out, verdict_code(verdict))
		return {}, {}, false
	}
	return need, given, true
}

// The mixed service checks its shape and authority first, so the shared
// preflight only reads command and plugin resources for that route.
@(private)
seal_step_tree :: proc(s: ^Session, out: ^Report, given: sg.Needs) -> ([32]u8, bool) {
	// Every check of the machine for the root and all callees, before anything
	// durable exists.
	// Admission probes a container engine when anything in the tree starts a
	// container. The signals are armed first, so that a stop reaches the probes.
	if s.calls.frame == nil && .Container in tree_need(s) {
		if !arm_signals(s, out) {return {}, false}
		s.stops_probes = true
	}
	// The engine probes of the root and of every callee share one allowance.
	allowance := crun.Allowance{now = s.platform.raw_now, ctx = s.platform.ctx}
	s.probes = &allowance
	checked := step_preflight(s, out, true) && calls_preflight(s, out)
	s.probes = nil
	if !checked {
		return {}, false
	}
	// The grant is sealed here once, before the first directory, so no crash can
	// leave a partial one.
	if !step_targets(s, out) {
		return {}, false
	}
	sealed: [32]u8
	if own_seal(s) {
		value, ok := session_seal(s, given)
		if !ok {
			report_error(out, "internal_validate")
			return {}, false
		}
		sealed = value
		if s.calls.frame == nil && s.plan.calls > 0 {
			if !calls_seal(s, out, sealed) {return {}, false}
			s.calls.tree.endpoint = s.container.endpoint
			s.calls.tree.targets = s.targets[:]
		}
	}
	return sealed, true
}
