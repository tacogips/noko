package runhost

// Execution entry: provision all memory before creating anything durable,
// then run the create or reopen path under one store owner for the whole
// operation. Cleanup drains workers, closes the owner with its token,
// restores signals and releases every allocation exactly once.

import fr "../flowrun"
import ms "../modelswitch"
import rc "../recovery"
import rs "../runstate"
import st "../runstore"
import "core:mem"

@(private)
Session :: struct {
	a:           mem.Allocator,
	platform:    Platform,
	req:         Request,
	out:         ^Report,
	plan:        ^fr.Plan,
	admitted:    Admitted,
	qplan:       ^fr.Plan, // durable question source (legacy contract, no pin)
	source:      []u8, // exact create-path snapshot bytes, freed after staging
	source_backing: []u8,
	owner:       st.Owner,
	token:       u64,
	owner_live:  bool,
	root_fd:     i32,
	host_fd:     i32,
	device:      u64,
	inode:       u64,
	identity:    rs.Identity,
	header:      rs.Header,
	boot:        [16]u8,
	binding_fp:  [32]u8,
	binding_bytes: [BINDING_BYTES]u8,
	has_pin:     bool, // new-version binding with a committed instance pin
	pin:         [32]u8,
	binding:     st.Binding,
	result_ctx:  Result_Ctx,
	ws_a:        ^rs.Workspace,
	ws_b:        ^rs.Workspace,
	head:        ^rs.Workspace,
	scratch:     ^rs.Workspace,
	// A durable review run keeps its head here. It is exclusive with head.
	review:      ^rs.Review_Workspace,
	stamp:       st.Stamp,
	summary:     st.Summary,
	pool:        ^fr.Effect_Pool,
	clock_ctx:   Clock_Ctx,
	slots:       [2]Slot_State,
	next_gen:    u64,
	input_copy:  []u8,
	has_grant:   bool,
	grant:       fr.Grant,
	armed:       bool,
	force_cancel: bool,
	// In-place model selection (opted-in runs only; see model.odin).
	model_on:    bool,
	manifest:    Manifest,
	alt_grant:   fr.Grant,
	lock_fd:     i32,
	locked:      bool,
	hist:        ms.History,
	plan_mask:   ms.Mask,
	// Launch-profile mode (binding v3): sealed manifest, per-slot preflighted
	// public grants and flowrun grants. Borrowed strings live in argv.
	profile_on:  bool,
	pmanifest:   Profile_Manifest,
	pgrants:     [ms.MAX_PROFILES]Profile_Grant,
	pfr:         [ms.MAX_PROFILES]fr.Grant,
	// Monitored runs (binding v4): sealed manifest, engines and evidence chain.
	progress_on: bool,
	mon:         ^Progress_State,
	// Control host only: owner-side guard of a typed R6 call. Nil for the CLI.
	guard:       ^Control_Guard,
	// Derive only: the optional admission guard of a GraphQL rerun. Nil for the CLI.
	rguard:      ^Rerun_Guard,
	// Set only by the workflow CLI entry. No request field reaches it.
	observer:    bool,
	// The open run is a historical observation. It only yields a final view.
	historical:  bool,
}

// Typed Request validation for non-argv callers (design.md command
// boundary): the same invariants argv parsing guarantees, checked
// before any allocation or store touch.
@(private)
validate_request :: proc(req: Request) -> bool {
	if u8(req.op) > u8(Operation.Continue) {
		return false
	}
	if req.verb != operation_name(req.op) {
		return false
	}
	if !progress_request_valid(req) {
		return false
	}
	if !root_spelling_ok(req.root) || req.run_id == 0 {
		return false
	}
	if !window_request_valid(req) {
		return false
	}
	if req.has_grant {
		g := req.grant
		if !fr.grant_valid(&g) {
			return false
		}
	}
	if req.profile_mode {
		// Profile grants are exclusive with the legacy group and only for
		// run or resume; the catalog must match the supplied entries.
		if req.has_grant || len(req.allow_model) != 0 || (req.op != .Run && req.op != .Resume && req.op != .Continue) ||
		   !ms.catalog_valid(req.catalog) || req.profile_count != int(req.catalog.count) ||
		   !root_spelling_ok(req.workdir) {
			return false
		}
		for k in 0 ..< req.profile_count {
			if _, ok := ms.catalog_target(req.catalog, req.profiles[k].id); !ok ||
			   !root_spelling_ok(req.profiles[k].executable) || !root_spelling_ok(req.profiles[k].private_root) {
				return false
			}
		}
	}
	if len(req.allow_model) != 0 {
		alt := req.grant
		alt.model = req.allow_model
		if (req.op != .Run && req.op != .Resume && req.op != .Continue) || !req.has_grant || len(req.grant.model) == 0 ||
		   req.allow_model == req.grant.model || !fr.grant_valid(&alt) {
			return false
		}
	}
	switch req.op {
	case .Run:
		if len(req.file) == 0 || !no_nul(req.file) {
			return false
		}
		if req.max_steps == 0 || req.max_steps > fr.MAX_BUDGET {
			return false
		}
		if req.deadline_ms == 0 || req.deadline_ms > fr.MAX_DEADLINE_MS {
			return false
		}
	case .Resume:
		if len(req.file) != 0 {
			return false
		}
	case .Continue:
		if len(req.file) != 0 || !question_id_ok(req.question_id) || req.if_revision == 0 ||
		   req.if_revision > rs.MAX_REVISION {
			return false
		}
	case .Status, .Cancel:
		if len(req.file) != 0 || req.has_grant {
			return false
		}
	case .Model_Inspect, .Model_Set:
		return false // served only by execute_model
	}
	return true
}

@(private)
execute :: proc(req: Request, platform: Platform, a: mem.Allocator, out: ^Report) -> int {
	return execute_with(req, platform, a, out, nil)
}

@(private)
execute_with :: proc(req: Request, platform: Platform, a: mem.Allocator, out: ^Report, guard: ^Control_Guard, observer := false) -> int {
	out^ = {}
	out.kind = .None
	out.verb = req.verb
	out.op = req.op
	if !validate_request(req) {
		report_error(out, "usage")
		return 2
	}
	s, serr := new(Session, a)
	if serr != nil || s == nil {
		report_error(out, "out_of_memory")
		return 1
	}
	s.a = a
	s.platform = platform
	s.req = req
	s.out = out
	s.guard = guard
	s.observer = observer
	s.root_fd = -1
	s.host_fd = -1
	s.lock_fd = -1
	s.clock_ctx = {platform = platform}
	defer cleanup_session(s)
	s.ws_a, serr = new(rs.Workspace, a)
	if serr != nil {
		report_error(out, "out_of_memory")
		return exit_for_report(out)
	}
	s.ws_b, serr = new(rs.Workspace, a)
	if serr != nil {
		report_error(out, "out_of_memory")
		return exit_for_report(out)
	}
	s.input_copy, serr = make([]u8, fr.MAX_JOINED_BYTES, a)
	if serr != nil {
		report_error(out, "out_of_memory")
		return exit_for_report(out)
	}
	s.result_ctx.host_fd = -1
	switch req.op {
	case .Run:
		execute_run(s, out)
	case .Status, .Cancel, .Resume, .Continue:
		execute_reopen(s, out)
		if s.guard != nil { control_confirm(s, out) }
	case .Model_Inspect, .Model_Set:
		report_error(out, "usage")
	}
	return exit_for_report(out)
}

@(private)
cleanup_session :: proc(s: ^Session) {
	a := s.a
	if s.pool != nil {
		fr.effect_pool_destroy(s.pool)
		mem.zero_explicit(s.pool, size_of(fr.Effect_Pool))
		free(s.pool, a)
		s.pool = nil
	}
	// Release progress state only after the pool has joined every worker.
	progress_release(s)
	if s.owner_live {
		_ = st.close(&s.owner, s.token)
		s.owner_live = false
	}
	if s.armed {
		if s.platform.disarm != nil {
			s.platform.disarm(s.platform.ctx)
		}
		s.armed = false
	}
	if s.lock_fd >= 0 {
		model_unlock(s)
		close_fd(s.lock_fd)
		s.lock_fd = -1
	}
	if s.host_fd >= 0 {
		close_fd(s.host_fd)
		s.host_fd = -1
	}
	if s.root_fd >= 0 {
		close_fd(s.root_fd)
		s.root_fd = -1
	}
	// An admitted or question plan is released with its owner below. A durable
	// review run compiles a plain plan that nothing else owns.
	if s.plan != nil && !s.admitted.has && s.qplan == nil {
		fr.plan_release(&s.plan)
	}
	s.plan = nil
	admitted_release(&s.admitted)
	question_release(&s.qplan)
	if s.source_backing != nil {
		mem.zero_explicit(raw_data(s.source_backing), len(s.source_backing))
		delete(s.source_backing, a)
		s.source_backing = nil
		s.source = nil
	}
	if s.input_copy != nil {
		mem.zero_explicit(raw_data(s.input_copy), len(s.input_copy))
		delete(s.input_copy, a)
		s.input_copy = nil
	}
	if s.ws_a != nil {
		mem.zero_explicit(s.ws_a, size_of(rs.Workspace))
		free(s.ws_a, a)
	}
	if s.ws_b != nil {
		mem.zero_explicit(s.ws_b, size_of(rs.Workspace))
		free(s.ws_b, a)
	}
	mem.zero_explicit(s, size_of(Session))
	free(s, a)
}

@(private)
acquire_owner :: proc(s: ^Session) -> st.Status {
	s.owner = {}
	tok, ist := st.acquire(&s.owner, s.root_fd, s.device, s.inode)
	if ist.reason == .None {
		s.token = tok
		s.owner_live = true
	}
	return ist
}

// Like acquire_owner but never creates owner.lock.
@(private)
acquire_existing_owner :: proc(s: ^Session) -> st.Status {
	s.owner = {}
	tok, ist := st.acquire_existing(&s.owner, s.root_fd, s.device, s.inode)
	if ist.reason == .None {
		s.token = tok
		s.owner_live = true
	}
	return ist
}

@(private)
make_pool :: proc(s: ^Session, start_ms: u64, budget_ms: u64) -> bool {
	pool, err := new(fr.Effect_Pool, s.a)
	if err != nil || pool == nil {
		return false
	}
	s.pool = pool
	if !fr.effect_pool_create(pool, s.a, s.identity.run_id, start_ms, budget_ms, session_clock_now, &s.clock_ctx) {
		return false
	}
	return true
}

@(private)
execute_run :: proc(s: ^Session, out: ^Report) {
	req := s.req
	if s.platform.snapshot == nil {
		report_error(out, "internal")
		return
	}
	snap := s.platform.snapshot(s.platform.ctx, req.file, s.a)
	switch snap.status {
	case .Ok:
	case .Io:
		report_error(out, "io")
		return
	case .Limit:
		report_error(out, "limit")
		return
	case .Out_Of_Memory:
		report_error(out, "out_of_memory")
		return
	}
	s.source = snap.bytes
	s.source_backing = snap.backing
	if req.durable_window {
		// Own pin, binding and driver. Never the legacy compile or create.
		window_run(s, out)
		return
	}
	supplied := req.has_grant || req.profile_mode
	ad, qplan, acode := admit_or_question(snap.bytes, supplied, s.a)
	if len(acode) != 0 {
		report_error(out, acode)
		return
	}
	s.admitted = ad
	s.qplan = qplan
	plan := qplan if qplan != nil else admitted_plan(&s.admitted)
	s.plan = plan
	// A monitored run starts with one tool-free agent turn at a time. Anything
	// else, including a durable question source, is refused here, before a
	// store, a manifest or a worker exists.
	if req.progress.enabled && (plan_has_question(plan) || !progress_plan_ok(plan)) {
		report_error(out, "unsupported")
		return
	}
	if plan.agents > 0 && !supplied {
		report_error(out, "denied")
		return
	}
	if plan.agents == 0 && supplied {
		report_error(out, "denied")
		return
	}
	if req.has_grant && !fr.grant_valid(&req.grant) {
		report_error(out, "denied")
		return
	}
	s.has_grant = req.has_grant
	s.grant = req.grant
	// Launch profiles: validate every entry (including unused ones) through
	// the shared preflight before anything durable exists, then seal.
	profile_bytes: [PROFILE_MANIFEST_MAX]u8
	profile_n := 0
	if req.profile_mode {
		if !profile_preflight(req, &s.pgrants, &s.pfr) {
			report_error(out, "denied")
			return
		}
		pm, pmok := profile_seal(req, &s.pgrants)
		if !pmok {
			report_error(out, "internal_validate")
			return
		}
		profile_n = profile_manifest_encode(pm, profile_bytes[:])
		if profile_n == 0 {
			report_error(out, "internal_validate")
			return
		}
		s.pmanifest = pm
		s.profile_on = true
		s.has_grant = true
		def_slot, _ := ms.catalog_target(pm.catalog, pm.catalog.default)
		s.grant = s.pfr[int(def_slot)]
		s.plan_mask = agent_mask(plan)
	}
	// Opt-in model switching: seal the manifest (both models and both full
	// grant fingerprints) before anything durable exists.
	manifest_bytes: [MANIFEST_MAX]u8
	manifest_n := 0
	if len(req.allow_model) != 0 {
		m, mok := manifest_for(req.grant, req.allow_model)
		if !mok {
			report_error(out, "denied")
			return
		}
		manifest_n = manifest_encode(m, manifest_bytes[:])
		if manifest_n == 0 {
			report_error(out, "internal_validate")
			return
		}
		s.manifest = m
		s.alt_grant = req.grant
		s.alt_grant.model = req.allow_model
		s.plan_mask = agent_mask(plan)
	}
	// Walk the root and arm signals before creating anything durable.
	root_fd, device, inode, wreason := walk_root(req.root)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	s.root_fd = root_fd
	s.device = device
	s.inode = inode
	if s.platform.arm != nil {
		if !s.platform.arm(s.platform.ctx) {
			report_error(out, "io")
			return
		}
		s.armed = true
	}
	now, ok_now := now_of(s.platform)
	boot, ok_boot := boot_of(s.platform)
	if !ok_now || !ok_boot {
		report_error(out, "clock")
		return
	}
	s.boot = boot
	s.identity = {run_id = req.run_id}
	if !make_pool(s, now, req.deadline_ms) {
		report_error(out, "out_of_memory")
		return
	}
	ist := acquire_owner(s)
	if ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	idname := id_hex(req.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	hname := string(hname_arr[:])
	idname_s := string(idname[:])
	if exists, uncertain := entry_exists(s.root_fd, hname); exists || uncertain {
		set_store_error(out, .Stale, .Reserve)
		return
	}
	if exists, uncertain := entry_exists(s.root_fd, idname_s); exists || uncertain {
		set_store_error(out, .Stale, .Reserve)
		return
	}
	// Launch only: the one final decision, under the owner, after both absences.
	if s.platform.before_create != nil && !s.platform.before_create(s.platform.ctx, s.device, s.inode) {
		report_error(out, "denied")
		return
	}
	host_fd, mreason := make_host_dir(s.root_fd, hname)
	if mreason != .None {
		set_store_error(out, mreason, .Reserve)
		return
	}
	s.host_fd = host_fd
	if s.platform.after_create != nil { s.platform.after_create(s.platform.ctx) }
	definition := sha256(s.source)
	fp := grant_fingerprint(req.has_grant, req.grant)
	if manifest_n > 0 {
		// The binding's fingerprint field commits the whole sealed manifest.
		fp = manifest_commitment(manifest_bytes[:manifest_n])
	}
	if profile_n > 0 {
		fp = profile_manifest_commitment(profile_bytes[:profile_n])
	}
	// Opt-in progress policy: the resolved stall window replaces the literal
	// zero stall input and the binding field commits grant, policy and bound.
	stall_ms: u64
	progress_pol: rc.Policy
	grant_fp := fp
	if req.progress.enabled {
		pol, pok := progress_request_policy(req)
		if !pok {
			report_error(out, "usage")
			return
		}
		progress_pol = pol
		stall_ms = pol.stall_ms
		fp = progress_binding_field(pol, grant_fp)
	}
	// The plan ceiling (maxIssues) bounds the effective limit and policy.
	// A durable question source and a monitored run (NOKOHST4) keep the
	// legacy contract: no ceiling, no instance pin.
	legacy := s.qplan != nil || req.progress.enabled
	effective_limit := req.max_steps if legacy else min(req.max_steps, s.admitted.max_issues)
	kind := Binding_Kind.Ordinary
	if profile_n > 0 {
		kind = .Profile
	} else if manifest_n > 0 {
		kind = .Model
	}
	base_policy := policy_digest(fp, boot, effective_limit, now, req.deadline_ms, stall_ms)
	policy := base_policy
	if !legacy {
		pok: bool
		policy, pok = plan_policy_digest(kind, definition, s.admitted.instance, base_policy)
		if !pok || s.admitted.revision != definition {
			report_error(out, "internal_validate")
			return
		}
		s.has_pin = true
		s.pin = s.admitted.instance
	}
	s.identity = {run_id = req.run_id, definition = definition, policy = policy}
	s.binding_fp = fp
	header := rs.Header {
		identity = s.identity,
		limit = effective_limit,
		start_ms = now,
		deadline_ms = req.deadline_ms,
		stall_ms = stall_ms,
		monitored = req.progress.enabled,
	}
	s.header = header
	if !rs.header_valid(header) {
		report_error(out, "invalid_validate")
		return
	}
	s.result_ctx = {host_fd = host_fd, device = device, identity = s.identity}
	binding_bytes: [BINDING_BYTES]u8
	bok: bool
	if req.progress.enabled {
		binding_bytes, bok = build_binding_v4(header, boot, fp)
	} else if !legacy {
		binding_bytes, bok = build_binding_plan(kind, header, boot, fp)
	} else if profile_n > 0 {
		binding_bytes, bok = build_binding_v3(header, boot, fp)
	} else if manifest_n > 0 {
		binding_bytes, bok = build_binding_v2(header, boot, fp)
	} else {
		binding_bytes, bok = build_binding(header, boot, fp)
	}
	if !bok {
		report_error(out, "internal_validate")
		return
	}
	s.binding_bytes = binding_bytes
	if manifest_n > 0 || profile_n > 0 {
		// Permanent short lock first, held through create publication; then
		// the immutable manifest and the required initial empty history.
		if r := write_immutable(host_fd, MODEL_LOCK_NAME, nil, device); r != .None {
			set_store_error(out, r, .Stage)
			return
		}
		lfd, lr := open_lock_file(host_fd, MODEL_LOCK_NAME, device)
		if lr != .None {
			set_store_error(out, lr, .Stage)
			return
		}
		s.lock_fd = lfd
		s.model_on = true
		if r := lock_short(lfd, 500); r != .None {
			set_store_error(out, r, .Acquire)
			return
		}
		s.locked = true
		mbytes := manifest_bytes[:manifest_n]
		if profile_n > 0 {
			mbytes = profile_bytes[:profile_n]
		}
		if r := write_immutable(host_fd, MODEL_MANIFEST_NAME, mbytes, device); r != .None {
			set_store_error(out, r, .Stage)
			return
		}
		hist_bytes: [HISTORY_MAX]u8
		hn: int
		if profile_n > 0 {
			ph, _ := ms.profile_history(s.pmanifest.catalog)
			hn = profile_history_encode(s.identity, s.pmanifest.catalog, ph, hist_bytes[:])
		} else {
			hn = history_encode(s.identity, ms.History{}, hist_bytes[:])
		}
		if hn == 0 {
			report_error(out, "internal_validate")
			return
		}
		if r := write_immutable(host_fd, MODEL_HISTORY_NAME, hist_bytes[:hn], device); r != .None {
			set_store_error(out, r, .Stage)
			return
		}
	}
	if req.progress.enabled {
		// Stage the immutable policy manifest before the source, the binding
		// and the journal exist. A failure leaves inert debris only.
		manifest, mbytes, mok := progress_seal(header, progress_pol, grant_fp)
		if !mok || !progress_arm(s, manifest, mbytes[:], progress_pol) {
			report_error(out, mok ? "out_of_memory" : "internal_validate")
			return
		}
		if r := progress_stage(s, mbytes[:]); r != .None {
			set_store_error(out, r, .Stage)
			return
		}
	}
	if r := write_immutable(host_fd, "source", s.source, device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	if !legacy {
		if r := write_instance_pin(host_fd, device, &s.admitted); r != .None {
			set_store_error(out, r, .Stage)
			return
		}
	}
	if r := write_immutable(host_fd, "binding", binding_bytes[:], device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	// The frozen source is staged; the snapshot backing is released now.
	mem.zero_explicit(raw_data(s.source_backing), len(s.source_backing))
	delete(s.source_backing, s.a)
	s.source_backing = nil
	s.source = nil
	s.binding = {plan = plan, identity = s.identity}
	result, stamp := st.create(&s.owner, s.token, header, s.binding, s.ws_a)
	model_unlock(s)
	if result.status.reason == .Unknown_Commit {
		handle_unknown(s, st.Stamp{}, result)
		return
	}
	if result.status.reason != .None {
		set_store_error(out, result.status.reason, result.status.phase)
		return
	}
	s.stamp = stamp
	s.head = s.ws_a
	s.scratch = s.ws_b
	hit_barrier(s, .Before_Initial_Receipt)
	if reason := publish_receipt(s); reason != .None {
		set_store_error(out, reason, .Acknowledge)
		return
	}
	hit_barrier(s, .After_Create)
	drive(s, out)
}

@(private)
now_of :: proc(platform: Platform) -> (u64, bool) {
	if platform.now_ms == nil {
		return fr.native_now_ms(), true
	}
	return platform.now_ms(platform.ctx)
}

@(private)
boot_of :: proc(platform: Platform) -> ([16]u8, bool) {
	if platform.boot_uuid == nil {
		return fr.native_boot_uuid()
	}
	return platform.boot_uuid(platform.ctx)
}

@(private)
structural :: proc(s: ^Session, out: ^Report, code: string) {
	// A historical observation never publishes a partial view.
	if s.historical {
		report_error(out, code)
		return
	}
	out.summary = s.summary
	report_error(out, code)
	out.kind = .Structural_Report
}

@(private)
execute_reopen :: proc(s: ^Session, out: ^Report) {
	req := s.req
	root_fd, device, inode, wreason := walk_root(req.root)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	s.root_fd = root_fd
	s.device = device
	s.inode = inode
	if s.guard != nil && !control_lock_exists(s) {
		set_store_error(out, .Missing, .Acquire)
		return
	}
	ist: st.Status
	if history_caller(s.observer, s.guard != nil, req.op) {
		// Status and resume must not create a lock before a historical record
		// is ruled out.
		ist = acquire_existing_owner(s)
		if ist.reason == .Missing {
			if reason, phase, refuse := history_lock_absent(s); refuse {
				set_store_error(out, reason, phase)
				return
			}
			ist = acquire_owner(s)
		}
	} else {
		ist = acquire_owner(s)
	}
	if ist.reason == .Busy && req.op == .Cancel && s.guard == nil {
		if !cancel_busy(s, out) {
			return
		}
		ist = st.Status{reason = .None}
		close_fd(s.host_fd)
		s.host_fd = -1
	} else if ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	if req.op != .Status && s.platform.arm != nil {
		if !s.platform.arm(s.platform.ctx) {
			report_error(out, "io")
			return
		}
		s.armed = true
	}
	idname := id_hex(req.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	hname := string(hname_arr[:])
	host_fd, hreason := open_named_dir(s.root_fd, hname)
	if hreason != .None {
		set_store_error(out, hreason, .Read)
		return
	}
	s.host_fd = host_fd
	binding_buf: [BINDING_BYTES]u8
	n, breason := read_private_file(host_fd, "binding", binding_buf[:], BINDING_BYTES, device)
	if breason != .None {
		code := store_reason_name(breason)
		if breason == .Missing {
			code = "missing_read"
		}
		set_store_error(out, breason, .Read)
		_ = code
		return
	}
	if n != BINDING_BYTES {
		set_store_error(out, .Corrupt, .Read)
		return
	}
	if binding_is_review(binding_buf[:]) {
		report_error(out, REVIEW_BINDING_REJECTED)
		return
	}
	// A window binding takes its own path only. It is pinned and verified
	// there, never through the legacy, derived or monitored readers.
	if binding_is_window(binding_buf[:]) {
		wheader, _, _, wok := decode_window_binding(binding_buf[:])
		if !wok {
			set_store_error(out, .Corrupt, .Validate)
			return
		}
		if wheader.identity.run_id != req.run_id {
			set_store_error(out, .Identity_Mismatch, .Validate)
			return
		}
		if !window_mode_agrees(req, .Window) {
			set_store_error(out, .Policy, .Validate)
			return
		}
		// The typed control host has no window owner check, so it is refused
		// before any write.
		if s.guard != nil {
			report_error(out, "denied")
			return
		}
		window_reopen(s, out, binding_buf[:])
		return
	}
	// Wrong mode is refused before any recovery write.
	if !window_mode_agrees(req, .Legacy) {
		set_store_error(out, .Policy, .Validate)
		return
	}
	// A derived child never reopens as an ordinary entry run and a plain or plan
	// binding never reaches the derived hook. verify_binding_any picks exactly
	// one path from the magic and refuses everything else.
	derived := binding_is_derived(binding_buf[:])
	info, pin, vreason := verify_binding_any(host_fd, device, &binding_buf)
	if vreason != .None {
		set_store_error(out, vreason, .Validate)
		return
	}
	header, boot, fp := info.header, info.boot, info.fingerprint
	if header.identity.run_id != req.run_id {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	if stored, has := pin.?; has {
		s.has_pin = true
		s.pin = stored
	}
	s.boot = boot
	s.binding_fp = fp
	s.binding_bytes = binding_buf
	s.identity = header.identity
	s.header = header
	s.result_ctx = {host_fd = host_fd, device = device, identity = s.identity}
	if binding_is_v2(binding_buf[:]) {
		// A required manifest that is missing or drifted fails closed even
		// for status and safety-only recovery.
		if r := model_open(s, fp); r != .None {
			set_store_error(out, r, .Validate)
			return
		}
	}
	history: History_Evidence
	if binding_is_v3(binding_buf[:]) {
		if history_caller(s.observer, s.guard != nil, req.op) && history_binding(info.kind, info.version) {
			historical, r := history_open(s, fp, &history)
			if r != .None {
				set_store_error(out, r, .Validate)
				return
			}
			s.historical = historical
		}
		if !s.historical {
			if r := profile_open(s, fp); r != .None {
				set_store_error(out, r, .Validate)
				return
			}
		}
	}
	// Monitored runs: exact manifest, version, bounds and commitments on every
	// open. A manifest beside a legacy binding, or a missing one, fails closed.
	if !progress_mode_ok(binding_buf[:], header) {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	if r := progress_open(s, binding_buf[:], fp); r != .None {
		set_store_error(out, r, .Validate)
		return
	}
	summary, iist := st.inspect(&s.owner, s.token, s.identity, 0, {})
	if iist.reason != .None {
		set_store_error(out, iist.reason, iist.phase)
		return
	}
	if summary.identity != s.identity {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	s.summary = summary
	source_buf, serr := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if serr != nil {
		structural(s, out, "out_of_memory")
		return
	}
	sn, sreason := read_private_file(host_fd, "source", source_buf, 0, device)
	if sreason != .None {
		mem.zero_explicit(raw_data(source_buf), len(source_buf))
		delete(source_buf, s.a)
		structural(s, out, store_reason_name(sreason))
		return
	}
	if sha256(source_buf[:sn]) != s.identity.definition {
		mem.zero_explicit(raw_data(source_buf), len(source_buf))
		delete(source_buf, s.a)
		structural(s, out, "corrupt_validate")
		return
	}
	ad, qplan, acode := admit_or_question(source_buf[:sn], true, s.a, info.version)
	mem.zero_explicit(raw_data(source_buf), len(source_buf))
	delete(source_buf, s.a)
	if len(acode) != 0 {
		structural(s, out, acode)
		return
	}
	s.admitted = ad
	s.qplan = qplan
	// A question source only exists under a legacy binding and carries no pin.
	if qplan != nil && (info.version != .Legacy || s.has_pin) {
		structural(s, out, "corrupt_validate")
		return
	}
	// Legacy bindings predate the ceiling and keep their stored limit.
	if info.version == .Plan_1 && header.limit > s.admitted.max_issues {
		structural(s, out, "corrupt_validate")
		return
	}
	if pr := check_admitted_pin(info, pin, &s.admitted); pr != .None {
		structural(s, out, store_reason_name(pr))
		return
	}
	plan := qplan if qplan != nil else admitted_plan(&s.admitted)
	s.plan = plan
	// Source and pin are frozen bytes. Recheck them once hydration is done.
	if !recheck_plan_material(s) {
		structural(s, out, "corrupt_validate")
		return
	}
	s.plan_mask = agent_mask(plan)
	s.binding = {plan = plan, identity = s.identity}
	head: ^rs.Workspace
	stamp: st.Stamp
	rst: st.Status
	if derived {
		head, stamp, rst = derived_rebuild(s, header, summary)
	} else {
		head, stamp, rst = st.rebuild(
			&s.owner, s.token, header, s.binding, summary.revision, summary.digest,
			result_reader, &s.result_ctx, s.ws_a, s.ws_b,
		)
	}
	if rst.reason != .None {
		code_s := store_reason_name(rst.reason)
		structural(s, out, code_s)
		return
	}
	s.head = head
	s.stamp = stamp
	s.scratch = s.ws_b if head == s.ws_a else s.ws_a
	// A historical run ends here, before receipt repair, recovery and grants.
	if s.historical {
		history_view(s, out, &history, summary)
		return
	}
	if s.guard != nil {
		// Compare identity, receipt and revision under ownership before any
		// repair, forced cancel, recovery or write.
		if code, ok := control_owner_check(s); !ok {
			report_error(out, code)
			return
		}
	}
	// The evidence chain must match the selected committed history exactly.
	if r := progress_verify(s); r != .None {
		set_store_error(out, r, .Validate)
		return
	}
	if is_terminal(s) {
		if req.op == .Continue {
			// A finished run has no question left. Nothing is committed.
			report_error(out, "stale_question")
			return
		}
		if req.op != .Status {
			if reason := ensure_receipt(s); reason != .None {
				set_store_error(out, reason, .Acknowledge)
				return
			}
		}
		fill_view(s, out)
		return
	}
	if req.op == .Status {
		fill_view(s, out)
		return
	}
	if req.op == .Continue && !question_matches(s) {
		report_error(out, "stale_question")
		return
	}
	if req.op == .Cancel {
		s.force_cancel = true
	}
	// Grant gate for resume, before any recovery mutation, with the
	// safety-only exception guaranteeing a terminal decision with no launch.
	// The sample that authorizes safety-only recovery is the same sample
	// later handed to st.recover: a transient clock loss cannot clear
	// between the check and the mutation (no TOCTOU re-sample).
	sample: rs.Sample
	lost := false
	have_sample := false
	if req.op == .Resume || req.op == .Continue {
		sample, lost = current_sample(s)
		have_sample = true
		safety := safety_only(s, sample, lost)
		grant_matches: bool
		supplied := req.has_grant || req.profile_mode
		if s.profile_on {
			// Fresh authority: the complete original profile grant must
			// reproduce the sealed catalog, default and every launch
			// fingerprint, including entries no step currently uses.
			grant_matches = req.profile_mode && profile_resume_authorizes(&s.pmanifest, req, &s.pgrants, &s.pfr)
		} else if req.profile_mode {
			grant_matches = false
		} else if s.model_on {
			// Fresh authority: the complete original group plus the one
			// alternate must reproduce both sealed fingerprints.
			grant_matches = req.has_grant && fr.grant_valid(&req.grant) &&
				manifest_authorizes(&s.manifest, req.grant, req.allow_model)
		} else if s.progress_on {
			// Fresh authority must reproduce the grant sealed in the manifest.
			// The binding field commits it together with the policy.
			grant_matches = req.has_grant && fr.grant_valid(&req.grant) &&
				grant_fingerprint(true, req.grant) == s.mon.manifest.grant && len(req.allow_model) == 0
		} else {
			fp_now := grant_fingerprint(true, req.grant)
			grant_matches = req.has_grant && fr.grant_valid(&req.grant) && fp_now == fp &&
				len(req.allow_model) == 0
		}
		if plan.agents == 0 && supplied {
			report_error(out, "denied")
			return
		}
		// Launch consent is checked before the answer is consumed. A
		// continue always launches, so it never takes the safety exception.
		if req.op == .Continue && !grant_matches {
			report_error(out, "denied")
			return
		}
		// A live pending wait with no winning stop is only redisplayed: no
		// grant is needed and nothing is committed.
		if req.op == .Resume && rs.wait_is_pending(s.head) && !safety {
			if supplied && !grant_matches {
				report_error(out, "denied")
				return
			}
			if s.guard != nil && !control_admit(s) {
				report_error(out, "denied")
				return
			}
			fill_view(s, out)
			return
		}
		if plan.agents > 0 && !safety && !grant_matches {
			report_error(out, "denied")
			return
		}
		if plan.agents > 0 && supplied && !grant_matches {
			// An explicitly supplied mismatched (or invalid) grant is
			// denied even when safety-only recovery is available:
			// grant-free safety-only recovery is the only exception,
			// and it must not mutate the journal under a wrong grant.
			report_error(out, "denied")
			return
		}
		if grant_matches && plan.agents > 0 {
			s.has_grant = true
			if s.profile_on {
				def_slot, _ := ms.catalog_target(s.pmanifest.catalog, s.pmanifest.catalog.default)
				s.grant = s.pfr[int(def_slot)]
			} else {
				s.grant = req.grant
				if s.model_on {
					s.alt_grant = req.grant
					s.alt_grant.model = req.allow_model
				}
			}
		}
	}
	if s.guard != nil && !control_admit(s) {
		report_error(out, "denied")
		return
	}
	if !make_pool(s, header.start_ms, header.deadline_ms) {
		report_error(out, "out_of_memory")
		return
	}
	if !have_sample {
		sample, lost = current_sample(s)
	}
	if lost {
		adv := advance(s, sample, {event = {op = .Stop, reason = .Clock_Lost}}, true)
		if adv == .Error || adv == .Unknown {
			return
		}
		if is_terminal(s) {
			fill_view(s, out)
			return
		}
		report_error(out, "internal")
		return
	}
	own_lock := s.model_on && !s.locked
	if own_lock {
		if r := model_lock(s); r != .None {
			set_store_error(out, r, .Acquire)
			return
		}
	}
	if s.progress_on {
		// The recovery record is deterministic. Publish its evidence entry
		// before the store appends the very same record.
		pre := rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample, {event = {op = .Recover}}, s.scratch)
		if pre.status == .Prepared {
			if r := progress_pre_append(s, sample, pre.record); r != .None {
				set_store_error(out, r, .Stage)
				return
			}
		}
	}
	rec, succ := st.recover(&s.owner, s.token, s.stamp, s.head, s.binding, sample, s.scratch)
	if own_lock {
		model_unlock(s)
	}
	if rec.status.reason == .Unknown_Commit {
		handle_unknown(s, s.stamp, rec.commit)
		return
	}
	if rec.status.reason != .None {
		set_store_error(out, rec.status.reason, rec.status.phase)
		return
	}
	switch rec.outcome {
	case .Committed:
		old := s.head
		s.head = s.scratch
		s.scratch = old
		s.stamp = succ
		if s.progress_on {
			if r := progress_post_append(s); r != .None {
				set_store_error(out, r, .Acknowledge)
				return
			}
		}
		if reason := publish_receipt(s); reason != .None {
			set_store_error(out, reason, .Acknowledge)
			return
		}
	case .Idle:
		s.stamp = succ
		if reason := ensure_receipt(s); reason != .None {
			set_store_error(out, reason, .Acknowledge)
			return
		}
	case .Unresolved:
		report_error(out, "internal_validate")
		return
	}
	if is_terminal(s) {
		fill_view(s, out)
		return
	}
	if req.op == .Continue {
		// Consume exactly once. The answer commit makes one reservation
		// eligible. The ordinary coordinator then dispatches it.
		if !answer_one(s, out) {
			return
		}
		if is_terminal(s) {
			fill_view(s, out)
			return
		}
	}
	drive(s, out)
}

@(private)
safety_only :: proc(s: ^Session, sample: rs.Sample, lost: bool) -> bool {
	if lost {
		return true
	}
	g := rs.decide_priority(s.head.header, s.head.last_ms, rs.active_view(s.head), sample, false, true)
	return g.priority != .Proceed
}

// Busy cancellation: place the monotonic marker under the verified h dir,
// then retry acquisition. Returns false when the report is already set.
@(private)
cancel_busy :: proc(s: ^Session, out: ^Report) -> bool {
	req := s.req
	idname := id_hex(req.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	hname := string(hname_arr[:])
	host_fd, hreason := open_named_dir(s.root_fd, hname)
	if hreason != .None {
		set_store_error(out, hreason, .Read)
		return false
	}
	s.host_fd = host_fd
	binding_buf: [BINDING_BYTES]u8
	n, breason := read_private_file(host_fd, "binding", binding_buf[:], BINDING_BYTES, s.device)
	if breason != .None || n != BINDING_BYTES {
		if breason == .None {
			breason = .Corrupt
		}
		set_store_error(out, breason, .Read)
		return false
	}
	if binding_is_review(binding_buf[:]) {
		report_error(out, REVIEW_BINDING_REJECTED)
		return false
	}
	if binding_is_window(binding_buf[:]) {
		header, boot, fp, ok := decode_window_binding(binding_buf[:])
		if !ok || header.identity.run_id != req.run_id || !window_mode_agrees(req, .Window) {
			set_store_error(out, .Corrupt, .Validate)
			return false
		}
		s.boot = boot
		s.binding_fp = fp
		s.identity = header.identity
		s.header = header
		if !window_check_pin(s, out, binding_buf[:]) {
			return false
		}
	} else {
		// A derived child is checked through the shared hook, never by the plain
		// policy rule, and a plain binding never reaches the hook.
		info, _, vreason := verify_binding_any(host_fd, s.device, &binding_buf)
		if vreason != .None {
			set_store_error(out, vreason, .Validate)
			return false
		}
		header, boot, fp := info.header, info.boot, info.fingerprint
		if header.identity.run_id != req.run_id || !window_mode_agrees(req, .Legacy) {
			set_store_error(out, .Corrupt, .Validate)
			return false
		}
		s.boot = boot
		s.binding_fp = fp
		s.identity = header.identity
		s.header = header
		// The committed policy, with the stall window, was checked by verify_binding.
		// A busy cancel checks the sealed manifest as strictly as any open.
		if binding_is_v3(binding_buf[:]) {
			// No marker beside a profile catalog that may not be launched.
			_, lock_fd, r := profile_check(host_fd, s.device, fp)
			if r != .None {
				set_store_error(out, r, .Validate)
				return false
			}
			close_fd(lock_fd)
		}
		if !progress_mode_ok(binding_buf[:], header) {
			set_store_error(out, .Corrupt, .Validate)
			return false
		}
		if r := progress_open(s, binding_buf[:], fp); r != .None {
			set_store_error(out, r, .Validate)
			return false
		}
	}
	// The matching journal directory must exist; the marker carries no
	// authority to write the journal itself.
	idname_s := string(idname[:])
	jfd, jreason := open_named_dir(s.root_fd, idname_s)
	if jreason != .None {
		set_store_error(out, jreason, .Read)
		return false
	}
	close_fd(jfd)
	if r := place_cancel_marker(host_fd, s.device); r != .None {
		set_store_error(out, r, .Stage)
		return false
	}
	// Retry acquisition up to 50 times at 20 ms intervals.
	for _ in 0 ..< 50 {
		if s.platform.wait_ms != nil {
			s.platform.wait_ms(s.platform.ctx, 20)
		} else {
			fr.native_wait_ms(20)
		}
		ist := acquire_owner(s)
		if ist.reason == .None {
			return true
		}
		if ist.reason != .Busy {
			set_store_error(out, ist.reason, ist.phase)
			return false
		}
	}
	out.kind = .Pending_Cancel
	return false
}
