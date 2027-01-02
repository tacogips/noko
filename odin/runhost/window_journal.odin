#+build darwin
package runhost

// Host side of the durable window journal (docs/migration/noko-window-durable.md,
// One committed cursor). It pairs the two runstate workspaces of a Session with
// their own window caches and drives the real runstore window entry points. It
// starts nothing and mints no right. The per-attempt driver is wired later.
//
// Contract for the driver
//   window_journal_init        once, after identity, header and binding bytes are set
//   window_journal_create      run path, creates the image and the first receipt
//   window_journal_reopen      resume path, verified fold of the selected prefix
//   window_journal_recover     after reopen, one fenced replacement record
//   window_journal_repair_receipt  guarded receipt repair of the confirmed head
//   window_journal_advance     propose, stage agent bytes, append, swap, receipt
//   window_journal_input       verified, copied input of one Reserved key
//   window_journal_entry       the live Dispatched entry after a fresh Dispatch
//   window_journal_owner_ok    pre start ownership and binding check
//   window_journal_stopped     true after an uncertain commit or receipt error
//   window_journal_release     wipes and frees, reverse order, safe to repeat
//
// Pairing. ws_a goes with caches[0] and ws_b with caches[1] for the whole life.
// A swap of head and scratch swaps the caches with them because the cache of a
// workspace is always found by its address. The head and its cache are never
// altered by a proposal, only the scratch pair is.
//
// Stop rule. An uncertain commit or a receipt error sets `stopped`. Every later
// call fails closed with no write. The driver then stops, drains its jobs and
// reopens through window_journal_reopen and window_journal_repair_receipt.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"

Window_Journal :: struct {
	s:       ^Session,
	env:     rs.Window_Env,
	caches:  [2]rs.Window_Cache,
	buf:     []u8, // one result read, MAX_TEXT_BYTES
	a:       mem.Allocator,
	stopped: bool,
	reason:  st.Reason, // why the journal stopped
	ready:   bool,
}

// Allocates the paired caches and one read buffer from `a`. The session must
// already hold identity, header, binding bytes and both workspaces. The session
// keeps its plan field. The binding plan is the one of the checked view, which
// the pin owns. False leaves nothing allocated.
window_journal_init :: proc(j: ^Window_Journal, s: ^Session, view: fr.Window_View, a: mem.Allocator) -> bool {
	if j == nil || j.ready || s == nil || s.ws_a == nil || s.ws_b == nil || s.ws_a == s.ws_b ||
	   view.plan == nil || a.procedure == nil || s.identity.run_id == 0 || s.identity != s.header.identity {
		return false
	}
	buf, err := make([]u8, fr.MAX_TEXT_BYTES, a)
	if err != nil {
		return false
	}
	j^ = {s = s, env = {plan = view.plan, view = view}, buf = buf, a = a}
	if !rs.window_cache_init(&j.caches[0], a) || !rs.window_cache_init(&j.caches[1], a) {
		window_journal_release(j)
		return false
	}
	// The window owner builds a view that is never admitted. Init runs only after
	// the session sealed or reopened the binding, which carries the authority
	// and grant checks. Every create and reopen re-verifies the binding bytes
	// in window_journal_binding_ok before any write.
	view.plan.admitted = true
	s.binding = {plan = view.plan, identity = s.identity, mode = .Window}
	j.ready = true
	return true
}

// Releases in reverse order of allocation. Safe to repeat.
window_journal_release :: proc(j: ^Window_Journal) {
	if j == nil {
		return
	}
	rs.window_cache_release(&j.caches[1])
	rs.window_cache_release(&j.caches[0])
	if j.buf != nil {
		mem.zero_explicit(raw_data(j.buf), len(j.buf))
		delete(j.buf, j.a)
	}
	j^ = {}
}

window_journal_stopped :: proc(j: ^Window_Journal) -> bool {
	return j == nil || !j.ready || j.stopped
}

// The cache paired with one of the two workspaces, or nil for any other pointer.
@(private)
journal_cache :: proc(j: ^Window_Journal, w: ^rs.Workspace) -> ^rs.Window_Cache {
	if j == nil || !j.ready || j.s == nil || w == nil {
		return nil
	}
	if w == j.s.ws_a {
		return &j.caches[0]
	}
	if w == j.s.ws_b {
		return &j.caches[1]
	}
	return nil
}

// The cache of the confirmed head, borrowed until the next commit.
window_journal_head_cache :: proc(j: ^Window_Journal) -> ^rs.Window_Cache {
	if j == nil || !j.ready {
		return nil
	}
	return journal_cache(j, j.s.head)
}

@(private)
journal_fail :: proc(j: ^Window_Journal, reason: st.Reason, phase: st.Phase) {
	if j.s.out != nil {
		set_store_error(j.s.out, reason, phase)
	}
}

@(private)
journal_stop :: proc(j: ^Window_Journal, reason: st.Reason, phase: st.Phase) {
	j.stopped = true
	j.reason = reason
	journal_fail(j, reason, phase)
}

// Both pairs must be sound before any write. Head and scratch are the two
// session workspaces with their own caches.
@(private)
journal_pairs :: proc(j: ^Window_Journal) -> (hc, sc: ^rs.Window_Cache, ok: bool) {
	if j == nil || !j.ready || j.stopped || j.s.head == nil || j.s.scratch == nil || j.s.head == j.s.scratch {
		return nil, nil, false
	}
	hc, sc = journal_cache(j, j.s.head), journal_cache(j, j.s.scratch)
	return hc, sc, hc != nil && sc != nil && hc != sc
}

// The closure that names the agent bytes of a Complete/Success record: the one
// matching Success closure, or the decisive Failure closure of a canonical
// overflow. Structure only. The window fold proves kind, phase and excess.
@(private)
journal_evidence :: proc(j: ^Window_Journal, record: rs.Record, current: ^rs.Workspace = nil) -> (r: rs.Receipt, ok: bool) {
	if at, overflow := st.window_overflow_closure(record, j.s.header, record.revision, journal_pin(j, current)); overflow {
		return record.closed[at], true
	}
	r = record.closed[0]
	e := record.event
	return r, record.closed_count == 1 && r.ticket == e.key.ticket && r.attempt == e.key.attempt && r.disposition == .Success
}

// The pin of the record's wave, read from the confirmed head cache. A record
// that is not a worker of that wave has no overflow, so a zero pin is returned.
@(private)
journal_pin :: proc(j: ^Window_Journal, current: ^rs.Workspace = nil) -> st.Window_Pin {
	c := journal_cache(j, current if current != nil else j.s.head)
	if c == nil || !c.opened {return {}}
	w := &c.cursor.window
	return {window = true, pinned = true, wave = w.id, source = c.source_step, worker = w.worker, join = w.join, n = w.n, c = w.c}
}

// The staged bytes the record needs, read back from the blob by key and ref.
// Only a canonical agent Complete success has any, exactly where replay reads
// them, so a proposal and a replay can never differ. Size, hash and EOF are
// checked by the reader and the hash and text once more here. The bytes live in
// the journal buffer until the next call.
@(private)
journal_payload :: proc(j: ^Window_Journal, record: rs.Record, current: ^rs.Workspace = nil) -> (payload: []u8, reason: st.Reason) {
	e := record.event
	if e.op != .Complete || e.outcome != .Success || fr.plan_node_kind(j.env.plan, e.key.ticket.step) != .Agent {
		return nil, .None
	}
	r, found := journal_evidence(j, record, current)
	if !found || r.output.size == 0 || int(r.output.size) > len(j.buf) {
		return nil, .Corrupt
	}
	mem.zero_explicit(raw_data(j.buf), len(j.buf))
	n, rr := result_reader(&j.s.result_ctx, e.key, r.output, j.buf)
	if rr != .None {
		return nil, rr
	}
	if n < 0 || n > len(j.buf) || n != int(r.output.size) {
		return nil, .Bad_Result
	}
	out := j.buf[:n]
	if ref_of(out) != r.output || !fr.text_valid(out) {
		return nil, .Bad_Result
	}
	return out, .None
}

// Reads one staged agent result for the driver with the same checks as replay.
// The destination must hold the whole result. A failure wipes the destination.
window_journal_read_result :: proc(j: ^Window_Journal, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, st.Reason) {
	if j == nil || !j.ready || key.identity != j.s.identity {
		return 0, .Invalid
	}
	return result_reader(&j.s.result_ctx, key, ref, dst)
}

@(private)
journal_reason :: proc "contextless" (v: rs.Window_Verdict) -> st.Reason {
	switch v {
	case .Ok: return .None
	case .Invalid, .Mismatch: return .Invalid
	case .Identity: return .Identity_Mismatch
	case .Stale: return .Stale
	case .Frozen: return .Frozen
	case .Limit: return .Limit
	}
	return .Invalid
}

// The runstore Window_Validate callback. Proves one proposed or stored record
// against the confirmed head, reading the agent bytes from the blob. On any
// failure the scratch pair is revoked and nothing was published.
@(private)
journal_validate :: proc(ctx: rawptr, current: ^rs.Workspace, record: rs.Record, scratch: ^rs.Workspace) -> st.Reason {
	j := cast(^Window_Journal)ctx
	if j == nil || !j.ready || j.s == nil || current != j.s.head || scratch != j.s.scratch {
		return .Invalid
	}
	return journal_validate_pair(j, current, scratch, record)
}

@(private)
journal_validate_pair :: proc(j: ^Window_Journal, current, scratch: ^rs.Workspace, record: rs.Record) -> st.Reason {
	cc, sc := journal_cache(j, current), journal_cache(j, scratch)
	if cc == nil || sc == nil || cc == sc {
		return .Invalid
	}
	defer mem.zero_explicit(raw_data(j.buf), len(j.buf))
	payload, reason := journal_payload(j, record, current)
	if reason != .None {
		rs.window_cache_clear(sc)
		return reason
	}
	return journal_reason(rs.window_apply_record(current, cc, j.env, record, payload, scratch, sc))
}

// The runstore Window_Replay callback. Folds the selected prefix into the two
// workspaces and their caches, then verifies the returned pair in full. Mints
// no right. On failure all four are revoked.
@(private)
journal_replay :: proc(ctx: rawptr, a, b: ^rs.Workspace, plan: ^fr.Plan, header: rs.Header, expected: rs.Identity, revision: u64, read: rs.Read_Record, read_ctx: rawptr) -> (head: ^rs.Workspace, ok: bool) {
	j := cast(^Window_Journal)ctx
	if j == nil || !j.ready || j.s == nil || a != j.s.ws_a || b != j.s.ws_b || plan != j.env.plan {
		return nil, false
	}
	h, c, good := rs.window_replay_prefix(a, b, &j.caches[0], &j.caches[1], j.env, header, expected, revision, read, read_ctx)
	if !good || h == nil || c == nil || c != journal_cache(j, h) || !rs.window_cache_verify(h, c) {
		a.revision, b.revision = 0, 0
		rs.window_cache_clear(&j.caches[0])
		rs.window_cache_clear(&j.caches[1])
		return nil, false
	}
	return h, true
}

// Image version, identity and binding must all agree. The selected image has to
// be a window image of this identity, the sealed binding bytes a window binding
// of this header, and the binding file the very bytes the session holds.
window_journal_binding_ok :: proc(j: ^Window_Journal) -> st.Reason {
	if j == nil || !j.ready {
		return .Invalid
	}
	s := j.s
	if s.binding.mode != .Window || s.binding.plan != j.env.plan || s.binding.identity != s.identity || s.header.identity != s.identity {
		return .Identity_Mismatch
	}
	header, _, _, mode, ok := decode_binding_any(s.binding_bytes[:])
	if !ok || mode != .Window || header != s.header {
		return .Policy
	}
	// A window has no admitted plan pin, so the window-aware recheck applies.
	if !receipt_recheck_binding(s) {
		return .Policy
	}
	return .None
}

// Pre start ownership. The selected head equals the confirmed stamp and head,
// the root and host binding still hold. The driver samples again before it
// consumes a start.
window_journal_owner_ok :: proc(j: ^Window_Journal) -> bool {
	if j == nil || !j.ready || j.stopped || !j.s.owner_live || j.s.head == nil {
		return false
	}
	s := j.s
	// Between appends the head is the one the last append verified.
	summary, ist := st.inspect_live(&s.owner, s.token, s.identity, s.stamp, s.head)
	return ist.reason == .None && summary.mode == .Window && st.compare_head(s.stamp, summary) == .None &&
		summary.revision == s.head.revision && receipt_recheck_binding(s)
}

// Creates the window image and publishes the first confirmed receipt. The
// session owner is live and the host directory holds source and binding.
window_journal_create :: proc(j: ^Window_Journal) -> bool {
	if j == nil || !j.ready || j.stopped || !j.s.owner_live {
		return false
	}
	s := j.s
	if reason := window_journal_binding_ok(j); reason != .None {
		journal_fail(j, reason, .Validate)
		return false
	}
	result, stamp := st.create(&s.owner, s.token, s.header, s.binding, s.ws_a)
	if result.status.reason == .Unknown_Commit {
		handle_unknown(s, st.Stamp{}, result)
		j.stopped, j.reason = true, .Unknown_Commit
		return false
	}
	if result.status.reason != .None {
		journal_fail(j, result.status.reason, result.status.phase)
		return false
	}
	rs.window_cache_clear(&j.caches[0])
	rs.window_cache_clear(&j.caches[1])
	s.stamp, s.head, s.scratch = stamp, s.ws_a, s.ws_b
	hit_barrier(s, .Before_Initial_Receipt)
	if reason := publish_receipt(s); reason != .None {
		journal_stop(j, reason, .Acknowledge)
		return false
	}
	hit_barrier(s, .After_Create)
	return true
}

// Reopens the selected image through the window fold. Both caches are rebuilt
// from the committed prefix and verified in full before the head is exposed.
// Recovery and receipt repair stay separate calls.
window_journal_reopen :: proc(j: ^Window_Journal) -> bool {
	if j == nil || !j.ready || !j.s.owner_live {
		return false
	}
	s := j.s
	if reason := window_journal_binding_ok(j); reason != .None {
		journal_fail(j, reason, .Validate)
		return false
	}
	summary, ist := st.inspect(&s.owner, s.token, s.identity, 0, {})
	if ist.reason != .None {
		journal_fail(j, ist.reason, ist.phase)
		return false
	}
	if summary.identity != s.identity || summary.mode != .Window {
		journal_fail(j, .Identity_Mismatch, .Validate)
		return false
	}
	head, stamp, rst := st.window_rebuild(
		&s.owner, s.token, s.header, s.binding, summary.revision, summary.digest,
		result_reader, &s.result_ctx, s.ws_a, s.ws_b, journal_replay, j,
	)
	if rst.reason != .None {
		journal_fail(j, rst.reason, rst.phase)
		return false
	}
	cache := journal_cache(j, head)
	if head == nil || cache == nil || head.header != s.header || stamp.revision != summary.revision || !rs.window_cache_verify(head, cache) {
		rs.window_cache_clear(&j.caches[0])
		rs.window_cache_clear(&j.caches[1])
		journal_fail(j, .Corrupt, .Validate)
		return false
	}
	s.summary = summary
	s.head, s.stamp = head, stamp
	s.scratch = s.ws_b if head == s.ws_a else s.ws_a
	j.stopped, j.reason = false, .None
	return true
}

// Guarded repair of the confirmed head receipt. An absent receipt is installed,
// a proven earlier one replaced and anything else is kept and refused.
window_journal_repair_receipt :: proc(j: ^Window_Journal) -> bool {
	if j == nil || !j.ready || j.s.head == nil {
		return false
	}
	if reason := ensure_receipt(j.s); reason != .None {
		journal_stop(j, reason, .Acknowledge)
		return false
	}
	return true
}

// Installs a committed successor. Only a definite commit reaches here. The
// head and scratch swap, and the caches follow by address. The normal confirmed
// receipt is published before the caller may produce an effect. A receipt error
// stops the journal. The head is already the committed one.
//
// `predecessor` is the stamp a live append replaced, so a receipt that still
// names it costs one head inspection. Recovery passes nothing and keeps the
// full ancestry query. For r earlier frames a live append visits 2r in the
// append, r+1 in its candidate and 2(r+1) here, where only the last frame is
// decoded.
@(private)
journal_install :: proc(j: ^Window_Journal, successor: st.Stamp, op: rs.Operation, predecessor: st.Stamp = {}) -> Adv {
	s := j.s
	old := s.head
	s.head = s.scratch
	s.scratch = old
	s.stamp = successor
	if reason := publish_receipt(s, predecessor); reason != .None {
		journal_stop(j, reason, .Acknowledge)
		return .Error
	}
	note_terminal_commit(s, old.terminal.cause, op)
	switch op {
	case .Reserve: hit_barrier(s, .After_Reserve)
	case .Dispatch: hit_barrier(s, .After_Dispatch)
	case .Complete: hit_barrier(s, .After_Receipt_Commit)
	case .Park, .Answer_True, .Answer_False, .Poll, .Progress, .Stop, .Recover:
	case .Replace_Reserve, .Prompt_Reject, .Prompt_Retry, .Watch_Meta: // legacy window journal refuses these
	case .Reconcile, .Loss: // version two only, no window journal carries them
	}
	return .Committed
}

// Publishes one proposed record. A failure or an uncertain commit never swaps.
// Uncertainty stops the journal and resolves from metadata with no launch.
window_journal_append :: proc(j: ^Window_Journal, record: rs.Record) -> Adv {
	_, sc, ok := journal_pairs(j)
	if !ok {
		return .Error
	}
	s := j.s
	prev := s.stamp
	result, successor := st.window_append(&s.owner, s.token, s.stamp, s.head, s.binding, record.event, record, journal_validate, j, s.scratch)
	if result.status.reason == .None {
		trace_record(s, record)
		return journal_install(j, successor, record.event.op, prev)
	}
	rs.window_cache_clear(sc)
	if result.status.reason == .Unknown_Commit {
		j.stopped, j.reason = true, .Unknown_Commit
		handle_unknown(s, prev, result)
		return .Unknown
	}
	journal_fail(j, result.status.reason, result.status.phase)
	return .Error
}

// Proposes the next record from the confirmed pair with the real window fold.
window_journal_prepare :: proc(j: ^Window_Journal, sample: rs.Sample, command: rs.Command) -> rs.Decision {
	hc, sc, ok := journal_pairs(j)
	if !ok {
		return {}
	}
	s := j.s
	return rs.window_prepare(s.head, hc, j.env, s.identity, s.head.revision, sample, command, s.scratch, sc)
}

// Propose and publish. Clock loss is folded into the explicit Stop first so that
// every stored proposal is exactly the recorded one. Winning agent bytes are
// staged by key and ref before the append. If a stop wins after staging, the
// stop is proposed and published instead and the blob stays inert. The event
// that commits decides, never the requested one.
window_journal_advance :: proc(j: ^Window_Journal, sample: rs.Sample, command_in: rs.Command, clock_lost: bool) -> Adv {
	if _, _, ok := journal_pairs(j); !ok {
		return .Error
	}
	s := j.s
	command, use := command_in, sample
	if clock_lost {
		use = pin_clock_sample(use, s.head.last_ms)
		if command.event.op != .Stop {
			command = {event = {op = .Stop, reason = .Clock_Lost}}
		}
	}
	decision := window_journal_prepare(j, use, command)
	switch decision.status {
	case .Idle: return .Idle
	case .Frozen: return .Frozen
	case .Stale, .Invalid: return .Stale
	case .Rejected_Identity:
		journal_fail(j, .Identity_Mismatch, .Validate)
		return .Error
	case .Rejected_Revision:
		journal_fail(j, .Stale, .Validate)
		return .Error
	case .Prepared:
	}
	record := decision.record
	e := record.event
	if e.op == .Complete && e.outcome == .Success && fr.plan_node_kind(j.env.plan, e.key.ticket.step) == .Agent {
		evidence, found := journal_evidence(j, record)
		if !found || evidence.output.size == 0 || evidence.output.hash == ([32]u8{}) {
			journal_fail(j, .Corrupt, .Validate)
			return .Error
		}
		if r := stage_result(&s.result_ctx, e.key, evidence.output, command.payload); r != .None {
			journal_fail(j, r, .Stage)
			return .Error
		}
		hit_barrier(s, .After_Result_Sync)
		sample2, lost2 := current_sample(s)
		if lost2 {
			sample2 = pin_clock_sample(sample2, s.head.last_ms)
		}
		if stop_wins(s, sample2, lost2) {
			stop := rs.Command{event = {op = .Poll}}
			if lost2 {
				stop = {event = {op = .Stop, reason = .Clock_Lost}}
			}
			d2 := window_journal_prepare(j, sample2, stop)
			if d2.status == .Prepared {
				return window_journal_append(j, d2.record)
			}
			if d2.status == .Idle {
				return .Idle
			}
			journal_fail(j, .Invalid, .Validate)
			return .Error
		}
	}
	return window_journal_append(j, record)
}

// One fenced recovery record after a takeover. Replaces only Reserved attempts
// and preserves serials and cursor. Unresolved Dispatch freezes the run and is
// never repeated. A higher priority stop commits instead. When nothing needs
// replacing the fence is released after a fresh inspection with no write. No
// right is minted. A Committed result means the confirmed receipt is published.
window_journal_recover :: proc(j: ^Window_Journal, sample: rs.Sample, clock_lost: bool) -> Adv {
	if _, _, ok := journal_pairs(j); !ok {
		return .Error
	}
	s := j.s
	if !s.owner_live || !s.owner.recovery_required {
		return .Idle
	}
	use := sample
	command := rs.Command{event = {op = .Recover}}
	if clock_lost {
		use = pin_clock_sample(use, s.head.last_ms)
		command = {event = {op = .Stop, reason = .Clock_Lost}}
	}
	decision := window_journal_prepare(j, use, command)
	_, sc, _ := journal_pairs(j)
	prev := s.stamp
	switch decision.status {
	case .Prepared:
		result, successor := st.window_recover(&s.owner, s.token, s.stamp, s.head, s.binding, decision.record, journal_validate, j, s.scratch)
		if result.status.reason == .None && result.outcome == .Committed {
			return journal_install(j, successor, decision.record.event.op)
		}
		rs.window_cache_clear(sc)
		if result.status.reason == .Unknown_Commit {
			j.stopped, j.reason = true, .Unknown_Commit
			handle_unknown(s, prev, result.commit)
			return .Unknown
		}
		journal_fail(j, result.status.reason if result.status.reason != .None else .Invalid, result.status.phase)
		return .Error
	case .Idle:
		result, _ := st.window_recover_idle(&s.owner, s.token, s.stamp, s.head, s.binding)
		if result.status.reason != .None || result.outcome != .Idle {
			journal_fail(j, result.status.reason if result.status.reason != .None else .Invalid, result.status.phase)
			return .Error
		}
		return .Idle
	case .Frozen:
		return .Frozen
	case .Stale, .Invalid:
		return .Stale
	case .Rejected_Identity:
		journal_fail(j, .Identity_Mismatch, .Validate)
		return .Error
	case .Rejected_Revision:
		journal_fail(j, .Stale, .Validate)
		return .Error
	}
	return .Error
}

// The live Dispatched entry of one key. Used right after a committed Dispatch of
// this acquisition. Replay and recovery never call it to mint anything.
window_journal_entry :: proc(j: ^Window_Journal, key: rs.Key) -> (entry: rs.Active, ok: bool) {
	if j == nil || !j.ready || j.s.head == nil {
		return {}, false
	}
	for e in rs.active_view(j.s.head) {
		if e.key == key && e.phase == .Dispatched {
			return e, true
		}
	}
	return {}, false
}

// The input of one Reserved key, verified and copied into the session buffer so
// it stays alive through the job. A worker operand comes from the checked view.
// The join array and the source text must hash to the ref the head holds, with
// the exact size. The returned string borrows s.input_copy until the next call.
window_journal_input :: proc(j: ^Window_Journal, key: rs.Key) -> (kind: fr.Node_Kind, input: string, ok: bool) {
	hc, _, paired := journal_pairs(j)
	if !paired {
		return {}, "", false
	}
	s := j.s
	kind, input, ok = rs.window_reservation_input(s.head, hc, j.env, key)
	if !ok || len(input) > len(s.input_copy) || len(input) > fr.MAX_JOINED_BYTES {
		return {}, "", false
	}
	t := key.ticket
	bytes := transmute([]u8)input
	worker := hc.opened && t.wave != 0 && t.wave == hc.cursor.window.id && t.step == hc.cursor.window.worker
	if worker {
		if len(bytes) > fr.MAX_TEXT_BYTES || !fr.text_valid(bytes) {
			return {}, "", false
		}
	} else if ref_of(bytes) != s.head.input && !(len(bytes) == 0 && s.head.input.size == 0) {
		return {}, "", false
	}
	copy(s.input_copy[:], bytes)
	return kind, string(s.input_copy[:len(bytes)]), true
}
