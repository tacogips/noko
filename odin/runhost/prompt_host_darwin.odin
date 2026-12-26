package runhost

// Typed operations of the prompt repair opt-in for direct consumers: create,
// verified reopen, one paired transition, the one explicit repair and history
// views. Nothing here starts a worker or process. An acknowledged launch record
// is history, not permission: prompt_drive_darwin.odin must still consume
// agentpolicy and adapter authorization.

import "../adapter"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

PROMPT_BODY_DOMAIN :: "noko-prompt-admission-v1/body"
PROMPT_ASSEMBLY_DOMAIN :: "noko-prompt-admission-v1/assembly"
PROMPT_FRAME_DOMAIN :: "noko-prompt-admission-v1/frame"

@(private)
Prompt_Engines :: struct {
	cur, next, restored, spare: rc.Engine,
	image, compare: [rc.IMAGE_MAX]u8,
}

// Heap owned from create or open until prompt_host_close.
Prompt_Host :: struct {
	a: mem.Allocator,
	root_fd, host_fd: i32,
	device: u64,
	owns_fds: bool,
	// Observes the descriptor releases in a test build; empty otherwise.
	release_probe: st.Release_Probe,
	owner: st.Owner,
	token: u64,
	owner_live: bool,
	policy: Prompt_Policy,
	plan: ^fr.Plan,
	ws_a, ws_b, head, scratch: ^rs.Workspace,
	engines: ^Prompt_Engines,
	chain: st.Prompt_Chain,
	stamp: st.Stamp,
	result_ctx: Result_Ctx,
	authorized: bool, // the supplied grant matched the sealed one
	fenced: bool, // reopened: history and safety only until a repair commits
	dead: bool, // an indeterminate append, only a reopen may continue
	// The new-work record now being published. The counter and the callback are
	// used by test and driver builds only.
	check_op: rs.Operation,
	check_count: u64,
	before_check: proc(h: ^Prompt_Host),
}

Prompt_Result :: struct {
	reason: st.Reason,
	status: rs.Status,
	deny: Prompt_Deny,
	repair: rp.Repair_Deny,
	record: rs.Record,
}

// One explicit repair request. text is borrowed for the call only.
Prompt_Repair :: struct {
	id, head: u64,
	renewal: u32,
	text: string,
	consent, revoked, cancelled: bool,
	boot: [16]u8,
	now_ms: u64,
	grant: fr.Grant,
}

// History by value. No workspace, engine or right is exposed.
Prompt_View :: struct {
	revision: u64,
	digest: st.Digest,
	phase: rs.Prompt_Phase,
	rejection: st.Prompt_Rejection,
	parent, successor: rs.Key,
	parked_revision, retried_revision: u64,
	parent_frame_bytes, successor_frame_bytes: u64,
	retry_id, retry_head: u64,
	intent, image: st.Digest,
	image_size, effective_limit, scheduler_used, launches, allowance_used: u32,
	charged: u64,
	terminal: rs.Cause,
	blocked, unknown: bool,
}

@(private)
prompt_commit :: proc(domain, value: string) -> st.Digest {
	a := sha256(transmute([]u8)domain)
	return sha256_parts(a[:], transmute([]u8)value)
}

// Measure one assembled input. An empty rejection measures the original step
// input, otherwise the fixed handover line precedes text. assembled borrows dst
// or text. Nothing is retained.
prompt_measure :: proc(rejection: rp.Rejection, text: string, dst: []u8) -> (f: st.Prompt_Observed, assembled: string, ok: bool) {
	if rejection == .None {
		// The policy layer refuses blank, NUL or invalid input, so it must never
		// be claimed or dispatched.
		if len(text) == 0 || len(text) > fr.MAX_TEXT_BYTES || !utf8.valid_string(text) ||
		   strings.index_byte(text, 0) >= 0 || len(strings.trim_space(text)) == 0 {return {}, "", false}
		assembled = text
	} else {
		assembled = assemble_repair(dst, rejection, text) or_return
	}
	size := adapter.claude_frame_bytes(assembled) or_return
	f.body = prompt_commit(PROMPT_BODY_DOMAIN, text)
	f.assembly = prompt_commit(PROMPT_ASSEMBLY_DOMAIN, assembled)
	f.frame = prompt_commit(PROMPT_FRAME_DOMAIN, assembled)
	f.input_rev = prompt_le(f.assembly[:8])
	f.frame_bytes = size
	return f, assembled, f.input_rev != 0
}

@(private)
prompt_host_new :: proc(a: mem.Allocator) -> (h: ^Prompt_Host, ok: bool) {
	host, err := new(Prompt_Host, a)
	if err != nil || host == nil {return nil, false}
	host.a = a
	host.root_fd, host.host_fd = -1, -1
	host.owns_fds = true
	ea, eb, ee: mem.Allocator_Error
	host.ws_a, ea = new(rs.Workspace, a)
	host.ws_b, eb = new(rs.Workspace, a)
	host.engines, ee = new(Prompt_Engines, a)
	if ea != nil || eb != nil || ee != nil {
		prompt_host_close(host)
		return nil, false
	}
	return host, true
}

// Wipe and release once. Safe on a partly built host.
prompt_host_close :: proc(h: ^Prompt_Host) {
	_ = prompt_host_close_checked(h)
}

@(private)
prompt_host_seam :: proc(h: ^Prompt_Host, platform: Platform) {
	when st.RELEASE_FAULTS {
		h.release_probe = platform.release_probe
		h.owner.release_probe = platform.release_probe
	}
}

// As prompt_host_close. False when the owner or a directory did not close,
// now or after an earlier append of this host. Borrowed directories stay open.
prompt_host_close_checked :: proc(h: ^Prompt_Host) -> (released: bool) {
	if h == nil {return true}
	a := h.a
	released = true
	if h.owner_live && st.close(&h.owner, h.token).reason != .None {released = false}
	if h.owns_fds {
		if !release_slot(h.release_probe, &h.host_fd) {released = false}
		if !release_slot(h.release_probe, &h.root_fd) {released = false}
	}
	if h.plan != nil {fr.plan_release(&h.plan)}
	if h.engines != nil {
		mem.zero_explicit(h.engines, size_of(Prompt_Engines))
		free(h.engines, a)
	}
	for w in ([2]^rs.Workspace{h.ws_a, h.ws_b}) {
		if w != nil {
			mem.zero_explicit(w, size_of(rs.Workspace))
			free(w, a)
		}
	}
	mem.zero_explicit(h, size_of(Prompt_Host))
	free(h, a)
	return
}

@(private)
prompt_dir_name :: proc(buf: ^[18]u8, run_id: u64) -> string {
	id := id_hex(run_id)
	copy(buf[:2], "h-")
	copy(buf[2:], id[:])
	return string(buf[:])
}

@(private)
prompt_compile :: proc(h: ^Prompt_Host, source: []u8) -> bool {
	plan, code := fr.plan_compile(source, h.a)
	if code != .None || plan == nil {return false}
	h.plan = plan
	return progress_plan_ok(plan)
}

@(private)
prompt_arm_result :: proc(h: ^Prompt_Host) {
	h.result_ctx = {host_fd = h.host_fd, device = h.device, identity = h.policy.header.identity}
}

// Seal and publish a new run. Every file is synced before the journal exists.
prompt_host_create :: proc(root: string, source: []u8, run_id: u64, boot: [16]u8, now_ms: u64, grant: fr.Grant, cfg: Prompt_Config, a: mem.Allocator) -> (h: ^Prompt_Host, reason: st.Reason) {
	supplied := grant
	commitment, granted := admission_grant_commitment(grant)
	if !granted || !fr.grant_valid(&supplied) || !prompt_grant_ok(grant) {return nil, .Policy}
	host, made := prompt_host_new(a)
	if !made {return nil, .Limit}
	defer if reason != .None {
		prompt_host_close(host)
		h = nil
	}
	if !prompt_compile(host, source) {return nil, .Unsupported}
	policy, sealed := prompt_seal_policy(run_id, sha256(source), commitment, boot, now_ms, cfg)
	if !sealed {return nil, .Invalid}
	host.policy = policy
	apply_access_rule(host.plan, policy.rule)
	manifest, encoded := prompt_manifest_encode(policy)
	binding, bound := build_binding_v5(policy)
	if !encoded || !bound {return nil, .Invalid}
	root_fd, device, inode, walked := walk_root(root)
	if walked != .None {return nil, walked}
	host.root_fd, host.device = root_fd, device
	token, acquired := st.acquire(&host.owner, root_fd, device, inode)
	if acquired.reason != .None {return nil, acquired.reason}
	host.token, host.owner_live = token, true
	nbuf: [18]u8
	name := prompt_dir_name(&nbuf, run_id)
	for entry in ([2]string{name, name[2:]}) {
		exists, uncertain := entry_exists(root_fd, entry)
		if exists || uncertain {return nil, .Stale}
	}
	host_fd, made_dir := make_host_dir(root_fd, name)
	if made_dir != .None {return nil, made_dir}
	host.host_fd = host_fd
	if r := write_immutable(host_fd, PROMPT_MANIFEST_NAME, manifest[:], device); r != .None {return nil, r}
	if r := write_immutable(host_fd, "source", source, device); r != .None {return nil, r}
	if r := write_immutable(host_fd, "binding", binding[:], device); r != .None {return nil, r}
	prompt_arm_result(host)
	result, stamp := st.create_prompt(&host.owner, token, policy.header, {plan = host.plan, identity = policy.header.identity}, policy.anchor, host.ws_a)
	if result.status.reason != .None {return nil, result.status.reason}
	chain, started := st.prompt_chain_start(policy.header, policy.anchor)
	if !started {return nil, .Corrupt}
	host.chain = chain
	host.stamp = stamp
	host.head, host.scratch = host.ws_a, host.ws_b
	host.authorized = true
	return host, .None
}

// Read the binding, manifest and source of an existing run and rebuild the
// sealed policy. host_fd, root_fd and device are already set.
@(private)
prompt_load :: proc(h: ^Prompt_Host, run_id: u64) -> st.Reason {
	binding: [BINDING_BYTES]u8
	n, r := read_private_file(h.host_fd, "binding", binding[:], BINDING_BYTES, h.device)
	if r != .None {return r}
	if !binding_is_v5(binding[:n]) {return .Unsupported}
	manifest: [PROMPT_MANIFEST_BYTES]u8
	mn, mr := read_private_file(h.host_fd, PROMPT_MANIFEST_NAME, manifest[:], PROMPT_MANIFEST_BYTES, h.device)
	if mr != .None {return mr}
	// A monitored manifest beside this binding is a mixed generation.
	mixed, uncertain := entry_exists(h.host_fd, PROGRESS_MANIFEST_NAME)
	if mixed || uncertain {return .Corrupt}
	policy, ok := prompt_open_policy(binding[:n], manifest[:mn])
	if !ok {return .Corrupt}
	if policy.header.identity.run_id != run_id {return .Identity_Mismatch}
	h.policy = policy
	source, err := make([]u8, fr.MAX_INPUT_BYTES, h.a)
	if err != nil {return .Limit}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, h.a)
	}
	sn, sr := read_private_file(h.host_fd, "source", source, 0, h.device)
	if sr != .None {return sr}
	if sha256(source[:sn]) != policy.header.identity.definition {return .Corrupt}
	if !prompt_compile(h, source[:sn]) {return .Corrupt}
	apply_access_rule(h.plan, policy.rule)
	prompt_arm_result(h)
	return .None
}

// Restore the named image and check it against the header and policy. The mode
// bits are absent from the image and are sealed by the journal header.
@(private)
prompt_image_check :: proc(h: ^Prompt_Host, r: ^st.Prompt_Receipt) -> st.Reason {
	e := h.engines
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := progress_image_name(&nbuf, r.image)
	n, reason := read_private_file(h.host_fd, name, e.compare[:], int(r.image_size), h.device)
	if reason == .Missing {return .Incomplete}
	if reason != .None {return reason}
	want := rc.Restore_Expect{identity = h.policy.header.identity, head_revision = r.engine_head, commitment = r.image}
	if rc.restore(&e.restored, &e.spare, e.compare[:n], want) != .Ok {return .Corrupt}
	header := h.policy.header
	header.monitored = false
	header.prompt_retry = false
	if e.restored.header != header || e.restored.revision != r.engine_after ||
	   e.restored.digest != rc.policy_digest(h.policy.recovery) || e.restored.policy != h.policy.recovery {
		return .Corrupt
	}
	return .None
}

// Replay: derive the receipt again from the transition, the prior engine and
// the stored facts. Any difference rejects the whole prefix.
@(private)
prompt_observe :: proc(ctx: rawptr, prior, next: ^rs.Workspace, record: ^rs.Record, receipt: ^st.Prompt_Receipt, chain: ^st.Prompt_Chain) -> st.Reason {
	h := cast(^Prompt_Host)ctx
	e := h.engines
	derived, deny, _ := prompt_pair(&h.policy, h.plan, &e.cur, &e.next, e.image[:], prior, next, record, chain, receipt.observed)
	if deny != .None {return .Corrupt}
	stored := receipt^
	stored.links = {}
	if stored != derived {return .Corrupt}
	if derived.engine_after != derived.engine_before {
		if r := prompt_image_check(h, &derived); r != .None {return r}
		e.cur = e.next
	}
	prompt_receipt_evidence(record, receipt)
	return .None
}

@(private)
prompt_receipt_evidence :: proc(record: ^rs.Record, receipt: ^st.Prompt_Receipt) {
	when RUNHOST_DRIVER {
		if os.get_env_alloc("RH_PROMPT_RECEIPTS", context.temp_allocator) == "1" {
			encoded := st.prompt_receipt_encode(receipt^)
			digest := sha256(encoded[:])
			buf: [4][64]u8
			journal_previous, receipt_previous, record_digest := receipt.journal_previous, receipt.receipt_previous, receipt.record
			a := hex_lower(buf[0][:], journal_previous[:])
			b := hex_lower(buf[1][:], receipt_previous[:])
			c := hex_lower(buf[2][:], record_digest[:])
			d := hex_lower(buf[3][:], digest[:])
			fmt.eprintfln("prompt-receipt %d %s %s %s %s", record.revision,
				string(buf[0][:a]), string(buf[1][:b]), string(buf[2][:c]), string(buf[3][:d]))
		}
	} else {
		_ = fmt.eprintfln
		_ = os.get_env_alloc
		_ = record
		_ = receipt
	}
}

// Verified reopen under the owner. A supplied grant must be the sealed one even
// for reads and safety. Without it no launch record can ever be admitted.
prompt_host_open :: proc(root: string, run_id: u64, a: mem.Allocator, supplied: ^fr.Grant = nil) -> (h: ^Prompt_Host, reason: st.Reason) {
	if supplied != nil && !prompt_grant_ok(supplied^) {return nil, .Policy}
	host, made := prompt_host_new(a)
	if !made {return nil, .Limit}
	defer if reason != .None {
		prompt_host_close(host)
		h = nil
	}
	root_fd, device, inode, walked := walk_root(root)
	if walked != .None {return nil, walked}
	host.root_fd, host.device = root_fd, device
	nbuf: [18]u8
	host_fd, opened := open_named_dir(root_fd, prompt_dir_name(&nbuf, run_id))
	if opened != .None {return nil, opened}
	host.host_fd = host_fd
	if r := prompt_load(host, run_id); r != .None {return nil, r}
	if supplied != nil {
		commitment, ok := admission_grant_commitment(supplied^)
		if !ok || commitment != host.policy.grant {return nil, .Policy}
		host.authorized = true
	}
	token, acquired := st.acquire(&host.owner, root_fd, device, inode)
	if acquired.reason != .None {return nil, acquired.reason}
	host.token, host.owner_live = token, true
	header := host.policy.header
	head, chain, _, stamp, status := st.reopen_prompt(&host.owner, token, header, {plan = host.plan, identity = header.identity}, host.policy.anchor, result_reader, &host.result_ctx, prompt_observe, host, host.ws_a, host.ws_b)
	if status.reason != .None {return nil, status.reason}
	host.head = head
	host.scratch = host.ws_b if head == host.ws_a else host.ws_a
	host.chain = chain
	host.stamp = stamp
	host.fenced = true
	history_crash_cut("prompt_after_reopen")
	return host, .None
}

// Lock-free paired verification of one committed snapshot for a busy cancel.
// root_fd and host_fd are borrowed. Nothing is written.
@(private)
prompt_snapshot_verify :: proc(root_fd, host_fd: i32, device, run_id: u64, a: mem.Allocator) -> st.Reason {
	host, made := prompt_host_new(a)
	if !made {return .Limit}
	defer prompt_host_close(host)
	host.owns_fds = false
	host.root_fd, host.host_fd, host.device = root_fd, host_fd, device
	if r := prompt_load(host, run_id); r != .None {return r}
	_, _, _, status := st.committed_prompt(root_fd, host.policy.header, host.plan, host.policy.anchor, result_reader, &host.result_ctx, prompt_observe, host, host.ws_a, host.ws_b)
	return status.reason
}

// Asked by the store while it copies the selected prefix and once more after the
// pending image is synced, immediately before the rename that selects it.
@(private)
prompt_cancel_marked :: proc "contextless" (ctx: rawptr) -> bool {
	context = runtime.default_context()
	h := cast(^Prompt_Host)ctx
	when ODIN_TEST || RUNHOST_DRIVER {
		h.check_count += 1
		if h.before_check != nil {h.before_check(h)}
		// One call per copied chunk (as many as the revision), then the last one.
		if h.check_count == h.stamp.revision + 1 {prompt_cut(h.check_op, false)}
	}
	return marker_present(h.host_fd, h.device)
}

// A driver-only process cut beside a record that creates new work. Release
// builds compile the underlying exit to nothing.
@(private)
prompt_cut :: proc(op: rs.Operation, acknowledged: bool) {
	name: string
	#partial switch op {
	case .Reserve: name = acknowledged ? "prompt_after_ack:reserve" : "prompt_before_rename:reserve"
	case .Dispatch: name = acknowledged ? "prompt_after_ack:dispatch" : "prompt_before_rename:dispatch"
	case .Prompt_Retry: name = acknowledged ? "prompt_after_ack:retry" : "prompt_before_rename:retry"
	case .Complete: if acknowledged {name = "prompt_after_ack:complete"}
	}
	// An empty name would equal an unset selector.
	if name != "" {history_crash_cut(name)}
}

// One transition: prepare, pair, sync the image and then append. Nothing is
// written when the transition or its pairing is refused.
prompt_host_step :: proc(h: ^Prompt_Host, command: rs.Command, now_ms: u64, cancel: bool, facts: st.Prompt_Observed) -> (out: Prompt_Result) {
	if h == nil || !h.owner_live || h.dead {
		out.reason = .Ownership_Lost
		return
	}
	header := h.policy.header
	sample := rs.Sample{now_ms = now_ms, cancel = cancel || marker_present(h.host_fd, h.device)}
	decision := rs.prepare(h.head, h.plan, header.identity, rs.head_revision(h.head), sample, command, h.scratch)
	out.status = decision.status
	if decision.status != .Prepared {return}
	record := decision.record
	e := h.engines
	receipt, deny, why := prompt_pair(&h.policy, h.plan, &e.cur, &e.next, e.image[:], h.head, h.scratch, &record, &h.chain, facts)
	if deny != .None {
		out.deny, out.repair = deny, why
		return
	}
	if receipt.kind == .Request && receipt.effect.kind == u8(rc.Effect_Kind.Launch) && !h.authorized {
		out.deny = .Authority
		return
	}
	advanced := receipt.engine_after != receipt.engine_before
	if advanced {
		nbuf: [PROGRESS_NAME_BYTES]u8
		name := progress_image_name(&nbuf, receipt.image)
		if r := progress_write_same(h.host_fd, name, e.image[:receipt.image_size], e.compare[:], h.device); r != .None {
			out.reason = r
			return
		}
		history_crash_cut("prompt_after_image")
	}
	// The result blob is durable before the record that names it.
	if record.event.op == .Complete && record.event.outcome == .Success && len(command.payload) != 0 &&
	   fr.plan_node_kind(h.plan, record.event.key.ticket.step) == .Agent {
		if r := stage_result(&h.result_ctx, record.event.key, ref_of(command.payload), command.payload); r != .None {
			out.reason = r
			return
		}
		history_crash_cut("prompt_after_result")
	}
	// A cancellation that becomes visible during publication wins over new work.
	// Closing records are never held back by it.
	check: st.Cancel_Check
	op := record.event.op
	if op == .Reserve || op == .Dispatch || op == .Prompt_Retry {
		check = prompt_cancel_marked
		h.check_op, h.check_count = op, 0
	}
	result, successor := st.append_prompt(
		&h.owner, h.token, h.stamp, h.head, {plan = h.plan, identity = header.identity}, h.policy.anchor,
		sample, command, record, receipt, result_reader, &h.result_ctx, h.scratch, check, h,
	)
	if result.status.reason == .Cancelled && !cancel {
		// Nothing was selected. The same proposal under the cancellation can
		// only close the run.
		return prompt_host_step(h, command, now_ms, true, facts)
	}
	if result.status.reason != .None {
		out.reason = result.status.reason
		if result.status.reason == .Unknown_Commit {h.dead = true}
		return
	}
	linked := receipt
	linked.identity = record.identity
	linked.revision = record.revision
	linked.journal_previous = h.chain.journal
	linked.receipt_previous = h.chain.receipt
	linked.record = st.prompt_record_digest(record)
	if st.prompt_chain_accept(&h.chain, record, linked, successor.digest) != .None {
		h.dead = true
		out.reason = .Corrupt
		return
	}
	if advanced {e.cur = e.next}
	h.head, h.scratch = h.scratch, h.head
	h.stamp = successor
	prompt_cut(record.event.op, true)
	if record.event.op == .Prompt_Retry {h.fenced = false}
	out.record = record
	return
}

// The one explicit repair. A repeat of the committed request is classified
// before the stale head check and writes nothing. A fresh request commits the
// reservation, intent and charge together.
prompt_host_repair :: proc(h: ^Prompt_Host, request: Prompt_Repair) -> (class: rp.Retry_Class, out: Prompt_Result) {
	dst: [fr.MAX_TEXT_BYTES]u8
	defer mem.zero_explicit(raw_data(dst[:]), len(dst))
	class, out, _ = prompt_repair_into(h, request, dst[:])
	return
}

// As prompt_host_repair. The assembled input is written into dst and returned
// for the dispatch of the acknowledging process. It borrows dst.
@(private)
prompt_repair_into :: proc(h: ^Prompt_Host, request: Prompt_Repair, dst: []u8) -> (class: rp.Retry_Class, out: Prompt_Result, assembled: string) {
	if h == nil || !h.owner_live || h.dead {
		out.reason = .Ownership_Lost
		return .Invalid, out, ""
	}
	commitment, granted := admission_grant_commitment(request.grant)
	if !granted || commitment != h.policy.grant {
		out.deny = .Authority
		return .Invalid, out, ""
	}
	rejection: rp.Rejection
	switch h.chain.rejection {
	case .None:
		out.deny = .Unsupported
		return .Invalid, out, ""
	case .Local_Overflow:
		rejection = .Local_Overflow
	case .Provider_Refusal:
		rejection = .Provider_Refusal
	}
	facts, text, measured := prompt_measure(rejection, request.text, dst)
	if !measured {
		out.deny = .Facts
		return .Invalid, out, ""
	}
	assembled = text
	facts.retry_id, facts.retry_head = request.id, request.head
	facts.consent, facts.owner_ok = request.consent, true
	facts.revoked, facts.cancelled = request.revoked, request.cancelled
	facts.boot = request.boot
	facts.supplied_grant = commitment
	facts.renewal = request.renewal
	if h.chain.retried {
		// Rebuild the intent against the original reservation.
		original := rs.Record{expected = h.chain.retry_head}
		intent := prompt_intent(&h.policy, &original, &h.chain, h.chain.successor, facts, h.chain.retry_limit)
		class = rp.classify_retry({present = true, id = h.chain.retry_id, head = h.chain.retry_head, intent = h.chain.intent}, request.id, request.head, intent)
		return
	}
	class = rp.classify_retry({}, request.id, request.head, facts.assembly)
	if class != .Fresh {return}
	if request.head != rs.head_revision(h.head) {
		out.reason = .Stale
		return
	}
	authorized := h.authorized
	h.authorized = true
	out = prompt_host_step(h, {event = {op = .Prompt_Retry, key = h.chain.parent}}, request.now_ms, request.cancelled, facts)
	if out.reason != .None || out.status != .Prepared || out.deny != .None {h.authorized = authorized}
	return
}

prompt_host_view :: proc(h: ^Prompt_Host) -> (v: Prompt_View) {
	if h == nil || h.head == nil {return}
	c := &h.chain
	v.revision, v.digest = h.stamp.revision, h.stamp.digest
	if p, ok := rs.prompt_view(h.head); ok {
		v.phase = p.phase
		v.parent, v.successor = p.parent, p.successor
		v.parked_revision, v.retried_revision = p.parked_revision, p.retried_revision
	}
	v.rejection = c.rejection
	v.parent_frame_bytes, v.successor_frame_bytes = c.frame_bytes, c.retry_frame_bytes
	v.retry_id, v.retry_head, v.intent = c.retry_id, c.retry_head, c.intent
	v.image, v.image_size = c.image, c.image_size
	v.effective_limit = c.retried ? c.retry_limit : c.header_limit
	v.scheduler_used = h.head.scheduler.used
	v.charged = c.charged
	v.launches = rc.totals_of(&h.engines.cur).launches
	v.allowance_used = h.engines.cur.allowance_used
	if end, done := rs.terminal_view(h.head); done {v.terminal = end.cause}
	v.blocked = h.fenced && c.retried && !c.dispatched
	v.unknown = h.dead
	return
}

// Existing CLI entry points on a version 5 run. Status and ordinary resume never
// dispatch. Cancel closes the run through one safety record. Every path fully
// verifies the pair first. The session owner is released before the call.
@(private)
prompt_session :: proc(s: ^Session, out: ^Report) {
	req := s.req
	supplied := prompt_resolved_grant(req.grant)
	h, reason := prompt_host_open(req.root, req.run_id, s.a, req.has_grant ? &supplied : nil)
	if reason != .None {
		set_store_error(out, reason, .Validate)
		return
	}
	prompt_host_seam(h, s.platform)
	prompt_session_run(s, out, h)
	// The view is copied into the report, so a failed release leaves it whole.
	if !prompt_host_close_checked(h) {s.cleanup_failed = true}
}

@(private = "file")
prompt_session_run :: proc(s: ^Session, out: ^Report, h: ^Prompt_Host) {
	req := s.req
	if s.guard != nil || req.profile_mode || len(req.allow_model) != 0 || req.progress.enabled {
		report_error(out, "unsupported")
		return
	}
	terminal := h.head.terminal.cause != .None
	if req.op == .Cancel && !terminal {
		now, clock := now_of(s.platform)
		boot, booted := boot_of(s.platform)
		if !clock || !booted || boot != h.policy.boot {
			report_error(out, "clock")
			return
		}
		closed := prompt_host_step(h, {event = {op = .Stop, reason = .Cancel}}, now, true, {})
		if closed.reason != .None || closed.status != .Prepared || closed.deny != .None {
			failure := closed.reason
			if failure == .None {failure = .Invalid}
			set_store_error(out, failure, .Acknowledge)
			return
		}
	} else if req.op != .Status && req.op != .Cancel && !terminal {
		report_error(out, "unsupported")
		return
	}
	s.head, s.stamp, s.plan = h.head, h.stamp, h.plan
	s.rule = h.policy.rule
	fill_view(s, out)
	// The host still owns both and releases them.
	s.head, s.stamp, s.plan = nil, {}, nil
}
