package main

// Production replay of tests/prompt_route/route.qnt through the typed prompt
// host, its journal, recovery and the public runprogress decision. Only decoded
// inputs and earlier production results reach the production calls. Expected
// state is read by compare alone. Each trace uses a fresh private store below
// .raven of the working directory. No worker or process starts.
//
//   replay TRACE...   replay ITF traces, printing each issued turn as TURN
//   replay corpus     print the byte corpus
//   replay vectors    print the decision grid compared with PromptRoute.lean

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import "../../../odin/adapter"
import ap "../../../odin/agentpolicy"
import fr "../../../odin/flowrun"
import host "../../../odin/runhost"
import rc "../../../odin/recovery"
import rp "../../../odin/runprogress"
import rs "../../../odin/runstate"
import st "../../../odin/runstore"

START :: u64(1000)
DEADLINE :: u64(600000)

Input :: struct {
	op: string,
	plan, text, b, steps, ceil, reps, id, head, renew, grant, key, clock, boot, owner,
	cancel, revoked, consent, cut, worker, probe: int,
}

Snapshot :: struct {
	reason, status, deny, repair, class, event, recovery, terminal, outcome: string,
	phase, rev, engine, parkRev, retryRev, parent, successor, keyed, size, succSize, body,
	succBody, used, charged, limit, allowance, launches, intent, blocked, unknown, right,
	issues, turn, cont, open, mSize, mLine, probeLimit: int,
}

Expected :: struct {cur: Snapshot}

State :: struct {
	root: [1100]u8,
	root_len: int,
	now: u64,
	plan: int,
	h: ^host.Prompt_Host,
	agent: rs.Key,
	issue: [2]host.Prompt_Issue,
	acked: rs.Key, // key whose launch this process acknowledged
	measured: st.Prompt_Observed,
	reserved_text: int, // driver memory of the decoded request
	saved_head_revision: u64,
	worker: int,
	joined: bool,
	scalars: fr.Job_Scalars,
	journal: []u8, // the previous selected prefix
	journal_n: int,
	cur: Snapshot,
}

count, steps: int

input_fields := [?]string{
	"op", "plan", "text", "b", "steps", "ceil", "reps", "id", "head", "renew", "grant",
	"key", "clock", "boot", "owner", "cancel", "revoked", "consent", "cut", "worker", "probe",
}

operations := [?]string{
	"init", "dispatch", "start", "issue", "join", "reject", "complete", "cancel", "repair",
	"probe", "measure", "reopen", "damage", "crash",
}

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(r: q.Record, field: string, top: int) -> (v: int, err: q.Decode_Error) {
	n := q.expect_int(q.field_value(r, field), i64) or_return
	if n < 0 || n > i64(top) {return 0, bad(field)}
	return int(n), nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Input, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "aux"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, input_fields[:]) or_return
	op := q.expect_string(q.field_value(r, "op")) or_return
	for name in operations {
		if name == op {v.op = name}
	}
	if v.op == "" {return {}, bad("unknown operation")}
	v.plan = ranged(r, "plan", 1) or_return
	v.text = ranged(r, "text", CORPUS_N) or_return
	v.b = ranged(r, "b", 6) or_return
	v.steps = ranged(r, "steps", 4) or_return
	v.ceil = ranged(r, "ceil", 6) or_return
	v.reps = ranged(r, "reps", 1) or_return
	v.id = ranged(r, "id", 9) or_return
	v.head = ranged(r, "head", 2) or_return
	v.renew = ranged(r, "renew", 7) or_return
	v.grant = ranged(r, "grant", 3) or_return
	v.key = ranged(r, "key", 3) or_return
	v.clock = ranged(r, "clock", 4) or_return
	v.boot = ranged(r, "boot", 1) or_return
	v.owner = ranged(r, "owner", 1) or_return
	v.cancel = ranged(r, "cancel", 1) or_return
	v.revoked = ranged(r, "revoked", 1) or_return
	v.consent = ranged(r, "consent", 1) or_return
	v.cut = ranged(r, "cut", 3) or_return
	v.worker = ranged(r, "worker", 5) or_return
	v.probe = ranged(r, "probe", 29) or_return
	return v, nil
}

string_fields := [?]string{
	"reason", "status", "deny", "repair", "class", "event", "recovery", "terminal", "outcome",
}

number_fields := [?]string{
	"phase", "rev", "engine", "parkRev", "retryRev", "parent", "successor", "keyed", "size",
	"succSize", "body", "succBody", "used", "charged", "limit", "allowance", "launches",
	"intent", "blocked", "unknown", "right", "issues", "turn", "cont", "open", "mSize",
	"mLine", "probeLimit",
}

// In the order of string_fields and number_fields.
strings_of :: proc(s: ^Snapshot) -> [9]^string {
	return {&s.reason, &s.status, &s.deny, &s.repair, &s.class, &s.event, &s.recovery, &s.terminal, &s.outcome}
}

numbers_of :: proc(s: ^Snapshot) -> [28]^int {
	return {&s.phase, &s.rev, &s.engine, &s.parkRev, &s.retryRev, &s.parent, &s.successor, &s.keyed,
		&s.size, &s.succSize, &s.body, &s.succBody, &s.used, &s.charged, &s.limit, &s.allowance,
		&s.launches, &s.intent, &s.blocked, &s.unknown, &s.right, &s.issues, &s.turn, &s.cont,
		&s.open, &s.mSize, &s.mLine, &s.probeLimit}
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	names: [dynamic]string
	names.allocator = a
	append(&names, ..string_fields[:])
	append(&names, ..number_fields[:])
	q.require_exact_fields(r, names[:]) or_return
	texts := strings_of(&e.cur)
	for field, i in texts {
		value := q.expect_string(q.field_value(r, string_fields[i])) or_return
		field^ = strings.clone(value, a)
	}
	numbers := numbers_of(&e.cur)
	for field, i in numbers {
		n := q.expect_int(q.field_value(r, number_fields[i]), i64) or_return
		field^ = int(n)
	}
	return e, nil
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want, got := e.cur, s.cur
	ok := true
	gs, ws := strings_of(&got), strings_of(&want)
	for field, i in ws {
		ok = q.check_field(diffs, string_fields[i], field^, gs[i]^) && ok
	}
	gn, wn := numbers_of(&got), numbers_of(&want)
	for field, i in wn {
		ok = q.check_field(diffs, number_fields[i], field^, gn[i]^) && ok
	}
	return ok
}

// Synthetic grants. 1 another model, 2 effort only, 3 another route.
grant_of :: proc(variant: int) -> fr.Grant {
	g := fr.Grant{executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "m"}
	switch variant {
	case 1: g.model = "n"
	case 2: g.effort_medium = true
	case 3: g.route = .Codex
	}
	return g
}

limit_of :: proc(i: int) -> u64 {
	table := [7]u64{215, 214, 216, 161, 160, 162, 4000}
	return table[i]
}

// Status names are static strings of this binary or of the step arena.
name_of :: proc(value: any) -> string {return fmt.tprint(value)}

line_of :: proc(rejection: rp.Rejection) -> string {
	#partial switch rejection {
	case .Local_Overflow: return host.HANDOVER_LOCAL_OVERFLOW
	case .Provider_Refusal: return host.HANDOVER_PROVIDER_REFUSAL
	}
	return ""
}

rejection_of :: proc(r: st.Prompt_Rejection) -> rp.Rejection {
	switch r {
	case .None: return .None
	case .Local_Overflow: return .Local_Overflow
	case .Provider_Refusal: return .Provider_Refusal
	}
	return .None
}

forget :: proc(s: ^State) {
	s.issue = {}
	s.acked = {}
}

drop :: proc(s: ^State) {
	if s.h != nil {host.prompt_host_close(s.h)}
	s.h = nil
	forget(s)
}

cleanup :: proc(s: ^State) {
	drop(s)
	delete(s.journal)
	s.journal = nil
}

// .raven may be a link and the store follows none, so resolve it first.
make_root :: proc(s: ^State) -> bool {
	parent: [1024]u8
	if posix.realpath(".raven", raw_data(parent[:])) == nil {return false}
	TAIL :: "/route-XXXXXX"
	n := copy(s.root[:], string(cstring(&parent[0])))
	copy(s.root[n:], TAIL)
	s.root[n + len(TAIL)] = 0
	if posix.mkdtemp(&s.root[0]) == nil {return false}
	s.root_len = n + len(TAIL)
	return true
}

plan_source :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"format":"noko-local-v1","id":"repair","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"`)
	for c in text {
		switch c {
		case '"': strings.write_string(&b, "\\\"")
		case '\\': strings.write_string(&b, "\\\\")
		case:
			if c < 0x20 {fmt.sbprintf(&b, "\\u%04x", int(c))} else {strings.write_rune(&b, c)}
		}
	}
	strings.write_string(&b, `"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],`)
	strings.write_string(&b, `"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`)
	return strings.to_string(b)
}

// Create the store and reserve the sole agent ticket behind the literal seed.
setup :: proc(s: ^State, in_: Input) -> bool {
	make_root(s) or_return
	s.now = START
	cfg := host.Prompt_Config{
		stall_s = 5, max_replacements = u32(in_.reps), max_steps = u32(in_.steps),
		step_ceiling = u32(in_.ceil), deadline_ms = DEADLINE, prompt_limit = limit_of(in_.b),
	}
	source := plan_source(corpus(in_.plan + 1))
	h, reason := host.prompt_host_create(string(s.root[:s.root_len]), transmute([]u8)source, 7, {0 = 1}, s.now, grant_of(0), cfg, context.allocator)
	if reason != .None {return false}
	s.h = h
	key: rs.Key
	for op in ([4]rs.Operation{.Reserve, .Dispatch, .Complete, .Reserve}) {
		c := rs.Command{event = {op = op}}
		if op != .Reserve {c.event.key = key}
		if op == .Complete {c.event.outcome = .Success}
		s.now += 10
		out := host.prompt_host_step(s.h, c, s.now, false, {})
		if out.reason != .None || out.status != .Prepared || out.deny != .None {return false}
		if op == .Reserve {key = out.record.issued[0]}
	}
	s.agent = key
	return true
}

// Observe history through the live host, or through a fresh verified reader
// when this process holds none.
observe :: proc(s: ^State) {
	c := &s.cur
	reader := s.h
	if reader == nil {
		h, reason := host.prompt_host_open(string(s.root[:s.root_len]), 7, context.allocator)
		if reason != .None {
			c.cont = 0
			return
		}
		reader = h
	}
	defer if s.h == nil {host.prompt_host_close(reader)}

	v := host.prompt_host_view(reader)
	c.phase, c.rev = int(v.phase), int(v.revision)
	c.parkRev, c.retryRev = int(v.parked_revision), int(v.retried_revision)
	c.parent, c.successor = int(v.parent.attempt), int(v.successor.attempt)
	parent, successor: rs.Key
	if v.phase != .None {parent = s.agent}
	if v.phase == .Retried {
		successor = s.agent
		successor.attempt += 1
	}
	c.keyed = bit(v.parent == parent && v.successor == successor)
	c.size, c.succSize = int(v.parent_frame_bytes), int(v.successor_frame_bytes)
	c.used, c.charged, c.limit = int(v.scheduler_used), int(v.charged), int(v.effective_limit)
	c.allowance, c.launches = int(v.allowance_used), int(v.launches)
	c.terminal = name_of(v.terminal)
	c.blocked, c.unknown = bit(v.blocked), bit(v.unknown)

	data := make([]u8, JOURNAL_MAX)
	n, read := read_journal(s, data)
	c.cont = 0
	if read {
		history, decoded := history_of(data[:n])
		c.engine = int(history.engine)
		c.recovery = history.recovery
		c.body, c.succBody = body_code(history.body), body_code(history.succ_body)
		c.intent = bit(history.intent)
		// The previous selected prefix is still the start of this one.
		prefix := s.journal_n - SEAL
		c.cont = bit(decoded && history.identity_ok && sealed(data[:n], v) &&
		             (prefix <= 0 || (n >= s.journal_n && string(data[:prefix]) == string(s.journal[:prefix]))))
		s.journal_n = copy(s.journal, data[:n])
	}
	delete(data)
}

finish_observation :: proc(s: ^State) {
	observe(s)
	c := &s.cur
	c.open = bit(s.h != nil)
	slot := s.issue[c.phase == 2 ? 1 : 0].grant.state
	#partial switch slot {
	case .Held: c.right = 1
	case .Spent: c.right = 2
	case: c.right = 0
	}
}

apply_init :: proc(s: ^State, in_: Input) -> bool {
	if in_.op != "init" || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	s.plan = in_.plan
	s.journal = make([]u8, JOURNAL_MAX)
	s.cur = {reason = "None", status = "SetupFailed", deny = "None", repair = "None", class = "None",
		event = "Reserve", recovery = "None", terminal = "None", outcome = "None"}
	if setup(s, in_) {
		s.cur.status = "Prepared"
		finish_observation(s)
	}
	return true
}

reset_step :: proc(s: ^State) {
	c := &s.cur
	c.reason, c.status, c.deny, c.repair, c.class, c.event, c.outcome = "None", "None", "None", "None", "None", "None", "None"
	c.turn, c.mSize, c.mLine, c.probeLimit = 0, 0, 0, 0
}

current_key :: proc(s: ^State, phase: rs.Prompt_Phase, selector: int) -> rs.Key {
	key := s.agent
	if phase == .Retried {key.attempt += 1}
	switch selector {
	case 1: key.ticket.step += 1
	case 2: key.attempt += 1
	case 3: key = s.agent
	}
	return key
}

// The sample of a host step: 1 before the run start, 2 at the deadline.
sample_of :: proc(s: ^State, clock: int) -> u64 {
	switch clock {
	case 1: return START - 500
	case 2:
		s.now = START + DEADLINE
		return s.now
	}
	s.now += 10
	return s.now
}

arm :: proc(s: ^State, cut: int, on: bool) -> bool {
	switch cut {
	case 1: return set_immutable(s, RUN_DIR, on)
	case 3: return set_immutable(s, JOURNAL, on)
	}
	return true
}

record_result :: proc(s: ^State, out: host.Prompt_Result) -> (committed: bool) {
	c := &s.cur
	c.reason, c.status, c.deny = name_of(out.reason), name_of(out.status), name_of(out.deny)
	c.repair = name_of(out.repair)
	if out.record.revision != 0 {c.event = name_of(out.record.event.op)}
	return out.reason == .None && out.status == .Prepared && out.deny == .None
}

// A reply lost after selection: the process never learns the result.
lose_reply :: proc(s: ^State) {
	c := &s.cur
	c.reason, c.status, c.deny, c.event = "None", "Dropped", "None", "None"
	drop(s)
}

// One paired transition with the cut of this input.
publish :: proc(s: ^State, command: rs.Command, in_: Input, facts: st.Prompt_Observed) -> (committed: bool) {
	if !arm(s, in_.cut, true) {
		s.cur.status = "CutFailed"
		return false
	}
	out := host.prompt_host_step(s.h, command, sample_of(s, in_.clock), false, facts)
	if !arm(s, in_.cut, false) {
		s.cur.status = "CutFailed"
		return false
	}
	committed = record_result(s, out)
	if committed && in_.cut == 2 {
		lose_reply(s)
		return false
	}
	return
}

dispatch :: proc(s: ^State, in_: Input) {
	view := host.prompt_host_view(s.h)
	successor := view.phase == .Retried
	key := current_key(s, view.phase, in_.key)
	text := corpus(s.plan + 1)
	// The initial input is the one projected by runstate from the stored plan.
	if _, projected, ok := rs.reservation_input(s.h.head, s.h.plan, s.agent); ok && projected != text {
		s.cur.status = "Projection"
		return
	}
	rejection := rp.Rejection.None
	if successor {
		rejection = rejection_of(view.rejection)
		text = corpus(s.reserved_text)
	}
	dst: [fr.MAX_TEXT_BYTES]u8
	facts, _, ok := host.prompt_measure(rejection, text, dst[:])
	if !ok {
		s.cur.status = "Unmeasured"
		return
	}
	if publish(s, {event = {op = .Dispatch, key = key}}, in_, facts) {
		s.measured = facts
		data := make([]u8, JOURNAL_MAX)
		defer delete(data)
		if n, read := read_journal(s, data); read {
			if history, decoded := history_of(data[:n]); decoded && history.launch {s.acked = key}
		}
	}
}

// The production order of the final issue: gate, route, then the one-use issue.
issue :: proc(s: ^State, in_: Input) {
	view := host.prompt_host_view(s.h)
	successor := view.phase == .Retried
	key := current_key(s, view.phase, in_.key)
	rejection := successor ? rejection_of(view.rejection) : rp.Rejection.None
	text := corpus(successor ? s.reserved_text : s.plan + 1)
	dst: [fr.MAX_TEXT_BYTES]u8
	facts, assembled, measured := host.prompt_measure(rejection, text, dst[:])
	grant := grant_of(in_.grant)
	commitment, committed := host.admission_grant_commitment(grant)
	elapsed := u64(100)
	switch in_.clock {
	case 2: elapsed = DEADLINE
	case 3: elapsed = DEADLINE - 1
	case 4: elapsed = 400000
	}
	start := s.h.policy.header.start_ms
	sealed_assembly := successor ? s.h.chain.retry_assembly : s.h.chain.assembly
	_, ended := rs.terminal_view(s.h.head)
	// A stale token stands for a lost owner.
	token := s.h.token + u64(in_.owner)
	s.cur.status = "Denied"
	turn, allowed := host.prompt_gate({
		acknowledged = s.acked == key && sealed_assembly == s.measured.assembly,
		owner_ok = st.check_prompt_owner(&s.h.owner, token, s.h.stamp, s.h.head, s.h.policy.anchor) == .None,
		granted = in_.revoked == 0 && committed && commitment == s.h.policy.grant,
		clock_ok = in_.clock != 1,
		input_ok = measured && facts.frame == s.measured.frame && facts.frame_bytes == s.measured.frame_bytes &&
		           facts.frame_bytes <= s.h.policy.recovery.final_limit,
		cancelled = in_.cancel == 1,
		stopped = ended,
		start_ms = start,
		now_ms = in_.clock == 1 ? start - 1 : start + elapsed,
		deadline_ms = s.h.policy.header.deadline_ms,
	})
	if !allowed {return}
	// The route borrows the static corpus, not the temporary assembly buffer.
	route, resolved := host.prompt_route(grant_of(0), host.prompt_attempt_of(key, 1, 1), text, view.revision, turn, true)
	if !resolved || !host.prompt_issue_begin(&s.issue[successor ? 1 : 0], route, key.attempt) {return}
	s.cur.status = "Issued"
	s.cur.turn = int(turn)
	s.cur.issues += 1
	encoded := hex.encode(transmute([]u8)assembled, context.temp_allocator)
	fmt.printfln("TURN %d %s", key.attempt, string(encoded))
}

// Worker observations through the production scalar and outcome mapping.
join :: proc(s: ^State, in_: Input) {
	view := host.prompt_host_view(s.h)
	slot := &s.issue[view.phase == .Retried ? 1 : 0]
	if slot.grant.state != .Held {
		s.cur.status = "Idle"
		return
	}
	o := adapter.Step_Outcome{
		reason = .Refused, stop = .Refused, turn_ran = true, turn_completed = true,
		cleanup = .Succeeded, evidence = adapter.ALL_EVIDENCE - {.Stop_Ok},
	}
	switch in_.worker {
	case 1: o.reason, o.stop = .Truncated, .Truncated
	case 2: o.cleanup, o.cleanup_failed = .Failed, true
	case 3: o.reason, o.stop, o.evidence = .None, .Completed, adapter.ALL_EVIDENCE
	case 4: o.unknown_outcome = true
	case 5: o.reason, o.stop, o.unknown_outcome = .Cancelled, .Completed, true
	}
	s.scalars = fr.scalars_of(&o)
	s.joined, s.worker = true, in_.worker
	mapped := rp.map_job(s.scalars)
	host.prompt_issue_finish(slot, s.scalars)
	s.cur.status = "Joined"
	s.cur.outcome = fmt.tprintf("%v/%v", mapped.outcome, mapped.effects)
}

reject :: proc(s: ^State, in_: Input) {
	view := host.prompt_host_view(s.h)
	facts: st.Prompt_Observed
	if s.joined {
		refused := s.scalars.valid && s.scalars.refused
		facts = {
			stop_refused = refused, terminal_evidence = refused, exited = refused, joined = refused,
			retired = refused, cleanup_done = refused,
			effects = refused ? st.PROMPT_EFFECTS_NONE : st.PROMPT_EFFECTS_UNKNOWN,
		}
	}
	if in_.worker == 1 {facts.joined = false}
	if in_.worker == 2 {facts.effects = st.PROMPT_EFFECTS_UNKNOWN}
	if publish(s, {event = {op = .Prompt_Reject, key = current_key(s, view.phase, in_.key)}}, in_, facts) {
		s.joined = false
	}
}

// Settle once from the joined scalars, as the live turn does.
complete :: proc(s: ^State, in_: Input) {
	view := host.prompt_host_view(s.h)
	command := rs.Command{event = {op = .Complete, key = current_key(s, view.phase, in_.key), outcome = .Success}}
	facts: st.Prompt_Observed
	if in_.worker != 1 && s.joined {
		mapped := rp.map_job(s.scalars)
		switch {
		case s.worker == 5:
			command.event.outcome = mapped.effects == .Unknown ? .Lost : .Timeout
		case s.scalars.refused:
			command.event.outcome = .Failed
			facts.stop_refused = true
		case:
			#partial switch mapped.outcome {
			case .Success: command.event.outcome = .Success
			case .Cancelled: command.event.outcome = .Cancelled
			case .Timeout: command.event.outcome = .Timeout
			case .Internal: command.event.outcome = .Internal
			case: command.event.outcome = .Failed
			}
		}
	}
	answer := "answer"
	if command.event.outcome == .Success {command.payload = transmute([]u8)answer}
	publish(s, command, in_, facts)
}

repair :: proc(s: ^State, in_: Input) {
	view := host.prompt_host_view(s.h)
	head := view.revision
	switch in_.head {
	case 1: head -= 1
	case 2: head = s.saved_head_revision
	}
	request := host.Prompt_Repair{
		id = u64(in_.id), head = head, renewal = u32(in_.renew), text = corpus(in_.text),
		consent = in_.consent == 1, revoked = in_.revoked == 1, cancelled = in_.cancel == 1,
		boot = {0 = u8(1 + in_.boot)}, grant = grant_of(in_.grant),
	}
	if view.phase == .Parked {
		s.reserved_text, s.saved_head_revision = in_.text, head
	}
	if !arm(s, in_.cut, true) {
		s.cur.status = "CutFailed"
		return
	}
	request.now_ms = sample_of(s, in_.clock)
	class, out := host.prompt_host_repair(s.h, request)
	if !arm(s, in_.cut, false) {
		s.cur.status = "CutFailed"
		return
	}
	committed := record_result(s, out)
	s.cur.class = name_of(class)
	if committed && out.record.event.op == .Prompt_Retry {
		s.joined = false
		if in_.cut == 2 {lose_reply(s)}
	}
}

// Public admit_repair over facts of the selected prefix, with one input varied.
// A probe is never a journal transition.
probe :: proc(s: ^State, in_: Input) {
	view := host.prompt_host_view(s.h)
	chain := &s.h.chain
	policy := &s.h.policy
	rejection := rejection_of(view.rejection)
	refusal := rejection == .Provider_Refusal
	dst: [fr.MAX_TEXT_BYTES]u8
	measured, _, ok := host.prompt_measure(rejection, corpus(in_.text), dst[:])
	supplied, committed := host.admission_grant_commitment(grant_of(in_.grant))
	if !ok || !committed {
		s.cur.status = "Unmeasured"
		return
	}
	p := rp.Rejected_Parent{
		rejection = rejection, stop_refused = refusal, launches = view.launches,
		effects = .None_Outstanding, cleanup_done = refusal, terminal_evidence = refusal,
		body = chain.body, assembly = chain.assembly, input_rev = chain.input_rev, frame_bytes = chain.frame_bytes,
	}
	c := rp.Repair_Candidate{body = measured.body, assembly = measured.assembly, input_rev = measured.input_rev, frame_bytes = measured.frame_bytes}
	a := rp.Repair_Authority{
		bound_grant = policy.grant, supplied_grant = supplied, consent = in_.consent == 1, owner_ok = true,
		revoked = in_.revoked == 1, cancelled = in_.cancel == 1,
	}
	limit, ceiling := policy.header.limit, policy.anchor.step_ceiling
	b := rp.Repair_Bounds{
		final_limit = policy.recovery.final_limit, scheduler_used = u64(view.scheduler_used),
		monitor_charged = view.charged, step_limit = limit, step_ceiling = ceiling,
		renewed_limit = u32(in_.renew), allowance_used = view.allowance_used,
		max_replacements = policy.recovery.max_replacements, attempt = s.agent.attempt,
		max_attempts = u64(limit) + rs.MAX_REPLACEMENTS, revision_room = true,
	}
	switch in_.probe {
	case 1: c.frame_bytes, b.final_limit = p.frame_bytes, rc.DEFAULT_FINAL_BYTES
	case 2: a.supplied_grant, _ = host.admission_grant_commitment(grant_of(1))
	case 3: p.effects = .Unknown
	case 4: b.scheduler_used, b.renewed_limit = u64(limit), 0
	case 5: p.stop_refused = !p.stop_refused
	case 6: p.terminal_evidence = false
	case 7: p.cleanup_done = false
	case 8: p.launches = 2
	case 9: p.launches = refusal ? 0 : 1
	case 10: p.repaired = true
	case 11: c.input_rev = p.input_rev
	case 12: c.assembly = p.assembly
	case 13: c.frame_bytes = 0
	case 14: b.final_limit = 0
	case 15: b.final_limit = c.frame_bytes - 1
	case 16: a.expired = true
	case 17: a.owner_ok = false
	case 18: b.revision_room = false
	case 19: b.attempt = b.max_attempts
	case 20: b.step_ceiling = limit - 1
	case 21: b.scheduler_stopped = true
	case 22: b.scheduler_used, b.renewed_limit = u64(ceiling), ceiling
	case 23: b.scheduler_used, b.monitor_charged = max(u64), 1
	case 24: b.scheduler_used, b.renewed_limit = u64(limit), ceiling
	case 25: p.rejection = .None
	case 26: b.allowance_used = b.max_replacements
	case 27: a.cancelled = true
	case 28: a.revoked = true
	case 29: a.consent = false
	}
	decision := rp.admit_repair(p, c, a, b)
	s.cur.status = "Probed"
	s.cur.repair = name_of(decision.deny)
	s.cur.probeLimit = int(decision.charge_limit)
}

measure :: proc(s: ^State, in_: Input) {
	rejection := rp.Rejection(in_.worker)
	dst: [fr.MAX_TEXT_BYTES]u8
	facts, assembled, ok := host.prompt_measure(rejection, corpus(in_.text), dst[:])
	if !ok {
		s.cur.status = "Unmeasured"
		return
	}
	s.cur.status = "Measured"
	s.cur.mSize = int(facts.frame_bytes)
	line := line_of(rejection)
	s.cur.mLine = bit(line != "" && strings.has_prefix(assembled, line))
}

reopen :: proc(s: ^State, in_: Input) {
	drop(s)
	grant := grant_of(in_.grant == 2 ? 1 : 0)
	supplied: ^fr.Grant = in_.grant == 1 ? nil : &grant
	h, reason := host.prompt_host_open(string(s.root[:s.root_len]), 7, context.allocator, supplied)
	s.cur.reason = name_of(reason)
	s.cur.status = reason == .None ? "Opened" : "Refused"
	if reason == .None {s.h = h}
}

// The image file the view names, below the run's host directory.
image_path :: proc(dst: []u8, digest: st.Digest, suffix: string) -> string {
	copy_of := digest
	encoded := hex.encode(copy_of[:], context.temp_allocator)
	return fmt.bprintf(dst, "/h-0000000000000007/i-%s%s", string(encoded), suffix)
}

// Change the selected evidence, require a refusal that writes nothing, restore.
damage :: proc(s: ^State, in_: Input) {
	digest: st.Digest
	if s.h != nil {digest = host.prompt_host_view(s.h).image}
	drop(s)
	c := &s.cur
	c.status = "DamageFailed"
	path_buf, moved_buf: [1200]u8
	journal := path_of(s, path_buf[:], JOURNAL)
	name, away: [128]u8
	original, hidden: cstring
	flip: [1]u8
	fd := posix.FD(-1)
	if in_.worker == 0 {
		fd = posix.open(journal, {.RDWR})
		if fd < 0 || posix.pread(fd, &flip[0], 1, HEADER + 40) != 1 {return}
		flip[0] ~= 1
		if posix.pwrite(fd, &flip[0], 1, HEADER + 40) != 1 {return}
	} else {
		if digest == (st.Digest{}) {return}
		original = path_of(s, path_buf[:], image_path(name[:], digest, ""))
		hidden = path_of(s, moved_buf[:], image_path(away[:], digest, ".away"))
		if c_rename(original, hidden) != 0 {return}
	}
	before := make([]u8, JOURNAL_MAX)
	after := make([]u8, JOURNAL_MAX)
	defer delete(before)
	defer delete(after)
	before_n, before_ok := read_journal(s, before)
	grant := grant_of(0)
	h, reason := host.prompt_host_open(string(s.root[:s.root_len]), 7, context.allocator, &grant)
	if h != nil {host.prompt_host_close(h)}
	after_n, after_ok := read_journal(s, after)
	unchanged := before_ok && after_ok && string(before[:before_n]) == string(after[:after_n])
	if in_.worker == 0 {
		flip[0] ~= 1
		restored := posix.pwrite(fd, &flip[0], 1, HEADER + 40) == 1
		posix.close(fd)
		if !restored {return}
	} else if c_rename(hidden, original) != 0 {
		return
	}
	if !unchanged {return}
	c.reason = name_of(reason)
	c.status = reason == .None ? "Accepted" : "Refused"
}

apply_step :: proc(s: ^State, in_: Input) -> bool {
	steps += 1
	reset_step(s)
	// A setup failure shows as a state difference at init.
	if s.root_len == 0 {return false}
	needs_host := false
	switch in_.op {
	case "dispatch", "start", "issue", "join", "reject", "complete", "cancel", "repair", "probe":
		needs_host = true
	}
	if needs_host && s.h == nil {
		s.cur.status = "NoHost"
	} else {
		switch in_.op {
		case "dispatch": dispatch(s, in_)
		case "start":
			view := host.prompt_host_view(s.h)
			publish(s, {event = {op = .Progress, key = current_key(s, view.phase, in_.key)}}, in_, {})
		case "issue": issue(s, in_)
		case "join": join(s, in_)
		case "reject": reject(s, in_)
		case "complete": complete(s, in_)
		case "cancel":
			publish(s, {event = {op = .Stop, reason = .Cancel}}, in_, {})
		case "repair": repair(s, in_)
		case "probe": probe(s, in_)
		case "measure": measure(s, in_)
		case "reopen": reopen(s, in_)
		case "damage": damage(s, in_)
		case "crash":
			drop(s)
			s.cur.status = "Crashed"
		case:
			return false
		}
	}
	// A refused transition of the dead host names its own reason.
	finish_observation(s)
	return true
}

action_name :: proc(in_: Input) -> string {return in_.op}

print_corpus :: proc() {
	for code in 1 ..= CORPUS_N {
		text := corpus(code)
		fmt.printfln("C %d %s", code, string(hex.encode(transmute([]u8)text, context.temp_allocator)))
	}
}

main :: proc() {
	// The policy package is linked for the issue state the replay reads.
	#assert(u64(ap.TURN_DEADLINE_MS) == 300000)
	if len(os.args) == 2 && os.args[1] == "corpus" {
		print_corpus()
		return
	}
	if len(os.args) == 2 && os.args[1] == "vectors" {
		vectors()
		return
	}
	driver := q.Driver(State, Expected, Input){
		name = "prompt-route", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 {os.exit(1)}
}
