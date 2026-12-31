package wrike

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:mem"
import auth "../auth"
import "admin"
import "reader"
import "spec"
import "writer"

INTENT_TTL :: 300

// Explicit workflow authority. Preview binds the readonly revision and
// selection. Apply additionally binds the sealed run and dispatch ticket in
// the exclusive consumption record. Zero values designate standalone CLI.
Workflow_Preview :: struct {
	source, snapshot, instance, step, owner: string,
}
Workflow_Dispatch :: struct {
	preview: Workflow_Preview,
	seal: Digest,
	device, inode, run: u64,
	step, serial: u32,
}

Effect :: union {writer.Change, admin.Group_Removal}

Mutation :: struct {
	account, host: string,
	effect: Effect,
	reader_account: string,
	reader_grant: spec.ID,
	workflow: Workflow_Preview,
}

Effect_Result :: enum u8 {
	Invalid, Planned, Expired, Refused, Authentication, Pre_Send, Rejected, Pending,
	Completed, Outcome_Unknown, Already_Consumed, Stopped,
}

Preview :: struct {
	id: Intent_ID,
	confirmation: Digest,
	operation: spec.ID,
	role: spec.Role,
	target: spec.Target,
	host, correlation: string,
	fields: writer.Facts,
	issued, expires: i64,
}

Receipt :: struct {
	state: Effect_Result,
	id_size: int,
	id: [spec.MAX_ID]u8,
}

@(private)
Effect_Request :: struct {
	op: spec.ID,
	target: spec.Target,
	path, body, correlation: string,
	facts: writer.Facts,
	lookup: reader.Request,
	max_bytes: int,
}

@(private)
build_effect :: proc(m: ^Mutation, a: mem.Allocator) -> (Effect_Request, bool) {
	if m == nil || !spec.account_name(m.account) ||
	   m.host != "" && !spec.host_valid(m.host) || !preview_valid(m.workflow) {
		return {}, false
	}
	switch e in m.effect {
	case writer.Change:
		w, ok := writer.build(e, a)
		if !ok {return {}, false}
		result := Effect_Request{e.op, e.target, w.path, w.body, e.correlation, w.facts, {}, 0}
		if m.reader_account != "" {
			get, allowed := lookup_request(e.op, e.target)
			if !allowed || m.reader_grant != get.op || !spec.account_name(m.reader_account) ||
			   m.reader_account == m.account || !writer.valid_correlation(e.correlation) {
				return {}, false
			}
			result.lookup = get
		} else if m.reader_grant != .Invalid {return {}, false}
		return result, true
	case admin.Group_Removal:
		path, ok := admin.build(e, a)
		if !ok || m.reader_account != "" || m.reader_grant != .Invalid {return {}, false}
		return {op = .Groups_Delete, target = {.Group, e.group}, path = path}, true
	case: return {}, false
	}
	return {}, false
}

mutation_valid :: proc(m: ^Mutation, scratch: mem.Allocator) -> bool {
	_, ok := build_effect(m, scratch)
	return ok
}

@(private)
bytes_of :: proc(value: ^$T) -> []u8 {return (cast(^[size_of(T)]u8)value)[:]}

@(private)
Fixed_Text :: distinct [spec.MAX_ID + 1]u8

@(private)
as_text :: proc(t: ^Fixed_Text) -> string {
	for c, i in t {if c == 0 {return string(t[:i])}}
	return ""
}

@(private)
freeze_text :: proc(s: string) -> Fixed_Text {
	text: Fixed_Text
	if len(s) <= spec.MAX_ID {copy(text[:], s)}
	return text
}

@(private)
Stored_Binding :: struct #packed {
	account, subject, host: Fixed_Text,
	policy: Digest,
	login: auth.Login,
	generation: u64be,
}

@(private)
Plan_Body :: struct #packed {
	version: u8,
	op: spec.ID,
	role: spec.Role,
	target_kind: spec.Target_Kind,
	method: spec.Method,
	id: Intent_ID,
	uid, device, inode, issued, expires: u64be,
	writer_binding, reader_binding: Stored_Binding,
	reader_grant: spec.ID,
	target, correlation: Fixed_Text,
	request, workflow, observed: Digest,
	facts: writer.Facts,
}

@(private)
Plan_Record :: struct #packed {body: Plan_Body, confirmation: Digest}

@(private)
Use_Record :: struct #packed {
	id: Intent_ID,
	confirmation, dispatch, tag: Digest,
}

@(private)
Receipt_Record :: struct #packed {
	id: Intent_ID,
	confirmation: Digest,
	state: Effect_Result,
	identifier: Fixed_Text,
	tag: Digest,
}

@(private)
digest :: proc(text: string) -> Digest {
	result: Digest
	hash.hash_string_to_buffer(.SHA256, text, result[:])
	return result
}

@(private)
frame :: proc(ctx: ^hmac.Context, s: string) {
	size := u64be(len(s))
	hmac.update(ctx, bytes_of(&size))
	hmac.update(ctx, transmute([]u8)s)
}

@(private)
tag :: proc(key: ^Digest, domain: string, bytes: []u8) -> Digest {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key[:])
	frame(&ctx, domain)
	hmac.update(&ctx, bytes)
	result: Digest
	hmac.final(&ctx, result[:])
	return result
}

@(private)
same_digest :: proc(left, right: ^Digest) -> bool {
	return crypto.compare_constant_time(left[:], right[:]) == 1
}

@(private)
request_digest :: proc(r: ^Effect_Request) -> Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	for field in ([?]string{r.path, "", r.body}) {
		size := u64be(len(field))
		hash.update(&h, bytes_of(&size))
		hash.update(&h, transmute([]u8)field)
	}
	out: Digest
	hash.final(&h, out[:])
	return out
}

@(private)
preview_valid :: proc(w: Workflow_Preview) -> bool {
	if w == {} {return true}
	for s in ([?]string{w.source, w.snapshot, w.instance, w.step, w.owner}) {
		if s == "" || !spec.text(s, spec.MAX_ID) {return false}
	}
	return true
}

@(private)
workflow_digest :: proc(w: Workflow_Preview) -> Digest {
	if w == {} {return {}}
	fields := [?]Fixed_Text{freeze_text(w.source), freeze_text(w.snapshot), freeze_text(w.instance),
	                       freeze_text(w.step), freeze_text(w.owner)}
	out: Digest
	hash.hash_bytes_to_buffer(.SHA256, bytes_of(&fields), out[:])
	return out
}

@(private)
dispatch_digest :: proc(w: Workflow_Dispatch) -> Digest {
	if w == {} {return {}}
	data := struct #packed {
		preview, seal: Digest,
		device, inode, run, step, serial: u64be,
	}{workflow_digest(w.preview), w.seal, u64be(w.device), u64be(w.inode), u64be(w.run),
	  u64be(w.step), u64be(w.serial)}
	out: Digest
	hash.hash_bytes_to_buffer(.SHA256, bytes_of(&data), out[:])
	return out
}

@(private)
binding_record :: proc(b: ^Binding) -> Stored_Binding {
	if b.auth.generation == 0 {return {}}
	return {freeze_text(b.policy.account), freeze_text(b.policy.subject), freeze_text(b.policy.host),
	        digest(b.policy.canonical), b.auth.login, u64be(b.auth.generation)}
}

@(private)
intent_record :: proc(id: Intent_ID, env: ^Env, w, r: ^Binding, m: ^Mutation, req: ^Effect_Request,
                      issued: i64, observed: Digest) -> Plan_Body {
	row := spec.get(req.op)
	return {
		version = spec.VERSION, id = id, op = req.op, role = row.role,
		target_kind = req.target.kind, method = row.method,
		uid = u64be(env.owner.uid), device = u64be(env.owner.device), inode = u64be(env.owner.inode),
		issued = u64be(issued), expires = u64be(issued + INTENT_TTL),
		writer_binding = binding_record(w), reader_binding = binding_record(r),
		reader_grant = m.reader_grant, target = freeze_text(req.target.id),
		correlation = freeze_text(req.correlation), request = request_digest(req),
		workflow = workflow_digest(m.workflow), observed = observed, facts = req.facts,
	}
}

@(private)
valid_plan :: proc(p: ^Plan_Record, key: ^Digest, id: Intent_ID, owner: Root_Identity) -> bool {
	v := &p.body
	row := spec.get(v.op)
	if id == {} || v.id != id || v.version != spec.VERSION || row.role == .Reader ||
	   row.role == .Invalid || v.role != row.role || v.method != row.method ||
	   (Root_Identity{u64(v.uid), u64(v.device), u64(v.inode)}) != owner ||
	   u64(v.issued) > u64(max(i64) - INTENT_TTL) || v.expires != v.issued + INTENT_TTL ||
	   !spec.valid_target(v.op, v.target_kind) || !spec.identifier(as_text(&v.target)) {
		return false
	}
	expected := tag(key, "noko/wrike/v1/plan", bytes_of(v))
	return same_digest(&expected, &p.confirmation)
}

@(private)
fresh :: proc(p: ^Plan_Body, now: i64) -> bool {
	return now >= i64(p.issued) && now < i64(p.expires)
}
