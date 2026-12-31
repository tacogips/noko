#+build darwin
package workcli

// Darwin host of the delegation actions. Reads hold the topic shared lock over
// one board snapshot and create nothing. Edits go only through the guarded
// store entry. Reports never carry input, payload, findings, signatures or
// private paths.

import tp "../topics"
import topicstore "../topics/store"
import wb "../workboard"
import store "../workboard/store"
import "core:crypto"
import "core:sys/posix"

@(private)
Doc :: struct {
	b:     ^Buffer,
	json:  bool,
	count: int,
}

@(private)
doc_key :: proc(d: ^Doc, key: string) {
	if d.json {
		put(d.b, d.count == 0 ? "{" : ",")
		put_quoted(d.b, key, true)
		put(d.b, ":")
	} else {
		put(d.b, key)
		put(d.b, ": ")
	}
	d.count += 1
}

@(private)
doc_line :: proc(d: ^Doc) {
	if !d.json {put(d.b, "\n")}
}

@(private)
doc_text :: proc(d: ^Doc, key, value: string) {
	doc_key(d, key)
	if d.json {put_quoted(d.b, value, true)} else {put_escaped(d.b, value, false)}
	doc_line(d)
}

@(private)
doc_num :: proc(d: ^Doc, key: string, value: u64) {
	doc_key(d, key)
	put_u64(d.b, value)
	doc_line(d)
}

@(private)
doc_bool :: proc(d: ^Doc, key: string, value: bool) {
	doc_key(d, key)
	put(d.b, value ? "true" : "false")
	doc_line(d)
}

@(private)
doc_hex :: proc(d: ^Doc, key: string, bytes: []u8) {
	doc_key(d, key)
	if d.json {put_byte(d.b, '"')}
	for c in bytes {put_hex(d.b, u32(c), 2)}
	if d.json {put_byte(d.b, '"')}
	doc_line(d)
}

@(private)
doc_end :: proc(d: ^Doc) {
	if d.json {put(d.b, d.count == 0 ? "{}\n" : "}\n")}
}

@(private)
refuse :: proc(out: ^Buffer, json: bool, outcome: Outcome, reason: string) -> int {
	d := Doc{b = out, json = json}
	doc_text(&d, "outcome", outcome_name(outcome))
	doc_text(&d, "reason", reason)
	doc_end(&d)
	return exit_code(outcome)
}

@(private)
refuse_reason :: proc(out: ^Buffer, json: bool, why: wb.Reason) -> int {
	return refuse(out, json, outcome_of_reason(why), REASON_SLUGS[why])
}

@(private)
refuse_policy :: proc(out: ^Buffer, json: bool, why: tp.Reason) -> int {
	#partial switch why {
	case .Busy: return refuse(out, json, .Busy, "busy")
	case .Missing: return refuse(out, json, .Missing_Topic, "missing_topic")
	case .Wrong_Bot: return refuse(out, json, .Denied, "wrong_bot")
	case .Unsafe: return refuse(out, json, .Unsafe, "unsafe_store")
	case .Corrupt: return refuse(out, json, .Corrupt, "corrupt")
	}
	return refuse(out, json, .Io, "policy_unavailable")
}

@(private)
trusted_seconds :: proc(ctx: rawptr) -> (u64, bool) {
	t := posix.time(nil)
	if t <= 0 {return 0, false}
	return u64(t), true
}

// Every delegated task of the topic must belong to the named instance.
@(private)
binding_ok :: proc(s: ^wb.State, p: ^Delegation_Args, policy: topicstore.Scoped_Policy) -> bool {
	for &m in s.handover.tasks {
		if m.delegated && m.topic == p.topic && (m.bot != p.bot || m.topic_device != policy.device || m.topic_inode != policy.inode) {return false}
	}
	return true
}

@(private)
phase_label :: proc(m: ^wb.Managed, now: u64) -> string {
	if m.phase == .Active && !wb.lease_live(m, now) {return "expired"}
	return PHASE_NAMES[m.phase]
}

@(private)
next_actions :: proc(m: ^wb.Managed, now: u64) -> string {
	switch m.phase {
	case .Active: return wb.lease_live(m, now) ? "renew run handover release cancel" : "resume cancel"
	case .Pending: return "accept reject supersede cancel"
	case .Returned: return "retry supersede"
	case .Accepted: return "reopen"
	case .Suspended: return "answer cancel"
	case .Interrupted: return "resume cancel"
	case .Cancelled: return ""
	}
	return ""
}

// The fields a signer needs, shared by preview and status.
@(private)
put_fences :: proc(d: ^Doc, s: ^wb.State, p: ^Delegation_Args, policy: topicstore.Scoped_Policy, t: ^wb.Task, m: ^wb.Managed, now: u64) {
	doc_num(d, "now", now)
	doc_num(d, "version", s.version)
	doc_num(d, "task", u64(t.id))
	doc_text(d, "name", wb.name_string(&p.name))
	doc_num(d, "bot", p.bot)
	doc_num(d, "topic_device", policy.device)
	doc_num(d, "topic_inode", policy.inode)
	doc_num(d, "policy", u64(policy.revision))
	doc_bool(d, "policy_active", policy.life == .Active)
	doc_num(d, "device", s.handover.device)
	doc_num(d, "inode", s.handover.inode)
	nonce := s.handover.nonce
	if !s.handover.bound {crypto.rand_bytes(nonce[:])}
	doc_hex(d, "nonce", nonce[:])
	doc_num(d, "revision", t.revision)
	doc_num(d, "edit_version", t.edit_version)
	content := wb.task_content(t)
	doc_hex(d, "content", content[:])
	doc_num(d, "generation", m.generation)
	doc_num(d, "attempt", m.attempt)
	doc_num(d, "epoch", m.epoch)
	doc_num(d, "name_epoch", wb.name_epoch(&s.handover, p.topic, p.name))
	doc_num(d, "deadline", m.deadline)
	doc_hex(d, "head", m.head[:])
}

@(private)
report_status :: proc(d: ^Doc, s: ^wb.State, p: ^Delegation_Args, policy: topicstore.Scoped_Policy, t: ^wb.Task, m: ^wb.Managed, managed: bool, now: u64) {
	doc_text(d, "outcome", "ok")
	put_fences(d, s, p, policy, t, m, now)
	if !managed {
		doc_text(d, "phase", "unmanaged")
		doc_text(d, "next", "delegate")
		return
	}
	doc_hex(d, "owner", m.owner[:])
	doc_hex(d, "worker", m.worker[:])
	doc_hex(d, "reviewer", m.reviewer[:])
	doc_hex(d, "snapshot", m.snapshot[:])
	current, why := wb.current_snapshot(s, t.id)
	doc_text(d, "predecessors", why != .None ? REASON_SLUGS[why] : current == m.base ? "current" : "changed")
	if why == .None {doc_hex(d, "current_snapshot", current[:])}
	doc_hex(d, "delivery", m.delivery[:])
	doc_num(d, "finding_seq", m.finding)
	doc_text(d, "phase", phase_label(m, now))
	doc_bool(d, "expired", m.phase == .Active && !wb.lease_live(m, now))
	doc_text(d, "interrupted", m.phase == .Interrupted ? "released" : m.phase == .Active && !wb.lease_live(m, now) ? "expired" : "none")
	if m.phase == .Suspended && m.question_seq > 0 {
		doc_num(d, "question_id", m.question_id)
		doc_text(d, "question", string(s.handover.log[m.question_seq - 1].req.payload))
		doc_bool(d, "allows_continue", .Continue in m.choices)
		doc_bool(d, "allows_stop", .Stop in m.choices)
	}
	doc_text(d, "next", next_actions(m, now))
}

@(private)
doc_list :: proc(d: ^Doc, key: string, l: ^$L) {
	doc_key(d, key)
	put(d.b, "[")
	for i in 0 ..< int(l.n) {
		if i > 0 {put(d.b, ",")}
		put_quoted(d.b, tp.entry_string(&l.items[i]), true)
	}
	put(d.b, "]")
	doc_line(d)
}

// The delegation settings read under the same lock as the fences. Only local
// execution exists, whatever the settings name.
@(private)
put_settings :: proc(d: ^Doc, settings: ^tp.Policy) {
	restriction := "unrestricted"
	if settings.restrict_nodes {restriction = settings.nodes.n == 0 ? "local_only" : "listed"}
	doc_text(d, "node_restriction", restriction)
	doc_list(d, "delegatable_tags", &settings.tags)
	if settings.restrict_nodes {
		doc_list(d, "allow_delegate_nodes", &settings.nodes)
	} else {
		doc_key(d, "allow_delegate_nodes")
		put(d.b, "null")
		doc_line(d)
	}
	doc_list(d, "preferred_workflows", &settings.workflows)
	doc_text(d, "execution", "local")
}

@(private)
report_preview :: proc(d: ^Doc, s: ^wb.State, p: ^Delegation_Args, policy: topicstore.Scoped_Policy, t: ^wb.Task, managed: bool, now: u64) {
	input := transmute([]u8)p.values[.Input]
	pre, why := wb.predecessors(s, t.id)
	reason := ""
	busy := false
	for &other in s.handover.tasks {
		if other.delegated && other.task != t.id && other.topic == p.topic && other.name == p.name && wb.lease_live(&other, now) {busy = true}
	}
	settings := policy.policy
	switch {
	case managed: reason = "managed_task"
	case t.kind != .Task || t.status != .Todo: reason = "illegal_transition"
	case policy.life != .Active: reason = "inactive_policy"
	case tp.placement(&settings, tp.Candidate{local = true}) != .Eligible: reason = "unsupported_placement"
	case p.worker == p.reviewer || p.worker == (wb.Key{}) || p.reviewer == (wb.Key{}): reason = "not_authorized"
	case busy: reason = "name_busy"
	case why != .None: reason = REASON_SLUGS[why]
	}
	empty: wb.Managed
	doc_text(d, "outcome", "ok")
	doc_text(d, "operation", "noko.specialist.delegate")
	doc_bool(d, "eligible", reason == "")
	doc_text(d, "reason", reason)
	put_fences(d, s, p, policy, t, &empty, now)
	put_settings(d, &settings)
	doc_hex(d, "worker", p.worker[:])
	doc_hex(d, "reviewer", p.reviewer[:])
	doc_num(d, "ttl", p.ttl)
	doc_num(d, "deadline_proposed", now + p.ttl)
	digest := wb.sha256(input)
	doc_hex(d, "input_digest", digest[:])
	if why == .None {
		snapshot := wb.snapshot_digest(input, pre)
		doc_hex(d, "snapshot", snapshot[:])
	}
}

@(private)
report_list :: proc(d: ^Doc, s: ^wb.State, p: ^Delegation_Args, now: u64) {
	doc_text(d, "outcome", "ok")
	doc_num(d, "version", s.version)
	doc_key(d, "items")
	if d.json {put(d.b, "[")} else {put(d.b, "\n")}
	shown := 0
	last: u64
	more := false
	// The table is ascending by task.
	for &m in s.handover.tasks {
		if !m.delegated || m.topic != p.topic || u64(m.task) <= p.after {continue}
		if .Phase in p.seen && PHASE_NAMES[m.phase] != p.values[.Phase] {continue}
		if shown == LIST_LIMIT {
			more = true
			break
		}
		if d.json && shown > 0 {put(d.b, ",")}
		row := Doc{b = d.b, json = d.json}
		doc_num(&row, "task", u64(m.task))
		doc_text(&row, "name", wb.name_string(&m.name))
		doc_text(&row, "phase", phase_label(&m, now))
		doc_num(&row, "attempt", m.attempt)
		doc_num(&row, "epoch", m.epoch)
		doc_num(&row, "deadline", m.deadline)
		if d.json {put(d.b, "}")}
		shown += 1
		last = u64(m.task)
	}
	if d.json {put(d.b, "]")}
	doc_num(d, "count", u64(shown))
	if more {doc_num(d, "next_after", last)}
}

@(private)
Read_Call :: struct {
	p:    ^Delegation_Args,
	out:  ^Buffer,
	code: int,
	inspection: ^Delegation_Inspection,
}

@(private)
read_locked :: proc(ctx: rawptr, policy: topicstore.Scoped_Policy) {
	call := cast(^Read_Call)ctx
	p, out := call.p, call.out
	json := .Json in p.seen
	dir, derr := open_dir(p.values[.Store])
	if derr != .None {
		if call.inspection != nil {call.inspection.status = .Refused; return}
		call.code = refuse(out, json, derr == .Unsafe ? Outcome.Unsafe : Outcome.Io, derr == .Missing ? "store_missing" : "unsafe_store")
		return
	}
	st, owhy := store.open(dir, context.allocator)
	closed := posix.close(posix.FD(dir)) == .OK
	if owhy != .None {
		if call.inspection != nil {call.inspection.status = delegation_inspect_reason(owhy); return}
		call.code = refuse_reason(out, json, owhy)
		return
	}
	defer {
		dropped := store.close_checked(st)
		if !dropped && call.inspection != nil {call.inspection.status = .Failed}
	}
	if !closed && call.inspection != nil {return}
	device, inode := store.identity(st)
	if device == policy.device && inode == policy.inode {
		if call.inspection != nil {call.inspection.status = delegation_inspect_reason(.Unsafe_Path); return}
		call.code = refuse_reason(out, json, .Unsafe_Path)
		return
	}
	state, swhy := store.snapshot(st, context.allocator)
	if swhy != .None {
		if call.inspection != nil {call.inspection.status = delegation_inspect_reason(swhy); return}
		call.code = refuse_reason(out, json, swhy)
		return
	}
	defer wb.state_release(&state)
	// Binding is checked before anything about a lease is disclosed.
	if !binding_ok(&state, p, policy) {
		if call.inspection != nil {call.inspection.status = delegation_inspect_reason(.Foreign_Store); return}
		call.code = refuse_reason(out, json, .Foreign_Store)
		return
	}
	now, ok := trusted_seconds(nil)
	if !ok || now < state.handover.last_at {
		if call.inspection != nil {call.inspection.status = delegation_inspect_reason(.Clock_Regressed); return}
		call.code = refuse_reason(out, json, .Clock_Regressed)
		return
	}
	if call.inspection != nil {
		call.inspection.status = delegation_inspect_snapshot(call.inspection, p, &state, policy, device, inode, now)
		return
	}
	d := Doc{b = out, json = json}
	if p.verb.kind == .List {
		report_list(&d, &state, p, now)
		doc_end(&d)
		return
	}
	ti := wb.find_task(&state, wb.Task_ID(p.task))
	if ti < 0 {
		call.code = refuse_reason(out, json, .Missing_Task)
		return
	}
	t := &state.tasks[ti]
	if t.topic != p.topic {
		call.code = refuse_reason(out, json, .Scope_Mismatch)
		return
	}
	m: wb.Managed
	managed := false
	if i := wb.managed_index(&state.handover, t.id); i >= 0 {
		m, managed = state.handover.tasks[i], true
	}
	if p.verb.kind == .Preview {
		report_preview(&d, &state, p, policy, t, managed, now)
		doc_end(&d)
		return
	}
	if managed && !m.delegated {
		call.code = refuse_reason(out, json, .Managed_Task)
		return
	}
	if managed && m.name != p.name {
		call.code = refuse_reason(out, json, .Scope_Mismatch)
		return
	}
	if p.verb.kind == .Monitor {
		if !monitor_lease(p, &m, managed) {
			call.code = refuse_reason(out, json, .Stale_Lease)
			return
		}
		doc_text(&d, "outcome", "ok")
		doc_text(&d, "phase", phase_label(&m, now))
		doc_bool(&d, "cancelled", m.phase == .Cancelled)
		doc_num(&d, "deadline", m.deadline)
		doc_num(&d, "version", state.version)
		doc_end(&d)
		return
	}
	report_status(&d, &state, p, policy, t, &m, managed, now)
	doc_end(&d)
}

@(private)
Run_Bridge :: struct {
	ctx:    rawptr,
	runner: Literal_Runner,
}

@(private)
run_bridge :: proc(ctx: rawptr, input: []u8, out: []u8) -> (int, bool) {
	b := cast(^Run_Bridge)ctx
	n, status := b.runner(b.ctx, string(input), out)
	return n, status == .Ok
}

@(private)
execute_edit :: proc(p: ^Delegation_Args, ctx: rawptr, runner: Literal_Runner, out: ^Buffer) -> int {
	json := .Json in p.seen
	request_hex, signature_hex := p.values[.Request], p.values[.Signature]
	usage :: proc(out: ^Buffer) -> int {
		put(out, "noko: usage: --request must be one canonical signed envelope matching the action and its options\n")
		return 2
	}
	sig: wb.Signature
	if !hex_decode(signature_hex, sig[:]) || len(request_hex) == 0 || len(request_hex) % 2 != 0 || len(request_hex) > 2 * MAX_ENVELOPE {return usage(out)}
	wire, err := make([]u8, len(request_hex) / 2, context.allocator)
	if err != .None {return refuse_reason(out, json, .Out_Of_Memory)}
	defer delete(wire, context.allocator)
	if !hex_decode(request_hex, wire) {return usage(out)}
	req, ok := wb.request_parse(wire)
	if !ok {return usage(out)}
	dg := &req.delegation
	if !dg.present || dg.route != p.verb.route || req.topic != p.topic || u64(req.task) != p.task || dg.name != p.name || dg.bot != p.bot {return usage(out)}
	// Authority comes from explicit flags only.
	id := p.values[.Operation]
	group, action := p.verb.group, p.verb.action
	named := len(id) == len("noko.") + len(group) + 1 + len(action) && id[:5] == "noko." &&
		id[5:5 + len(group)] == group && id[5 + len(group)] == '.' && id[6 + len(group):] == action
	switch {
	case p.values[.Profile] != "local": return refuse(out, json, .Denied, "denied_profile")
	case p.values[.Target] != "local": return refuse(out, json, .Denied, "denied_target")
	case .Write not_in p.seen: return refuse(out, json, .Denied, "denied_write")
	case !named: return refuse(out, json, .Denied, "denied_operation")
	case .Expected not_in p.seen: return refuse(out, json, .Denied, "denied_version")
	}
	topics_dir, terr := open_dir(p.values[.Topics])
	if terr != .None {return refuse(out, json, terr == .Missing ? Outcome.Io : Outcome.Unsafe, terr == .Missing ? "topics_missing" : "unsafe_store")}
	defer posix.close(posix.FD(topics_dir))
	dir, derr := open_dir(p.values[.Store])
	if derr != .None {return refuse(out, json, derr == .Missing ? Outcome.Io : Outcome.Unsafe, derr == .Missing ? "store_missing" : "unsafe_store")}
	st, owhy := store.open(dir, context.allocator)
	posix.close(posix.FD(dir))
	if owhy != .None {return refuse_reason(out, json, owhy)}
	defer store.close(st)
	bridge := Run_Bridge{ctx, runner}
	reply := store.delegation_apply(st, topics_dir, p.expected, req, sig, &bridge, clock_of_bridge, run_bridge, context.allocator)
	if reply.policy != .None {return refuse_policy(out, json, reply.policy)}
	r := reply.result
	if r.reason != .None {return refuse_reason(out, json, r.reason)}
	d := Doc{b = out, json = json}
	doc_text(&d, "outcome", r.changed ? "ok" : "unchanged")
	doc_text(&d, "operation", id)
	doc_num(&d, "version", r.version)
	doc_num(&d, "task", u64(r.task))
	doc_num(&d, "revision", r.revision)
	doc_bool(&d, "replayed", r.replayed)
	doc_end(&d)
	return 0
}

@(private)
clock_of_bridge :: proc(ctx: rawptr) -> (u64, bool) {
	return trusted_seconds(ctx)
}

@(private)
execute_read :: proc(p: ^Delegation_Args, out: ^Buffer) -> int {
	json := .Json in p.seen
	topics_dir, terr := open_dir(p.values[.Topics])
	if terr != .None {return refuse(out, json, terr == .Missing ? Outcome.Io : Outcome.Unsafe, terr == .Missing ? "topics_missing" : "unsafe_store")}
	defer posix.close(posix.FD(topics_dir))
	call := Read_Call{p = p, out = out}
	why := topicstore.with_policy(topics_dir, tp.MainBot_ID(p.bot), p.topic, &call, read_locked, context.allocator)
	if why != .None {return refuse_policy(out, json, why)}
	return call.code
}

@(private)
proposal_refusal :: proc(err: wb.Proposal_Error) -> (Outcome, string) {
	switch err {
	case .None: return .Ok, ""
	case .Not_Found: return .Rejected, "proposal_not_found"
	case .Already_Decided: return .Rejected, "proposal_already_decided"
	case .Expired: return .Rejected, "proposal_expired"
	case .Invalid_Proposal: return .Rejected, "invalid_proposal"
	case .Busy: return .Busy, "busy"
	case .Corrupt: return .Corrupt, "corrupt"
	case .Unsafe_Store: return .Unsafe, "unsafe_store"
	case .IO: return .Io, "io"
	case .Out_Of_Memory: return .Io, "out_of_memory"
	}
	return .Io, "io"
}

// Resolve one proposal in the private app root. The root comes only from --store
// or the named variable, never from the home or working directory.
@(private)
execute_approve :: proc(p: ^Approve_Args, out: ^Buffer) -> int {
	root := p.store
	if root == "" {
		value := posix.getenv(DRONE_ROOT_ENV)
		if value != nil {root = string(value)}
	}
	if root == "" || !path_ok(root) {return refuse(out, p.json, .Denied, "private_store_root_required")}
	now, ok := trusted_seconds(nil)
	if !ok {return refuse(out, p.json, .Io, "clock_unavailable")}
	decided := store.proposal_decide_store(root, p.id, p.decision, i64(now))
	if decided.err != .None {
		outcome, reason := proposal_refusal(decided.err)
		return refuse(out, p.json, outcome, reason)
	}
	d := Doc{b = out, json = p.json}
	doc_text(&d, "outcome", "ok")
	doc_text(&d, "operation", "noko.drone.approve")
	doc_text(&d, "proposal_id", p.id)
	doc_text(&d, "status", decided.next_status == .Approved ? "Approved" : "Rejected")
	doc_bool(&d, "continuation", decided.enqueue_continuation)
	doc_end(&d)
	return 0
}

@(private)
delegation_execute :: proc(group: string, args: []string, ctx: rawptr, runner: Literal_Runner, out: ^Buffer) -> (code: int, to_err: bool) {
	wants_help :: proc(s: string) -> bool {return s == "--help" || s == "-h"}
	if len(args) == 1 && wants_help(args[0]) {
		delegation_help(out, group, "")
		return 0, false
	}
	if len(args) >= 1 {
		if v, found := verb_find(group, args[0]); found {
			if len(args) == 2 && wants_help(args[1]) {
				delegation_help(out, group, v.action)
				return 0, false
			}
			if v.kind == .Approve {
				if p, ok := parse_approve(args[1:]); ok {
					return execute_approve(&p, out), false
				}
			} else if p, ok := parse_delegation(v, args[1:]); ok {
				code = v.kind == .Edit ? execute_edit(&p, ctx, runner, out) : execute_read(&p, out)
				return code, code == 2
			}
		}
	}
	put(out, "noko: usage: invalid delegation arguments\nTry: noko ")
	put(out, group)
	put(out, " --help\n")
	return 2, true
}

// args are the arguments after the group word. A missing runner is refused
// before any store IO or effect.
delegation_main :: proc(group: string, args: []string, ctx: rawptr, runner: Literal_Runner) -> int {
	host_prepare()
	if runner == nil {
		_ = host_write(2, "noko: error: no local operation runner\n")
		return 1
	}
	out: Buffer
	defer buffer_release(&out)
	code, to_err := delegation_execute(group, args, ctx, runner, &out)
	if out.overflow {
		_ = host_write(2, OUTPUT_LIMIT)
		return 1
	}
	if !host_write(to_err ? 2 : 1, string(out.data[:])) {
		_ = host_write(2, WRITE_FAILED)
		return 1
	}
	return code
}

@(private)
monitor_lease :: proc(p: ^Delegation_Args, m: ^wb.Managed, managed: bool) -> bool {
	return managed && m.delegated && m.name == p.name && m.attempt == p.attempt && m.epoch == p.epoch
}

Delegation_Inspect_Status :: enum u8 {Failed, Ready, Refused, Busy, Stale, Truncated}

Delegation_Inspect_Row :: struct {
	task, attempt, epoch, deadline, version: u64,
	device, inode, topic_device, topic_inode: u64,
	name: wb.Name,
	phase: string,
	cancelled: bool,
}

Delegation_Inspection :: struct {
	// Selection zero lists this topic. A monitor must match every selection pin.
	selected: Delegation_Inspect_Row,
	user: rawptr,
	emit: proc(user: rawptr, row: Delegation_Inspect_Row) -> bool,
	status: Delegation_Inspect_Status,
}

@(private)
delegation_inspect_reason :: proc(why: wb.Reason) -> Delegation_Inspect_Status {
	return .Busy if why == .Busy else .Refused
}

// No new topic or board is created. The same scoped observation, root
// separation, snapshot and binding check as the monitor CLI precede emission.
inspect_delegation :: proc(board, topics: string, bot: u64, topic: wb.Topic_ID, read: ^Delegation_Inspection) -> Delegation_Inspect_Status {
	if !wb.topic_valid(topic) || bot == 0 || read.emit == nil {return .Refused}
	read.status = .Failed
	dir, err := open_dir(topics)
	if err != .None {return .Refused}
	p := Delegation_Args{topic = topic, bot = bot, task = read.selected.task,
		name = read.selected.name, attempt = read.selected.attempt, epoch = read.selected.epoch}
	p.values[.Store] = board
	call := Read_Call{p = &p, inspection = read}
	why := topicstore.with_policy(dir, tp.MainBot_ID(bot), topic, &call, read_locked, context.allocator)
	if posix.close(posix.FD(dir)) != .OK {return .Failed}
	if why == .Busy {return .Busy}
	if why != .None {return .Refused}
	return read.status
}

@(private)
delegation_inspect_snapshot :: proc(read: ^Delegation_Inspection, p: ^Delegation_Args,
	state: ^wb.State, policy: topicstore.Scoped_Policy, device, inode, now: u64) -> Delegation_Inspect_Status {
	want := read.selected
	if want.task != 0 && (want.device != device || want.inode != inode ||
		want.topic_device != policy.device || want.topic_inode != policy.inode) {return .Stale}
	count := 0
	for &m in state.handover.tasks {
		if !m.delegated || m.topic != p.topic || (want.task != 0 && u64(m.task) != want.task) {continue}
		if want.task != 0 && !monitor_lease(p, &m, true) {return .Stale}
		if count == 100 {return .Truncated}
		if !read.emit(read.user, {
			task = u64(m.task), attempt = m.attempt, epoch = m.epoch, deadline = m.deadline,
			version = state.version, device = device, inode = inode, topic_device = policy.device,
			topic_inode = policy.inode, name = m.name, phase = phase_label(&m, now), cancelled = m.phase == .Cancelled,
		}) {return .Failed}
		count += 1
	}
	if want.task != 0 && count == 0 {return .Stale}
	return .Ready
}
