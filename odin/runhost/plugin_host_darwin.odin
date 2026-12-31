package runhost

// The plugin effect of the coordinator: the targets resolved before a run may
// launch, the stable request of one live step, its worker and the grant check of
// a reopen (docs/migration/noko-plugin-steps.md sections 8 and 9).

import "core:mem"
import "core:os"
import ds "../datastep"
import fpl "../flowplan"
import fr "../flowrun"
import pxl "../pluginexec/local"
import px "../pluginexec"
import pr "../pluginrun"
import sg "../stepgrant"

@(private)
Plugin_Session :: struct {
	home:    string, // owned by s.a
	policy:  ^Standalone_Plugin_Policy, // lifetime: the invocation, through worker join
	targets: [fr.MAX_NODES]^pxl.Step_Target, // owned by s.a; nil for other nodes
}

// Test seam of the worker's own resolve and launch. A nil member uses the plugin
// stores, or prepares the plugin's storage and runs the program confined.
@(private)
Plugin_Worker_Seam :: struct {
	ctx:     rawptr, // lifetime: the test that set it, past the worker's return
	resolve: proc(ctx: rawptr, env: pxl.Env, want: px.Step_Want, target: ^pxl.Step_Target, a: mem.Allocator) -> px.Step_Refusal,
	// The output is owned by a.
	launch:  proc(ctx: rawptr, request: pr.Request, a: mem.Allocator) -> (output: []u8, end: pr.End, status: pr.Status),
}

// Filled by the coordinator, then only read and written by one worker until the
// job is joined.
@(private)
Plugin_Slot :: struct {
	a:       mem.Allocator, // used by the worker; the session allocator is thread safe
	guard:   [1100]u8,
	guard_n: int,
	view:    fpl.Plugin_View, // lifetime: s.admitted.handle, released after the pool is destroyed
	// lifetime: s.plugin, released after the pool is destroyed
	target:  ^pxl.Step_Target,
	home:    string, // lifetime: s.plugin.home
	dir:     string, // borrows argv, which outlives the call
	limit:   int,
	policy:  ^Standalone_Plugin_Policy, // lifetime: the invocation, through worker join
	binding: [32]u8,
	mixed_launch: Maybe(Mixed_Launch_Plugin),
	seam:    Plugin_Worker_Seam, // zero in production
	out:     [fr.MAX_RESULT_BYTES]u8,
}

@(private)
plugin_release :: proc(s: ^Session) {
	for &target in s.plugin.targets {
		if target == nil {continue}
		pxl.destroy_step_target(target)
		free(target, s.a)
		target = nil
	}
	delete(s.plugin.home, s.a)
	s.plugin = {}
}

@(private)
plugin_refuse :: proc(out: ^Report, code, node, name: string) -> bool {
	report_error(out, code)
	out.command.set = true
	out.command.node_len = copy(out.command.node[:], node)
	out.command.name_len = copy(out.command.name[:], name)
	return false
}

// Resolves every plugin node in the store of HOME and of the project directory.
// Creates nothing. On refusal the report is set; the session owns what was
// resolved before it.
//
// A node is resolved once per session. A resume compares the grant with the
// values of exactly these targets, and the later preflight keeps them, so a
// store that changes between the two cannot replace what was approved. Each
// worker still resolves again and refuses a difference.
@(private)
plugin_resolve :: proc(s: ^Session, out: ^Report) -> bool {
	plan := s.plan
	if plan == nil || plan.plugins == 0 {return true}
	if !s.admitted.has {
		report_error(out, "internal")
		return false
	}
	if s.platform.resolve_plugin == standalone_plugin_callback {
		run := (^Launch_Run)(s.platform.ctx)
		policy := &run.standalone.plugin.policy
		if !standalone_plugin_request(&s.req, policy.target.project) || plan.calls != 0 ||
		   !standalone_plugin_shape(&s.admitted.handle) {
			report_error(out, "denied")
			return false
		}
		s.plugin.policy = policy
	}
	if s.plugin.home == "" {
		home, found := os.lookup_env_alloc("HOME", s.a)
		if !found || !root_spelling_ok(home) {
			delete(home, s.a)
			report_error(out, "plugin_store")
			return false
		}
		s.plugin.home = home
	}
	handle := &s.admitted.handle
	env := pxl.Env{home = s.plugin.home, cwd = s.req.plugin_dir}
	for i in 0 ..< plan.n_nodes {
		index := fpl.Node_Index(i)
		view, is_plugin := fpl.plugin(handle, index)
		if !is_plugin || s.plugin.targets[i] != nil {continue}
		if s.plugin.policy != nil && !standalone_plugin_view(s.plugin.policy, view) {
			report_error(out, "denied")
			return false
		}
		target, err := new(pxl.Step_Target, s.a)
		if err != nil {
			report_error(out, "out_of_memory")
			return false
		}
		want := px.Step_Want{view.id, view.version, view.integrity}
		resolve := s.platform.resolve_plugin
		refusal := resolve(s.platform.ctx, env, want, target, s.a) if resolve != nil else pxl.resolve_step(env, want, target, s.a)
		if refusal != .None {
			free(target, s.a)
			node, _ := fpl.node(handle, index)
			return plugin_refuse(out, px.step_refusal_code(refusal), node.id, view.id)
		}
		s.plugin.targets[i] = target
		if frame := s.calls.frame; frame != nil {
			if frozen, pinned := frame.tree.mixed_launch_plugin.?; pinned {
				identity, ready := launch_mixed_plugin_identity(target)
				if !ready || identity != frozen {
					node, _ := fpl.node(handle, index)
					return plugin_refuse(out, "denied", node.id, view.id)
				}
			}
		}
	}
	return true
}

// Fills the stable request of one dispatched plugin step.
@(private)
plugin_prepare :: proc(s: ^Session, slot_idx: int, ticket: fr.Ticket) -> bool {
	if !s.admitted.has {return false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(ticket.step))
	if !found {return false}
	view, is_plugin := fpl.plugin(handle, sv.node)
	if !is_plugin || int(sv.node) >= len(s.plugin.targets) {return false}
	target := s.plugin.targets[sv.node]
	if target == nil {return false}
	if policy := s.plugin.policy; policy != nil {
		if s.authority != {.Plugin} || !standalone_plugin_view(policy, view) ||
		   !standalone_plugin_equal(policy.target, target) || len(s.targets) != 1 ||
		   s.targets[0] != sg.target_value(view.id, target.digest) {
			return false
		}
		seal, ok := session_seal(s, {.Plugin})
		if !ok || seal != s.binding_fp || seal != policy.seal {return false}
	}
	slot := s.steps.plugins[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Plugin_Slot, s.a)
		if err != nil {return false}
		s.steps.plugins[slot_idx] = slot
	}
	mem.zero_explicit(slot, size_of(Plugin_Slot))
	slot.a = s.a
	guard := s.platform.plugin_guard
	exe := guard(s.platform.ctx, &slot.guard) if guard != nil else pr.self_path(&slot.guard)
	if exe == "" {return false}
	slot.guard_n = len(exe)
	slot.view = view
	slot.target = target
	slot.home = s.plugin.home
	slot.dir = s.req.plugin_dir
	slot.limit = fr.result_limit(.Plugin, ticket.wave)
	slot.policy = s.plugin.policy
	slot.binding = s.binding_fp
	if frame := s.calls.frame; frame != nil {
		slot.mixed_launch = frame.tree.mixed_launch_plugin
	}
	return true
}

@(private)
digest_of_hex :: proc "contextless" (text: string) -> (out: [32]u8, ok: bool) {
	if len(text) != 64 {return {}, false}
	for i in 0 ..< 32 {
		high := hex_nibble(text[2 * i]) or_return
		low := hex_nibble(text[2 * i + 1]) or_return
		out[i] = high << 4 | low
	}
	return out, true
}

// The name of the sealed target goes into the evidence, not the plan's id.
@(private)
plugin_fail :: proc(job: ^fr.Job, p: ^Plugin_Slot, reason: Plugin_Reason, code: i32 = 0) {
	evidence: [FAILURE_BYTES]u8
	n := plugin_failure_text(evidence[:], p.target.facts.plugin, p.target.facts.action, reason, code)
	fr.job_command_done(job, evidence[:n], true)
}

// Runs on the job's worker thread.
@(private)
plugin_work :: proc(ctx: rawptr, job: ^fr.Job) {
	p := (^Plugin_Slot)(ctx)
	// A JSON form is never longer than its text; a text form is a JSON string.
	room := min(6 * len(job.eff.input) + 2, pr.MAX_INPUT)
	input, input_err := make([]u8, room, p.a)
	if input_err != nil {
		fr.job_command_lost(job, true)
		return
	}
	defer {
		mem.zero_explicit(raw_data(input), len(input))
		delete(input, p.a)
	}
	input_n, input_reason := ds.normalize(job.eff.input, p.view.input_as, input, p.a, {job, fr.job_cancelled})
	#partial switch input_reason {
	case .None:
	case .Out_Of_Memory:
		fr.job_command_lost(job, true)
		return
	case .Cancelled:
		fr.job_command_stopped(job)
		return
	case:
		plugin_fail(job, p, .Input)
		return
	}

	// Resolve again: a changed plugin never runs.
	fresh: pxl.Step_Target
	want := px.Step_Want{p.view.id, p.view.version, p.view.integrity}
	env_of := pxl.Env{home = p.home, cwd = p.dir}
	refusal: px.Step_Refusal
	if p.seam.resolve != nil {
		refusal = p.seam.resolve(p.seam.ctx, env_of, want, &fresh, p.a)
	} else {
		refusal = pxl.resolve_step(env_of, want, &fresh, p.a)
	}
	defer pxl.destroy_step_target(&fresh)
	if refusal == .Memory {
		fr.job_command_lost(job, true)
		return
	}
	if refusal != .None {
		plugin_fail(job, p, .Changed)
		return
	}
	if frozen, pinned := p.mixed_launch.?; pinned {
		identity, ready := launch_mixed_plugin_identity(&fresh)
		if !ready || identity != frozen {
			plugin_fail(job, p, .Changed)
			return
		}
	}
	if fresh.digest != p.target.digest {
		plugin_fail(job, p, .Changed)
		return
	}
	if policy := p.policy; policy != nil {
		unique: pxl.Step_Target
		defer pxl.destroy_step_target(&unique)
		fresh_refusal := standalone_plugin_fresh(policy.target, env_of, &unique, p.a)
		if fresh_refusal == .Memory {
			fr.job_command_lost(job, true)
			return
		}
		if fresh_refusal != .None || !standalone_plugin_equal(policy.target, &fresh) ||
		   !standalone_plugin_worker_grant(p.dir, p.view.id, fresh.digest, p.binding, policy.seal) {
			plugin_fail(job, p, .Changed)
			return
		}
		if fr.job_cancelled(job) {
			fr.job_command_stopped(job)
			return
		}
	}
	program_digest, digest_ok := digest_of_hex(fresh.facts.executable_digest)
	if !digest_ok {
		plugin_fail(job, p, .Changed)
		return
	}
	guard := string(p.guard[:p.guard_n])
	// Nothing of noko's own environment is passed on.
	env := [7]pr.Env_Entry {
		{"PATH", "/usr/bin:/bin"},
		{"LC_ALL", "C"},
		{"NOKO_BIN_PATH", guard},
		{"NOKO_PLUGIN_ROOT", fresh.facts.root},
		{"NOKO_PLUGIN_CONFIG_DIR", fresh.config},
		{"NOKO_PLUGIN_STATE_DIR", fresh.state},
		{"NOKO_PLUGIN_ID", fresh.facts.plugin},
	}
	writes := [2]string{fresh.config, fresh.state}
	request := pr.Request {
		home        = p.home,
		program     = fresh.program,
		digest      = program_digest,
		args        = fresh.facts.args,
		working_dir = fresh.facts.root,
		writes      = writes[:],
		env         = env[:],
		input       = input[:input_n],
		timeout_ms  = px.step_timeout_ms(p.view.timeout_ms, fresh.facts.timeout_seconds),
	}
	output: []u8
	end: pr.End
	status: pr.Status
	if p.seam.launch != nil {
		output, end, status = p.seam.launch(p.seam.ctx, request, p.a)
	} else if !pxl.prepare_step_storage(&fresh) {
		status = .Refused
	} else {
		output, end, status = pr.run(guard, request, fr.job_cancelled, job, p.a)
	}
	defer {
		mem.zero_explicit(raw_data(output), len(output))
		delete(output, p.a)
	}
	switch status {
	case .Lost:
		fr.job_command_lost(job, false)
	case .Not_Started:
		fr.job_command_lost(job, true)
	case .Cancelled:
		fr.job_command_stopped(job)
	case .Refused:
		plugin_fail(job, p, .Refused)
	case .Ended:
		plugin_finish(job, p, end, output)
	}
}

// The result of a program that ran and was reaped.
@(private)
plugin_finish :: proc(job: ^fr.Job, p: ^Plugin_Slot, end: pr.End, output: []u8) {
	#partial switch end.kind {
	case .Exited:
		if end.code != 0 {
			plugin_fail(job, p, .Exit, end.code)
			return
		}
		n, reason := ds.normalize(string(output), .Json, p.out[:p.limit], p.a, {job, fr.job_cancelled})
		#partial switch reason {
		case .None: fr.job_command_done(job, p.out[:n], false)
		// The program ran, so this is not a proven no-start.
		case .Out_Of_Memory: fr.job_command_lost(job, false)
		case .Cancelled: fr.job_command_stopped(job)
		case .Limit: plugin_fail(job, p, .Result_Limit)
		case: plugin_fail(job, p, .Result)
		}
	case .Signalled: plugin_fail(job, p, .Signal, end.code)
	case .Timed_Out: plugin_fail(job, p, .Timeout)
	case .Output_Limit: plugin_fail(job, p, .Output_Limit)
	case: fr.job_command_lost(job, false)
	}
}
