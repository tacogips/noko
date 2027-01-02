#+build darwin
package eventstore

// The RC4 local claim operations. Each mutating call locks the store, opens one
// immediate transaction, reloads every fact, takes one decision from
// odin/eventstore/policy and records the request ID with its exact arguments
// and outcome before commit. The only effect is one row in effects. Nothing
// here runs a worker or retries a delivery.
//
// A .Uncertain result means the commit may or may not be durable. The caller
// inspects by exact identity and never assumes a free slot.

import "base:runtime"
import policy "./policy"

@(private)
CLAIM_BACKING :: 6 * ID_MAX

@(private)
Claim_Op :: enum u8 {
	Initialize = 1,
	Enqueue    = 2,
	Transfer   = 3,
	Dispatch   = 4,
}

// Canonical bytes of one request. Every text field is at most ID_MAX bytes, so
// the fixed buffer holds any validated request.
@(private)
Claim_Args :: struct {
	data: [1024]u8,
	n:    int,
}

@(private)
claim_put_byte :: proc(a: ^Claim_Args, value: u8) {
	a.data[a.n] = value
	a.n += 1
}

@(private)
claim_put_int :: proc(a: ^Claim_Args, value: i64) {
	for i in 0 ..< 8 {
		claim_put_byte(a, u8(u64(value) >> (u64(i) * 8)))
	}
}

@(private)
claim_put_text :: proc(a: ^Claim_Args, value: string) {
	claim_put_byte(a, u8(len(value)))
	a.n += copy(a.data[a.n:], value)
}

@(private)
claim_put_binding :: proc(a: ^Claim_Args, b: Claim_Binding) {
	claim_put_text(a, b.owner)
	claim_put_text(a, b.execution)
	claim_put_text(a, b.revision)
	claim_put_int(a, b.generation)
	claim_put_int(a, b.deadline)
	claim_put_byte(a, u8(b.route))
}

@(private)
claim_head :: proc(a: ^Claim_Args, op: Claim_Op, scope: Claim_Scope, request, routine: string) {
	claim_put_byte(a, u8(op))
	authority := scope.authority
	for b in authority {
		claim_put_byte(a, b)
	}
	claim_put_text(a, scope.instance)
	claim_put_text(a, request)
	claim_put_text(a, routine)
}

@(private)
claim_binding_ok :: proc(b: Claim_Binding) -> bool {
	return policy.valid_id(b.owner) && policy.valid_id(b.execution) && policy.valid_id(b.revision) && b.generation >= 1 && b.deadline > 0 && u8(b.route) <= 1
}

@(private)
Claim_Txn :: struct {
	h:       Handle,
	live:    bool,
	args:    Claim_Args,
	request: string,
	out:     ^Claim_Receipt,
}

// Outcome to persist for one accepted, superseded or skipped request.
@(private)
Claim_Record :: struct {
	outcome:           Claim_Outcome,
	reason:            Claim_Reason,
	generation:        i64,
	candidate:         i64,
	winner_generation: i64,
}

@(private)
claim_refusal :: proc(v: policy.Claim_Verdict) -> Claim_Error {
	#partial switch v {
	case .Unknown_Binding:
		return .Unknown_Binding
	case .Not_Authorized:
		return .Not_Authorized
	case .Remote_Only:
		return .Remote_Only
	case .Privilege_Expansion:
		return .Privilege_Expansion
	case .Reused_Identity:
		return .Reused_Identity
	case .Exhausted:
		return .Exhausted
	case .Invalid:
		return .Invalid_Input
	}
	return .Corrupt
}

// Appends one stored ID to backing. The result points into backing only.
@(private)
claim_copy_text :: proc(backing: []u8, used: ^int, text: []u8) -> string {
	start := used^
	used^ += copy(backing[start:], text)
	return string(backing[start:used^])
}

// Moves one stored binding into caller-owned backing. The result holds no
// reference to row, which may be reused or go out of scope.
@(private)
claim_copy_binding :: proc(backing: []u8, used: ^int, row: ^Claim_Row) -> Claim_Binding {
	owner := claim_copy_text(backing, used, row.ids[0][:row.lens[0]])
	execution := claim_copy_text(backing, used, row.ids[1][:row.lens[1]])
	revision := claim_copy_text(backing, used, row.ids[2][:row.lens[2]])
	return Claim_Binding {
		owner = owner,
		execution = execution,
		revision = revision,
		generation = row.generation,
		deadline = row.deadline,
		route = row.route,
	}
}

// Looks up a request ID. Replay fills out from the stored receipt and the
// immutable bindings it names.
@(private)
claim_history :: proc(h: ^Handle, request: string, args: []u8, out: ^Claim_Receipt) -> (verdict: policy.Claim_Replay, err: Claim_Error) {
	stmt, perr := sql_prepare(h.db, "SELECT args=?2, outcome, reason, candidate, generation, winner_generation, routine FROM receipts WHERE request_id=?1")
	if perr != .None {
		return .Fresh, claim_error(perr)
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{request, args}); e != .None {
		return .Fresh, claim_error(e)
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return policy.claim_replay_decide(false, false), .None
	}
	if rc != SQLITE_ROW {
		return .Fresh, claim_error(sql_error(rc))
	}
	values: [6]i64
	for i in 0 ..< 6 {
		if !column_is_int(stmt, i32(i)) {
			return .Fresh, .Corrupt
		}
		values[i] = sqlite3_column_int64(stmt, i32(i))
	}
	verdict = policy.claim_replay_decide(true, values[0] == 1)
	if verdict != .Replay {
		return verdict, .None
	}
	routine: [ID_MAX]u8
	rn, rok := column_text(stmt, 6, routine[:])
	if !rok || values[1] < 1 || values[1] > i64(Claim_Outcome.Skipped) || values[2] < 0 || values[2] > i64(Claim_Reason.Already_Won) {
		return .Fresh, .Corrupt
	}
	bound: Claim_Row
	if e := claim_load(h, string(routine[:rn]), values[4], &bound); e != .None {
		return .Fresh, e
	}
	if !bound.found || values[4] < 1 {
		return .Fresh, .Corrupt
	}
	used := 0
	out.outcome = Claim_Outcome(u8(values[1]))
	out.reason = Claim_Reason(u8(values[2]))
	out.candidate = values[3]
	out.binding = claim_copy_binding(out.backing, &used, &bound)
	out.has_winner = false
	out.winner = {}
	if values[5] > 0 {
		won: Claim_Row
		if e := claim_load(h, string(routine[:rn]), values[5], &won); e != .None {
			return .Fresh, e
		}
		if !won.found {
			return .Fresh, .Corrupt
		}
		out.has_winner = true
		out.winner = claim_copy_binding(out.backing, &used, &won)
	}
	return verdict, .None
}

// Locks, binds the scope, opens the transaction and answers a recorded request.
// done is true when out already holds the historical receipt.
@(private)
claim_begin :: proc(t: ^Claim_Txn, root: string, scope: Claim_Scope) -> (done: bool, err: Claim_Error) {
	t.h.root_fd, t.h.lock_fd, t.h.inbox_fd, t.h.sink_fd = -1, -1, -1, -1
	if claim_fault("before-lock") {
		return false, .Full
	}
	if e := claim_attach(&t.h, root, scope, .Write); e != .None {
		return false, e
	}
	if cancel_requested() {
		return false, .Cancelled
	}
	if e := sql_execute(t.h.db, "BEGIN IMMEDIATE"); e != .None {
		return false, claim_error(e)
	}
	t.live = true
	verdict, herr := claim_history(&t.h, t.request, t.args.data[:t.args.n], t.out)
	if herr != .None {
		return false, herr
	}
	switch verdict {
	case .Fresh:
		return false, .None
	case .Replay:
		t.out.replayed = true
		return true, .None
	case .Conflict:
		return false, .Request_Conflict
	}
	return false, .Corrupt
}

// Records the outcome, rechecks the pinned root and commits.
@(private)
claim_finish :: proc(t: ^Claim_Txn, routine: string, record: Claim_Record) -> Claim_Error {
	args := []Arg {
		t.request,
		t.args.data[:t.args.n],
		i64(record.outcome),
		i64(record.reason),
		routine,
		record.generation,
		record.candidate,
		record.winner_generation,
	}
	if e := claim_write(&t.h, "INSERT INTO receipts(request_id,args,outcome,reason,routine,generation,candidate,winner_generation) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)", args, 1); e != .None {
		return e
	}
	verdict, herr := claim_history(&t.h, t.request, t.args.data[:t.args.n], t.out)
	if herr != .None {
		return herr
	}
	if verdict != .Replay {
		return .Corrupt
	}
	if claim_fault("before-commit") {
		return .Full
	}
	if cancel_requested() {
		return .Cancelled
	}
	// The root is rechecked last, immediately before the effect becomes durable.
	if e := claim_bound(&t.h); e != .None {
		return e
	}
	if sql_execute(t.h.db, "COMMIT") != .None {
		return .Uncertain
	}
	t.live = false
	if claim_fault("after-commit") {
		return .Uncertain
	}
	return .None
}

@(private)
claim_close :: proc(t: ^Claim_Txn) {
	if t.live {
		rollback(&t.h)
		t.live = false
	}
	close_handle(&t.h)
}

@(private)
claim_receipt_make :: proc(allocator: runtime.Allocator) -> (receipt: Claim_Receipt, err: Claim_Error) {
	backing, aerr := make([]u8, CLAIM_BACKING, allocator)
	if aerr != nil {
		return {}, .Out_Of_Memory
	}
	return Claim_Receipt{allocator = allocator, backing = backing}, .None
}

// Creates the authority of one routine at generation one.
claim_initialize :: proc(root: string, scope: Claim_Scope, req: Claim_Initialize_Request, allocator := context.allocator) -> (receipt: Claim_Receipt, err: Claim_Error) {
	first := Claim_Binding{req.owner, req.execution, req.revision, 1, req.deadline, req.route}
	if !policy.valid_id(scope.instance) || !policy.valid_id(req.request) || !policy.valid_id(req.routine) || !claim_binding_ok(first) || req.now < 0 {
		return {}, .Invalid_Input
	}
	receipt = claim_receipt_make(allocator) or_return
	err = claim_initialize_txn(root, scope, req, first, &receipt)
	if err != .None {
		claim_receipt_destroy(&receipt)
	}
	return
}

@(private)
claim_initialize_txn :: proc(root: string, scope: Claim_Scope, req: Claim_Initialize_Request, first: Claim_Binding, out: ^Claim_Receipt) -> Claim_Error {
	t := Claim_Txn{request = req.request, out = out}
	claim_head(&t.args, .Initialize, scope, req.request, req.routine)
	claim_put_binding(&t.args, first)
	claim_put_int(&t.args, req.now)
	defer claim_close(&t)
	if done := claim_begin(&t, root, scope) or_return; done {
		return .None
	}
	current: Claim_Row
	claim_load(&t.h, req.routine, 0, &current) or_return
	if current.found {
		return .Routine_Exists
	}
	if policy.claim_expired(req.now, req.deadline) {
		return .Invalid_Input
	}
	args := []Arg{req.routine, req.owner, req.execution, req.revision, req.deadline, i64(req.route)}
	claim_write(&t.h, "INSERT INTO bindings(routine,generation,owner,execution,revision,deadline,route) VALUES(?1,1,?2,?3,?4,?5,?6)", args, 1) or_return
	return claim_finish(&t, req.routine, Claim_Record{outcome = .Initialized, generation = 1})
}

// Queues one immutable candidate. It grants no dispatch right.
claim_enqueue :: proc(root: string, scope: Claim_Scope, req: Claim_Enqueue_Request, allocator := context.allocator) -> (receipt: Claim_Receipt, err: Claim_Error) {
	if !policy.valid_id(scope.instance) || !policy.valid_id(req.request) || !policy.valid_id(req.routine) || !policy.valid_id(req.occurrence) || !claim_binding_ok(req.expected) || req.now < 0 {
		return {}, .Invalid_Input
	}
	receipt = claim_receipt_make(allocator) or_return
	err = claim_enqueue_txn(root, scope, req, &receipt)
	if err != .None {
		claim_receipt_destroy(&receipt)
	}
	return
}

@(private)
claim_enqueue_txn :: proc(root: string, scope: Claim_Scope, req: Claim_Enqueue_Request, out: ^Claim_Receipt) -> Claim_Error {
	t := Claim_Txn{request = req.request, out = out}
	claim_head(&t.args, .Enqueue, scope, req.request, req.routine)
	claim_put_text(&t.args, req.occurrence)
	claim_put_binding(&t.args, req.expected)
	claim_put_int(&t.args, req.now)
	defer claim_close(&t)
	if done := claim_begin(&t, root, scope) or_return; done {
		return .None
	}
	current, bound: Claim_Row
	claim_load(&t.h, req.routine, 0, &current) or_return
	if !current.found {
		return .Unknown_Routine
	}
	claim_load(&t.h, req.routine, req.expected.generation, &bound) or_return
	effect: [1]i64
	won := claim_ints(&t.h, "SELECT generation FROM effects WHERE routine=?1 AND occurrence=?2", []Arg{req.routine, req.occurrence}, effect[:]) or_return
	verdict := policy.enqueue_decide(
		policy.Enqueue_Facts {
			known = bound.found && claim_binding_equal(claim_row_binding(&bound), req.expected),
			generation = req.expected.generation,
			current = current.generation,
			won = won,
			now = req.now,
			deadline = bound.deadline,
		},
	)
	record := Claim_Record{generation = req.expected.generation, winner_generation = effect[0] if won else 0}
	#partial switch verdict {
	case .Accept:
		key := []Arg{req.routine, req.occurrence, req.expected.generation}
		find: cstring = "SELECT candidate_id FROM candidates WHERE routine=?1 AND occurrence=?2 AND generation=?3"
		id: [1]i64
		queued := claim_ints(&t.h, find, key, id[:]) or_return
		if !queued {
			claim_write(&t.h, "INSERT INTO candidates(routine,occurrence,generation,state) VALUES(?1,?2,?3,0)", key, 1) or_return
			inserted := claim_ints(&t.h, find, key, id[:]) or_return
			if !inserted {
				return .Corrupt
			}
		}
		record.outcome = .Queued
		record.candidate = id[0]
	case .Superseded:
		record.outcome, record.reason = .Superseded, .Displaced
	case .Skipped_Won:
		record.outcome, record.reason = .Skipped, .Already_Won
	case .Skipped_Expired:
		record.outcome, record.reason = .Skipped, .Expired
	case:
		return claim_refusal(verdict)
	}
	return claim_finish(&t, req.routine, record)
}

// Replaces the current owner and supersedes its queued candidates. Committed
// effects and earlier bindings stay unchanged.
claim_transfer :: proc(root: string, scope: Claim_Scope, req: Claim_Transfer_Request, allocator := context.allocator) -> (receipt: Claim_Receipt, err: Claim_Error) {
	successor := Claim_Binding{req.owner, req.execution, req.revision, 1, req.deadline, req.route}
	if !policy.valid_id(scope.instance) || !policy.valid_id(req.request) || !policy.valid_id(req.routine) || !claim_binding_ok(req.expected) || !claim_binding_ok(successor) || req.now < 0 {
		return {}, .Invalid_Input
	}
	receipt = claim_receipt_make(allocator) or_return
	err = claim_transfer_txn(root, scope, req, successor, &receipt)
	if err != .None {
		claim_receipt_destroy(&receipt)
	}
	return
}

@(private)
claim_transfer_txn :: proc(root: string, scope: Claim_Scope, req: Claim_Transfer_Request, successor: Claim_Binding, out: ^Claim_Receipt) -> Claim_Error {
	t := Claim_Txn{request = req.request, out = out}
	claim_head(&t.args, .Transfer, scope, req.request, req.routine)
	claim_put_binding(&t.args, req.expected)
	claim_put_binding(&t.args, successor)
	claim_put_byte(&t.args, u8(1) if req.authorized else u8(0))
	claim_put_int(&t.args, req.now)
	defer claim_close(&t)
	if done := claim_begin(&t, root, scope) or_return; done {
		return .None
	}
	current, bound: Claim_Row
	claim_load(&t.h, req.routine, 0, &current) or_return
	if !current.found {
		return .Unknown_Routine
	}
	claim_load(&t.h, req.routine, req.expected.generation, &bound) or_return
	used: [1]i64
	_ = claim_ints(&t.h, "SELECT count(*) FROM bindings WHERE routine=?1 AND execution=?2", []Arg{req.routine, req.execution}, used[:]) or_return
	verdict := policy.transfer_decide(
		policy.Transfer_Facts {
			authorized = req.authorized,
			known = bound.found && claim_binding_equal(claim_row_binding(&bound), req.expected),
			generation = req.expected.generation,
			current = current.generation,
			route = current.route,
			next_route = req.route,
			same_owner = req.owner == claim_row_binding(&current).owner,
			execution_used = used[0] > 0,
			now = req.now,
			next_deadline = req.deadline,
		},
	)
	record := Claim_Record{generation = req.expected.generation}
	#partial switch verdict {
	case .Accept:
		next, ok := policy.claim_next_generation(current.generation)
		if !ok {
			return .Exhausted
		}
		args := []Arg{req.routine, next, req.owner, req.execution, req.revision, req.deadline, i64(req.route)}
		claim_write(&t.h, "INSERT INTO bindings(routine,generation,owner,execution,revision,deadline,route) VALUES(?1,?2,?3,?4,?5,?6,?7)", args, 1) or_return
		queued: [1]i64
		_ = claim_ints(&t.h, "SELECT count(*) FROM candidates WHERE routine=?1 AND state=0", []Arg{req.routine}, queued[:]) or_return
		claim_write(&t.h, "UPDATE candidates SET state=2, closed_by=?1 WHERE routine=?2 AND state=0", []Arg{req.request, req.routine}, i32(queued[0])) or_return
		record.outcome, record.generation = .Transferred, next
	case .Superseded:
		record.outcome, record.reason = .Superseded, .Displaced
	case:
		return claim_refusal(verdict)
	}
	return claim_finish(&t, req.routine, record)
}

// Compare-and-claim of one queued candidate. Commit is the linearization point
// of the only effect.
claim_dispatch :: proc(root: string, scope: Claim_Scope, req: Claim_Dispatch_Request, allocator := context.allocator) -> (receipt: Claim_Receipt, err: Claim_Error) {
	if !policy.valid_id(scope.instance) || !policy.valid_id(req.request) || !policy.valid_id(req.routine) || !policy.valid_id(req.occurrence) || !claim_binding_ok(req.expected) || req.candidate < 1 || req.now < 0 {
		return {}, .Invalid_Input
	}
	receipt = claim_receipt_make(allocator) or_return
	err = claim_dispatch_txn(root, scope, req, &receipt)
	if err != .None {
		claim_receipt_destroy(&receipt)
	}
	return
}

@(private)
claim_dispatch_txn :: proc(root: string, scope: Claim_Scope, req: Claim_Dispatch_Request, out: ^Claim_Receipt) -> Claim_Error {
	t := Claim_Txn{request = req.request, out = out}
	claim_head(&t.args, .Dispatch, scope, req.request, req.routine)
	claim_put_text(&t.args, req.occurrence)
	claim_put_int(&t.args, req.candidate)
	claim_put_binding(&t.args, req.expected)
	claim_put_byte(&t.args, u8(1) if req.local_grant else u8(0))
	claim_put_int(&t.args, req.now)
	defer claim_close(&t)
	if done := claim_begin(&t, root, scope) or_return; done {
		return .None
	}
	current, bound: Claim_Row
	claim_load(&t.h, req.routine, 0, &current) or_return
	if !current.found {
		return .Unknown_Routine
	}
	// generation, state, key match
	candidate: [3]i64
	found := claim_ints(&t.h, "SELECT generation, state, (routine=?2 AND occurrence=?3) FROM candidates WHERE candidate_id=?1", []Arg{req.candidate, req.routine, req.occurrence}, candidate[:]) or_return
	if !found || candidate[2] != 1 {
		return .Unknown_Candidate
	}
	if candidate[1] < 0 || candidate[1] > 3 {
		return .Corrupt
	}
	claim_load(&t.h, req.routine, req.expected.generation, &bound) or_return
	effect: [1]i64
	won := claim_ints(&t.h, "SELECT generation FROM effects WHERE routine=?1 AND occurrence=?2", []Arg{req.routine, req.occurrence}, effect[:]) or_return
	state := policy.Candidate_State(u8(candidate[1]))
	verdict := policy.dispatch_decide(
		policy.Dispatch_Facts {
			known = bound.found && claim_binding_equal(claim_row_binding(&bound), req.expected) && req.expected.generation == candidate[0],
			local_grant = req.local_grant,
			route = bound.route,
			generation = candidate[0],
			current = current.generation,
			state = state,
			won = won,
			now = req.now,
			deadline = bound.deadline,
		},
	)
	record := Claim_Record{generation = candidate[0], candidate = req.candidate, winner_generation = effect[0] if won else 0}
	#partial switch verdict {
	case .Accept:
		row := claim_row_binding(&bound)
		args := []Arg{req.routine, req.occurrence, req.candidate, candidate[0], row.owner, row.execution, row.revision}
		claim_write(&t.h, "INSERT INTO effects(routine,occurrence,candidate_id,generation,owner,execution,revision) VALUES(?1,?2,?3,?4,?5,?6,?7)", args, 1) or_return
		claim_write(&t.h, "UPDATE candidates SET state=1 WHERE candidate_id=?1 AND state=0", []Arg{req.candidate}, 1) or_return
		record.outcome, record.winner_generation = .Claimed, candidate[0]
	case .Superseded:
		record.outcome, record.reason = .Superseded, .Displaced
	case .Skipped_Won:
		record.outcome, record.reason = .Skipped, .Already_Won
	case .Skipped_Expired:
		if state == .Queued {
			claim_write(&t.h, "UPDATE candidates SET state=3 WHERE candidate_id=?1 AND state=0", []Arg{req.candidate}, 1) or_return
		}
		record.outcome, record.reason = .Skipped, .Expired
	case:
		return claim_refusal(verdict)
	}
	return claim_finish(&t, req.routine, record)
}

// Read-only inspection of one routine, one occurrence and optionally one
// recorded request. It never writes or repairs.
claim_inspect :: proc(root: string, scope: Claim_Scope, routine, occurrence: string, request := "", allocator := context.allocator) -> (view: Claim_View, err: Claim_Error) {
	if !policy.valid_id(scope.instance) || !policy.valid_id(routine) || !policy.valid_id(occurrence) || (request != "" && !policy.valid_id(request)) {
		return {}, .Invalid_Input
	}
	backing, aerr := make([]u8, CLAIM_BACKING, allocator)
	if aerr != nil {
		return {}, .Out_Of_Memory
	}
	view = Claim_View{allocator = allocator, backing = backing}
	err = claim_inspect_read(root, scope, routine, occurrence, request, &view)
	if err != .None {
		claim_view_destroy(&view)
	}
	return
}

@(private)
claim_inspect_read :: proc(root: string, scope: Claim_Scope, routine, occurrence, request: string, view: ^Claim_View) -> Claim_Error {
	h: Handle
	claim_attach_read(&h, root, scope) or_return
	defer close_handle(&h)
	current: Claim_Row
	claim_load(&h, routine, 0, &current) or_return
	if !current.found {
		return .Unknown_Routine
	}
	used := 0
	view.current = claim_copy_binding(view.backing, &used, &current)
	queued: [1]i64
	_ = claim_ints(&h, "SELECT count(*) FROM candidates WHERE routine=?1 AND occurrence=?2 AND state=0", []Arg{routine, occurrence}, queued[:]) or_return
	view.queued = queued[0]
	effect: [2]i64
	won := claim_ints(&h, "SELECT generation, candidate_id FROM effects WHERE routine=?1 AND occurrence=?2", []Arg{routine, occurrence}, effect[:]) or_return
	if won {
		winner: Claim_Row
		claim_load(&h, routine, effect[0], &winner) or_return
		if !winner.found {
			return .Corrupt
		}
		view.has_winner = true
		view.winner = claim_copy_binding(view.backing, &used, &winner)
		view.winner_candidate = effect[1]
	}
	if request != "" {
		record: [3]i64
		found := claim_ints(&h, "SELECT outcome, reason, candidate FROM receipts WHERE request_id=?1", []Arg{request}, record[:]) or_return
		if found {
			if record[0] < 1 || record[0] > i64(Claim_Outcome.Skipped) || record[1] < 0 || record[1] > i64(Claim_Reason.Already_Won) {
				return .Corrupt
			}
			view.has_record = true
			view.record_outcome = Claim_Outcome(u8(record[0]))
			view.record_reason = Claim_Reason(u8(record[1]))
			view.record_candidate = record[2]
		}
	}
	return .None
}

// Attaches for reading. A failed validation leaves nothing open.
@(private)
claim_attach_read :: proc(h: ^Handle, root: string, scope: Claim_Scope) -> Claim_Error {
	e := claim_attach(h, root, scope, .Read)
	if e != .None {
		close_handle(h)
	}
	return e
}
