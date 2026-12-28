#+build darwin
package runhost

import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import fr "../flowrun"
import lg "../launchgate"
import ms "../modelswitch"
import sg "../stepgrant"

// Kept at a stable address by the launch server. Request strings borrow
// immutable argv. The separate commitments also detect drift in borrowed views.
Catalog_Launch_Intent :: struct {
	req: Request,
	device, inode: u64,
	revision, instance: [32]u8,
	request_fp, grant_fp: [32]u8,
	max_issues, effective: u32,
	admitted: bool,
}

Catalog_Launch_Observe :: #type proc(ctx: rawptr) -> lg.Catalog_Facts

catalog_launch_request_valid :: proc(req: Request) -> bool {
	return req.native == {} && req.op == .Run && req.has_snapshot && req.file == "" && req.allow_model == "" &&
		!req.commands && !req.state && !req.plugins && !req.containers && !req.git.on && !req.workflows &&
		req.workflow_dir == "" && !req.durable_window && req.progress == {} &&
		req.prompt == {} && !req.pause_uncertain &&
		(!req.has_grant || (req.grant.route == .Claude_Code && !req.grant.effort_medium &&
		 !req.grant.child_per_dispatch && req.grant.standalone == {})) && validate_request(req)
}

@(private)
catalog_launch_hash_number :: proc(hash: ^sha2.Context_256, n: u64) {
	buf: [8]u8
	put_le(buf[:], n)
	sha2.update(hash, buf[:])
}

@(private)
catalog_launch_hash_text :: proc(hash: ^sha2.Context_256, text: string) {
	catalog_launch_hash_number(hash, u64(len(text)))
	sha2.update(hash, transmute([]u8)text)
}

@(private)
catalog_launch_request_hash :: proc(req: ^Request) -> (out: [32]u8) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, req.snapshot.authority[:])
	catalog_launch_hash_text(&hash, req.snapshot.id)
	catalog_launch_hash_number(&hash, u64(req.snapshot.sequence))
	catalog_launch_hash_text(&hash, req.root)
	catalog_launch_hash_number(&hash, req.run_id)
	catalog_launch_hash_number(&hash, u64(req.max_steps))
	catalog_launch_hash_number(&hash, req.deadline_ms)
	inputs := input_view(&req.inputs)
	catalog_launch_hash_number(&hash, u64(len(inputs.bindings)))
	for b in inputs.bindings {
		catalog_launch_hash_text(&hash, b.name)
		catalog_launch_hash_text(&hash, b.value)
	}
	catalog_launch_hash_number(&hash, u64(len(inputs.dependencies)))
	for id in inputs.dependencies { catalog_launch_hash_text(&hash, id) }
	sha2.final(&hash, out[:])
	return
}

// Checks the machine and runstore read-only, before opening the catalog.
catalog_launch_prepare :: proc(intent: ^Catalog_Launch_Intent, req: Request) -> bool {
	if !catalog_launch_request_valid(req) || !catalog_grant_preflight(req) { return false }
	commit, ok := launch_grant_commit(req)
	if !ok { return false }
	fd, device, inode, walked := walk_root(req.root)
	if walked != .None { return false }
	unused := launch_ids_absent(fd, req.run_id)
	closed := posix.close(posix.FD(fd)) == .OK
	if !unused || !closed { return false }
	intent^ = {req = req, device = device, inode = inode, grant_fp = commit}
	intent.request_fp = catalog_launch_request_hash(&intent.req)
	return true
}

catalog_launch_unchanged :: proc(intent: ^Catalog_Launch_Intent) -> bool {
	if !catalog_launch_request_valid(intent.req) || catalog_launch_request_hash(&intent.req) != intent.request_fp { return false }
	commit, ok := launch_grant_commit(intent.req)
	return ok && commit == intent.grant_fp &&
		intent.effective == min(intent.req.max_steps, intent.max_issues)
}

// Rewalk the pinned runstore path without symlinks.
catalog_launch_store_bound :: proc(intent: ^Catalog_Launch_Intent) -> bool {
	fd, device, inode, walked := walk_root(intent.req.root)
	if walked != .None { return false }
	closed := posix.close(posix.FD(fd)) == .OK
	return closed && device == intent.device && inode == intent.inode
}

// The caller owns the preview bytes through admission. Only digest values
// and limits survive the read-only preparation.
catalog_launch_admit :: proc(intent: ^Catalog_Launch_Intent, sel: Catalog_Selected, a: mem.Allocator) -> bool {
	req := &intent.req
	if intent.admitted || !catalog_launch_unchanged(intent) || !catalog_coordinates_match(sel.coord, req.snapshot) ||
	   !catalog_source_bounded(sel.source) { return false }
	supplied := req.has_grant || req.profile_mode
	ad, code := admit_source_inputs(sel.source, input_view(&req.inputs), supplied, a)
	if code != "" { return false }
	defer admitted_release(&ad)
	if !catalog_admission_matches(&ad, sel.coord.id, sel.source, sel.revision, sel.instance) { return false }
	plan := admitted_plan(&ad)
	apply_access_rule(plan, ACCESS_CREATE_RULE)
	if fr.plan_versioned(plan) && !versioned_request_ok(req^, false) { return false }
	if sg.admit_run(plan_needs(plan), request_given(req, false)) != .Granted { return false }
	if req.has_grant && fr.grant_access_check(plan, &req.grant).refused { return false }
	if req.profile_mode {
		pgrants: [ms.MAX_PROFILES]Profile_Grant
		grants: [ms.MAX_PROFILES]fr.Grant
		if !profile_preflight(req^, &pgrants, &grants) { return false }
		for i in 0 ..< req.profile_count {
			if fr.grant_access_check(plan, &grants[i]).refused { return false }
		}
	}
	intent.revision, intent.instance = ad.revision, ad.instance
	intent.max_issues = ad.max_issues
	intent.effective = min(req.max_steps, ad.max_issues)
	intent.admitted = true
	return true
}

@(private)
catalog_launch_before_create :: proc(ctx: rawptr, device, inode: u64) -> bool {
	run := (^Launch_Run)(ctx)
	if run == nil { return false }
	intent := run.catalog
	facts := run.observe(run.observe_ctx)
	facts.request = facts.request && catalog_launch_unchanged(intent)
	matches_store := device == intent.device && inode == intent.inode && catalog_launch_store_bound(intent)
	// execute holds the runstore owner and has just observed both absences.
	base := lg.Facts{intent = matches_store, owner = true, unused = true, live = !launch_signalled(ctx)}
	return lg.lg_catalog_commit(run.gate, base, facts)
}

// Count acknowledged dispatches and the staged agent result, which the
// ordinary coordinator observes only after the physical worker join.
when RUNHOST_DRIVER {
	@(private)
	catalog_launch_driver_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
		run := (^Launch_Run)(ctx)
		if point == .After_Dispatch { run.dispatches += 1 }
		if point == .After_Result_Sync { run.joined_results += 1 }
		driver_barrier(ctx, point)
	}
}

catalog_launch_execute :: proc(
	intent: ^Catalog_Launch_Intent, host: ^Catalog_Host, gate: ^lg.Gate,
	live: Launch_Live_Proc, live_ctx: rawptr, observe: Catalog_Launch_Observe, observe_ctx: rawptr, a: mem.Allocator,
) -> Launch_Report {
	if intent == nil || !intent.admitted || gate == nil || observe == nil || !catalog_host_complete(host) { return {} }
	run := Launch_Run{catalog = intent, gate = gate, live = live, live_ctx = live_ctx, observe = observe, observe_ctx = observe_ctx, a = a}
	if gate.phase != .Published || gate.rights != 1 || !gate.borrow || !gate.authenticated ||
	   !gate.admitted || gate.stop || gate.claimed || launch_signalled(&run) ||
	   !catalog_launch_unchanged(intent) { return {} }
	platform := launch_platform(&run)
	platform.snapshot = nil
	platform.before_create = catalog_launch_before_create
	when RUNHOST_DRIVER { platform.barrier = catalog_launch_driver_barrier }
	out: Report
	code := execute_catalog(intent.req, host, platform, a, &out)
	report := launch_confirm(intent.req, gate, &out, code, intent)
	when RUNHOST_DRIVER {
		report.dispatches, report.joined_results = run.dispatches, run.joined_results
	}
	return report
}
