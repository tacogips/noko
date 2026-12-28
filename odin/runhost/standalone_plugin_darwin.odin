#+build darwin
package runhost

import fpl "../flowplan"
import fr "../flowrun"
import px "../pluginexec"
import pxl "../pluginexec/local"
import sg "../stepgrant"
import "core:mem"
import "core:strings"
import "core:sys/posix"

// One read-only resolution, owned by the invocation. Pass an empty target and release it once.
Standalone_Plugin_Target :: struct {
	target: pxl.Step_Target,
	home_buf: [1024]u8,
	home_n: int,
	project, id: string, // lifetime: caller argv, through execute and worker join
}

Standalone_Plugin_Selection :: struct {
	version, integrity, executable: string, // lifetime: the target
	base_timeout_ms: u64,
	seatbelt_compatible: bool,
}

standalone_plugin_resolve :: proc(
	project, id: string, target: ^Standalone_Plugin_Target, a: mem.Allocator,
) -> px.Step_Refusal {
	if !root_spelling_ok(project) || !px.step_id_ok(id) || strings.index_byte(id, '/') < 0 {
		return .Arguments
	}
	home := string(posix.getenv("HOME"))
	if !root_spelling_ok(home) {return .Store}
	refusal := pxl.resolve_step({home = home, cwd = project}, {id = id}, &target.target, a)
	if refusal != .None {return refusal}
	target.home_n = copy(target.home_buf[:], home)
	target.project, target.id = project, id
	return .None
}

standalone_plugin_destroy :: proc(target: ^Standalone_Plugin_Target) {
	pxl.destroy_step_target(&target.target)
	target^ = {}
}

standalone_plugin_selection :: proc(target: ^Standalone_Plugin_Target) -> Standalone_Plugin_Selection {
	facts := &target.target.facts
	return {
		facts.version, facts.manifest_digest, facts.executable,
		px.step_timeout_ms(0, facts.timeout_seconds),
		target.target.arena != nil && (target.target.trust.backend == .Auto || target.target.trust.backend == .Seatbelt),
	}
}

@(private)
Standalone_Plugin_Policy :: struct {
	target: ^Standalone_Plugin_Target, // lifetime: caller through worker join
	timeout: u32,
	seal: [32]u8,
}

@(private)
Standalone_Plugin_Run :: struct {
	policy: Standalone_Plugin_Policy,
	admitted: proc(ctx: rawptr),
	claimed: proc(ctx: rawptr),
	ctx: rawptr, // lifetime: invocation
	resolved, spent, no_memory: bool,
}

@(private)
standalone_plugin_request :: proc(req: ^Request, project: string) -> bool {
	return req.op == .Run && step_modes_ok(req^) && request_given(req, false) == {.Plugin} &&
	       req.plugin_dir == project && !req.workflows && req.workflow_dir == "" && req.max_steps == 2
}

@(private)
standalone_plugin_seal :: proc(req: ^Request, id: string, digest: [32]u8) -> ([32]u8, bool) {
	values := [1][32]u8{sg.target_value(id, digest)}
	scratch: Grant_Scratch
	grant := request_grant(req, {.Plugin}, "", values[:], &scratch)
	return sg.seal(&grant)
}

// Recompute the single-target grant from the directory captured at dispatch.
@(private)
standalone_plugin_worker_grant :: proc(
	dir, id: string, digest, binding, expected: [32]u8,
) -> bool {
	req := Request{plugins = true, plugin_dir = dir}
	seal, ok := standalone_plugin_seal(&req, id, digest)
	return ok && seal == binding && seal == expected
}

@(private)
standalone_plugin_want :: proc(target: ^Standalone_Plugin_Target) -> px.Step_Want {
	return {target.id, target.target.facts.version, target.target.facts.manifest_digest}
}

@(private)
standalone_plugin_env :: proc(target: ^Standalone_Plugin_Target) -> pxl.Env {
	return {home = string(target.home_buf[:target.home_n]), cwd = target.project}
}

@(private)
standalone_plugin_equal :: proc(target: ^Standalone_Plugin_Target, fresh: ^pxl.Step_Target) -> bool {
	return fresh.arena != nil && fresh.digest == target.target.digest && fresh.trust == target.target.trust
}

// Every fresh lookup uses the original ID, so a new match cannot hide behind
// the version or integrity filters in the generated plan.
@(private)
standalone_plugin_fresh :: proc(
	target: ^Standalone_Plugin_Target, env: pxl.Env, fresh: ^pxl.Step_Target, a: mem.Allocator,
) -> px.Step_Refusal {
	expected := standalone_plugin_env(target)
	if env.home != expected.home || env.cwd != expected.cwd {return .Changed}
	refusal := pxl.resolve_step(env, {id = target.id}, fresh, a)
	if refusal == .None && !standalone_plugin_equal(target, fresh) {
		pxl.destroy_step_target(fresh)
		return .Changed
	}
	return refusal
}

@(private)
standalone_plugin_callback :: proc(
	ctx: rawptr, env: pxl.Env, want: px.Step_Want, target: ^pxl.Step_Target, a: mem.Allocator,
) -> px.Step_Refusal {
	run := (^Launch_Run)(ctx)
	own := run.standalone.plugin
	pinned := own.policy.target
	if own.resolved || want != standalone_plugin_want(pinned) {return .Changed}
	refusal := standalone_plugin_fresh(pinned, env, target, a)
	own.resolved = refusal == .None
	return refusal
}

@(private)
standalone_plugin_shape :: proc(handle: ^fpl.Plan) -> bool {
	summary, ok := fpl.summary(handle)
	if !ok || summary.id != "noko-node-plugin" || summary.nodes != 2 || summary.steps != 2 ||
	   summary.edges != 1 || summary.plugins != 1 || summary.parameters != 0 || summary.dependencies != 0 {
		return false
	}
	edge, edge_ok := fpl.edge(handle, 0)
	if !edge_ok || edge.source != summary.entry || edge.source == edge.destination ||
	   edge.wave || edge.equals_size != 0 {
		return false
	}
	entry, entry_ok := fpl.step(handle, edge.source)
	sink, sink_ok := fpl.step(handle, edge.destination)
	if !entry_ok || !sink_ok || entry.id != "input" || sink.id != "node" ||
	   entry.role != .Ordinary || sink.role != .Ordinary || entry.route != .Local ||
	   sink.route != .Finish || sink.projection != .Incoming || entry.projection != .Incoming ||
	   sink.value_size != 0 || sink.advisory_size != 0 || entry.value_size != 0 || entry.advisory_size != 0 {
		return false
	}
	input, input_ok := fpl.node(handle, entry.node)
	node, node_ok := fpl.node(handle, sink.node)
	return input_ok && node_ok && input.id == "input" && input.kind == .Literal &&
	       input.literal_size > 0 && input.literal_size <= 4096 && node.id == "node" && node.kind == .Plugin
}

@(private)
standalone_plugin_view :: proc(policy: ^Standalone_Plugin_Policy, view: fpl.Plugin_View) -> bool {
	want := standalone_plugin_want(policy.target)
	return view.id == want.id && view.version == want.version && view.integrity == want.integrity &&
	       !view.repeatable && view.input_as == .Json && view.timeout_ms == policy.timeout
}

// Called under the live owner. Even a refused decision spends permission.
@(private)
standalone_plugin_spend :: proc(spent: ^bool) -> bool {
	if spent^ {return false}
	spent^ = true
	return true
}

@(private)
standalone_plugin_receipt :: proc(decoded: bool, seen, expected: [32]u8, ambiguous: bool) -> bool {
	return decoded && seen == expected && !ambiguous
}

@(private)
standalone_plugin_before_create :: proc(ctx: rawptr, device, inode: u64) -> bool {
	run := (^Launch_Run)(ctx)
	own := run.standalone.plugin
	if !standalone_plugin_spend(&own.spent) {return false}
	intent := run.intent
	target := own.policy.target
	if !own.resolved || device != intent.device || inode != intent.inode ||
	   !standalone_plugin_request(&intent.req, target.project) || fr.native_signalled() ||
	   !launch_file_unchanged(run) {
		return false
	}
	if own.admitted != nil {own.admitted(own.ctx)}
	fd, current_device, current_inode, reason := walk_root(intent.req.root)
	if reason != .None {return false}
	if !release_slot({}, &fd) || current_device != device || current_inode != inode {return false}
	fresh: pxl.Step_Target
	defer pxl.destroy_step_target(&fresh)
	env := pxl.Env{home = string(posix.getenv("HOME")), cwd = intent.req.plugin_dir}
	refusal := standalone_plugin_fresh(target, env, &fresh, run.a)
	own.no_memory = refusal == .Memory
	if refusal != .None {return false}
	seal, ok := standalone_plugin_seal(&intent.req, target.id, fresh.digest)
	return ok && seal == own.policy.seal && !fr.native_signalled() && launch_file_unchanged(run)
}

standalone_plugin_execute :: proc(
	intent: ^Launch_Intent, target: ^Standalone_Plugin_Target, timeout: u32,
	admitted: proc(ctx: rawptr), a: mem.Allocator, hooks: Standalone_Hooks,
) -> Standalone_Report {
	if intent == nil || target == nil || target.target.arena == nil || intent.agents != 0 ||
	   intent.legacy || intent.effective != 2 || !standalone_plugin_request(&intent.req, target.project) ||
	   timeout == 0 || u64(timeout) > px.step_timeout_ms(0, target.target.facts.timeout_seconds) {
		return {}
	}
	seal, ok := standalone_plugin_seal(&intent.req, target.id, target.target.digest)
	if !ok {return {}}
	plugin := Standalone_Plugin_Run{policy = {target, timeout, seal}, admitted = admitted, claimed = hooks.claimed, ctx = hooks.ctx}
	own := Standalone_Run{plugin = &plugin}
	run := Launch_Run{intent = intent, a = a, standalone = &own}
	platform := standalone_platform(&run)
	platform.before_create = standalone_plugin_before_create
	platform.resolve_plugin = standalone_plugin_callback
	report := standalone_report(&run, platform, hooks)
	report.out_of_memory = report.out_of_memory || plugin.no_memory
	return report
}
