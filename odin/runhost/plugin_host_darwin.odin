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

@(private)
Plugin_Session :: struct {
	granted: bool, // the matching --plugins grant of this process
	home:    string, // owned by s.a
	targets: [fr.MAX_NODES]^pxl.Step_Target, // owned by s.a; nil for other nodes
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
@(private)
plugin_resolve :: proc(s: ^Session, out: ^Report) -> bool {
	plan := s.plan
	if plan == nil || plan.plugins == 0 {return true}
	if !s.admitted.has {
		report_error(out, "internal")
		return false
	}
	home, found := os.lookup_env_alloc("HOME", s.a)
	if !found || !root_spelling_ok(home) {
		delete(home, s.a)
		report_error(out, "plugin_store")
		return false
	}
	delete(s.plugin.home, s.a)
	s.plugin.home = home
	handle := &s.admitted.handle
	env := pxl.Env{home = s.plugin.home, cwd = s.req.plugin_dir}
	for i in 0 ..< plan.n_nodes {
		index := fpl.Node_Index(i)
		view, is_plugin := fpl.plugin(handle, index)
		if !is_plugin {continue}
		target, err := new(pxl.Step_Target, s.a)
		if err != nil {
			report_error(out, "out_of_memory")
			return false
		}
		want := px.Step_Want{view.id, view.version, view.integrity}
		if refusal := pxl.resolve_step(env, want, target, s.a); refusal != .None {
			free(target, s.a)
			node, _ := fpl.node(handle, index)
			return plugin_refuse(out, px.step_refusal_code(refusal), node.id, view.id)
		}
		if old := s.plugin.targets[i]; old != nil {
			pxl.destroy_step_target(old)
			free(old, s.a)
		}
		s.plugin.targets[i] = target
	}
	return true
}

// Seals the targets of every plugin node, in node order.
@(private)
plugin_grant_fingerprint :: proc(s: ^Session, base: [32]u8) -> [32]u8 {
	digests: [fr.MAX_NODES][32]u8
	n := 0
	for target in s.plugin.targets {
		if target == nil {continue}
		digests[n] = target.digest
		n += 1
	}
	return plugin_fingerprint(base, s.req.plugin_dir, digests[:n])
}

// The grant of a reopen for a plan with command or plugin steps. Each selector
// must be present exactly when its steps are. reported is true when resolving
// already set the report.
@(private)
launch_grant_matches :: proc(s: ^Session, out: ^Report, sealed: [32]u8) -> (matches, reported: bool) {
	req := s.req
	plan := s.plan
	if req.commands != (plan.commands > 0) || req.plugins != (plan.plugins > 0) {return false, false}
	if len(req.allow_model) != 0 || req.profile_mode || (req.has_grant && !fr.grant_valid(&req.grant)) ||
	   (plan.agents > 0 && !req.has_grant) {
		return false, false
	}
	base: [32]u8
	if req.commands {
		base = command_fingerprint(req.command_dir, req.has_grant, req.grant)
	} else {
		base = grant_fingerprint(req.has_grant, req.grant)
	}
	if req.plugins {
		if !plugin_resolve(s, out) {return false, true}
		base = plugin_grant_fingerprint(s, base)
	}
	return base == sealed, false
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
	slot := s.steps.plugins[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Plugin_Slot, s.a)
		if err != nil {return false}
		s.steps.plugins[slot_idx] = slot
	}
	mem.zero_explicit(slot, size_of(Plugin_Slot))
	slot.a = s.a
	exe := pr.self_path(&slot.guard)
	if exe == "" {return false}
	slot.guard_n = len(exe)
	slot.view = view
	slot.target = target
	slot.home = s.plugin.home
	slot.dir = s.req.plugin_dir
	slot.limit = fr.result_limit(.Plugin, ticket.wave)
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
	refusal := pxl.resolve_step({home = p.home, cwd = p.dir}, want, &fresh, p.a)
	defer pxl.destroy_step_target(&fresh)
	if refusal == .Memory {
		fr.job_command_lost(job, true)
		return
	}
	if refusal != .None {
		plugin_fail(job, p, .Changed)
		return
	}
	if fresh.digest != p.target.digest {
		plugin_fail(job, p, .Changed)
		return
	}
	program_digest, digest_ok := digest_of_hex(fresh.facts.executable_digest)
	if !digest_ok {
		plugin_fail(job, p, .Changed)
		return
	}
	if !pxl.prepare_step_storage(&fresh) {
		plugin_fail(job, p, .Refused)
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
	output, end, status := pr.run(guard, request, fr.job_cancelled, job, p.a)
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
