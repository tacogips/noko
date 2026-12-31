#+build darwin
package runhost

// Host side of in-place model selection: the permanent per-run short flock,
// atomic history publication, owner-side history loading and the external
// `workflow model inspect|set` operations. External requests take only the
// short lock; they never take store ownership, so they proceed while the
// run owner waits on children. They convey no launch authority.

import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import st "../runstore"
import "base:runtime"
import "core:mem"
import "core:sys/posix"

foreign import mh_libc "system:c"

@(default_calling_convention = "c")
foreign mh_libc {
	@(private, link_name = "flock")
	mh_flock :: proc(fd: i32, op: i32) -> i32 ---
}

@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
LOCK_UN :: 8
@(private)
EWOULDBLOCK :: 35

MODEL_LOCK_NAME     :: "models.lock"
MODEL_MANIFEST_NAME :: "model-manifest"
MODEL_HISTORY_NAME  :: "models.hist"
MODEL_STAGING_NAME  :: "models.new"

// Bounded contention: one try per 10 ms. Never blocks without a bound.
@(private)
lock_short :: proc(fd: i32, tries: int) -> st.Reason {
	if fd < 0 {
		return .Invalid
	}
	for _ in 0 ..< tries {
		if mh_flock(fd, LOCK_EX | LOCK_NB) == 0 {
			return .None
		}
		err := rh_errno()^
		if err == EWOULDBLOCK {
			fr.native_wait_ms(10)
			continue
		}
		if err != EINTR {
			return .IO
		}
	}
	return .Busy
}

@(private)
unlock_short :: proc(fd: i32) {
	if fd >= 0 {
		_ = mh_flock(fd, LOCK_UN)
	}
}

// The permanent lock file is created empty and never replaced.
@(private)
open_lock_file :: proc(dir: i32, name: string, device: u64) -> (fd: i32, reason: st.Reason) {
	nbuf, ok := name_buffer(name)
	if !ok || dir < 0 {
		return -1, .Invalid
	}
	fd = i32(sys_openat(posix.FD(dir), cname_of(&nbuf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		err := rh_errno()^
		if err == ENOENT {
			return -1, .Missing
		}
		if err == ELOOP || err == ENOTDIR {
			return -1, .Policy
		}
		return -1, .IO
	}
	_, _, _, size, _, _, mok := fd_meta(fd)
	if !mok || size != 0 || !file_binding_ok(dir, name, fd, device) {
		posix.close(posix.FD(fd))
		return -1, .Policy
	}
	return fd, .None
}

// Re-sync a published name after interrupted publication before relying on it.
@(private)
resync_named :: proc(dir: i32, name: string, device: u64) -> st.Reason {
	nbuf, ok := name_buffer(name)
	if !ok || dir < 0 {
		return .Invalid
	}
	fd := i32(sys_openat(posix.FD(dir), cname_of(&nbuf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		if rh_errno()^ == ENOENT {
			return .Missing
		}
		return .IO
	}
	defer posix.close(posix.FD(fd))
	if !file_binding_ok(dir, name, fd, device) {
		return .Policy
	}
	return sync_file_and_dir(fd, dir)
}

// Private exclusive staging under a fixed name (the caller holds the short
// lock, so a stale staging file from an interrupted publication is
// truncated, never followed), file sync, atomic same-directory rename and
// parent/full barriers. Success means the new image is durable.
@(private)
publish_history :: proc(dir: i32, device: u64, data: []u8) -> st.Reason {
	sbuf, sok := name_buffer(MODEL_STAGING_NAME)
	dbuf, dok := name_buffer(MODEL_HISTORY_NAME)
	if !sok || !dok || dir < 0 || len(data) == 0 || len(data) > HISTORY_MAX {
		return .Invalid
	}
	fd := i32(sys_openat(posix.FD(dir), cname_of(&sbuf), {.CREAT, .TRUNC, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		return .IO
	}
	closed := false
	defer if !closed {
		posix.close(posix.FD(fd))
	}
	if !file_binding_ok(dir, MODEL_STAGING_NAME, fd, device) {
		return .Policy
	}
	if !write_all_fd(fd, data) {
		return .IO
	}
	if r := sync_file_and_dir(fd, dir); r != .None {
		return r
	}
	if !file_binding_size_ok(dir, MODEL_STAGING_NAME, fd, device, u64(len(data))) {
		return .Policy
	}
	history_crash_cut("history_before_rename")
	if posix.renameat(posix.FD(dir), cname_of(&sbuf), posix.FD(dir), cname_of(&dbuf)) != .OK {
		return .IO
	}
	history_crash_cut("history_after_rename")
	if posix.fsync(posix.FD(dir)) != .OK {
		return .IO
	}
	if r := sync_file_and_dir(fd, dir); r != .None {
		return r
	}
	if !file_binding_size_ok(dir, MODEL_HISTORY_NAME, fd, device, u64(len(data))) {
		return .Policy
	}
	closed = true
	if posix.close(posix.FD(fd)) != .OK {
		return .IO
	}
	return .None
}

@(private)
agent_mask :: proc(plan: ^fr.Plan) -> ms.Mask {
	m: ms.Mask
	for i in 0 ..< plan.n_steps {
		if fr.plan_node_kind(plan, u32(i)) == .Agent {
			ms.mask_set(&m, u32(i))
		}
	}
	return m
}

// ---------------------------------------------------------------------------
// Owner side
// ---------------------------------------------------------------------------

@(private)
model_lock :: proc(s: ^Session) -> st.Reason {
	if !s.model_on || s.lock_fd < 0 {
		return .Invalid
	}
	// The owner waits longer than an external writer: a request holds the
	// lock only while it reads the committed prefix and publishes.
	if r := lock_short(s.lock_fd, 500); r != .None {
		return r
	}
	s.locked = true
	return .None
}

@(private)
model_unlock :: proc(s: ^Session) {
	if s.locked {
		unlock_short(s.lock_fd)
		s.locked = false
	}
}

// Under the lock: re-sync, read and validate the selected history against
// the identity, plan and the owner's own head (never ahead of the journal).
@(private)
model_load :: proc(s: ^Session) -> st.Reason {
	catalog: Maybe(ms.Catalog)
	if s.profile_on {
		catalog = s.pmanifest.catalog
	}
	buf: [HISTORY_MAX]u8
	h, _, _, r := model_history_read(s, catalog, buf[:])
	if r != .None {
		return r
	}
	s.hist = h
	return .None
}

// The read checks of model_load with an explicit catalog. Nil selects the
// two-model format. The bytes stay in the caller's buffer and the history is
// returned without being installed in the session.
@(private)
model_history_read :: proc(s: ^Session, catalog: Maybe(ms.Catalog), buf: []u8) -> (history: ms.History, size: int, terminal: rs.Terminal, reason: st.Reason) {
	if r := resync_named(s.host_fd, MODEL_HISTORY_NAME, s.device); r != .None {
		return {}, 0, {}, r
	}
	n, r := read_private_file(s.host_fd, MODEL_HISTORY_NAME, buf, 0, s.device)
	if r != .None {
		return {}, 0, {}, r
	}
	h: ms.History
	ok: bool
	if c, profiles := catalog.?; profiles {
		h, ok = profile_history_decode(buf[:n], s.identity, c, s.plan_mask)
	} else {
		h, ok = history_decode(buf[:n], s.identity, s.plan_mask)
	}
	if !ok {
		return {}, 0, {}, .Corrupt
	}
	for i in 0 ..< int(h.count) {
		row := h.rows[i]
		if row.anchor_revision > s.head.revision {
			return {}, 0, {}, .Corrupt
		}
		if row.anchor_revision == s.head.revision && row.anchor_digest != s.stamp.digest {
			return {}, 0, {}, .Corrupt
		}
	}
	// Every anchor (old ones included) must name a revision of the committed
	// journal prefix by digest, and the owner must match its selected head.
	ctx := new(Model_Ctx, s.a)
	if ctx == nil {
		return {}, 0, {}, .Limit
	}
	defer free(ctx, s.a)
	ctx.hist = h
	cheader, summary, cstatus := st.committed(s.root_fd, s.identity.run_id, nil, nil, observe_model, ctx)
	if cstatus.reason != .None {
		return {}, 0, {}, cstatus.reason
	}
	if cheader != s.header || summary.identity != s.identity ||
	   summary.revision != s.head.revision || summary.digest != s.stamp.digest {
		return {}, 0, {}, .Corrupt
	}
	if ctx.overflow {
		return {}, 0, {}, .Limit
	}
	if ctx.mismatch || ctx.matched != int(h.count) {
		return {}, 0, {}, .Corrupt
	}
	return h, n, summary.terminal, .None
}

// Open the sealed manifest and the permanent lock for an opted-in run.
@(private)
model_open :: proc(s: ^Session, commitment: [32]u8) -> st.Reason {
	buf: [MANIFEST_MAX]u8
	n, r := read_private_file(s.host_fd, MODEL_MANIFEST_NAME, buf[:], 0, s.device)
	if r != .None {
		return r
	}
	m, ok := manifest_decode(buf[:n])
	if !ok || manifest_commitment(buf[:n]) != commitment {
		return .Corrupt
	}
	fd, lr := open_lock_file(s.host_fd, MODEL_LOCK_NAME, s.device)
	if lr != .None {
		return lr
	}
	s.manifest = m
	s.lock_fd = fd
	s.model_on = true
	return .None
}

// The strict checks of a sealed profile run with no session effect. On success
// the caller owns the returned lock descriptor.
@(private)
profile_check :: proc(host: i32, device: u64, commitment: [32]u8) -> (m: Profile_Manifest, fd: i32, reason: st.Reason) {
	buf: [PROFILE_MANIFEST_MAX]u8
	n, r := read_private_file(host, MODEL_MANIFEST_NAME, buf[:], 0, device)
	if r != .None {
		return {}, -1, r
	}
	ok: bool
	m, ok = profile_manifest_decode(buf[:n])
	if !ok || profile_manifest_commitment(buf[:n]) != commitment {
		return {}, -1, .Corrupt
	}
	fd, reason = open_lock_file(host, MODEL_LOCK_NAME, device)
	return
}

// Open the sealed profile manifest (binding v3) and the permanent lock.
@(private)
profile_open :: proc(s: ^Session, commitment: [32]u8) -> st.Reason {
	m, fd, r := profile_check(s.host_fd, s.device, commitment)
	if r != .None {
		return r
	}
	s.pmanifest = m
	s.lock_fd = fd
	s.model_on = true
	s.profile_on = true
	return .None
}

// ---------------------------------------------------------------------------
// External inspect / set
// ---------------------------------------------------------------------------

@(private)
Dispatch_Entry :: struct {
	step:     u32,
	revision: u32,
}

@(private)
Model_Ctx :: struct {
	profile:    bool,
	pmanifest:  Profile_Manifest,
	// Set only by external inspection of earlier sealed bytes.
	historical: [ms.MAX_PROFILES]bool,
	manifest:   Manifest,
	hist:       ms.History,
	dispatches: [rs.MAX_REVISION]Dispatch_Entry,
	n_dispatch: int,
	overflow:   bool,
	mismatch:   bool,
	matched:    int,
	has_result: bool,
	result:     ms.Result,
}

// Final checkpoint for model operations. It rechecks the host directory and
// the binding bytes, and for Plan_1 runs the instance pin. Legacy runs never
// touch the pin.
Model_Final :: struct {
	root, host: i32,
	device:     u64,
	host_name:  string,
	binding:    [BINDING_BYTES]u8,
	has_pin:    bool,
	pin_fd:     i32,
	pin:        [32]u8,
}

@(private)
model_final_check :: proc "contextless" (ctx: rawptr) -> bool {
	context = runtime.default_context()
	c := (^Model_Final)(ctx)
	if c == nil {return false}
	got: [BINDING_BYTES]u8
	fd, r := session_open_file(c.host, "binding", c.device, got[:])
	if fd >= 0 {close_fd(fd)}
	if r != .None || got != c.binding || !host_dir_ok(c.root, c.host, c.host_name, c.device) {return false}
	return !c.has_pin || instance_pin_final_ok(c.host, c.pin_fd, c.device, c.pin)
}

@(private)
observe_model :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	c := cast(^Model_Ctx)ctx
	for i in 0 ..< int(c.hist.count) {
		row := c.hist.rows[i]
		if row.anchor_revision == revision {
			if row.anchor_digest == digest {
				c.matched += 1
			} else {
				c.mismatch = true
			}
		}
	}
	if record != nil && record.event.op == .Dispatch {
		if c.n_dispatch >= len(c.dispatches) {
			c.overflow = true
			return
		}
		c.dispatches[c.n_dispatch] = Dispatch_Entry{step = record.event.key.ticket.step, revision = u32(revision)}
		c.n_dispatch += 1
	}
}

@(private)
step_dispatches :: proc(c: ^Model_Ctx, step: u32, out: []u64) -> []u64 {
	n := 0
	for i in 0 ..< c.n_dispatch {
		if c.dispatches[i].step == step && n < len(out) {
			out[n] = u64(c.dispatches[i].revision)
			n += 1
		}
	}
	return out[:n]
}

@(private)
refusal_code :: proc "contextless" (r: ms.Refusal) -> string {
	switch r {
	case .None: return "internal"
	case .Terminal: return "terminal"
	case .Invalid: return "invalid_request"
	case .Stale: return "stale_revision"
	case .Future: return "future_revision"
	case .Exhausted: return "exhausted"
	case .No_Op: return "no_change"
	}
	return "internal"
}

@(private)
effect_name :: proc "contextless" (e: ms.Effect) -> string {
	switch e {
	case .Pending: return "pending"
	case .Dispatched: return "dispatched"
	case .Superseded: return "superseded"
	case .Unchanged: return "unchanged"
	case .Unused: return "unused"
	}
	return "pending"
}

@(private)
bput_model_name :: proc(b: ^Builder, c: ^Model_Ctx, t: ms.Target) {
	if c.profile {
		bput_profile_tuple(b, c, t)
		return
	}
	bput_qstr(b, manifest_model(&c.manifest, t))
}

// Public tuple only: profile ID, adapter, model and effort. Never a path,
// environment value or fingerprint.
@(private)
bput_profile_tuple :: proc(b: ^Builder, c: ^Model_Ctx, t: ms.Target) {
	id, ok := ms.catalog_profile(c.pmanifest.catalog, t)
	spec, sok := ms.profile_spec(id)
	model, mok := profile_view_model(c, int(t))
	if !ok || !sok || !mok {
		bput(b, "null")
		return
	}
	bput(b, "{\"profile\":")
	bput_qstr(b, spec.id)
	bput(b, ",\"adapter\":")
	bput_qstr(b, adapter_name(spec.adapter))
	bput(b, ",\"model\":")
	bput_qstr(b, model)
	bput(b, ",\"effort\":")
	bput_qstr(b, effort_name(spec.effort))
	bput(b, "}")
}

// The model the sealed bytes name for one slot, shared by the CLI renderer and
// the typed snapshot. The result borrows `c`.
@(private)
profile_view_model :: proc(c: ^Model_Ctx, slot: int) -> (string, bool) {
	return profile_manifest_model(&c.pmanifest, slot)
}

// Public spellings shared by the CLI renderer and the typed snapshot.
@(private)
adapter_name :: proc "contextless" (k: ms.Adapter_Kind) -> string {
	switch k {
	case .Claude_Code: return "claude_code"
	case .Codex: return "codex"
	case .Antigravity: return "antigravity"
	case .Pi_Rpc: return "pi_rpc"
	case .Cursor_Acp: return "cursor_acp"
	case .Kiro_Acp: return "kiro_acp"
	case .OpenCode_Acp: return "opencode_acp"
	case .Muse_Acp: return "muse_acp"
	case .None: return "none"
	}
	return "none"
}

@(private)
effort_name :: proc "contextless" (e: ms.Effort) -> string {
	return "medium" if e == .Medium else "unset"
}

@(private)
render_model_json :: proc(
	b: ^Builder, c: ^Model_Ctx, plan: ^fr.Plan, pm: ms.Mask, id: u64, revision: u64, digest: st.Digest, terminal: bool,
) {
	bput(b, "{\"id\":\"")
	bput_u64(b, id)
	bput(b, "\",\"journal_revision\":\"")
	bput_u64(b, revision)
	bput(b, "\",\"journal_digest\":\"")
	bput_hex32(b, digest)
	bput(b, "\",\"terminal\":")
	bput(b, "true" if terminal else "false")
	bput(b, ",\"model_revision\":\"")
	bput_u64(b, u64(c.hist.count))
	if c.profile {
		bput(b, "\",\"mode\":\"profiles\",\"default\":")
		dt, _ := ms.catalog_target(c.pmanifest.catalog, c.pmanifest.catalog.default)
		bput_model_name(b, c, dt)
		bput(b, ",\"profiles\":[")
		for i in 0 ..< int(c.pmanifest.catalog.count) {
			if i > 0 {
				bput(b, ",")
			}
			bput_model_name(b, c, ms.Target(i))
		}
		bput(b, "]")
	} else {
		bput(b, "\",\"base\":")
		bput_model_name(b, c, .Base)
		bput(b, ",\"alternate\":")
		bput_model_name(b, c, .Alternate)
	}
	bput(b, ",\"steps\":[")
	first := true
	scratch: [rs.MAX_REVISION]u64
	for i in 0 ..< plan.n_steps {
		step := u32(i)
		if !ms.mask_has(pm, step) {
			continue
		}
		if !first {
			bput(b, ",")
		}
		first = false
		ds := step_dispatches(c, step, scratch[:])
		bput(b, "{\"step\":")
		bput_qstr(b, fr.plan_step_id(plan, step))
		bput(b, ",\"desired\":")
		bput_model_name(b, c, ms.desired(c.hist, step))
		bput(b, ",\"last_dispatched\":")
		if len(ds) == 0 {
			bput(b, "null")
		} else {
			bput_model_name(b, c, ms.choose(c.hist, step, ds[len(ds) - 1]))
		}
		bput(b, ",\"dispatches\":\"")
		bput_u64(b, u64(len(ds)))
		bput(b, "\"}")
	}
	bput(b, "],\"requests\":[")
	for r in 0 ..< int(c.hist.count) {
		row := c.hist.rows[r]
		if r > 0 {
			bput(b, ",")
		}
		bput(b, "{\"revision\":\"")
		bput_u64(b, u64(row.revision))
		bput(b, "\",\"anchor\":\"")
		bput_u64(b, row.anchor_revision)
		bput(b, "\",\"target\":")
		bput_model_name(b, c, row.target)
		bput(b, ",\"effects\":[")
		efirst := true
		for i in 0 ..< plan.n_steps {
			step := u32(i)
			if !ms.mask_has(row.mask, step) {
				continue
			}
			if !efirst {
				bput(b, ",")
			}
			efirst = false
			ds := step_dispatches(c, step, scratch[:])
			eff, at, has := ms.project(c.hist, u32(r), step, ds, terminal)
			bput(b, "{\"step\":")
			bput_qstr(b, fr.plan_step_id(plan, step))
			bput(b, ",\"old\":")
			bput_model_name(b, c, ms.desired_at(c.hist, step, u32(r)))
			bput(b, ",\"new\":")
			bput_model_name(b, c, row.target)
			bput(b, ",\"effect\":\"")
			bput(b, effect_name(eff))
			bput(b, "\",\"dispatch_revision\":")
			if has {
				bput(b, "\"")
				bput_u64(b, at)
				bput(b, "\"")
			} else {
				bput(b, "null")
			}
			bput(b, "}")
		}
		bput(b, "]}")
	}
	bput(b, "]")
	if c.has_result {
		bput(b, ",\"result\":{\"outcome\":\"")
		bput(b, "appended" if c.result.outcome == .Appended else "duplicate")
		bput(b, "\",\"revision\":\"")
		bput_u64(b, u64(c.result.revision))
		bput(b, "\",\"changed\":\"")
		bput_u64(b, u64(ms.mask_count(c.result.changed)))
		bput(b, "\"}")
	}
	bput(b, "}\n")
}

// One external operation. Reads only; the sole write is the atomic history
// replacement of an accepted set, under the short lock.
@(private)
execute_model :: proc(req: Request, a: mem.Allocator, out: ^Report) -> int {
	out^ = {}
	out.kind = .None
	out.verb = req.verb
	out.op = req.op
	model_operation(req, a, out)
	return exit_for_report(out)
}

// Replaces the durable history; publish_history outside the tests.
@(private)
History_Publish :: #type proc(dir: i32, device: u64, data: []u8) -> st.Reason

// An admitted proposal that is not yet durable.
@(private)
Model_Change :: struct {
	host:    i32,
	device:  u64,
	next:    ms.History,
	encoded: []u8, // lifetime: the caller's, over the call
	publish: History_Publish,
}

@(private)
MODEL_REPLY_BYTES :: 1 << 21

// The reply of one model operation. It is allocated and rendered against the
// proposed history before that history is published, so no ordinary failure can
// follow a durable change. out owns the buffer only on success.
@(private)
model_answer :: proc(
	ctx: ^Model_Ctx, plan: ^fr.Plan, pm: ms.Mask, run_id, revision: u64, digest: [32]u8, terminal: bool,
	change: Maybe(Model_Change), a: mem.Allocator, out: ^Report,
) {
	buf, berr := make([]u8, MODEL_REPLY_BYTES, a)
	if berr != nil {
		report_error(out, "out_of_memory")
		return
	}
	proposed, appends := change.?
	if appends {ctx.hist = proposed.next}
	b := Builder{buf = buf, ok = true}
	render_model_json(&b, ctx, plan, pm, run_id, revision, digest, terminal)
	if !b.ok {
		delete(buf, a)
		report_error(out, "limit")
		return
	}
	if appends && proposed.publish(proposed.host, proposed.device, proposed.encoded) != .None {
		// Unknown selection: the caller inspects and retries identically.
		delete(buf, a)
		report_error(out, "unknown_model_request")
		return
	}
	out.model_json = buf
	out.model_len = b.n
	out.kind = .Model_Report
}

// With a sink, an inspect request hands the validated snapshot to the sink
// while the plan, history and short lock are held. The sink must copy what it
// keeps. No JSON is rendered and the sink path never publishes.
@(private)
model_operation :: proc(req: Request, a: mem.Allocator, out: ^Report, sink: Inspect_Sink = nil, sink_ctx: rawptr = nil, publish: History_Publish = publish_history, read_only := false) {
	if !root_spelling_ok(req.root) || req.run_id == 0 || (req.op != .Model_Inspect && req.op != .Model_Set) {
		report_error(out, "usage")
		return
	}
	root_fd, device, _, wreason := walk_root(req.root)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	defer close_fd(root_fd)
	idname := id_hex(req.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	host_fd, hreason := open_named_dir(root_fd, string(hname_arr[:]))
	if hreason != .None {
		set_store_error(out, hreason, .Read)
		return
	}
	defer close_fd(host_fd)
	binding_buf: [BINDING_BYTES]u8
	n, breason := read_private_file(host_fd, "binding", binding_buf[:], BINDING_BYTES, device)
	if breason != .None {
		set_store_error(out, breason, .Read)
		return
	}
	if binding_is_review(binding_buf[:n]) {
		report_error(out, REVIEW_BINDING_REJECTED)
		return
	}
	// A derived child is never model-switchable and never reaches the plan path.
	if binding_is_derived(binding_buf[:n]) {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	info, pin, vreason := verify_binding(host_fd, device, binding_buf[:n])
	if vreason != .None {
		set_store_error(out, vreason, .Validate)
		return
	}
	_, _, _, contract, dok := decode_binding_contract(binding_buf[:n])
	if !dok {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	// The pause-uncertain contract never pairs with a model or profile binding.
	if contract == .V2 {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	header, fp := info.header, info.fingerprint
	if header.identity.run_id != req.run_id {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	// Switching is never enabled retroactively on unsealed runs.
	is_profile := binding_is_v3(binding_buf[:n])
	if !binding_is_v2(binding_buf[:n]) && !is_profile {
		report_error(out, "model_switch_unavailable")
		return
	}
	// A request must name the mode the run was sealed in.
	if (is_profile && req.op == .Model_Set && req.profile == .None) ||
	   (!is_profile && req.op == .Model_Set && req.profile != .None) {
		report_error(out, "wrong_selection_mode")
		return
	}
	ctx, cerr := new(Model_Ctx, a)
	if cerr != nil || ctx == nil {
		report_error(out, "out_of_memory")
		return
	}
	defer {
		mem.zero_explicit(ctx, size_of(Model_Ctx))
		free(ctx, a)
	}
	mbuf: [PROFILE_MANIFEST_MAX]u8
	mn, mreason := read_private_file(host_fd, MODEL_MANIFEST_NAME, mbuf[:], 0, device)
	if mreason != .None {
		set_store_error(out, mreason, .Read)
		return
	}
	if is_profile {
		// Only inspect may read a historical tuple. Set stays strict. The
		// commitment always covers the original bytes.
		parsed: Profile_Inspection
		pok: bool
		if req.op == .Model_Inspect {
			parsed, pok = profile_manifest_inspect(mbuf[:mn])
		} else {
			parsed.manifest, pok = profile_manifest_decode(mbuf[:mn])
		}
		if !pok || profile_manifest_commitment(mbuf[:mn]) != fp {
			set_store_error(out, .Corrupt, .Validate)
			return
		}
		ctx.profile = true
		ctx.pmanifest = parsed.manifest
		ctx.historical = parsed.historical
	} else {
		manifest, mok := manifest_decode(mbuf[:mn])
		if !mok || manifest_commitment(mbuf[:mn]) != fp {
			set_store_error(out, .Corrupt, .Validate)
			return
		}
		ctx.manifest = manifest
	}
	source_buf, serr := make([]u8, fr.MAX_INPUT_BYTES, a)
	if serr != nil {
		report_error(out, "out_of_memory")
		return
	}
	sn, sreason := read_private_file(host_fd, "source", source_buf, 0, device)
	if sreason != .None || sha256(source_buf[:sn]) != header.identity.definition {
		mem.zero_explicit(raw_data(source_buf), len(source_buf))
		delete(source_buf, a)
		reason := sreason
		if reason == .None {
			reason = .Corrupt
		}
		set_store_error(out, reason, .Validate)
		return
	}
	admitted, qplan, acode := admit_or_question(source_buf[:sn], true, a, info.version)
	mem.zero_explicit(raw_data(source_buf), len(source_buf))
	delete(source_buf, a)
	if len(acode) != 0 {
		report_error(out, acode)
		return
	}
	defer admitted_release(&admitted)
	defer question_release(&qplan)
	// A question source only exists under a legacy binding and carries no pin.
	if qplan != nil && info.version != .Legacy {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	if pr := check_admitted_pin(info, pin, &admitted); pr != .None {
		set_store_error(out, pr, .Validate)
		return
	}
	plan := qplan if qplan != nil else admitted_plan(&admitted)
	pm := agent_mask(plan)

	// Resolve the request before touching any lock or file.
	set_mask: ms.Mask
	target := ms.Target.Base
	if req.op == .Model_Set {
		for k in 0 ..< req.step_count {
			idx := -1
			for i in 0 ..< plan.n_steps {
				if fr.plan_step_id(plan, u32(i)) == req.steps[k] {
					if idx >= 0 {
						report_error(out, "ambiguous_step")
						return
					}
					idx = i
				}
			}
			if idx < 0 {
				report_error(out, "unknown_step")
				return
			}
			if !ms.mask_has(pm, u32(idx)) {
				report_error(out, "not_agent_step")
				return
			}
			ms.mask_set(&set_mask, u32(idx))
		}
		// Only the two sealed model names are accepted, byte for byte. In
		// profile mode only a catalog member is accepted.
		if ctx.profile {
			t, tok := ms.catalog_target(ctx.pmanifest.catalog, req.profile)
			if !tok {
				report_error(out, "unauthorized_profile")
				return
			}
			target = t
		} else if req.model == manifest_base(&ctx.manifest) {
			target = .Base
		} else if req.model == manifest_alt(&ctx.manifest) {
			target = .Alternate
		} else {
			report_error(out, "unauthorized_model")
			return
		}
	}

	lock_fd: i32 = -1
	defer if lock_fd >= 0 {close_fd(lock_fd)}
	locked := false
	defer if locked {unlock_short(lock_fd)}
	if !read_only {
		lreason: st.Reason
		lock_fd, lreason = open_lock_file(host_fd, MODEL_LOCK_NAME, device)
		if lreason != .None {
			set_store_error(out, lreason, .Read)
			return
		}
		if r := lock_short(lock_fd, 100); r != .None {
			set_store_error(out, r, .Acquire)
			return
		}
		locked = true
		if r := resync_named(host_fd, MODEL_HISTORY_NAME, device); r != .None {
			set_store_error(out, r, .Sync)
			return
		}
	}
	hbuf: [HISTORY_MAX]u8
	hn, hreason2 := read_private_file(host_fd, MODEL_HISTORY_NAME, hbuf[:], 0, device)
	if hreason2 != .None {
		set_store_error(out, hreason2, .Read)
		return
	}
	hist: ms.History
	hok: bool
	if ctx.profile {
		hist, hok = profile_history_decode(hbuf[:hn], header.identity, ctx.pmanifest.catalog, pm)
	} else {
		hist, hok = history_decode(hbuf[:hn], header.identity, pm)
	}
	if !hok {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	ctx.hist = hist
	final := new(Model_Final, a)
	if final == nil {
		report_error(out, "out_of_memory")
		return
	}
	defer {
		if final.pin_fd >= 0 {close_fd(final.pin_fd)}
		mem.zero_explicit(final, size_of(Model_Final))
		free(final, a)
	}
	final^ = Model_Final{root = root_fd, host = host_fd, device = device, host_name = string(hname_arr[:]), binding = binding_buf, pin_fd = -1}
	if info.version == .Plan_1 {
		pfd, pr := session_open_file(host_fd, INSTANCE_PIN_NAME, device, final.pin[:])
		if pr != .None || final.pin != pin.? {
			if pfd >= 0 {close_fd(pfd)}
			set_store_error(out, .Corrupt, .Validate)
			return
		}
		final.has_pin, final.pin_fd = true, pfd
	}
	cheader, summary, cstatus := st.committed(root_fd, req.run_id, model_final_check, final, observe_model, ctx, req.op == .Model_Set)
	if cstatus.reason != .None {
		set_store_error(out, cstatus.reason, cstatus.phase)
		return
	}
	if cheader != header || summary.identity != header.identity {
		set_store_error(out, .Identity_Mismatch, .Validate)
		return
	}
	if ctx.overflow {
		set_store_error(out, .Limit, .Validate)
		return
	}
	// Every anchor must name a revision of this validated prefix, by digest.
	if ctx.mismatch || ctx.matched != int(ctx.hist.count) {
		set_store_error(out, .Corrupt, .Validate)
		return
	}
	if read_only {
		again: [HISTORY_MAX]u8
		again_size, reason := read_private_file(host_fd, MODEL_HISTORY_NAME, again[:], 0, device)
		if reason != .None || again_size != hn || again != hbuf {
			set_store_error(out, .Stale, .Validate)
			return
		}
	}
	terminal := summary.terminal.cause != .None
	if sink != nil {
		if req.op != .Model_Inspect {
			report_error(out, "usage")
			return
		}
		snap := Model_Snapshot{
			ctx = rawptr(ctx), plan = rawptr(plan), mask = pm, id = req.run_id,
			revision = summary.revision, terminal = terminal, origin = header.identity,
		}
		if !sink(sink_ctx, &snap) {
			report_error(out, "internal")
			return
		}
		out.kind = .Model_Report
		return
	}
	change: Maybe(Model_Change)
	enc: [HISTORY_MAX]u8
	if req.op == .Model_Set {
		next: ms.History
		res: ms.Result
		if ctx.profile {
			next, res = ms.propose_profile(
				ctx.hist, ctx.pmanifest.catalog, req.if_revision, set_mask, target,
				summary.revision, summary.digest, pm, terminal,
			)
		} else {
			next, res = ms.propose(ctx.hist, req.if_revision, set_mask, target, summary.revision, summary.digest, pm, terminal)
		}
		if res.outcome == .Refused {
			report_error(out, refusal_code(res.refusal))
			return
		}
		if res.outcome == .Appended {
			en: int
			if ctx.profile {
				en = profile_history_encode(header.identity, ctx.pmanifest.catalog, next, enc[:])
			} else {
				en = history_encode(header.identity, next, enc[:])
			}
			if en == 0 {
				report_error(out, "internal")
				return
			}
			change = Model_Change{host = host_fd, device = device, next = next, encoded = enc[:en], publish = publish}
		}
		ctx.has_result = true
		ctx.result = res
	}
	model_answer(ctx, plan, pm, req.run_id, summary.revision, summary.digest, terminal, change, a, out)
}
