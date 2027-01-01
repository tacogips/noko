package runhost

// Execution entry: provision all memory before creating anything durable,
// then run the create or reopen path under one store owner for the whole
// operation. Cleanup drains workers, closes the owner with its token,
// restores signals and releases every allocation exactly once.

import crun "../containerrun"
import fr "../flowrun"
import ms "../modelswitch"
import rc "../recovery"
import rs "../runstate"
import st "../runstore"
import sg "../stepgrant"
import "core:mem"
import "core:sync"

// Value-only identity of this call's acknowledged terminal receipt.
@(private)
Named_Commit :: struct {
	valid:    bool,
	expected: Receipt_Data,
}

@(private)
Session :: struct {
	fresh_terminal: bool, // set only by an acknowledged live terminal transition
	a:           mem.Allocator,
	platform:    Platform,
	watch:       ^Watch_Runtime,
	watch_read:  bool,
	watch_totals: rc.Totals,
	media:       Media_Session,
	req:         Request,
	desktop_cancel: ^Desktop_Catalog_Pin,
	out:         ^Report,
	plan:        ^fr.Plan,
	// Borrowed window owner view, used only to report access when plan is nil.
	window_plan: ^fr.Plan,
	// The record generation of this run. The zero value runs locked.
	rule:        Access_Rule,
	command:     Command_Session,
	container:   Container_Session,
	plugin:      Plugin_Session,
	steps:       Step_Hosts, // slots of the other recorded step kinds
	calls:       Call_Session,
	// The live step authority: the needs of this session after the grant gate, or
	// empty. A call itself has no bit; see calls.granted.
	authority:   sg.Needs,
	// The plugin target values the seal covers, owned by s.a. Call_Tree.targets
	// borrows it in a root.
	targets:     [dynamic][32]u8,
	admitted:    Admitted,
	mixed_launch: ^Launch_Run, // lifetime: the root launch_execute frame through cleanup
	effective_values: ^Effective_Launch, // borrowed from launch or reopened_effective
	reopened_effective: Effective_Launch,
	effective_wait_probed: bool, // used only in the driver build
	qplan:       ^fr.Plan, // durable question source (legacy contract, no pin)
	source:      []u8, // exact create-path snapshot bytes, freed after staging
	source_backing: []u8,
	owner:       st.Owner,
	token:       u64,
	owner_live:  bool,
	instance_parent: Instance_Root_Pin,
	request_cancel_only: bool,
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
	// Framing contract read from the hashed binding header (or chosen once at
	// creation). Never inferred from argv on reopen.
	contract:    st.Contract,
	result_ctx:  Result_Ctx,
	ws_a:        ^rs.Workspace,
	ws_b:        ^rs.Workspace,
	head:        ^rs.Workspace,
	scratch:     ^rs.Workspace,
	// The prompt repair opt-in. It owns the host, whose plan, head and stamp the
	// session borrows.
	prompt:      ^Prompt_Live,
	// A durable review run keeps its head here. It is exclusive with head.
	review:      ^rs.Review_Workspace,
	stamp:       st.Stamp,
	summary:     st.Summary,
	// Head inspections of receipt publication. Each one scans the image twice.
	// The successor ones are those that decode the final record only.
	receipt_inspects: u64,
	receipt_successor_inspects: u64,
	pool:        ^fr.Effect_Pool,
	clock_ctx:   Clock_Ctx,
	slots:       [fr.MAX_CONCURRENCY]Slot_State,
	next_gen:    u64,
	input_copy:  []u8,
	has_grant:   bool,
	grant:       fr.Grant,
	armed:       bool,
	// A fresh root armed its signals before admission, so a stop reaches the
	// engine probes of the root and of every callee (call_probe_open). A live
	// root resume or continue sets it for its own probes.
	stops_probes: bool,
	// The caller of the probes settles a stop it observed there: a joined
	// cancellation then sets probe_stopped and reports nothing.
	recovers_stop, probe_stopped: bool,
	// What the engine probes of the root's and the callees' admission share.
	// lifetime: a local of execute, set only while those checks run; nil gives
	// each probe list an allowance of its own.
	probes:       ^crun.Allowance,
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
	// Typed library calls only: the caller's expected stored revision.
	expected:    Maybe(u64),
	// The open run is a historical observation. It only yields a final view.
	historical:  bool,
	// A release did not succeed. cleanup_session returns it.
	cleanup_failed: bool,
	// Typed HTTP mode (NOKOHTP1, http_host.odin). `typed` is set for any
	// typed entry. `http_on` only after a fresh run prepared its state.
	typed:       ^Http_Input,
	http_on:     bool,
	http:        rawptr, // flowrun turn state, released with `a` after the pool is joined
	http_clock:  Http_Clock,
	pend:        Http_Pending,
	// Catalog binding. cat is borrowed from the caller. cat_live means a
	// selection is held and release is still owed. The snapshot token is a
	// private copy, and the digests are the selected pair.
	cat:          ^Catalog_Host,
	cat_live:     bool,
	is_catalog:   bool,
	is_native: bool,
	native_live: bool,
	native_grant: Native_Grant,
	native_identity: [32]u8,
	native_service: Service_Config,
	cat_snap:     [CATALOG_SNAPSHOT_MAX]u8,
	cat_snap_n:   int,
	cat_revision: [32]u8,
	cat_instance: [32]u8,
}

// Typed Request validation for non-argv callers (design.md command
// boundary): the same invariants argv parsing guarantees, checked
// before any allocation or store touch.
@(private)
validate_request :: proc(req: Request) -> bool {
	if u8(req.op) > u8(Operation.Reconcile) {
		return false
	}
	has_inputs := req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0
	// The version two contract is a creation choice. Models, profiles,
	// monitoring, catalog selection and prompt repair are not part of it.
	if req.pause_uncertain && (req.op != .Run || len(req.allow_model) != 0 || req.profile_mode ||
	   req.progress.enabled || req.has_snapshot || req.prompt != {}) {
		return false
	}
	if req.prompt != {} && (req.has_snapshot || has_inputs) {
		return false
	}
	if req.verb != operation_name(req.op) {
		return false
	}
	if req.containers && !container_request_ok(req) {
		return false
	}
	if req.commands {
		if !step_modes_ok(req) || !root_spelling_ok(req.command_dir) {
			return false
		}
	} else if len(req.command_dir) != 0 {
		return false
	}
	if !state_request_ok(req) {
		return false
	}
	if req.git.on {
		if !step_modes_ok(req) || !root_spelling_ok(req.git.repo) || !git_paths_apart(req.git.repo, req.root) {
			return false
		}
	} else if req.git.push || len(req.git.repo) != 0 {
		return false
	}
	if !plugin_request_ok(req) {
		return false
	}
	if !workflows_request_ok(req) || !media_request_ok(req) {return false}
	if !watch_request_valid(req) {
		return false
	}
	if !progress_request_valid(req) || !prompt_request_valid(req) {
		return false
	}
	if !root_spelling_ok(req.root) || req.run_id == 0 || !catalog_request_ok(req) || !native_request_ok(req) {
		return false
	}
	if !window_request_valid(req) {
		return false
	}
	// The window route never sees the catalog alternative or its inputs.
	if req.durable_window && (req.has_snapshot || has_inputs) {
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
	if _, pinned := req.selected.?; pinned && req.op != .Cancel {return false}
	switch req.op {
	case .Run:
		if !req.has_snapshot && (len(req.file) == 0 || !no_nul(req.file)) {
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
	case .Reconcile:
		args := req.reconcile
		if len(req.file) != 0 || args.head_revision == 0 || args.dispatch_revision == 0 {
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

// The typed HTTP entry. It carries no control guard and never observes.
@(private)
execute_in :: proc(req: Request, platform: Platform, a: mem.Allocator, out: ^Report, typed: ^Http_Input) -> int {
	return execute_with(req, platform, a, out, nil, false, typed)
}

// Compatibility signature for the control and typed routes. It never carries
// a catalog.
@(private)
execute_with :: proc(
	req: Request, platform: Platform, a: mem.Allocator, out: ^Report, guard: ^Control_Guard,
	observer := false, typed: ^Http_Input = nil, expected: Maybe(u64) = nil,
) -> int {
	return execute_with_host(req, platform, nil, a, out, guard, observer, typed, expected)
}

// Typed entry for a catalog start. The adapter must be complete and the
// request must name a snapshot. The adapter and request are borrowed for the
// call. No other route reaches the catalog alternative.
// lifetime: capture is optional caller-owned storage borrowed through return.
@(private)
execute_catalog :: proc(
	req: Request, host: ^Catalog_Host, platform: Platform, a: mem.Allocator, out: ^Report,
	capture: ^Named_Commit = nil,
) -> int {
	if !catalog_host_complete(host) {
		if capture != nil {capture^ = {}}
		out^ = {}
		out.verb = req.verb
		out.op = req.op
		report_error(out, "usage")
		return 2
	}
	return execute_with_host(req, platform, host, a, out, nil, capture = capture)
}

@(private)
execute_with_host :: proc(
	req: Request, platform: Platform, cat: ^Catalog_Host, a: mem.Allocator, out: ^Report,
	guard: ^Control_Guard, observer := false, typed: ^Http_Input = nil, expected: Maybe(u64) = nil,
	call: ^Call_Frame = nil, effective: ^Effective_Launch = nil, mixed_launch: ^Launch_Run = nil,
	instance_parent: Instance_Root_Pin = {},
	desktop_cancel: ^Desktop_Catalog_Pin = nil,
	request_cancel_only := false,
	capture: ^Named_Commit = nil,
) -> int {
	if capture != nil {capture^ = {}}
	out^ = {}
	out.kind = .None
	out.verb = req.verb
	out.op = req.op
	if !validate_request(req) || req.has_snapshot != (cat != nil) ||
	   (req.media_grant != "" && effective != nil) ||
	   (req.native != {} || req.media_grant != "") && (typed != nil || guard != nil || call != nil) {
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
	s.desktop_cancel = desktop_cancel
	s.cat = cat
	s.out = out
	s.guard = guard
	s.observer = observer
	s.typed = typed
	s.effective_values = effective
	s.mixed_launch = mixed_launch
	s.instance_parent = instance_parent
	s.request_cancel_only = request_cancel_only
	if call != nil {s.calls = {tree = call.tree, frame = call}}
	s.expected = expected
	s.root_fd = -1
	s.host_fd = -1
	s.lock_fd = -1
	s.clock_ctx = {platform = platform}
	pending: Named_Commit
	execute_session(s, out, &pending if capture != nil else nil)
	// Joins the workers first. The exit is decided only after every release.
	fresh := s.fresh_terminal && (req.op == .Run || req.op == .Resume || req.op == .Continue) &&
	         out.kind == .View_Report && !out.has_unknown
	if !cleanup_session(s) {out.cleanup_failed = true}
	out.fresh_terminal = fresh && !out.cleanup_failed
	if capture != nil && !out.cleanup_failed {capture^ = pending}
	return exit_for_report(out)
}

@(private)
execute_session :: proc(s: ^Session, out: ^Report, capture: ^Named_Commit) {
	a, req := s.a, s.req
	serr: mem.Allocator_Error
	s.ws_a, serr = new(rs.Workspace, a)
	if serr != nil {
		report_error(out, "out_of_memory")
		return
	}
	s.ws_b, serr = new(rs.Workspace, a)
	if serr != nil {
		report_error(out, "out_of_memory")
		return
	}
	s.input_copy, serr = make([]u8, fr.MAX_JOINED_BYTES, a)
	if serr != nil {
		report_error(out, "out_of_memory")
		return
	}
	s.result_ctx.host_fd = -1
	switch req.op {
	case .Run:
		execute_run(s, out, capture)
	case .Status, .Cancel, .Resume, .Continue, .Reconcile:
		execute_reopen(s, out)
		if s.guard != nil { control_confirm(s, out) }
	case .Model_Inspect, .Model_Set:
		report_error(out, "usage")
	}
	call_capture(s) // does nothing without a caller
}

// Arms the stop signals of this session once; cleanup_session disarms them
// once. False reports the refusal.
@(private)
arm_signals :: proc(s: ^Session, out: ^Report) -> bool {
	if s.armed || s.platform.arm == nil {return true}
	if !s.platform.arm(s.platform.ctx) {
		report_error(out, "io")
		return false
	}
	s.armed = true
	return true
}

// Releases the session. False when an owner or a descriptor did not close.
@(private)
cleanup_session :: proc(s: ^Session) -> (released: bool) {
	a := s.a
	if s.pool != nil {
		fr.effect_pool_destroy(s.pool)
		mem.zero_explicit(s.pool, size_of(fr.Effect_Pool))
		free(s.pool, a)
		s.pool = nil
	}
	// A callee session reports its failed release through the shared tree.
	if s.calls.frame == nil && s.calls.tree != nil && sync.atomic_load(&s.calls.tree.cleanup_failed) {
		s.cleanup_failed = true
	}
	effective_release(&s.reopened_effective)
	// The command and step slots are only borrowed by joined workers.
	command_release(s)
	container_release(s)
	step_hosts_release(s)
	mem.dynamic_arena_destroy(&s.media.arena)
	plugin_release(s)
	// Every child that borrowed the list is joined.
	delete(s.targets)
	s.targets = nil
	// Release progress state only after the pool has joined every worker.
	progress_release(s)
	prompt_release(s)
	// Every worker is joined by now. The turn state outlives them.
	if s.http != nil {
		fr.turn_host_terminate(s.http)
		fr.turn_host_release(s.http, a)
		s.http = nil
		s.http_on = false
	}
	_ = session_close_owner(s)
	if s.armed {
		if s.platform.disarm != nil {
			s.platform.disarm(s.platform.ctx)
		}
		s.armed = false
	}
	if s.lock_fd >= 0 {
		model_unlock(s)
		_ = session_close_fd(s, &s.lock_fd)
	}
	_ = session_close_fd(s, &s.host_fd)
	_ = session_close_fd(s, &s.root_fd)
	// Runstore resources first, then the catalog selection, so the release
	// order is the reverse of the acquisition order. Every exit that never
	// reached st.create refuses the run, so a release failure adds nothing.
	_ = catalog_release(s)
	mem.zero_explicit(&s.cat_snap, size_of(s.cat_snap))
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
	released = !s.cleanup_failed
	mem.zero_explicit(s, size_of(Session))
	free(s, a)
	return
}

@(private)
acquire_owner :: proc(s: ^Session) -> st.Status {
	s.owner = {}
	tok, ist := st.acquire(&s.owner, s.root_fd, s.device, s.inode)
	if ist.reason == .None {
		s.token = tok
		s.owner_live = true
		session_arm_owner(s)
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
		session_arm_owner(s)
	}
	return ist
}

// The owner for the first attempt and every retry of a cancel. With a selected
// plan a missing permanent lock is Missing and is never created.
@(private)
acquire_cancel_owner :: proc(s: ^Session) -> st.Status {
	if _, selected := s.req.selected.?; selected {return acquire_existing_owner(s)}
	return acquire_owner(s)
}

@(private)
make_pool :: proc(s: ^Session, start_ms: u64, budget_ms: u64) -> bool {
	pool, err := new(fr.Effect_Pool, s.a)
	if err != nil || pool == nil {
		return false
	}
	s.pool = pool
	if !fr.effect_pool_create(pool, s.a, s.identity.run_id, start_ms, budget_ms, session_clock_now, &s.clock_ctx, session_clock_sample) {
		return false
	}
	if s.effective_values != nil {effective_configure_pool(s)}
	return true
}

// Holds the exclusive owner and opens the private host directory for creation.
@(private)
reserve_create :: proc(s: ^Session, out: ^Report, now: u64) -> bool {
	req := s.req
	if !make_pool(s, now, req.deadline_ms) {
		report_error(out, "out_of_memory")
		return false
	}
	if s.effective_values != nil {
		when RUNHOST_DRIVER {st.probe_cut("effective_prelock")}
		if !effective_prelock(s) {
			report_error(out, "denied")
			return false
		}
	}
	ist := acquire_owner(s)
	if ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return false
	}
	idname := id_hex(req.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	hname := string(hname_arr[:])
	idname_s := string(idname[:])
	when RUNHOST_DRIVER {driver_peek(s.root_fd)}
	host_state := observe_name(s.root_fd, hname)
	run_state := observe_name(s.root_fd, idname_s)
	when RUNHOST_DRIVER {st.probe_cut("observed")}
	// Revalidate authority after the observations and before the first mkdir.
	bound := st.owner_bound(&s.owner, s.token)
	authority: Reservation_Authority = .Verified if bound == .None else .Unverified
	if !reservation_permitted(authority, host_state, run_state) {
		set_store_error(out, bound if bound != .None else .Stale, .Reserve)
		return false
	}
	// Launch only: the one final decision, under the owner, after both absences.
	allowed := true
	if s.mixed_launch != nil {
		allowed = launch_commit(s.mixed_launch, s.device, s.inode, s)
	} else if s.platform.before_create != nil {
		allowed = s.platform.before_create(s.platform.ctx, s.device, s.inode)
	}
	if !allowed {
		report_error(out, "denied")
		return false
	}
	host_fd, mreason := make_host_dir(s.root_fd, hname)
	if mreason != .None {
		set_store_error(out, mreason, .Reserve)
		return false
	}
	s.host_fd = host_fd
	if s.platform.after_create != nil { s.platform.after_create(s.platform.ctx) }
	when RUNHOST_DRIVER {st.probe_cut("synced_host")}
	return true
}

@(private)
execute_run :: proc(s: ^Session, out: ^Report, capture: ^Named_Commit) {
	req := s.req
	// A file is snapshotted once. A catalog start reads no file.
	if !req.has_snapshot {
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
		if req.watch != {} {
			watch_create(s)
			return
		}
		if req.durable_window {
			// Own pin, binding and driver. Never the legacy compile or create.
			// The window path has no typed manifest check, so typed input stops here.
			if s.typed != nil {
				report_error(out, "denied")
				return
			}
			window_run(s, out)
			return
		}
	}
	supplied := req.has_grant || req.profile_mode
	typed := s.typed != nil
	ad: Admitted
	qplan: ^fr.Plan
	acode: string
	if req.has_snapshot {
		// Every supplied launch authority is checked before the catalog is
		// opened, so a refusal here holds and commits nothing.
		if !catalog_grant_preflight(req) {
			report_error(out, "denied")
			return
		}
		// Catalog first, runstore later. The selection stays held until the
		// journal is published or the run is refused.
		if code := catalog_select(s); len(code) != 0 {
			report_error(out, code)
			return
		}
		catalog_cut(CATALOG_CUT_AFTER_SELECT)
		ad, acode = admit_catalog_source(s.source, input_view(&s.req.inputs), supplied, req.native != {}, s.a)
	} else if s.effective_values != nil {
		ad, acode = admit_effective(s.source, s.effective_values, supplied, s.a)
	} else {
		if req.media_grant != "" {
			ad, acode = admit_media_source(s.source, s.a)
		} else if s.calls.frame != nil {
			ad, acode = admit_bound(s.source, s.calls.frame.bindings[:s.calls.frame.n_bindings], s.a)
		} else {
			ad, qplan, acode = admit_or_question(s.source, supplied || typed, s.a, command = req.commands, workflow = req.workflows)
		}
	}
	if len(acode) != 0 {
		report_error(out, acode)
		return
	}
	s.admitted = ad
	s.qplan = qplan
	if req.has_snapshot {
		s.is_catalog = true
		if !catalog_plan_matches(s) {
			report_error(out, "corrupt")
			return
		}
	}
	s.is_native = s.is_catalog && s.admitted.natives != 0
	if s.is_native != (req.native != {}) {report_error(out, "denied"); return}
	plan := qplan if qplan != nil else admitted_plan(&s.admitted)
	s.plan = plan
	s.rule = ACCESS_CREATE_RULE
	apply_access_rule(plan, s.rule)
	// Sleep, data and command steps need version 4 records, which the other run
	// modes do not write. Refused before anything durable exists.
	if fr.plan_versioned(plan) && !s.is_native && !versioned_request_ok(req, s.typed != nil) {
		report_error(out, "denied" if plan_needs(plan) - {.Agent} != {} else "unsupported")
		return
	}
	if req.prompt != {} {
		// The prompt path has no typed manifest check, so typed input stops here.
		if typed {
			report_error(out, "denied")
			return
		}
		// Own binding, journal and pairing. Never the legacy create below.
		prompt_run(s, out)
		return
	}
	// A monitored run starts with one tool-free agent turn at a time. Anything
	// else, including a durable question source, is refused here, before a
	// store, a manifest or a worker exists.
	if req.progress.enabled && (plan_has_question(plan) || !progress_plan_ok(plan)) {
		report_error(out, "unsupported")
		return
	}
	// The version two contract has no question record. A typed question plan is
	// refused before a store or a directory exists.
	if req.pause_uncertain && (s.qplan != nil || plan_has_question(plan)) {
		report_error(out, "usage")
		return
	}
	need, given, admitted := admit_step_tree(s, out, typed)
	if !admitted {return}
	if s.is_native && !native_admit(s) {report_error(out, "denied"); return}
	s.native_live = s.is_native
	s.media.selected = req.media_grant != ""
	if s.media.selected && (!arm_signals(s, out) || !media_preflight(s)) {
		if out.kind != .Error {report_error(out, "denied")}
		return
	}
	// Typed turns give the agent only.
	if typed && given - {.Agent} != {} {
		report_error(out, "denied")
		return
	}
	// Typed HTTP inputs never mix with a local grant, a model switch, a profile
	// catalog, monitored progress or a question plan. The whole plan and manifest
	// are checked here, before any directory, lock, pool or job exists.
	http_fp: [32]u8
	if typed {
		if r := fr.turns_access_check(plan); r.refused {
			report_access(out, r)
			return
		}
		if supplied || req.progress.enabled || req.pause_uncertain || len(req.allow_model) != 0 || qplan != nil || !fr.turn_host_check(plan, s.typed.turns, s.typed.ctx) {
			report_error(out, "denied")
			return
		}
		d, dok := http_manifest_digest(req.run_id, s.typed.turns, s.typed.ctx, s.a)
		if !dok {
			report_error(out, "denied")
			return
		}
		http_fp = d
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
	// Every route that could run an agent must express its level, and this is
	// checked before a directory, store entry or child exists.
	if !typed && refuse_access(s, out, plan) {
		return
	}
	sealed, preflight := seal_step_tree(s, out, given)
	if !preflight {return}
	// Every gate passed, so steps may start. A child was admitted by its root.
	s.authority = need
	s.calls.granted = plan.calls > 0
	// Walk the root and arm signals before creating anything durable.
	root_fd, device, inode, wreason := walk_instance_root(req.root, s.instance_parent)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	s.root_fd = root_fd
	s.device = device
	s.inode = inode
	if !arm_signals(s, out) {return}
	now, ok_now := now_of(s.platform)
	boot, ok_boot := boot_of(s.platform)
	if !ok_now || !ok_boot {
		report_error(out, "clock")
		return
	}
	s.boot = boot
	s.identity = {run_id = req.run_id}
	if typed {
		// A zero start could not be told from a lost clock, and the absolute end
		// must not overflow. Both fail before any durable state exists.
		if now == 0 || req.deadline_ms > max(u64) - now {
			report_error(out, "clock")
			return
		}
		s.http_clock = {platform = s.platform, boot = boot, start_ms = now}
		h, hcode := fr.turn_host_prepare(plan, req.run_id, now + req.deadline_ms, s.typed.turns, s.typed.ctx, s.a)
		if hcode != .None {
			report_error(out, "out_of_memory" if hcode == .Out_Of_Memory else "denied")
			return
		}
		s.http = h
		s.http_on = true
	}
	definition := sha256(s.source)
	fp := native_social_store_seal(s, sealed)
	// Opt-in progress policy: the resolved stall window replaces the literal
	// zero stall input and the binding field commits grant, policy and bound.
	stall_ms: u64
	progress_pol: rc.Policy
	grant_fp: [32]u8
	if s.media.selected {
		if !reserve_create(s, out, now) {return}
		value, staged := media_stage(s, sealed)
		if !staged {report_error(out, "media_stage_failed"); return}
		fp = value
	} else {
		if frame := s.calls.frame; frame != nil && frame.mixed.generation != 0 {
			fp = mixed_claim_hash(frame.mixed,frame.mixed_source,frame.tree.digest,frame.name,sealed)
		}
		if manifest_n > 0 {
			// The binding's fingerprint field commits the whole sealed manifest.
			fp = manifest_commitment(manifest_bytes[:manifest_n])
		}
		if profile_n > 0 {
			fp = profile_manifest_commitment(profile_bytes[:profile_n])
		}
		// With calls, in a root and in a child, the binding holds the digest of the
		// root's callee file, which contains the root's seal.
		if plan.calls > 0 {fp = s.calls.tree.digest}
		grant_fp = fp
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
		if typed {
			// The binding's fingerprint field commits the whole typed manifest.
			fp = http_fp
		}
		if s.effective_values != nil {fp = effective_seal_authority(s, fp)}
	}
	// The plan ceiling (maxIssues) bounds the effective limit and policy.
	// A durable question source and a monitored run (NOKOHST4) keep the
	// legacy contract: no ceiling, no instance pin.
	legacy := s.qplan != nil || req.progress.enabled || req.pause_uncertain
	effective_limit := launch_issue_limit(req.max_steps, s.admitted.max_issues, legacy, s.effective_values != nil)
	kind := Binding_Kind.Ordinary
	if profile_n > 0 {
		kind = .Profile
	} else if manifest_n > 0 {
		kind = .Model
	} else if typed {
		kind = .Http
	}
	base_policy := policy_digest(fp, boot, effective_limit, now, req.deadline_ms, stall_ms, s.rule)
	policy := base_policy
	if !legacy {
		pok: bool
		if s.is_catalog {
			coord, cok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
			if !cok {
				report_error(out, "internal_validate")
				return
			}
			policy, pok = catalog_policy_digest(kind, coord, definition, s.admitted.instance, base_policy, s.is_native)
		} else {
			policy, pok = plan_policy_digest(kind, definition, s.admitted.instance, base_policy)
		}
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
		commands = fr.plan_versioned(plan),
		dynamic_items = fr.plan_dynamic(plan),
	}
	s.header = header
	if !rs.header_valid(header) {
		report_error(out, "invalid_validate")
		return
	}
	binding_bytes: [BINDING_BYTES]u8
	bok: bool
	// The contract is chosen here once and hashed into the binding header.
	// Only the plain legacy binding carries version two. Monitored runs, plan
	// bindings, models, profiles, typed and question sources never take it.
	contract := st.Contract.V2 if req.pause_uncertain else st.Contract.V1
	if contract == .V2 && (req.progress.enabled || s.qplan != nil || profile_n > 0 || manifest_n > 0 || typed) {
		report_error(out, "usage")
		return
	}
	s.contract = contract
	if s.is_catalog {
		binding_bytes, bok = build_binding_catalog(kind, header, boot, fp, s.is_native)
	} else if req.progress.enabled {
		binding_bytes, bok = build_binding_v4(header, boot, fp)
	} else if header.commands {
		binding_bytes, bok = build_binding_command(header, boot, fp)
	} else if !legacy {
		binding_bytes, bok = build_binding_plan(kind, header, boot, fp)
	} else if profile_n > 0 {
		binding_bytes, bok = build_binding_v3(header, boot, fp)
	} else if manifest_n > 0 {
		binding_bytes, bok = build_binding_v2(header, boot, fp)
	} else {
		binding_bytes, bok = build_binding(header, boot, fp, contract)
	}
	if !bok {
		report_error(out, "internal_validate")
		return
	}
	s.binding_bytes = binding_bytes
	if !s.media.selected && !reserve_create(s, out, now) {return}
	host_fd := s.host_fd
	s.result_ctx = {host_fd = host_fd, device = device, identity = s.identity}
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
	if !calls_stage(s, out) {return}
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
	if s.is_catalog {
		catalog_cut(CATALOG_CUT_BEFORE_SNAPSHOT)
		if r := write_immutable(host_fd, SNAPSHOT_FILE_NAME, s.cat_snap[:s.cat_snap_n], device); r != .None {
			set_store_error(out, r, .Stage)
			return
		}
		catalog_cut(CATALOG_CUT_AFTER_SNAPSHOT)
	}
	if e := s.effective_values; e != nil {
		if r := write_immutable(host_fd, EFFECTIVE_NAME, e.record[:e.used], device); r != .None {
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
	if s.is_catalog {
		// Owner, authority and the expected live head, rechecked through the
		// adapter while it still holds the catalog writer.
		if cs := s.cat.revalidate(s.cat.ctx); cs != .Ok {
			report_error(out, catalog_status_code(cs))
			return
		}
		catalog_cut(CATALOG_CUT_BEFORE_CREATE)
	}
	if s.effective_values != nil && !recheck_plan_material(s) {
		report_error(out, "corrupt_validate")
		return
	}
	s.binding = {plan = plan, identity = s.identity, contract = contract}
	result, stamp := st.create(&s.owner, s.token, header, s.binding, s.ws_a)
	model_unlock(s)
	if s.is_catalog {
		catalog_cut(CATALOG_CUT_AFTER_CREATE)
	}
	// Publication is decided. The catalog resources go now, before receipt,
	// recovery or any launch, and never wait on a child.
	released := catalog_release(s)
	if result.status.reason == .Unknown_Commit {
		handle_unknown(s, st.Stamp{}, result)
		return
	}
	if result.status.reason != .None {
		set_store_error(out, result.status.reason, result.status.phase)
		return
	}
	if !released {
		// The run stays committed. It is never launched from this process.
		report_error(out, "catalog_release")
		return
	}
	s.stamp = stamp
	s.head = s.ws_a
	s.scratch = s.ws_b
	hit_barrier(s, .Before_Initial_Receipt)
	when RUNHOST_DRIVER {
		if s.effective_values != nil {st.probe_cut("effective_published")}
	}
	if reason := publish_receipt(s); reason != .None {
		set_store_error(out, reason, .Acknowledge)
		return
	}
	hit_barrier(s, .After_Create)
	drive(s, out)
	if capture != nil {capture^ = named_commit(s, out)}
}

// Reached only after definite create, successful catalog release and initial
// receipt publication. drive reports a terminal view only after the append's
// receipt was acknowledged. Match that view to the still-owned live head.
@(private = "file")
named_commit :: proc(s: ^Session, out: ^Report) -> Named_Commit {
	if !s.is_catalog || s.is_native || s.cat_live || !s.owner_live || s.head == nil ||
	   out.kind != .View_Report || out.has_unknown || !out.view.has_terminal {
		return {}
	}
	kind := catalog_binding_kind(s.binding_bytes[:])
	if kind != .Ordinary && kind != .Model {return {}}
	run_id, terminal, viewed := receipt_view(s)
	stamp := s.stamp
	if !viewed || run_id != s.req.run_id || terminal.cause == .None ||
	   stamp.identity != s.head.header.identity || stamp.identity != s.identity ||
	   stamp.identity != out.view.identity || stamp.identity != terminal.identity ||
	   stamp.revision != s.head.revision || stamp.revision != out.view.revision ||
	   stamp.revision != terminal.revision || stamp.digest != out.view.digest ||
	   terminal != out.view.terminal {
		return {}
	}
	return {valid = true, expected = {
		binding = s.binding_bytes, revision = stamp.revision, chain = stamp.digest,
		run_id = run_id, terminal = terminal,
	}}
}

@(private)
now_of :: proc(platform: Platform) -> (u64, bool) {
	if platform.now_ms == nil {
		return native_sample(platform)
	}
	return platform.now_ms(platform.ctx)
}

// One native clock sample: a single read, and zero is a failed one.
@(private)
native_sample :: proc(platform: Platform) -> (u64, bool) {
	ms := platform.raw_now(platform.ctx) if platform.raw_now != nil else fr.native_now_ms()
	return ms, ms != 0
}

// The CLI sample: the native one, valid only with a readable boot session.
@(private)
cli_sample :: proc(platform: Platform, boot: proc() -> ([16]u8, bool)) -> (u64, bool) {
	_, booted := boot()
	ms, read := native_sample(platform)
	return ms, booted && read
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
	// A historical observation never publishes a partial view. A catalog
	// binding that failed verification, source recompilation or a required
	// input never discloses a summary either. One redacted error only.
	if s.historical || s.is_catalog {
		report_error(out, code)
		return
	}
	out.summary = s.summary
	report_error(out, code)
	out.kind = .Structural_Report
}

@(private)
execute_reopen :: proc(s: ^Session, out: ^Report, existing_only := false) {
	req := s.req
	root_fd, device, inode, wreason := walk_instance_root(req.root, s.instance_parent)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	s.root_fd = root_fd
	s.device = device
	s.inode = inode
	if s.desktop_cancel != nil && (s.desktop_cancel.device != device || s.desktop_cancel.inode != inode) {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	if s.guard != nil && !control_lock_exists(s) {
		set_store_error(out, .Missing, .Acquire)
		return
	}
	ist: st.Status
	if existing_only || (req.summary && req.op == .Status) || effective_owner_required(s) {
		ist = acquire_existing_owner(s)
	} else if history_caller(s.observer, s.guard != nil, req.op) {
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
		// A cancel of a selected plan must not create the lock either: a foreign
		// binding under this id has to stay exactly as it was.
		ist = acquire_cancel_owner(s)
	}
	if ist.reason == .Busy && req.op == .Cancel && s.guard == nil {
		if !cancel_busy(s, out) {
			return
		}
		ist = st.Status{reason = .None}
		_ = session_close_fd(s, &s.host_fd)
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
	// Under the owner, before any binding route and before any write. A busy
	// cancel reads the binding again here, under the owner it then holds.
	if !selected_binding_ok(req, binding_buf[:]) || !desktop_cancel_binding(s, host_fd, binding_buf[:]) {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	if binding_is_review(binding_buf[:]) {
		report_error(out, REVIEW_BINDING_REJECTED)
		return
	}
	if watch_binding_mode(binding_buf[:]) != .Off {
		watch_reopen(s, binding_buf)
		return
	}
	if req.watch_grant {
		report_error(out, "denied")
		return
	}
	if req.media_grant != "" {
		kind, version := binding_class(binding_buf[:])
		if kind != .Ordinary || version != .Plan_1 {report_error(out, "denied"); return}
	}
	// An explicit repair never falls through to a legacy or monitored resume.
	if req.prompt != {} && !binding_is_v5(binding_buf[:]) {
		report_error(out, "unsupported")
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
		// before any write. Typed input has no window manifest check either.
		if s.guard != nil || s.typed != nil {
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
	// The prompt repair version has its own paired open and no legacy fallback.
	if binding_is_v5(binding_buf[:]) {
		// No reconcile, typed manifest or catalog input exists on this path.
		if req.op == .Reconcile {
			set_store_error(out, .Unsupported, .Validate)
			return
		}
		if s.typed != nil {
			report_error(out, "denied")
			return
		}
		if req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0 {
			report_error(out, "usage")
			return
		}
		// The prompt host opens its own owner and descriptors. A release that
		// fails here stops before anything is opened, repaired or launched.
		if req.prompt != {} {
			if !session_release_store(s) {
				set_store_error(out, .IO, .Acquire)
				return
			}
			prompt_resume(s, out)
			return
		}
		if !session_close_owner(s) {
			set_store_error(out, .IO, .Acquire)
			return
		}
		prompt_session(s, out)
		return
	}
	// A derived child never reopens as an ordinary entry run and a plain or plan
	// binding never reaches the derived hook. verify_binding_any picks exactly
	// one path from the magic and refuses everything else. A catalog binding
	// uses its own pinned verifier and reads no mutable catalog data.
	derived := binding_is_derived(binding_buf[:])
	info: Binding_Info
	pin: Maybe([32]u8)
	vreason: st.Reason
	if catalog_binding_kind(binding_buf[:]) != .Invalid {
		info, pin, vreason = verify_catalog_binding(s, host_fd, device, binding_buf[:])
	} else {
		info, pin, vreason = verify_binding_any(host_fd, device, &binding_buf)
	}
	if vreason != .None {
		set_store_error(out, vreason, .Validate)
		return
	}
	if req.native != {} && !s.is_native || s.is_native && (s.typed != nil || s.guard != nil) {
		report_error(out, "denied"); return
	}
	header, boot, fp := info.header, info.boot, info.fingerprint
	// The catalog verifier already refused any contract but version one.
	contract := st.Contract.V1
	if !s.is_catalog {
		_, _, _, declared, dok := decode_binding_contract(binding_buf[:])
		if !dok {
			set_store_error(out, .Corrupt, .Validate)
			return
		}
		contract = declared
	}
	if header.identity.run_id != req.run_id {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	// Inputs are for catalog bindings only. Anything else refuses them.
	if !s.is_catalog && (req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0) {
		report_error(out, "usage")
		return
	}
	if stored, has := pin.?; has {
		s.has_pin = true
		s.pin = stored
	}
	// The hashed header selects the contract. Only the plain legacy binding may
	// carry version two. Plan, derived, model, profile and monitored bindings
	// never do, so a mixed binding is refused before any effect.
	if contract == .V2 && (info.kind != .Ordinary || info.version != .Legacy || derived || header.monitored) {
		set_store_error(out, .Unsupported, .Validate)
		return
	}
	if req.op == .Reconcile && contract != .V2 {
		set_store_error(out, .Unsupported, .Validate)
		return
	}
	s.contract = contract
	s.boot = boot
	s.binding_fp = fp
	s.binding_bytes = binding_buf
	s.identity = header.identity
	s.header = header
	s.result_ctx = {host_fd = host_fd, device = device, identity = s.identity}
	if info.kind == .Model {
		// A required manifest that is missing or drifted fails closed even
		// for status and safety-only recovery.
		if r := model_open(s, fp); r != .None {
			set_store_error(out, r, .Validate)
			return
		}
	}
	// Historical reads exist only for the original profile magics. A catalog
	// profile binding always takes the ordinary profile open.
	history: History_Evidence
	if info.kind == .Profile {
		if binding_is_v3(binding_buf[:]) && history_caller(s.observer, s.guard != nil, req.op) && history_binding(info.kind, info.version) {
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
	bound_values, values_reason := effective_open(s)
	if values_reason != .None || (bound_values && (s.is_catalog || info.version != .Plan_1 ||
	   info.kind != .Ordinary || header.deadline_ms != s.effective_values.input.options.deadline_ms ||
	   info.fingerprint != effective_fingerprint(s.effective_values) || !effective_identity_matches(s))) {
		mem.zero_slice(source_buf)
		delete(source_buf, s.a)
		structural(s, out, "corrupt_validate")
		return
	}
	if summary_allowed(s) {
		required, code := summary_requires_inputs(s, source_buf[:sn])
		if required || code != "" {
			mem.zero_explicit(raw_data(source_buf), len(source_buf))
			delete(source_buf, s.a)
			if code != "" {
				structural(s, out, code)
			} else {
				fill_summary(s, out)
			}
			return
		}
	}
	if !media_load_manifest(s, info, derived) || (bound_values && s.media.selected) {
		mem.zero_explicit(raw_data(source_buf), len(source_buf))
		delete(source_buf, s.a)
		structural(s, out, "corrupt_validate")
		return
	}
	ad: Admitted
	qplan: ^fr.Plan
	acode: string
	if s.media.selected {
		ad, acode = admit_media_source(source_buf[:sn], s.a)
	} else if s.is_catalog {
		// Frozen bytes recompiled with the resupplied inputs. No catalog read.
		ad, acode = admit_catalog_source(source_buf[:sn], input_view(&s.req.inputs), true, s.is_native, s.a)
	} else if bound_values {
		ad, acode = admit_effective(source_buf[:sn], s.effective_values, true, s.a)
	} else if s.calls.frame != nil {
		ad, acode = admit_bound(source_buf[:sn], s.calls.frame.bindings[:s.calls.frame.n_bindings], s.a)
	} else {
		ad, qplan, acode = admit_or_question(source_buf[:sn], true, s.a, info.version, info.header.commands)
	}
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
	if (bound_values && header.limit != s.admitted.max_issues) ||
	   (info.version == .Plan_1 && header.limit > s.admitted.max_issues) {
		structural(s, out, "corrupt_validate")
		return
	}
	if summary_allowed(s) && inputs_differ(s) {
		fill_summary(s, out)
		return
	}
	if pr := check_admitted_pin(info, pin, &s.admitted); pr != .None {
		structural(s, out, store_reason_name(pr))
		return
	}
	if s.is_catalog && (!catalog_reopen_matches(s) || s.is_native != (s.admitted.natives != 0)) {
		structural(s, out, "corrupt_validate")
		return
	}
	plan := qplan if qplan != nil else admitted_plan(&s.admitted)
	s.plan = plan
	if !media_binding_ok(s, fp) {
		structural(s, out, "corrupt_validate")
		return
	}
	if bound_values && req.has_grant {
		expected := request_given(&s.req, false)
		seal, ok := session_seal(s, expected)
		if !ok || seal != s.effective_values.grant_seal || !effective_grant_matches(s.effective_values, &req.grant) {
			report_error(out, "denied")
			return
		}
	}
	if header.commands != fr.plan_versioned(plan) || header.dynamic_items != fr.plan_dynamic(plan) {
		structural(s, out, "corrupt_validate")
		return
	}
	if !calls_reopen(s, out) {return}
	// The record generation that admitted this run, never the current one.
	s.rule = info.rule
	apply_access_rule(plan, s.rule)
	// Source and pin are frozen bytes. Recheck them once hydration is done.
	if !recheck_plan_material(s) {
		structural(s, out, "corrupt_validate")
		return
	}
	// Typed reopen recomputes the whole supplied manifest before recovery or any
	// mutation, even for a terminal head. A missing, changed or foreign binding
	// fails closed. No fresh HTTP right is created here: the grant gate below has
	// no matching legacy grant, so only read-only inspection, cancellation and
	// safety-only recovery remain.
	if s.typed != nil {
		d, dok := http_manifest_digest(req.run_id, s.typed.turns, s.typed.ctx, s.a)
		if info.kind != .Http || req.has_grant || req.profile_mode || len(req.allow_model) != 0 || !dok || d != fp ||
		   !fr.turn_host_check(plan, s.typed.turns, s.typed.ctx) {
			report_error(out, "denied")
			return
		}
	}
	s.plan_mask = agent_mask(plan)
	s.binding = {plan = plan, identity = s.identity, contract = contract}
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
	if !mixed_history(s,out,false) {return}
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
	// The caller fence is compared with the rebuilt head under this owner, after
	// the evidence checks and before any repair, recovery, write or launch.
	if library_route(.Resume, {well_formed = true, expected = s.expected, observed = u64(stamp.revision)}) == .Refuse {
		report_error(out, "stale_revision")
		return
	}
	if s.is_native && req.op == .Resume && req.native == {} && native_social_plan(&s.admitted.handle) {
		report_error(out, "denied")
		return
	}
	if s.is_native && req.native != {} {
		if !native_admit(s) {report_error(out, "denied"); return}
		seal, ok := session_seal(s, {})
		if !ok || native_social_store_seal(s, seal) != fp {report_error(out, "denied"); return}
	}
	if s.media.selected && req.media_grant != "" && !media_reopen_grant(s) {
		report_error(out, "denied")
		return
	}
	if is_terminal(s) {
		if req.op == .Resume && req.native == {} && s.is_native &&
		   (native_gmail_plan(&s.admitted.handle) || native_service_plan(&s.admitted.handle)) {
			report_error(out, "denied")
			return
		}
		if req.op == .Continue {
			// A finished run has no question left. Nothing is committed.
			report_error(out, "stale_question")
			return
		}
		if req.op == .Reconcile {
			// A repeated or late decision never appends or repairs here.
			set_store_error(out, .Frozen, .Validate)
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
	if req.op == .Resume || req.op == .Continue || req.op == .Reconcile {
		sample, lost = current_sample(s)
		have_sample = true
		// A failure decision always needs fresh matching authority. Only a
		// resume and a continue consider the safety-only sample.
		safety := req.op != .Reconcile && safety_only(s, sample, lost)
		need := tree_need(s)
		given := request_given(&s.req, false)
		// A foreign authority is refused first, whatever else holds.
		if extra := given - need; extra != {} {
			report_error(out, "denied")
			return
		}
		same_seal := false
		if given == need && given != {} {
			if s.profile_on {
				// Fresh authority: the complete original profile grant must
				// reproduce the sealed catalog, default and every launch
				// fingerprint, including entries no step currently uses.
				same_seal = req.profile_mode && profile_resume_authorizes(&s.pmanifest, req, &s.pgrants, &s.pfr)
			} else if s.model_on {
				// Fresh authority: the complete original group plus the one
				// alternate must reproduce both sealed fingerprints.
				same_seal = !req.profile_mode && req.has_grant && fr.grant_valid(&req.grant) &&
					manifest_authorizes(&s.manifest, req.grant, req.allow_model)
			} else if s.progress_on {
				// Fresh authority must reproduce the grant sealed in the manifest.
				// The binding field commits it together with the policy.
				same_seal = !req.profile_mode && req.has_grant && fr.grant_valid(&req.grant) &&
					grant_fingerprint(true, req.grant) == s.mon.manifest.grant && len(req.allow_model) == 0
			} else if plain_request(&s.req) {
				// Resolve what the seal covers. A failure refuses with its own
				// code and writes nothing.
				root_needs := s.calls.frame == nil && .Container in need
				if (root_needs || plan.containers > 0) && !container_endpoint(s, out) {return}
				if !plugin_resolve(s, out) {return}
				if .Plugin in need && !calls_targets(s, out) {return}
				if !step_targets(s, out) {return}
				if !own_seal(s) {
					// The digest compared in calls_reopen and the root's match
					// cover a child with calls.
					same_seal = true
				} else {
					value, ok := session_seal(s, given)
					sealed := fp
					if e := s.effective_values; e != nil {sealed = e.grant_seal}
					if s.calls.frame == nil && s.calls.tree != nil {sealed = s.calls.tree.callees.grant}
					same_seal = ok && value == sealed && effective_grant_matches(s.effective_values, &req.grant)
				}
			}
		}
		verdict, live := sg.admit_resume(need, given, same_seal, safety)
		if s.is_native {
			matching := req.native != {} && s.native_identity != {}
			verdict = native_resume_verdict(req.native != {}, matching, safety)
			s.native_live = verdict == .Granted
		}
		if s.media.selected {
			if verdict != .Granted || req.op != .Resume {
				report_error(out, "denied")
				return
			}
			verdict = native_resume_verdict(req.media_grant != "", s.media.config.identity != {}, safety)
			s.media.live = verdict == .Granted
		}
		launches := need != {} || plan.calls > 0 || s.is_native || s.media.selected
		pending := rs.wait_is_pending(s.head)
		if verdict == .Granted && !safety && !mixed_history(s,out,true) {return}
		switch resume_gate(req.op, given, verdict, launches, pending, safety) {
		case .Refuse:
			report_error(out, verdict_code(verdict))
			return
		case .Show:
			// A live pending wait is only redisplayed: nothing is committed.
			if s.guard != nil && !control_admit(s) {
				report_error(out, "denied")
				return
			}
			fill_view(s, out)
			return
		case .Proceed:
		}
		if req.op == .Resume && s.is_native && verdict == .Granted && s.native_live &&
		   !safety && !native_resume_admission(s) {
			report_error(out, "denied")
			return
		}
		if verdict == .Granted && launches {
			s.has_grant = plan.agents > 0
			if s.profile_on {
				def_slot, _ := ms.catalog_target(s.pmanifest.catalog, s.pmanifest.catalog.default)
				s.grant = s.pfr[int(def_slot)]
			} else {
				if plan.agents > 0 {s.grant = req.grant}
				if s.model_on {
					s.alt_grant = req.grant
					s.alt_grant.model = req.allow_model
				}
			}
			// Before any recovery write or child.
			if refuse_access(s, out, plan) {
				return
			}
			// Leftovers are removed before any recovery write, so a repeat
			// follows a confirmed absence. A safety resume checks only what the
			// removal needs.
			// A signal ends the probes of a live root resume or continue. The
			// cancellation, joined with its guard, is no refusal: the stop goes on
			// to a safety recovery, which checks nothing more and repeats nothing.
			s.recovers_stop = req.op != .Reconcile && !safety && s.calls.frame == nil
			if s.recovers_stop {s.stops_probes = true}
			ready := step_preflight(s, out, !safety)
			stopped := s.recovers_stop && s.probe_stopped
			if s.recovers_stop {s.stops_probes, s.recovers_stop = false, false}
			if !ready && !stopped {return}
			// The removal observes no stop and precedes every recovery write.
			if plan.containers > 0 && !container_sweep(s, out) {return}
			// The stop seen in a probe is retained for the sample below.
			if stopped {s.force_cancel = true}
			// The engine probes and the sweep take time. A resume or continue
			// that began live samples again, so that a stop which arrived
			// meanwhile reaches the recovery and nothing is authorized. An
			// earlier safety-only sample is the one that stays.
			if req.op != .Reconcile && !safety && .Container in need {
				sample, lost = current_sample(s)
				if safety_only(s, sample, lost) {safety, live = true, {}}
			}
			if s.calls.frame == nil && s.calls.tree != nil {
				s.calls.tree.endpoint = s.container.endpoint
				s.calls.tree.targets = s.targets[:]
			}
			s.authority = live
			s.calls.granted = plan.calls > 0 && !safety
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
	if req.op == .Reconcile {
		reconcile_run(s, sample, out)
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
	// A dispatched command that may repeat is no reason to decide without a grant.
	g := rs.decide_priority(s.head.header, s.head.last_ms, rs.active_view(s.head), sample, false, !rs.can_repeat(s.head, s.plan))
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
	if catalog_native_binding(binding_buf[:]) && (s.typed != nil || s.guard != nil) {
		report_error(out, "denied")
		return false
	}
	// Before the marker, which goes into the directory these bytes came from.
	if !selected_binding_ok(req, binding_buf[:]) || !desktop_cancel_binding(s, host_fd, binding_buf[:]) {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return false
	}
	if binding_is_review(binding_buf[:]) {
		report_error(out, REVIEW_BINDING_REJECTED)
		return false
	}
	if watch_binding_mode(binding_buf[:]) != .Off {
		if s.typed != nil || s.guard != nil || !watch_cancel_binding(s, binding_buf[:]) {
			set_store_error(out, .Policy, .Validate)
			return false
		}
		return cancel_mark_and_wait(s, out, host_fd)
	}
	// The prompt repair version verifies one stable committed snapshot, with its
	// source and images, before the marker is placed.
	if binding_is_v5(binding_buf[:]) {
		if !window_mode_agrees(req, .Legacy) || s.guard != nil || req.profile_mode || len(req.allow_model) != 0 {
			set_store_error(out, .Policy, .Validate)
			return false
		}
		if r := prompt_snapshot_verify(s.root_fd, host_fd, s.device, req.run_id, s.a); r != .None {
			set_store_error(out, r, .Validate)
			return false
		}
		return cancel_mark_and_wait(s, out, host_fd)
	}
	if binding_is_window(binding_buf[:]) {
		header, boot, fp, ok := decode_window_binding(binding_buf[:])
		if !ok || header.identity.run_id != req.run_id || !window_mode_agrees(req, .Window) {
			set_store_error(out, .Corrupt, .Validate)
			return false
		}
		// Refused before any window pin read. No marker is placed.
		if s.typed != nil {
			report_error(out, "denied")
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
		catalog_kind := catalog_binding_kind(binding_buf[:])
		info: Binding_Info
		vreason: st.Reason
		catalog_pin: [32]u8
		catalog_snap: [CATALOG_SNAPSHOT_MAX]u8
		catalog_n: int
		switch catalog_kind {
		case .Ordinary:
			info, catalog_pin, catalog_n, vreason = read_catalog_binding(host_fd, s.device, binding_buf[:], &catalog_snap)
		case .Invalid:
			// Derived children use the shared hook. Plain bindings never reach it.
			info, _, vreason = verify_binding_any(host_fd, s.device, &binding_buf)
		case .Model, .Profile, .Monitored, .Http:
			// These catalog modes require separate sealed-manifest verification.
			vreason = .Corrupt
		}
		if vreason != .None {
			set_store_error(out, vreason, .Validate)
			return false
		}
		header, boot, fp := info.header, info.boot, info.fingerprint
		if header.identity.run_id != req.run_id || !window_mode_agrees(req, .Legacy) {
			set_store_error(out, .Corrupt, .Validate)
			return false
		}
		// A typed cancellation of a live run proves the same manifest first. No
		// marker is placed for a foreign, changed or mixed HTTP binding.
		if s.typed != nil {
			d, dok := http_manifest_digest(req.run_id, s.typed.turns, s.typed.ctx, s.a)
			if info.kind != .Http || req.has_grant || req.profile_mode || len(req.allow_model) != 0 || !dok || d != fp {
				report_error(out, "denied")
				return false
			}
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
			// No marker after a probe that did not close.
			if !release_fd(s.platform.release_probe, lock_fd) {
				set_store_error(out, .IO, .Validate)
				return false
			}
		}
		if !progress_mode_ok(binding_buf[:], header) {
			set_store_error(out, .Corrupt, .Validate)
			return false
		}
		if r := progress_open(s, binding_buf[:], fp); r != .None {
			set_store_error(out, r, .Validate)
			return false
		}
		if catalog_kind == .Ordinary {
			status := verify_catalog_cancel_target(s, hname, &binding_buf, info, catalog_pin, catalog_snap[:catalog_n])
			if status.reason != .None {
				set_store_error(out, status.reason, status.phase)
				return false
			}
		}
	}
	return cancel_mark_and_wait(s, out, host_fd)
}

// Place the marker under an already verified host directory and wait for the
// owner.
@(private)
cancel_mark_and_wait :: proc(s: ^Session, out: ^Report, host_fd: i32) -> bool {
	// The matching journal directory must exist; the marker carries no
	// authority to write the journal itself.
	idname := id_hex(s.req.run_id)
	idname_s := string(idname[:])
	jfd, jreason := open_named_dir(s.root_fd, idname_s)
	if jreason != .None {
		set_store_error(out, jreason, .Read)
		return false
	}
	if !release_fd(s.platform.release_probe, jfd) {
		set_store_error(out, .IO, .Read)
		return false
	}
	if r := place_cancel_marker(host_fd, s.device); r != .None {
		set_store_error(out, r, .Stage)
		return false
	}
	if s.request_cancel_only && s.req.selected != nil && s.instance_parent.inode != 0 {
		out.kind = .Pending_Cancel
		return false
	}
	// Retry acquisition up to 50 times at 20 ms intervals.
	for _ in 0 ..< 50 {
		if s.platform.wait_ms != nil {
			s.platform.wait_ms(s.platform.ctx, 20)
		} else {
			fr.native_wait_ms(20)
		}
		ist := acquire_cancel_owner(s)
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

// The operator's one failure decision for a paused version two run. The owner
// is fresh, the grant matched and the head was rebuilt under this owner. The
// store rereads the selected image and checks the Dispatch frame, its chain
// digest and the operation ID before anything is written. The sample is the
// one taken at the grant gate, so a stop that already won also wins here and
// freezes its own cause. No worker is started and none is waited for.
@(private)
reconcile_run :: proc(s: ^Session, sample: rs.Sample, out: ^Report) {
	if s.contract != .V2 || !s.head.pause_uncertain {
		set_store_error(out, .Unsupported, .Validate)
		return
	}
	// Recheck the pinned host directory and the binding bytes just before the
	// store entry, as a continued run does before its start.
	if !recheck_binding(s) {
		set_store_error(out, .Ownership_Lost, .Validate)
		return
	}
	args := s.req.reconcile
	request := st.Reconcile_Request {
		head_revision     = args.head_revision,
		head_digest       = args.head_digest,
		operation         = args.operation,
		dispatch_revision = args.dispatch_revision,
		dispatch_digest   = args.dispatch_digest,
	}
	result, successor := st.reconcile(&s.owner, s.token, s.stamp, s.head, s.binding, sample, request, s.scratch)
	if result.status.reason == .Unknown_Commit {
		handle_unknown(s, s.stamp, result.commit)
		return
	}
	if result.status.reason != .None {
		set_store_error(out, result.status.reason, result.status.phase)
		return
	}
	// Definite commit. Swap only now, then publish the usual guarded receipt.
	old := s.head
	s.head = s.scratch
	s.scratch = old
	s.stamp = successor
	if reason := publish_receipt(s); reason != .None {
		set_store_error(out, reason, .Acknowledge)
		return
	}
	out.reconciled = result.reconciled
	fill_view(s, out)
}
