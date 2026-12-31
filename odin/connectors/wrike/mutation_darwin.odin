package wrike

import "core:crypto"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import secret "../secret"
import transport "../transport"
import "admin"
import "spec"
import "wire"
import "writer"

@(private)
load_bindings :: proc(env: ^Env, m: ^Mutation, req: ^Effect_Request, scratch: mem.Allocator) -> (Binding, Binding, bool) {
	w, state, st := inspect(env, m.account, m.host, scratch)
	if st != .Ok || state != .Active || w.policy.role != spec.get(req.op).role {return {}, {}, false}
	right, allowed := right_for(&w.policy, req.op, req.target)
	if !allowed || len(req.body) > right.max_bytes {return {}, {}, false}
	req.max_bytes = right.max_bytes
	if m.reader_account == "" {return w, {}, true}
	r, rstate, rst := inspect(env, m.reader_account, w.policy.host, scratch)
	if rst != .Ok || rstate != .Active || r.policy.role != .Reader || r.policy.subject != w.policy.subject {
		return {}, {}, false
	}
	if _, allowed_read := right_for(&r.policy, req.lookup.op, req.lookup.target); !allowed_read {return {}, {}, false}
	return w, r, true
}

@(private)
observe :: proc(env: ^Env, w, r: ^Binding, req: ^Effect_Request, m: ^Mutation,
                scratch: mem.Allocator) -> (Digest, bool) {
	if req.lookup.op == .Invalid {return {}, live(env, w)}
	change, writer_effect := m.effect.(writer.Change)
	if !writer_effect {return {}, false}
	lookup, ok := scan_lookup(env, r, w, change, req.facts, req.lookup, scratch)
	if !ok || lookup.matches != 0 {return {}, false}
	if spec.get(req.op).method == .Put {
		return lookup.fingerprint, lookup.count == 1 && lookup.fingerprint != {}
	}
	return {}, true
}

preview :: proc(env: ^Env, m: ^Mutation) -> (Preview, Effect_Result) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	req, valid := build_effect(m, a)
	if !valid {return {}, .Invalid}
	w, r, allowed := load_bindings(env, m, &req, a)
	if !allowed {return {}, .Authentication}
	now := unix_now(env)
	if now < 0 || now > max(i64) - INTENT_TTL {return {}, .Refused}
	observation, observed := observe(env, &w, &r, &req, m, a)
	if !observed || !live(env, &w) || r.auth.generation != 0 && !live(env, &r) {return {}, .Refused}
	dir := intent_dir(env, true)
	if dir < 0 {return {}, .Refused}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	if !key_at(dir, true, &key) {return {}, .Refused}
	id: Intent_ID
	crypto.rand_bytes(id[:])
	if id == {} {return {}, .Refused}
	plan := Plan_Record{body = intent_record(id, env, &w, &r, m, &req, now, observation)}
	plan.confirmation = tag(&key, "noko/wrike/v1/plan", bytes_of(&plan.body))
	name: [64]u8
	if !fresh(&plan.body, unix_now(env)) || !live(env, &w) || r.auth.generation != 0 && !live(env, &r) ||
	   !record_write(dir, record_name(id, ".plan", &name), bytes_of(&plan)) ||
	   !live(env, &w) || r.auth.generation != 0 && !live(env, &r) {
		return {}, .Refused
	}
	// Preview strings must not borrow the scratch policy or normalized request.
	return {id, plan.confirmation, req.op, spec.get(req.op).role, req.target,
	        pinned_host(w.policy.host), req.correlation, req.facts, now, now + INTENT_TTL}, .Planned
}

@(private)
pinned_host :: proc(host: string) -> string {
	for item in spec.HOSTS {if host == item {return item}}
	return ""
}

@(private)
directory_live :: proc(env: ^Env, dir: posix.FD, tracker := false) -> bool {
	now := intent_dir(env, false, tracker)
	if now < 0 {return false}
	old, ok := owner_of(dir)
	current, found := owner_of(now)
	closed := posix.close(now)
	return ok && found && old == current && closed == .OK
}

@(private)
Launch :: struct {
	s: ^Session,
	reader_binding: ^Binding,
	plan: ^Plan_Body,
	dir: posix.FD,
	last_wall: i64,
}

@(private)
launch_live :: proc(ctx: rawptr) -> bool {
	l := (^Launch)(ctx)
	env := l.s.env
	now := unix_now(env)
	if now < l.last_wall {return false}
	l.last_wall = now
	return session_live(l.s) && fresh(l.plan, now) && directory_live(env, l.dir) &&
	       (l.reader_binding.auth.generation == 0 || live(env, l.reader_binding))
}

@(private)
store_receipt :: proc(dir: posix.FD, key: ^Digest, plan: ^Plan_Record, state: Effect_Result, id: string, filename := ".receipt") -> bool {
	r := Receipt_Record{plan.body.id, plan.confirmation, state, freeze_text(id), {}}
	r.tag = tag(key, "noko/wrike/v1/receipt", bytes_of(&r)[:size_of(Receipt_Record)-size_of(Digest)])
	name: [64]u8
	return record_write(dir, record_name(r.id, filename, &name), bytes_of(&r))
}

@(private)
receipt :: proc(state: Effect_Result, id := "") -> Receipt {
	result := Receipt{state = state}
	if spec.identifier(id) {result.id_size = copy(result.id[:], id)}
	return result
}

@(private)
read_receipt :: proc(dir: posix.FD, key: ^Digest, plan: ^Plan_Record, filename := ".receipt") -> (Receipt, bool) {
	r: Receipt_Record
	name: [64]u8
	if !record_read(dir, record_name(plan.body.id, filename, &name), bytes_of(&r)) ||
	   r.id != plan.body.id || !same_digest(&r.confirmation, &plan.confirmation) {return {}, false}
	expected := tag(key, "noko/wrike/v1/receipt", bytes_of(&r)[:size_of(Receipt_Record)-size_of(Digest)])
	if !same_digest(&r.tag, &expected) {return {}, false}
	id := as_text(&r.identifier)
	#partial switch r.state {
	case .Completed:
		if !spec.identifier(id) {return {}, false}
	case .Authentication, .Rejected, .Pre_Send, .Pending:
		if id != "" {return {}, false}
	case: return {}, false
	}
	return receipt(r.state, id), true
}

@(private)
read_plan :: proc(env: ^Env, dir: posix.FD, key: ^Digest, id: Intent_ID, plan: ^Plan_Record) -> bool {
	name: [64]u8
	return key_at(dir, false, key) &&
	       record_read(dir, record_name(id, ".plan", &name), bytes_of(plan)) &&
	       valid_plan(plan, key, id, env.owner)
}

@(private)
plan_matches :: proc(env: ^Env, dir: posix.FD, m: ^Mutation, req: ^Effect_Request, w, r: ^Binding,
                     saved: ^Plan_Record, key, supplied: ^Digest, require_fresh: bool) -> bool {
	p := &saved.body
	rebuilt := intent_record(p.id, env, w, r, m, req, i64(p.issued), p.observed)
	expected := tag(key, "noko/wrike/v1/plan", bytes_of(&rebuilt))
	return same_digest(&expected, &saved.confirmation) && same_digest(&expected, supplied) &&
	       (!require_fresh || fresh(p, unix_now(env)) && marker(dir, p.id) == .Absent) && directory_live(env, dir)
}

// Used during stored workflow admission and reopen. The identity seals the
// exact stored account generations, operands and approved workflow context.
approval :: proc(env: ^Env, m: ^Mutation, id: Intent_ID, supplied: Digest, require_fresh: bool) -> (Digest, bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	req, valid := build_effect(m, a)
	if !valid {return {}, false}
	w, r, allowed := load_bindings(env, m, &req, a)
	if !allowed {return {}, false}
	dir := intent_dir(env, false)
	if dir < 0 {return {}, false}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	saved: Plan_Record
	stamp := supplied
	if !read_plan(env, dir, &key, id, &saved) ||
	   !plan_matches(env, dir, m, &req, &w, &r, &saved, &key, &stamp, require_fresh) {return {}, false}
	if !require_fresh {
		switch marker(dir, id) {
		case .Absent:
		case .Consumed: if !use_valid(dir, &key, &saved) {return {}, false}
		case .Unknown: return {}, false
		}
	}
	return saved.confirmation, live(env, &w, false) && (r.auth.generation == 0 || live(env, &r, false))
}

@(private)
authenticated_use :: proc(dir: posix.FD, key: ^Digest, plan: ^Plan_Record) -> (Use_Record, bool) {
	used: Use_Record
	name: [64]u8
	if !record_read(dir, record_name(plan.body.id, ".used", &name), bytes_of(&used)) ||
	   used.id != plan.body.id || !same_digest(&used.confirmation, &plan.confirmation) {return {}, false}
	expected := tag(key, "noko/wrike/v1/use", bytes_of(&used)[:size_of(Use_Record)-size_of(Digest)])
	return used, same_digest(&used.tag, &expected)
}

@(private)
use_valid :: proc(dir: posix.FD, key: ^Digest, plan: ^Plan_Record) -> bool {
	_, ok := authenticated_use(dir, key, plan)
	return ok
}

// Compares authenticated family evidence with the original host dispatch and
// an existing host receipt. Callers must independently verify the host commit.
matches_dispatch :: proc(env: ^Env, id: Intent_ID, supplied: Digest, expected: Workflow_Dispatch,
                         committed: Receipt) -> bool {
	if !workflow_dispatch_valid(expected) || expected == {} {return false}
	dir := intent_dir(env, false)
	if dir < 0 {return false}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	plan: Plan_Record
	stamp := supplied
	if !read_plan(env, dir, &key, id, &plan) || !same_digest(&plan.confirmation, &stamp) ||
	   plan.body.workflow != workflow_digest(expected.preview) {return false}
	used, valid := authenticated_use(dir, &key, &plan)
	want := dispatch_digest(expected)
	actual, found := read_receipt(dir, &key, &plan)
	return valid && same_digest(&used.dispatch, &want) && found && actual == committed &&
	       directory_live(env, dir)
}

@(private)
workflow_dispatch_valid :: proc(d: Workflow_Dispatch) -> bool {
	return d == {} || d.preview != {} && preview_valid(d.preview) && d.seal != {} &&
	       d.run != 0 && d.serial != 0 && d.inode != 0 && d.device != 0
}

@(private)
effect_cut :: proc(env: ^Env, point: string) {
	when #config(NOKO_WRIKE_OFFLINE, false) {
		if env.test != nil && env.fixture_cut != nil {env.fixture_cut(point)}
	}
}

apply :: proc(env: ^Env, m: ^Mutation, id: Intent_ID, supplied: Digest,
              dispatch: Workflow_Dispatch = {}) -> Receipt {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	req, valid := build_effect(m, a)
	if !valid || dispatch.preview != m.workflow || !workflow_dispatch_valid(dispatch) {
		return receipt(.Invalid)
	}
	dir := intent_dir(env, false)
	if dir < 0 {return receipt(.Refused)}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	saved: Plan_Record
	if !read_plan(env, dir, &key, id, &saved) {return receipt(.Refused)}
	if !fresh(&saved.body, unix_now(env)) {return receipt(.Expired)}
	w, r, allowed := load_bindings(env, m, &req, a)
	if !allowed {return receipt(.Authentication)}
	stamp := supplied
	if !plan_matches(env, dir, m, &req, &w, &r, &saved, &key, &stamp, false) {return receipt(.Refused)}
	if marker(dir, id) != .Absent {
		return receipt(.Already_Consumed if use_valid(dir, &key, &saved) else .Outcome_Unknown)
	}
	observed, ok := observe(env, &w, &r, &req, m, a)
	if !ok || observed != saved.body.observed {return receipt(.Refused)}
	s: Session
	if !session_open(&s, env, &w) {return receipt(.Authentication)}
	defer session_close(&s)
	launch := Launch{&s, &r, &saved.body, dir, i64(saved.body.issued)}
	http, ready := request(&s, spec.get(req.op).method, req.path, "", req.body,
	                       req.max_bytes, {&launch, launch_live})
	if !ready || !launch_live(&launch) {return receipt(.Pre_Send)}
	used := Use_Record{id, saved.confirmation, dispatch_digest(dispatch), {}}
	used.tag = tag(&key, "noko/wrike/v1/use", bytes_of(&used)[:size_of(Use_Record)-size_of(Digest)])
	name: [64]u8
	if !record_write(dir, record_name(id, ".used", &name), bytes_of(&used)) {
		return receipt(.Already_Consumed if use_valid(dir, &key, &saved) else .Outcome_Unknown)
	}
	effect_cut(env, "after_claim")
	stored_claim, verified := authenticated_use(dir, &key, &saved)
	if !verified || !same_digest(&stored_claim.dispatch, &used.dispatch) || !launch_live(&launch) {
		return receipt(.Outcome_Unknown)
	}
	response, fault := transport.perform(&s.client, http)
	defer transport.response_destroy(&response)
	if !launch_live(&launch) {return receipt(.Outcome_Unknown)}

	state, provider_id := effect_response(&response, fault, m.effect, w.policy.subject, secret.expose(s.lease.access), a)
	if state == .Outcome_Unknown || !launch_live(&launch) {return receipt(.Outcome_Unknown)}
	if state != .Completed {provider_id = ""}
	if !store_receipt(dir, &key, &saved, state, provider_id) {return receipt(.Outcome_Unknown)}
	effect_cut(env, "after_receipt")
	if !launch_live(&launch) {return receipt(.Outcome_Unknown)}
	return receipt(state, provider_id)
}

@(private)
effect_response :: proc(response: ^transport.Response, fault: transport.Failure, effect_value: Effect,
                        subject, token: string, a: mem.Allocator) -> (Effect_Result, string) {
	state := Effect_Result.Outcome_Unknown
	provider_id := ""
	if fault.code != .None {
		if fault.delivery == .Not_Sent {state = .Pre_Send}
		if fault.code == .Rate_Limited && fault.status == 429 {state = .Rejected}
	} else if response.status == 401 || response.status == 403 {
		state = .Authentication
	} else if response.status == 400 || response.status == 404 || response.status == 409 || response.status == 422 {
		state = .Rejected
	} else if response.status == 202 {
		state = .Pending
	} else if response.status == 200 || response.status == 201 {
		items, cursor, decoded := wire.envelope(response.body, a)
		if decoded && cursor == "" && len(items) == 1 {
			matches := false
			switch effect in effect_value {
			case writer.Change:
				if obj, object := items[0].(json.Object); object {
					provider_id, matches = writer.receipt_id(effect, obj, subject)
				}
			case admin.Group_Removal:
				provider_id, matches = admin.confirmed_id(effect, items[0], subject)
			}
			if matches && !strings.contains(provider_id, token) {state = .Completed}
		}
	}
	return state, provider_id
}

Status_Request :: struct {
	op: spec.ID,
	account, host: string,
	id: Intent_ID,
	reader_account: string,
	reader_grant: spec.ID,
}

status :: proc(env: ^Env, req: Status_Request) -> Receipt {
	if !spec.account_name(req.account) || req.host != "" && !spec.host_valid(req.host) ||
	   req.id == {} {return receipt(.Invalid)}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	dir := intent_dir(env, false)
	if dir < 0 {return receipt(.Refused)}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	saved: Plan_Record
	if !read_plan(env, dir, &key, req.id, &saved) || req.op != saved.body.op ||
	   req.account != as_text(&saved.body.writer_binding.account) {return receipt(.Refused)}
	p := &saved.body
	w, state, st := inspect(env, req.account, req.host, a)
	if st != .Ok || state != .Active || w.policy.role != p.role ||
	   w.policy.subject != as_text(&p.writer_binding.subject) || w.policy.host != as_text(&p.writer_binding.host) {
		return receipt(.Authentication)
	}
	target := spec.Target{p.target_kind, as_text(&p.target)}
	if _, allowed := right_for(&w.policy, p.op, target); !allowed || !live(env, &w) {return receipt(.Authentication)}
	if marker(dir, p.id) == .Absent {
		return receipt(.Planned if fresh(p, unix_now(env)) else .Expired)
	}
	if !use_valid(dir, &key, &saved) {return receipt(.Outcome_Unknown)}
	if req.reader_account != "" &&
	   (req.reader_account != as_text(&p.reader_binding.account) || req.reader_grant != p.reader_grant ||
	    !writer.valid_correlation(as_text(&p.correlation))) {return receipt(.Refused)}
	if result, found := read_receipt(dir, &key, &saved, ".completion"); found && result.state == .Completed {
		if !live(env, &w) || !directory_live(env, dir) {return receipt(.Refused)}
		return result
	}
	previous := Effect_Result.Outcome_Unknown
	if result, read := read_receipt(dir, &key, &saved); read {
		if !live(env, &w) || !directory_live(env, dir) {return receipt(.Refused)}
		if result.state != .Pending || req.reader_account == "" {return result}
		previous = .Pending
	}
	if req.reader_account == "" {return receipt(.Outcome_Unknown)}
	read, valid := lookup_request(p.op, target)
	if !valid || read.op != req.reader_grant {return receipt(.Refused)}
	r, rstate, rst := inspect(env, req.reader_account, w.policy.host, a)
	if rst != .Ok || rstate != .Active || binding_record(&r) != p.reader_binding {
		return receipt(.Authentication)
	}
	change := writer.Change{op = p.op, target = target, correlation = as_text(&p.correlation)}
	found, complete := scan_lookup(env, &r, &w, change, p.facts, read, a)
	if !complete || found.matches != 1 || found.conflict || found.unique_size == 0 ||
	   !directory_live(env, dir) || !live(env, &w) || !live(env, &r) {return receipt(previous)}
	id := string(found.unique[:found.unique_size])
	if !store_receipt(dir, &key, &saved, .Completed, id, ".completion") {
		// Another reader may have authenticated the same outcome first.
		settled, read := read_receipt(dir, &key, &saved, ".completion")
		if read && settled.state == .Completed && string(settled.id[:settled.id_size]) == id &&
		   directory_live(env, dir) && live(env, &w) && live(env, &r) {return settled}
		return receipt(.Outcome_Unknown)
	}
	if !directory_live(env, dir) || !live(env, &w) || !live(env, &r) {return receipt(.Outcome_Unknown)}
	return receipt(.Completed, id)
}
