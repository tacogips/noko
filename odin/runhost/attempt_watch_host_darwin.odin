package runhost

import fp "../flowplan"
import local "../flowplan/local"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:mem"

@(private)
Watch_Runtime :: struct {
	input: Watch_Input,
	folds: [2]Watch_Fold,
	current, provisional: ^Watch_Fold,
	window: ^Window_Journal,
	suffix: Watch_Suffix,
	live: [fr.MAX_CONCURRENCY]Watch_Live,
	assembly: [fr.MAX_JOINED_BYTES]u8,
}

@(private)
watch_allocate :: proc(s: ^Session) -> bool {
	if s.watch != nil {return false}
	w, err := new(Watch_Runtime, s.a)
	if err != nil || w == nil {return false}
	s.watch = w
	w.current, w.provisional = &w.folds[0], &w.folds[1]
	return true
}

@(private)
watch_release :: proc(s: ^Session) {
	if s.watch == nil {return}
	// Pool callbacks borrow fixed addresses in Watch_Runtime through join.
	window_drive_close_pool(s)
	mem.zero_explicit(s.watch, size_of(Watch_Runtime))
	free(s.watch, s.a)
	s.watch = nil
}

@(private)
watch_route :: proc(route: fr.Grant_Route) -> (st.Watch_Route, u32, bool) {
	#partial switch route {
	case .Claude_Code: return .Claude, u32(route) + 1, true
	case .Codex: return .Codex, u32(route) + 1, true
	case: return {}, 0, false
	}
}

@(private)
watch_plan_ok :: proc(plan: ^fr.Plan) -> bool {
	return plan != nil && plan.agents != 0 && plan_needs(plan) == {.Agent} &&
	       plan.calls == 0 && !fr.plan_versioned(plan) && !plan_has_question(plan)
}

@(private)
watch_plan_grant :: proc(plan: ^fr.Plan, grant: fr.Grant, trusted: bool) -> (st.Digest, bool) {
	g := grant
	if !watch_plan_ok(plan) || !fr.grant_valid(&g) || fr.grant_access_check(plan, &g).refused ||
	   !dir_owned_ok(g.home, true) || !dir_owned_ok(g.working_dir, g.route == .Codex) {
		return {}, false
	}
	if g.route == .Codex && (!has_dir_prefix(g.home, g.working_dir) || !codex_workdir_ok(g.working_dir)) {
		return {}, false
	}
	seed := watch_grant_commitment(g, trusted, u8(ACCESS_CREATE_RULE))
	executable, readable := hash_executable(g.executable)
	if !readable {return {}, false}
	// The ordered access levels are derivable from the pinned plan, and must
	// also bind the grant independently of the underlying legacy fingerprint.
	buf: [64 + fr.MAX_STEPS]u8
	copy(buf[:32], seed[:])
	copy(buf[32:64], executable[:])
	for i in 0 ..< plan.n_steps {
		buf[64+i] = u8(effect_access(ACCESS_CREATE_RULE, plan, u32(i)))
	}
	return sha256(buf[:64 + plan.n_steps]), true
}

@(private)
watch_grant_matches :: proc(s: ^Session) -> bool {
	if !s.has_grant {return false}
	route, _, valid := watch_route(s.grant.route)
	if !valid || route != s.watch.input.manifest.route || s.grant.standalone != {} ||
	   (route == .Claude && (s.grant.child_per_dispatch || s.req.watch_grant || s.req.watch_trusted)) ||
	   (route == .Codex && (!s.req.watch_grant || !watch_codex_grant_valid(s.grant, s.req.watch_trusted))) {
		return false
	}
	digest, ok := watch_plan_grant(s.binding.plan, s.grant, s.req.watch_trusted)
	return ok && digest == s.watch.input.manifest.grant
}

@(private)
watch_window_commitment :: proc(pin: ^Window_Pin) -> st.Digest {
	if pin == nil {return {}}
	return window_policy_digest(pin, {}, {}, pin.max_issues, 0, 0, 0, ACCESS_CREATE_RULE)
}

@(private)
watch_set_binding :: proc(s: ^Session, boot: [16]u8, binding: [BINDING_BYTES]u8, anchor: st.Digest, plan: ^fr.Plan) {
	w := s.watch
	h := w.input.header
	mode := st.Image_Mode.Window if h.watch == .Window else st.Image_Mode.Normal
	route := fr.Grant_Route.Codex if w.input.manifest.route == .Codex else fr.Grant_Route.Claude_Code
	s.header, s.identity, s.boot, s.binding_bytes = h, h.identity, boot, binding
	s.result_ctx = {host_fd = s.host_fd, device = s.device, identity = h.identity}
	s.binding = {plan = plan, identity = h.identity, mode = mode}
	s.rule = ACCESS_CREATE_RULE
	s.has_grant, s.grant = s.req.has_grant, s.req.grant
	w.current.reader = {dir = s.host_fd, device = s.device, previous = anchor}
	w.current.plan, w.current.policy, w.current.route = plan, w.input.policy, u32(route) + 1
	w.current.budget = {limit = h.limit, replacement_cap = w.input.policy.max_replacements}
}

@(private)
watch_report :: proc(s: ^Session) {
	fill_view(s, s.out)
	if s.out.kind == .View_Report {
		totals := watch_fold_totals(s.watch.current)
		if totals.overflow {set_store_error(s.out, .Limit, .Validate); return}
		s.watch_totals, s.watch_read = totals, true
		s.out.view.watch_on = true
		s.out.view.watch_nudges, s.out.view.watch_restarts = s.watch.current.budget.nudges, s.watch.current.budget.replacements
		s.out.view.watch_usage = monitor_usage_project(totals)
	}
}

@(private)
watch_create :: proc(s: ^Session) {
	out := s.out
	req := s.req
	if s.typed != nil || s.guard != nil || s.calls.frame != nil || s.effective_values != nil {
		report_error(out, "denied")
		return
	}
	var_pin: Window_Pin
	defer window_pin_release(&var_pin)
	view: fr.Window_View
	plan: ^fr.Plan
	compiler, instance: st.Digest
	limit: u32
	mode := rs.Watch_Mode.Normal
	if req.durable_window {
		var_code: fr.Code
		var_pin, var_code = window_admit_run_in_mode(s.source, req, s.a, watched = true)
		if var_code != .None {report_error(out, fr.code_text(var_code)); return}
		owned, ok := local.window_owner_view(&var_pin.owner)
		if !ok {report_error(out, "internal"); return}
		view, plan = owned, owned.plan
		s.window_plan = plan
		compiler, instance = var_pin.revision, var_pin.instance
		limit = window_effective_limit(req.max_steps, var_pin.max_issues)
		mode = .Window
	} else {
		admitted, code := admit_watched_source(s.source, s.a)
		if code != "" {report_error(out, code); return}
		s.admitted = admitted
		plan = admitted_plan(&s.admitted)
		s.plan = plan
		compiler, instance = admitted.revision, admitted.instance
		limit = launch_issue_limit(req.max_steps, admitted.max_issues, false, false)
	}
	if !watch_plan_ok(plan) {report_error(out, "unsupported"); return}
	apply_access_rule(plan, ACCESS_CREATE_RULE)
	grant, granted := watch_plan_grant(plan, req.grant, req.watch_trusted)
	policy, prompt, policy_ok := rp.watch_policy(req.watch, req.deadline_ms)
	route, _, route_ok := watch_route(req.grant.route)
	if !granted || !policy_ok || !route_ok {report_error(out, "denied"); return}
	if !watch_allocate(s) {report_error(out, "out_of_memory"); return}
	defer watch_release(s)
	j: Window_Journal
	defer window_journal_release(&j)
	defer s.watch.window = nil
	root, device, inode, reason := walk_root(req.root)
	if reason != .None {set_store_error(out, reason, .Acquire); return}
	s.root_fd, s.device, s.inode = root, device, inode
	if !arm_signals(s, out) {return}
	now, ok_now := now_of(s.platform)
	boot, ok_boot := boot_of(s.platform)
	if !ok_now || !ok_boot {report_error(out, "clock"); return}
	h := rs.Header{
		identity = {run_id = req.run_id, definition = sha256(s.source)}, limit = limit,
		start_ms = now, deadline_ms = req.deadline_ms, stall_ms = policy.stall_ms, monitored = true, watch = mode,
	}
	pin_hash := watch_window_commitment(&var_pin) if mode == .Window else st.Digest{}
	manifest := st.Watch_Manifest{
		mode = mode, route = route, strategy = st.Watch_Strategy(policy.strategy), run_id = req.run_id,
		start_ms = now, deadline_ms = h.deadline_ms, root_limit = h.limit, revision_limit = rs.MAX_REVISION,
		compiler = compiler, instance = instance, source = h.identity.definition, window_pin = pin_hash,
		grant = grant, policy = rc.policy_digest(policy), check_ms = policy.check_ms, stall_ms = policy.stall_ms,
		grace_ms = policy.grace_ms, final_limit = policy.final_limit, max_nudges = policy.max_nudges,
		max_replacements = policy.max_replacements, prompt = ref_of(transmute([]u8)prompt),
	}
	bytes, anchor, encoded := st.watch_manifest_encode(manifest)
	h.identity.policy = watch_binding_policy(h, boot, anchor)
	binding, sealed := build_watch_binding(h, boot, anchor)
	if !encoded || !sealed {report_error(out, "internal_validate"); return}
	s.identity = h.identity
	if !reserve_create(s, out, now) {return}
	s.watch.input.header, s.watch.input.manifest, s.watch.input.policy = h, manifest, policy
	copy(s.watch.input.text[:], prompt)
	watch_set_binding(s, boot, binding, anchor, plan)
	if mode == .Window {
		if !window_journal_init(&j, s, view, s.a) {report_error(out, "out_of_memory"); return}
		s.watch.window = &j
		watch_copy_step_limits(s, &var_pin.plan)
	} else if s.admitted.has {
		watch_copy_step_limits(s, &s.admitted.handle)
	}
	if r := watch_stage_input(s.host_fd, device, binding[:], bytes[:], prompt); r != .None {set_store_error(out, r, .Stage); return}
	if r := write_immutable(s.host_fd, "source", s.source, device); r != .None {set_store_error(out, r, .Stage); return}
	if r := write_immutable(s.host_fd, "binding", binding[:], device); r != .None {set_store_error(out, r, .Stage); return}
	window_release_snapshot(s)
	result, stamp := st.create_watch(&s.owner, s.token, h, s.binding, s.ws_a)
	if result.status.reason != .None {set_store_error(out, result.status.reason, result.status.phase); return}
	s.head, s.scratch, s.stamp = s.ws_a, s.ws_b, stamp
	hit_barrier(s, .Before_Initial_Receipt)
	if r := publish_receipt(s); r != .None {set_store_error(out, r, .Acknowledge); return}
	hit_barrier(s, .After_Create)
	watch_drive(s)
}

@(private)
watch_reopen :: proc(s: ^Session, binding_bytes: [BINDING_BYTES]u8, readback: ^Watch_Readback = nil) {
	binding := binding_bytes
	req, out := s.req, s.out
	mode := watch_binding_mode(binding[:])
	if s.typed != nil || s.guard != nil || s.effective_values != nil || s.calls.frame != nil ||
	   (req.op != .Resume && req.op != .Cancel && req.op != .Status) ||
	   !window_mode_agrees(req, .Window if mode == .Window else Binding_Mode.Legacy) ||
	   req.media_grant != "" || req.native != {} || req.profile_mode || req.allow_model != "" ||
	   req.commands || req.containers || req.state || req.git != {} || req.plugins || req.workflows || req.prompt != {} {
		report_error(out, "denied")
		return
	}
	if !watch_allocate(s) {report_error(out, "out_of_memory"); return}
	defer watch_release(s)
	w := s.watch
	if reason := watch_read_input(s.host_fd, s.device, binding[:], &w.input); reason != .None {
		set_store_error(out, reason, .Validate)
		return
	}
	h, boot, anchor, valid := watch_binding_header(binding[:])
	if !valid || h.identity.run_id != req.run_id {set_store_error(out, .Identity_Mismatch, .Validate); return}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {report_error(out, "out_of_memory"); return}
	defer {
		mem.zero_slice(source)
		delete(source, s.a)
	}
	n, reason := read_private_file(s.host_fd, "source", source, 0, s.device)
	if reason != .None || sha256(source[:n]) != h.identity.definition {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	pin: Window_Pin
	defer window_pin_release(&pin)
	j: Window_Journal
	defer window_journal_release(&j)
	defer w.window = nil
	plan: ^fr.Plan
	window_view: fr.Window_View
	m := w.input.manifest
	if mode == .Window {
		code: fr.Code
		pin, code = window_pin_open_in_mode(source[:n], true, s.a, watched = true)
		if code != .None {report_error(out, fr.code_text(code)); return}
		view, ok := local.window_owner_view(&pin.owner)
		if !ok || m.compiler != pin.revision || m.instance != pin.instance ||
		   m.window_pin != watch_window_commitment(&pin) || h.limit > pin.max_issues {
			set_store_error(out, .Corrupt, .Validate)
			return
		}
		plan, s.window_plan = view.plan, view.plan
		window_view = view
	} else {
		admitted, code := admit_watched_source(source[:n], s.a)
		if code != "" {report_error(out, code); return}
		s.admitted = admitted
		plan = admitted_plan(&s.admitted)
		s.plan = plan
		if m.compiler != admitted.revision || m.instance != admitted.instance || h.limit > admitted.max_issues {
			set_store_error(out, .Corrupt, .Validate)
			return
		}
	}
	if !watch_plan_ok(plan) {set_store_error(out, .Corrupt, .Validate); return}
	apply_access_rule(plan, ACCESS_CREATE_RULE)
	watch_set_binding(s, boot, binding, anchor, plan)
	if mode == .Window {
		if !window_journal_init(&j, s, window_view, s.a) {report_error(out, "out_of_memory"); return}
		w.window = &j
	}
	if req.has_grant && !watch_grant_matches(s) {report_error(out, "denied"); return}
	validate: st.Window_Validate
	if w.window != nil {validate = watch_window_validate}
	if readback != nil {
		readback.reason = watch_read_selected(s, source[:n], validate, readback)
		return
	}
	head, stamp, result := st.rebuild_watch(&s.owner, s.token, h, s.binding, s.ws_a, s.ws_b,
	                                      result_reader, &s.result_ctx, watch_fold_record, w.current, validate, w.window)
	if result.reason != .None {set_store_error(out, result.reason, result.phase); return}
	s.head, s.stamp = head, stamp
	s.scratch = s.ws_b if head == s.ws_a else s.ws_a
	if w.window != nil && !rs.window_cache_verify(head, journal_cache(w.window, head)) {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	if is_terminal(s) {
		if suffix_reason := watch_suffix_read(s); suffix_reason != .None {set_store_error(out, suffix_reason, .Validate); return}
	}
	if req.op == .Status {watch_report(s); return}
	s.force_cancel = req.op == .Cancel
	sample, lost := current_sample(s)
	if req.op == .Resume && !s.has_grant && !is_terminal(s) && !stop_wins(s, sample, lost) {
		report_error(out, "denied")
		return
	}
	if r := ensure_receipt(s); r != .None {set_store_error(out, r, .Acknowledge); return}
	if !is_terminal(s) {
		adv := watch_recover(s, sample, lost)
		if adv != .Committed && adv != .Idle {return}
	}
	if is_terminal(s) || !s.has_grant {watch_report(s); return}
	if !window_drive_open_pool(s) {report_error(out, "out_of_memory"); return}
	if mode == .Window {watch_copy_step_limits(s, &pin.plan)}
	else if s.admitted.has {watch_copy_step_limits(s, &s.admitted.handle)}
	watch_drive(s)
}

@(private)
watch_copy_step_limits :: proc(s: ^Session, handle: ^fp.Plan) {
	for i in 0 ..< s.binding.plan.n_steps {
		s.pool.step_timeouts_ms[i] = fp.step_timeout_ms(handle, fp.Step_Index(i))
	}
}

@(private)
watch_cancel_binding :: proc(s: ^Session, binding: []u8) -> bool {
	input: Watch_Input
	defer watch_input_clear(&input)
	if watch_read_input(s.host_fd, s.device, binding, &input) != .None ||
	   input.header.identity.run_id != s.req.run_id {return false}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {return false}
	defer {
		mem.zero_slice(source)
		delete(source, s.a)
	}
	n, reason := read_private_file(s.host_fd, "source", source, 0, s.device)
	if reason != .None || sha256(source[:n]) != input.header.identity.definition {return false}
	if input.header.watch == .Window {
		pin, code := window_pin_open_in_mode(source[:n], true, s.a, watched = true)
		if code != .None {return false}
		defer window_pin_release(&pin)
		if pin.revision != input.manifest.compiler || pin.instance != input.manifest.instance ||
		   watch_window_commitment(&pin) != input.manifest.window_pin {return false}
	} else {
		plan, code := admit_watched_source(source[:n], s.a)
		if code != "" {return false}
		defer admitted_release(&plan)
		if plan.revision != input.manifest.compiler || plan.instance != input.manifest.instance {return false}
	}
	s.header, s.identity = input.header, input.header.identity
	return true
}
