#+build darwin
package runhost

// Trusted workflow launch for `noko workflow serve --launch`
// (docs/migration/noko-graphql-launch.md). The caller is a host that already
// authenticated one GraphQL operation. This file owns the OS facts and the one
// durable run path.
//
//   launch_prepare  read-only intent: both store entries definitely absent, the
//                   private source file pinned by metadata and digest, and the
//                   full admission and grant checks of `workflow run`
//   launch_execute  the ordinary execute() path with two hooks. The before hook
//                   runs under the live store owner, after both absences and
//                   immediately before make_host_dir. It measures the facts and
//                   asks the launchgate to commit. The after hook records the
//                   claim that the durable create won.
//
// Nothing here starts a subprocess, probes a driver, resumes or repairs. A
// refused commit creates nothing. After a commit nothing is rolled back.

import "core:mem"
import "core:sys/posix"
import fr "../flowrun"
import lg "../launchgate"
import lv "../launchvalues"
import ms "../modelswitch"
import tr "../typedrun"

Launch_Intent :: struct {
	req:           Request, // strings borrow argv and stay valid for the launch
	mixed:         Maybe(Mixed_Launch_Commitment),
	device:        u64, // pinned store root
	inode:         u64,
	file_device:   u64, // pinned source file
	file_inode:    u64,
	file_size:     u64,
	digest:        [32]u8, // of the exact source bytes
	plan_revision: [32]u8,
	plan_instance: [32]u8,
	max_issues:    u32,
	legacy:        bool, // a durable question source keeps the legacy contract
	agents:        int,
	grant_fp:      [32]u8,
	effective:     u32, // min(K, max_issues) for compiled plans, else K
	entry:         [256]u8, // entry step ID, entry_len 0 when longer
	entry_len:     int,
	bound_values: ^Effective_Launch, // borrowed until execution and confirmation finish
	private_source: bool,
	identified:    bool, // a typed host bound a workflow name and ID
	identity:      Identity_Record,
}

// Bind the operator's workflow name and ID to the admitted source digest. False
// for an unusable value or a store that already binds either one differently.
// Read only. The records are written after the durable create.
launch_identify :: proc(intent: ^Launch_Intent, name, id: string) -> bool {
	if intent == nil || !tr.record_encode(name, id, intent.digest, &intent.identity) { return false }
	root_fd, device, _, walked := walk_root(intent.req.root)
	if walked != .None { return false }
	defer close_fd(root_fd)
	intent.identified = identity_compatible(root_fd, device, &intent.identity)
	return intent.identified
}

@(private)
launch_identity_free :: proc(l: ^Launch_Run) -> bool {
	if !l.intent.identified { return true }
	root_fd, device, _, walked := walk_root(l.intent.req.root)
	if walked != .None { return false }
	defer close_fd(root_fd)
	return identity_compatible(root_fd, device, &l.intent.identity)
}

// A failed write leaves the run unbound. The host then confirms no identity and
// reports a failure without retry or removal.
@(private)
launch_identity_persist :: proc(l: ^Launch_Run) {
	root_fd, device, _, walked := walk_root(l.intent.req.root)
	if walked != .None { return }
	defer close_fd(root_fd)
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(l.intent.req.run_id)
	copy(name[2:], hex[:])
	host, opened := open_named_dir(root_fd, string(name[:]))
	if opened != .None { return }
	defer close_fd(host)
	_ = identity_write(root_fd, host, device, &l.intent.identity)
}

// What a launch reports. Only a confirmed matching persisted receipt sets ok.
Launch_Report :: struct {
	ok:         bool,
	exit_code:  int,
	code:       [80]u8, // fixed CLI error code when not ok
	code_len:   int,
	session_id: u64,
	revision:   u64,
	waiting:    bool, // a durable question is pending
	terminal:   bool,
	cause:      string, // static CLI cause name, empty unless terminal
	committed:  bool, // the gate allowed the create attempt
	started:    bool, // this launch created the run entry
	dispatches, joined_results: int, // catalog driver evidence only
}

// Live-ness supplied by the host: false after a stop, expiry or lost authority.
Launch_Live_Proc :: #type proc(ctx: rawptr) -> bool

// One invocation, and the Platform.ctx of its callbacks. lifetime: the frame of
// launch_execute, catalog_launch_execute or standalone_execute. Its frame outlives execute():
// workers are drained and joined before that returns. Nothing is process wide,
// so one invocation never sees or clears another's. A child session gets its own
// platform and context (child_platform).
@(private)
Launch_Run :: struct {
	intent:     ^Launch_Intent,
	gate:       ^lg.Gate,
	live:       Launch_Live_Proc,
	live_ctx:   rawptr,
	a:          mem.Allocator,
	catalog:    ^Catalog_Launch_Intent,
	observe:    Catalog_Launch_Observe,
	observe_ctx: rawptr,
	journaled: proc(ctx: rawptr),
	journaled_ctx: rawptr,
	dispatches, joined_results: int,
	standalone: ^Standalone_Run, // set by standalone_execute only, same frame
}

@(private)
launch_file_meta :: proc(path: string, follow := false) -> (device, inode, links, size: u64, uid: u32, mode: u32, ok: bool) {
	buf: [4096]u8
	if len(path) == 0 || len(path) >= len(buf) { return }
	copy(buf[:], path)
	s: posix.stat_t
	path_c := cstring(raw_data(buf[:]))
	err := posix.stat(path_c, &s) if follow else posix.lstat(path_c, &s)
	if err != .OK { return }
	return meta_of(s)
}

// An owner-only regular single-link file in a private owned directory.
@(private)
launch_file_private :: proc(path: string) -> bool {
	if !root_spelling_ok(path) { return false }
	_, _, links, _, uid, mode, ok := launch_file_meta(path)
	if !ok || mode != 0o100600 || links != 1 || uid != u32(posix.geteuid()) { return false }
	cut := -1
	for i := len(path) - 1; i > 0; i -= 1 {
		if path[i] == '/' {
			cut = i
			break
		}
	}
	return cut > 0 && dir_owned_ok(path[:cut], true)
}

// The complete grant commitment: every supplied executable must be a ready
// owner-executable regular file, and its digest is bound with the grant fields.
// A profile set commits to the whole sealed manifest. No grant commits to the
// plain absent fingerprint. Used at prepare and again under the store owner.
@(private)
launch_grant_commit :: proc(req: Request) -> (commit: [32]u8, ok: bool) {
	if req.profile_mode {
		pg: [ms.MAX_PROFILES]Profile_Grant
		pf: [ms.MAX_PROFILES]fr.Grant
		if !profile_preflight(req, &pg, &pf) { return {}, false }
		pm, pmok := profile_seal(req, &pg)
		if !pmok { return {}, false }
		bytes: [PROFILE_MANIFEST_MAX]u8
		n := profile_manifest_encode(pm, bytes[:])
		if n == 0 { return {}, false }
		return profile_manifest_commitment(bytes[:n]), true
	}
	if !req.has_grant { return grant_fingerprint(false, {}), true }
	g := req.grant
	if !fr.grant_valid(&g) { return {}, false }
	if !dir_owned_ok(g.working_dir, false) || !dir_owned_ok(g.home, false) { return {}, false }
	digest, dok := hash_executable(g.executable)
	if !dok { return {}, false }
	fp := grant_fingerprint(true, g)
	both: [64]u8
	copy(both[:32], fp[:])
	copy(both[32:], digest[:])
	return sha256(both[:]), true
}

@(private)
launch_ids_absent ::proc(root_fd: i32, id: u64) -> bool {
	idname := id_hex(id)
	hname: [18]u8
	copy(hname[:2], "h-")
	copy(hname[2:], idname[:])
	if exists, uncertain := entry_exists(root_fd, string(hname[:])); exists || uncertain { return false }
	if exists, uncertain := entry_exists(root_fd, string(idname[:])); exists || uncertain { return false }
	return true
}

@(private)
launch_snapshot_free :: proc(snap: fr.Snapshot, a: mem.Allocator) {
	if snap.backing != nil {
		mem.zero_explicit(raw_data(snap.backing), len(snap.backing))
		delete(snap.backing, a)
	}
}

// Prepare a read-only intent. The returned code is a fixed CLI error code and
// is empty on success. Nothing durable is created, no listener or driver runs.
launch_prepare :: proc(req: Request, a: mem.Allocator) -> (intent: Launch_Intent, code: string) {
	return prepare_launch(req, a, nil, true)
}

// The caller owns values and must release it even if preparation fails.
launch_prepare_effective :: proc(
	req: Request, options: lv.Options, values: ^Effective_Launch, private_source: bool, a: mem.Allocator,
) -> (Launch_Intent, string) {
	if values == nil || req.op != .Run || !validate_request(req) {return {}, "usage"}
	if code := effective_build(values, req, options, a); code != "" {return {}, code}
	return prepare_launch(req, a, values, private_source)
}

@(private)
prepare_launch :: proc(req: Request, a: mem.Allocator, values: ^Effective_Launch, private_source: bool) -> (intent: Launch_Intent, code: string) {
	if req.op != .Run || !validate_request(req) || (private_source && !root_spelling_ok(req.file)) { return {}, "usage" }
	if private_source && !launch_file_private(req.file) { return {}, "denied" }
	root_fd, device, inode, wreason := walk_root(req.root)
	if wreason != .None { return {}, "io" }
	defer close_fd(root_fd)
	if !launch_ids_absent(root_fd, req.run_id) { return {}, "stale" }
	fdev, finode, _, fsize, _, _, fok := launch_file_meta(req.file, !private_source)
	if !fok { return {}, "io" }
	snap := fr.native_snapshot(req.file, a) if values == nil else
		effective_source_snapshot(req.file, fdev, finode, fsize, private_source, a)
	switch snap.status {
	case .Ok:
	case .Io: return {}, "io"
	case .Limit: return {}, "limit"
	case .Out_Of_Memory: return {}, "out_of_memory"
	}
	defer if values == nil {launch_snapshot_free(snap, a)}
	if values != nil {values.source = snap}
	device_after, inode_after, _, size_after, _, _, meta_ok := launch_file_meta(req.file, !private_source)
	if !meta_ok || fdev != device_after || finode != inode_after || fsize != size_after ||
	   u64(len(snap.bytes)) != fsize { return {}, "io" }
	supplied := req.has_grant || req.profile_mode
	ad: Admitted
	qplan: ^fr.Plan
	acode: string
	if values != nil {
		ad, acode = admit_effective(snap.bytes, values, supplied, a)
	} else {
		ad, qplan, acode = admit_or_question(snap.bytes, supplied, a)
	}
	if len(acode) != 0 { return {}, acode }
	defer {
		admitted_release(&ad)
		question_release(&qplan)
	}
	plan := qplan if qplan != nil else admitted_plan(&ad)
	if (plan.agents > 0) != supplied { return {}, "denied" }
	commit, cok := launch_grant_commit(req)
	grant := req.grant
	if !cok || (values != nil && supplied && !effective_grant_matches(values, &grant)) { return {}, "denied" }
	intent = Launch_Intent {
		req = req, device = device, inode = inode, file_device = fdev, file_inode = finode, file_size = fsize,
		digest = sha256(snap.bytes), agents = int(plan.agents), grant_fp = commit,
		legacy = qplan != nil, bound_values = values, private_source = private_source,
	}
	if qplan == nil {
		intent.plan_revision, intent.plan_instance, intent.max_issues = ad.revision, ad.instance, ad.max_issues
	}
	intent.effective = launch_issue_limit(req.max_steps, intent.max_issues, intent.legacy, values != nil)
	entry := fr.plan_step_id(plan, plan.entry)
	if len(entry) <= len(intent.entry) { intent.entry_len = copy(intent.entry[:], entry) }
	return intent, ""
}

// The pinned file still names the same bytes: same inode, size and digest.
@(private)
launch_file_unchanged :: proc(l: ^Launch_Run) -> bool {
	in_ := l.intent
	private_source := in_.bound_values == nil || in_.private_source
	_, mixed := in_.mixed.?
	dev, ino, links, size, uid, mode, ok := launch_file_meta(in_.req.file, !private_source)
	if !ok || dev != in_.file_device || ino != in_.file_inode || size != in_.file_size ||
	   (private_source && (links != 1 || mode != 0o100600 || uid != u32(posix.geteuid()) || !launch_file_private(in_.req.file))) {
		return false
	}
	snap := fr.native_snapshot(in_.req.file, l.a) if in_.bound_values == nil && !mixed else
		effective_source_snapshot(in_.req.file, dev, ino, size, private_source, l.a)
	defer launch_snapshot_free(snap, l.a)
	if snap.status != .Ok || u64(len(snap.bytes)) != in_.file_size || sha256(snap.bytes) != in_.digest {return false}
	device_after, inode_after, _, size_after, _, _, meta_ok := launch_file_meta(in_.req.file, !private_source)
	return meta_ok && device_after == dev && inode_after == ino && size_after == size
}

// The complete grant, executable digests and readiness still equal the intent.
@(private)
launch_grant_unchanged :: proc(l: ^Launch_Run) -> bool {
	commit, ok := launch_grant_commit(l.intent.req)
	return ok && commit == l.intent.grant_fp
}

// The checked snapshot: execute_run reads the source only through here, so the
// bytes it admits are the bytes the intent pinned.
@(private)
launch_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	l := (^Launch_Run)(ctx)
	if l == nil || l.intent == nil { return {status = .Io} }
	if l.intent.mixed != nil { return launch_mixed_snapshot(l.intent, path, a) }
	if path != l.intent.req.file { return {status = .Io} }
	if values := l.intent.bound_values; values != nil {
		bytes, err := make([]u8, len(values.source.bytes), a)
		if err != nil {return {status = .Out_Of_Memory}}
		copy(bytes, values.source.bytes)
		return {status = .Ok, bytes = bytes, backing = bytes}
	}
	snap := fr.native_snapshot(path, a)
	if snap.status != .Ok { return snap }
	if u64(len(snap.bytes)) != l.intent.file_size || sha256(snap.bytes) != l.intent.digest {
		launch_snapshot_free(snap, a)
		return {status = .Io}
	}
	return snap
}

@(private)
launch_before_create :: proc(ctx: rawptr, device, inode: u64) -> bool {
	l := (^Launch_Run)(ctx)
	return launch_commit(l, device, inode, nil)
}

@(private)
launch_commit :: proc(l: ^Launch_Run, device, inode: u64, s: ^Session) -> bool {
	if l == nil { return false }
	intent_ok: bool
	if l.intent.mixed != nil {
		if l.gate == nil || s == nil {return false}
		intent_ok = launch_mixed_revalidate(l, s)
	} else {
		intent_ok = launch_revalidate(l, device, inode)
	}
	if l.gate == nil {return intent_ok}
	live := l.live == nil || l.live(l.live_ctx)
	facts := lg.Facts {
		intent = intent_ok,
		owner = true, // the call site holds the live ordinary runstore owner
		unused = true, // the call site found both entries absent
		live = live && !fr.native_signalled(),
	}
	return lg.lg_commit(l.gate, facts)
}

// Cooperative cancel for the whole run: a signal, or the host reporting that it
// stopped, expired or lost authority. The run then drains and joins as usual.
@(private)
launch_signalled :: proc(ctx: rawptr) -> bool {
	l := (^Launch_Run)(ctx)
	if l == nil { return true }
	if l.live != nil && !l.live(l.live_ctx) { return true }
	return fr.native_signalled()
}

@(private)
launch_after_create :: proc(ctx: rawptr) {
	l := (^Launch_Run)(ctx)
	if l == nil || l.gate == nil || !lg.lg_create(l.gate) { return }
	if l.intent != nil && l.intent.identified { launch_identity_persist(l) }
}

@(private)
launch_platform :: proc(run: ^Launch_Run) -> Platform {
	platform := native_platform()
	platform.ctx = run
	platform.snapshot = launch_snapshot
	platform.signalled = launch_signalled
	platform.before_create = launch_before_create
	platform.after_create = launch_after_create
	return platform
}

// Run the prepared intent through the production durable path. The gate must be
// at an authenticated, admitted borrow. The result is projected only from a
// confirmed re-read of the saved state.
launch_execute :: proc(
	intent: ^Launch_Intent, gate: ^lg.Gate, live: Launch_Live_Proc, live_ctx: rawptr, a: mem.Allocator,
) -> (report: Launch_Report) {
	run := Launch_Run{intent = intent, gate = gate, live = live, live_ctx = live_ctx, a = a}
	out: Report
	if intent.mixed != nil && (gate == nil || live == nil) {return {}}
	mixed := &run if intent.mixed != nil else nil
	code := execute_with_host(intent.req, launch_platform(&run), nil, a, &out, nil,
		effective = intent.bound_values, mixed_launch = mixed)
	return launch_confirm(intent.req, gate, &out, code,
		effective = intent if intent.bound_values != nil else nil,
		mixed = intent if mixed != nil else nil)
}

@(private)
launch_confirm :: proc(req: Request, gate: ^lg.Gate, out: ^Report, exit_code: int, catalog: ^Catalog_Launch_Intent = nil, effective: ^Launch_Intent = nil, mixed: ^Launch_Intent = nil) -> (report: Launch_Report) {
	report.exit_code = exit_code
	report.committed = gate.ever_committed
	report.started = gate.starts == 1
	if out.kind != .View_Report || out.cleanup_failed || !report.started {
		code := report_code(out)
		for i in 0 ..< min(len(code), len(report.code)) {
			report.code[i] = code[i]
			report.code_len += 1
		}
		return
	}
	// A terminal or waiting answer needs the saved state back, not the report alone.
	receipt, reason := session_read_observed(req.root, req.run_id, nil, nil, allow_catalog = req.has_snapshot)
	if reason != .None { return }
	if catalog != nil {
		header, _, _, decoded := decode_binding_catalog(receipt.binding[:])
		key, key_ok := catalog_snapshot_decode(out.view.snapshot[:out.view.snapshot_n])
		if !decoded || !out.view.has_snapshot || !key_ok || key != req.snapshot ||
		   header.limit != catalog.effective || out.view.plan_revision != catalog.revision ||
		   out.view.plan_instance != catalog.instance { return }
	}
	if effective != nil && !effective_confirm(effective, &out.view, &receipt) {return}
	if mixed != nil && !launch_mixed_confirm(mixed, &out.view, &receipt) {return}
	status := session_status(receipt)
	if status.session_id != req.run_id || status.revision != out.view.revision { return }
	waiting := out.view.has_pending
	if waiting == status.terminal || status.terminal != out.view.has_terminal ||
	   receipt.chain != out.view.digest || receipt.terminal != out.view.terminal { return }
	report.ok = true
	report.session_id, report.revision = status.session_id, status.revision
	report.waiting, report.terminal, report.cause = waiting, status.terminal, status.cause
	return
}
