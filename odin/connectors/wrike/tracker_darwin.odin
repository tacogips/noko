package wrike

import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../auth"
import secret "../secret"
import transport "../transport"
import "spec"
import "wire"
import "writer"

TRACKER_CALL_LIMIT :: 30 * time.Second
TRACKER_MAX_RESULT :: 1024 * 1024

// Tracker rights are limited to one folder. The folder-update right is only
// interpreted here. Ordinary Wrike updates still require an exact task right.
Tracker_Accounts :: struct {
	host, folder, reader, writer: string,
	reader_login, writer_login: auth.Login,
}

Tracker_Authority :: struct {
	accounts: Tracker_Accounts,
	tenant: string,
	reader_generation, writer_generation: u64,
}

@(private)
tracker_bindings :: proc(env: ^Env, accounts: Tracker_Accounts, a: mem.Allocator) -> (Tracker_Authority, Binding, Binding, bool) {
	w, ws, wst := inspect(env, accounts.writer, accounts.host, a)
	r, rs, rst := inspect(env, accounts.reader, accounts.host, a)
	if wst != .Ok || rst != .Ok || ws != .Active || rs != .Active ||
	   w.policy.role != .Writer || r.policy.role != .Reader ||
	   w.auth.login != accounts.writer_login || r.auth.login != accounts.reader_login ||
	   w.policy.account == r.policy.account || w.policy.subject != r.policy.subject ||
	   !live(env, &w, false) || !live(env, &r, false) {
		return {}, {}, {}, false
	}
	folder := spec.Target{.Folder, accounts.folder}
	_, may_list := right_for(&r.policy, .Tasks_List, folder)
	_, may_create := right_for(&w.policy, .Tasks_Create, folder)
	_, may_update := right_for(&w.policy, .Tasks_Update, folder)
	if !may_list || !may_create || !may_update {return {}, {}, {}, false}
	return {accounts, w.policy.subject, r.auth.generation, w.auth.generation}, w, r, true
}

tracker_authority :: proc(env: ^Env, accounts: Tracker_Accounts, a: mem.Allocator) -> (Tracker_Authority, bool) {
	authority, _, _, ok := tracker_bindings(env, accounts, a)
	return authority, ok
}

Tracker_Mutation :: struct {
	authority: Tracker_Authority,
	scope: string, // SHA-256 commitment to the selected policy and the source event
	event: string,
	change: writer.Change,
}

Tracker_Proof :: struct {
	id: Intent_ID,
	confirmation, fingerprint: Digest,
	issued, expires, checked: i64,
}

@(private)
tracker_build :: proc(t: ^Tracker_Mutation, a: mem.Allocator) -> (Mutation, Effect_Request, bool) {
	if t == nil || len(t.scope) != 64 || !spec.identifier(t.scope) ||
	   !writer.valid_correlation(t.event) || t.change.correlation != t.event {return {}, {}, false}
	folder := spec.Target{.Folder, t.authority.accounts.folder}
	#partial switch t.change.op {
	case .Tasks_Create:
		if t.change.target != folder {return {}, {}, false}
	case .Tasks_Update:
		if t.change.target.kind != .Task || t.change.status == "" && t.change.custom_status == "" {return {}, {}, false}
	case: return {}, {}, false
	}
	built, ok := writer.build(t.change, a, tracker = true)
	if !ok {return {}, {}, false}
	m := Mutation{
		account = t.authority.accounts.writer, host = t.authority.accounts.host, effect = t.change,
		reader_account = t.authority.accounts.reader, reader_grant = .Tasks_List,
		workflow = {"specialist-tracker-v1", t.scope, t.event, "delivery", "specialist-runner"},
	}
	return m, {
		op = t.change.op, target = t.change.target, path = built.path, body = built.body,
		correlation = t.event, facts = built.facts, lookup = {op = .Tasks_List, target = folder},
	}, true
}

@(private)
tracker_right :: proc(t: ^Tracker_Mutation, req: ^Effect_Request, w: ^Binding) -> bool {
	right, allowed := right_for(&w.policy, req.op, {.Folder, t.authority.accounts.folder})
	if !allowed || len(req.body) > right.max_bytes {return false}
	req.max_bytes = min(right.max_bytes, TRACKER_MAX_RESULT)
	return true
}

@(private)
Tracker_Scan :: struct {
	change: writer.Change,
	facts: ^writer.Facts,
	tenant, current, legacy: string,
	fingerprint: Digest,
	matches, targets: int,
	id: [spec.MAX_ID]u8,
	size: int,
	conflict: bool,
}

@(private)
tracker_visit :: proc(ctx: rawptr, row: json.Object, token: string) -> bool {
	scan := (^Tracker_Scan)(ctx)
	id := wire.member(row, "id")
	if scan.change.op == .Tasks_Update && id == scan.change.target.id {
		scan.targets += 1
		text, err := json.unparse(row, {sort_maps_by_key = true}, context.temp_allocator)
		if err != nil {return false}
		scan.fingerprint = digest(text)
	}

	raw, present := row["description"]
	description, text := raw.(json.String)
	if present && !text && !wire.null(raw) {return false}
	current := strings.index(description, scan.current)
	legacy := strings.index(description, scan.legacy)
	if current < 0 && legacy < 0 {return true}
	scan.matches += 1
	_, valid := writer.receipt_id(scan.change, row, scan.tenant)
	if !valid || strings.contains(id, token) || current >= 0 && legacy >= 0 {
		scan.conflict = true
		return true
	}
	// Compare the full approved description after normalizing the historical
	// marker spelling. A marker embedded in different bytes proves nothing.
	facts := scan.facts^
	if legacy >= 0 {
		normalized, err := strings.concatenate({description[:legacy], scan.current,
			description[legacy+len(scan.legacy):]}, context.temp_allocator)
		if err != nil {return false}
		description = normalized
	}
	if facts[.Description].present && facts[.Description].digest != ([32]u8)(digest(description)) {
		scan.conflict = true
		return true
	}
	facts[.Description] = {}
	if !writer.facts_match(&facts, row, context.temp_allocator) {
		scan.conflict = true
		return true
	}
	scan.size = copy(scan.id[:], id)
	return true
}

@(private)
tracker_scan :: proc(env: ^Env, t: ^Tracker_Mutation, req: ^Effect_Request, w, r: ^Binding,
                     a: mem.Allocator) -> (Tracker_Scan, bool) {
	current, current_ok := writer.marker(t.event, a)
	legacy, legacy_err := strings.concatenate({"[riela-correlation:", t.event, "]"}, a)
	if !current_ok || legacy_err != nil {return {}, false}
	s := Tracker_Scan{change = t.change, facts = &req.facts, tenant = w.policy.subject, current = current, legacy = legacy}
	cursor, complete := read_rows(env, r, req.lookup, tracker_visit, &s, a, tracker = true)
	// The result contains only copied observation facts.
	s.change, s.facts, s.tenant, s.current, s.legacy = {}, nil, "", "", ""
	return s, complete && cursor == "" && live(env, w, false) && live(env, r)
}

@(private)
tracker_observation :: proc(env: ^Env, t: ^Tracker_Mutation, req: ^Effect_Request, w, r: ^Binding,
                            a: mem.Allocator) -> (Digest, bool) {
	s, ok := tracker_scan(env, t, req, w, r, a)
	return s.fingerprint, ok && s.matches == 0 &&
	       (req.op == .Tasks_Create || s.targets == 1 && s.fingerprint != {})
}

// All tracker plans live under a separate signing key and directory. Generic
// Wrike apply, workflow dispatch and status cannot consume or reconcile them.
tracker_preview :: proc(env: ^Env, t: ^Tracker_Mutation) -> (Preview, Effect_Result) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	m, req, valid := tracker_build(t, a)
	if !valid {return {}, .Invalid}
	authority, w, r, ok := tracker_bindings(env, t.authority.accounts, a)
	if !ok || authority != t.authority || !tracker_right(t, &req, &w) {return {}, .Authentication}
	started := unix_now(env)
	observed, seen := tracker_observation(env, t, &req, &w, &r, a)
	if !seen {return {}, .Refused}
	dir := intent_dir(env, true, tracker = true)
	if dir < 0 {return {}, .Refused}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	if !key_at(dir, true, &key) {return {}, .Refused}
	id: Intent_ID
	crypto.rand_bytes(id[:])
	if id == {} || !live(env, &w) || !live(env, &r) || !directory_live(env, dir, tracker = true) {return {}, .Refused}
	now := unix_now(env)
	if now < 0 || now < started || now > max(i64)-INTENT_TTL {return {}, .Refused}
	directory, owned := owner_of(dir)
	if !owned {return {}, .Refused}
	pinned_env := env^
	pinned_env.owner = directory
	plan := Plan_Record{body = intent_record(id, &pinned_env, &w, &r, &m, &req, now, observed)}
	plan.confirmation = tag(&key, "noko/wrike/v1/plan", bytes_of(&plan.body))
	name: [64]u8
	if !record_write(dir, record_name(id, ".plan", &name), bytes_of(&plan)) ||
	   !live(env, &w) || !live(env, &r) {return {}, .Refused}
	return {id, plan.confirmation, req.op, .Writer, req.target, pinned_host(w.policy.host),
	        t.event, req.facts, now, now+INTENT_TTL}, .Planned
}

@(private)
tracker_plan_matches :: proc(env: ^Env, dir: posix.FD, m: ^Mutation, req: ^Effect_Request, w, r: ^Binding,
                             plan: ^Plan_Record, key: ^Digest, supplied: Digest) -> bool {
	directory, owned := owner_of(dir)
	if !owned {return false}
	pinned_env := env^
	pinned_env.owner = directory
	rebuilt := intent_record(plan.body.id, &pinned_env, w, r, m, req, i64(plan.body.issued), plan.body.observed)
	expected := tag(key, "noko/wrike/v1/plan", bytes_of(&rebuilt))
	stamp := supplied
	return same_digest(&plan.confirmation, &expected) && same_digest(&stamp, &expected) &&
	       directory_live(env, dir, tracker = true) && live(env, w) && live(env, r)
}

@(private)
tracker_read_plan :: proc(dir: posix.FD, key: ^Digest, id: Intent_ID, plan: ^Plan_Record) -> bool {
	directory, owned := owner_of(dir)
	name: [64]u8
	return owned && key_at(dir, false, key) &&
	       record_read(dir, record_name(id, ".plan", &name), bytes_of(plan)) &&
	       valid_plan(plan, key, id, directory)
}

// Apply uses this verifier only. It never opens a provider session or creates
// a consumption marker. The host attaches the returned facts in SQLite.
tracker_approval :: proc(env: ^Env, t: ^Tracker_Mutation, id: Intent_ID, supplied: Digest) -> (Tracker_Proof, bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	m, req, valid := tracker_build(t, a)
	if !valid {return {}, false}
	authority, w, r, ok := tracker_bindings(env, t.authority.accounts, a)
	if !ok || authority != t.authority || !tracker_right(t, &req, &w) {return {}, false}
	dir := intent_dir(env, false, tracker = true)
	if dir < 0 {return {}, false}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	saved: Plan_Record
	if !tracker_read_plan(dir, &key, id, &saved) ||
	   !tracker_plan_matches(env, dir, &m, &req, &w, &r, &saved, &key, supplied) ||
	   marker(dir, id) != .Absent {return {}, false}
	now := unix_now(env)
	if !fresh(&saved.body, now) {return {}, false}
	return {id, saved.confirmation, saved.body.observed, i64(saved.body.issued), i64(saved.body.expires), now}, true
}

// Called only under the store writer lock that also serializes marker
// creation. A missing/unverified signing directory is never proof of absence.
tracker_unconsumed :: proc(env: ^Env, proof: Tracker_Proof) -> bool {
	dir := intent_dir(env, false, tracker = true)
	if dir < 0 {return false}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	p: Plan_Record
	confirmation := proof.confirmation
	return tracker_read_plan(dir, &key, proof.id, &p) && same_digest(&confirmation, &p.confirmation) &&
	       directory_live(env, dir, tracker = true) && marker(dir, proof.id) == .Absent
}

Tracker_Consume :: proc(data, marker_data: rawptr, last_seen: i64, mark: proc(rawptr) -> bool) -> bool

@(private)
Tracker_Send :: struct {
	session: ^Session,
	reader: ^Binding,
	dir: posix.FD,
	plan: ^Plan_Record,
	key: ^Digest,
	last_seen: i64,
	started: bool,
	probe_ctx: rawptr,
	probe: proc(rawptr),
	simulate_sync_failure: bool,
}

@(private)
tracker_send_live :: proc(s: ^Tracker_Send) -> bool {
	return session_live(s.session) && live(s.session.env, s.reader) &&
	       directory_live(s.session.env, s.dir, tracker = true)
}

@(private)
tracker_send_fresh :: proc(data: rawptr) -> bool {
	s := (^Tracker_Send)(data)
	if !tracker_send_live(s) {return false}
	now := unix_now(s.session.env)
	if now < s.last_seen {return false}
	s.last_seen = now
	return fresh(&s.plan.body, now)
}

@(private)
tracker_write_marker :: proc(data: rawptr) -> bool {
	s := (^Tracker_Send)(data)
	if !tracker_send_fresh(data) {return false}
	// The signed plan includes the frozen tracker identity. Use records in
	// this directory are inaccessible to ordinary connector commands.
	used := Use_Record{s.plan.body.id, s.plan.confirmation, s.plan.body.workflow, {}}
	used.tag = tag(s.key, "noko/wrike/v1/use", bytes_of(&used)[:size_of(Use_Record)-size_of(Digest)])
	name: [64]u8
	return record_write(s.dir, record_name(used.id, ".used", &name), bytes_of(&used), s.simulate_sync_failure)
}

@(private)
tracker_first_write :: proc(data: rawptr) -> bool {
	s := (^Tracker_Send)(data)
	if s.probe != nil {s.probe(s.probe_ctx)}
	if !use_valid(s.dir, s.key, s.plan) || !tracker_send_fresh(data) {return false}
	s.started = true
	return true
}

// Serve exclusively owns the callback that transitions a durable claim to a
// consumed delivery. No network call occurs inside that callback.
tracker_dispatch :: proc(env: ^Env, t: ^Tracker_Mutation, proof: Tracker_Proof, last_seen: i64,
                         data: rawptr, consume: Tracker_Consume, first_write_probe: proc(rawptr) = nil, simulate_sync_failure := false) -> Receipt {
	if consume == nil || last_seen < proof.issued || !env.foreground_admission {return receipt(.Invalid)}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	m, req, valid := tracker_build(t, a)
	if !valid {return receipt(.Invalid)}
	authority, w, r, ok := tracker_bindings(env, t.authority.accounts, a)
	if !ok || authority != t.authority || !tracker_right(t, &req, &w) {return receipt(.Pre_Send)}
	dir := intent_dir(env, false, tracker = true)
	if dir < 0 {return receipt(.Outcome_Unknown)}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	p: Plan_Record
	confirmation := proof.confirmation
	if !tracker_read_plan(dir, &key, proof.id, &p) || !same_digest(&confirmation, &p.confirmation) ||
	   p.body.observed != proof.fingerprint || i64(p.body.issued) != proof.issued ||
	   i64(p.body.expires) != proof.expires || marker(dir, proof.id) != .Absent {return receipt(.Outcome_Unknown)}
	if !tracker_plan_matches(env, dir, &m, &req, &w, &r, &p, &key, proof.confirmation) {return receipt(.Pre_Send)}
	before := unix_now(env)
	if before < last_seen || !fresh(&p.body, before) {return receipt(.Pre_Send)}
	observation, observed := tracker_observation(env, t, &req, &w, &r, a)
	if !observed || observation != p.body.observed {return receipt(.Pre_Send)}
	s: Session
	if !session_open(&s, env, &w) {return receipt(.Pre_Send)}
	defer session_close(&s)
	launch := Tracker_Send{&s, &r, dir, &p, &key, before, false, data, first_write_probe, simulate_sync_failure}
	http, ready := request(&s, spec.get(req.op).method, req.path, "", req.body, req.max_bytes)
	if !ready || !tracker_send_fresh(&launch) {return receipt(.Pre_Send)}
	if !consume(data, &launch, launch.last_seen, tracker_write_marker) {
		return receipt(.Pre_Send if marker(dir, proof.id) == .Absent else .Outcome_Unknown)
	}
	http.before_send = {&launch, tracker_first_write}
	reply, fault := transport.perform(&s.client, http)
	defer transport.response_destroy(&reply)
	if !launch.started {
		if !use_valid(dir, &key, &p) || !store_receipt(dir, &key, &p, .Pre_Send, "") {return receipt(.Outcome_Unknown)}
		return receipt(.Pre_Send)
	}
	if !tracker_send_live(&launch) {return receipt(.Outcome_Unknown)}
	state, id := effect_response(&reply, fault, m.effect, w.policy.subject, secret.expose(s.lease.access), a)
	// The first write gate may have opened before a socket failure. Only
	// explicit provider refusal or authenticated success is conclusive here.
	if state == .Pre_Send || state == .Outcome_Unknown {return receipt(.Outcome_Unknown)}
	if state == .Completed && (!tracker_safe_id(&r, env, id) || !tracker_id_clean(id, secret.expose(s.lease.access))) {
		return receipt(.Outcome_Unknown)
	}
	if state != .Completed {id = ""}
	if !store_receipt(dir, &key, &p, state, id) || !tracker_send_live(&launch) {return receipt(.Outcome_Unknown)}
	return receipt(state, id)
}

// A reply carrying either account's bearer must never become a displayed ID.
@(private)
tracker_safe_id :: proc(binding: ^Binding, env: ^Env, id: string) -> bool {
	if !spec.identifier(id) {return false}
	lease, ok := acquire(env, binding, false)
	defer auth.lease_destroy(&lease)
	return ok && tracker_id_clean(id, secret.expose(lease.access))
}

// Identifiers allow neither percent escapes nor padding. Check plain,
// hexadecimal and the two unpadded base64 spellings that can be valid IDs.
@(private)
tracker_id_clean :: proc(id, token: string) -> bool {
	if token == "" || strings.contains(id, token) {return false}
	encoded: [spec.MAX_ID]u8
	defer mem.zero_explicit(&encoded, size_of(encoded))
	if len(token) <= len(encoded)/2 {
		text := hex(transmute([]u8)token, encoded[:])
		lower: [spec.MAX_ID]u8
		defer mem.zero_explicit(&lower, size_of(lower))
		for byte, i in transmute([]u8)id {
			lower[i] = byte + ('a'-'A') if byte >= 'A' && byte <= 'Z' else byte
		}
		if strings.contains(string(lower[:len(id)]), text) {return false}
	}
	if len(token) <= len(encoded)/4*3 {
		// If standard base64 differs, its '+' or '/' cannot appear in an ID.
		text, err := base64.encode_into_buf(encoded[:], transmute([]u8)token, base64.ENC_URL_TABLE, {.No_Padding})
		if err != nil || strings.contains(id, string(text)) {return false}
	}
	return true
}

tracker_reconcile :: proc(env: ^Env, t: ^Tracker_Mutation, proof: Tracker_Proof) -> Receipt {
	if !env.foreground_admission {return receipt(.Invalid)}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	m, req, valid := tracker_build(t, a)
	if !valid {return receipt(.Invalid)}
	authority, w, r, ok := tracker_bindings(env, t.authority.accounts, a)
	if !ok || authority != t.authority || !tracker_right(t, &req, &w) {return receipt(.Authentication)}
	dir := intent_dir(env, false, tracker = true)
	if dir < 0 {return receipt(.Outcome_Unknown)}
	defer posix.close(dir)
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	p: Plan_Record
	if !tracker_read_plan(dir, &key, proof.id, &p) ||
	   !tracker_plan_matches(env, dir, &m, &req, &w, &r, &p, &key, proof.confirmation) ||
	   p.body.observed != proof.fingerprint || i64(p.body.issued) != proof.issued ||
	   i64(p.body.expires) != proof.expires || !use_valid(dir, &key, &p) {return receipt(.Outcome_Unknown)}
	prior, recorded := read_receipt(dir, &key, &p)
	if !recorded && record_presence(dir, proof.id, ".receipt") != .Absent {return receipt(.Outcome_Unknown)}
	if recorded && (prior.state == .Pre_Send || prior.state == .Authentication || prior.state == .Rejected) {return prior}
	found, complete := tracker_scan(env, t, &req, &w, &r, a)
	if !complete || found.matches != 1 || found.conflict || found.size == 0 ||
	   !directory_live(env, dir, tracker = true) {return receipt(.Outcome_Unknown)}
	id := string(found.id[:found.size])
	if !tracker_safe_id(&w, env, id) || !tracker_safe_id(&r, env, id) || recorded && prior.state == .Completed &&
	   string(prior.id[:prior.id_size]) != id {return receipt(.Outcome_Unknown)}
	if existing, read := read_receipt(dir, &key, &p, ".completion"); read {
		if existing.state == .Completed && string(existing.id[:existing.id_size]) == id {return existing}
		return receipt(.Outcome_Unknown)
	}
	if !store_receipt(dir, &key, &p, .Completed, id, ".completion") {return receipt(.Outcome_Unknown)}
	return receipt(.Completed, id)
}
